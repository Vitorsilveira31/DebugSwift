import Foundation
import Testing
@testable import DebugSwiftCore

struct RequestThresholdTrackerTests {
    /// A clock the test moves; the tracker reads it under its own lock, the test advances it here.
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var seconds: TimeInterval = 1_000_000
        private var wall: TimeInterval = 1_000_000
        var date: Date { lock.withLock { Date(timeIntervalSince1970: wall) } }
        var uptime: TimeInterval { lock.withLock { seconds } }
        /// Time passing: both clocks move.
        func advance(_ by: TimeInterval) { lock.withLock { seconds += by; wall += by } }
        /// The device's clock being set: only the wall clock moves.
        func setWallClock(by: TimeInterval) { lock.withLock { wall += by } }
    }

    private func tracker(_ clock: Clock, _ change: (inout RequestThresholdTracker.Settings) -> Void) -> RequestThresholdTracker {
        let tracker = RequestThresholdTracker(now: { clock.date }, uptime: { clock.uptime })
        tracker.update { settings in
            settings.isEnabled = true
            change(&settings)
        }
        return tracker
    }

    @Test func namesTheEndpointAfterTheFirstTwoPathComponents() {
        #expect(RequestThresholdTracker.endpoint(for: "https://a.test/v1/users/42?x=1") == "v1/users")
        #expect(RequestThresholdTracker.endpoint(for: "https://a.test/") == "a.test")
        #expect(RequestThresholdTracker.endpoint(for: "https://a.test") == "a.test")
        // An encoded slash stays in its segment, as both platforms read it before.
        #expect(RequestThresholdTracker.endpoint(for: "https://a.test/v1/a%2Fb/42") == "v1/a/b")
        #expect(RequestThresholdTracker.endpoint(for: "https://a.test/caf%C3%A9/x") == "café/x")
        #expect(RequestThresholdTracker.endpoint(for: "https://a.test/v1/%20/login") == "v1/login")
    }

    @Test func countsNothingWhileOff() {
        let tracker = RequestThresholdTracker()
        #expect(tracker.track(url: "https://a.test/x") == nil)
        #expect(tracker.currentCount() == 0)
    }

    @Test func recordsABreachPastTheGlobalLimit() throws {
        let clock = Clock()
        let tracker = tracker(clock) { $0.limit = 2; $0.alertEmoji = "🚨"; $0.alertMessage = "Too many" }
        #expect(tracker.track(url: "https://a.test/a") == nil)
        #expect(tracker.track(url: "https://a.test/b") == nil)
        let breach = try #require(tracker.track(url: "https://a.test/c"))
        #expect(breach.requestCount == 3)
        #expect(breach.threshold == 2)
        #expect(breach.endpoint == nil)
        #expect(breach.message == "🚨 Too many (3/2)")
        #expect(tracker.breaches().count == 1)
    }

    @Test func anEndpointLimitCountsOnlyThatEndpointInItsOwnWindow() throws {
        let clock = Clock()
        let tracker = tracker(clock) { $0.endpointLimits = ["v1/login": .init(limit: 1, timeWindow: 10)] }
        tracker.track(url: "https://a.test/v1/other")
        #expect(tracker.track(url: "https://a.test/v1/login") == nil)
        clock.advance(11)
        #expect(tracker.track(url: "https://a.test/v1/login") == nil)
        let breach = try #require(tracker.track(url: "https://a.test/v1/login"))
        #expect(breach.endpoint == "v1/login")
        #expect(breach.message == "⚠️ Request limit exceeded! (2/1)")
    }

    @Test func blocksOnlyWhenAskedAndTheLimitIsReached() {
        let clock = Clock()
        let tracker = tracker(clock) { $0.limit = 1 }
        tracker.track(url: "https://a.test/a")
        #expect(!tracker.shouldBlock(url: "https://a.test/a"))
        tracker.update { $0.shouldBlockRequests = true }
        #expect(tracker.shouldBlock(url: "https://a.test/a"))
        clock.advance(61)
        #expect(!tracker.shouldBlock(url: "https://a.test/a"))
    }

    @Test func concurrentRequestsCanNotAllGetUnderTheLimit() async {
        let clock = Clock()
        let tracker = tracker(clock) { $0.limit = 1; $0.shouldBlockRequests = true }
        let blocked = await withTaskGroup(of: Bool.self) { group in
            for _ in 0 ..< 20 { group.addTask { tracker.admit(url: "https://a.test/a").blocked } }
            return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
        }
        #expect(blocked == 19)
        #expect(tracker.currentCount() == 20)
    }

    @Test func theDefaultWindowClockMovesForward() async throws {
        let first = RequestThresholdTracker.continuousSeconds()
        try await Task.sleep(nanoseconds: 20_000_000)
        #expect(RequestThresholdTracker.continuousSeconds() > first)
    }

    @Test func settingTheDeviceClockDoesNotMoveTheWindow() {
        let clock = Clock()
        let tracker = tracker(clock) { $0.limit = 1; $0.shouldBlockRequests = true }
        tracker.track(url: "https://a.test/a")
        clock.setWallClock(by: -3_600)
        #expect(tracker.shouldBlock(url: "https://a.test/a"))
        clock.advance(61)
        #expect(!tracker.shouldBlock(url: "https://a.test/a"))
    }

    @Test func turningTrackingOffForgetsTheCountButClearingKeepsTheSettings() {
        let clock = Clock()
        let tracker = tracker(clock) { $0.limit = 1 }
        tracker.track(url: "https://a.test/a")
        tracker.track(url: "https://a.test/a")
        tracker.clearHistory()
        #expect(tracker.currentCount() == 0)
        #expect(tracker.breaches().isEmpty)
        #expect(tracker.settings.limit == 1)
        tracker.track(url: "https://a.test/a")
        tracker.update { $0.isEnabled = false }
        tracker.update { $0.isEnabled = true }
        #expect(tracker.currentCount() == 0)
    }

    @Test func keepsLimitsAndWindowsAtLeastOne() {
        let tracker = RequestThresholdTracker()
        tracker.update { $0.limit = 0; $0.timeWindow = 0; $0.endpointLimits = ["": .init(limit: 3), "a/b": .init(limit: 0, timeWindow: 0)] }
        #expect(tracker.settings.limit == 1)
        #expect(tracker.settings.timeWindow == 1)
        #expect(tracker.settings.endpointLimits == ["a/b": .init(limit: 1, timeWindow: 1)])
    }

    @Test func restartingTheCountKeepsTheBreaches() {
        let clock = Clock()
        let tracker = tracker(clock) { $0.limit = 1 }
        tracker.track(url: "https://a.test/a")
        tracker.track(url: "https://a.test/a")
        tracker.update(restartCount: true) { $0.isEnabled = true }
        #expect(tracker.currentCount() == 0)
        #expect(tracker.breaches().count == 1)
    }

    @Test func logsWriteFractionalWindows() {
        let tracker = RequestThresholdTracker()
        tracker.update { $0.timeWindow = 1.5; $0.endpointLimits = ["a/b": .init(limit: 2, timeWindow: 2.5)] }
        let logs = tracker.logs()
        #expect(logs.contains("requests per 1.5s"))
        #expect(logs.contains("- a/b: 2 per 2.5s"))
        #expect(RequestThresholdTracker.seconds(60) == "60")
    }

    @Test func snapshotTextIsWhatTheScreenReads() {
        let clock = Clock()
        let tracker = tracker(clock) { $0.limit = 5; $0.timeWindow = 30; $0.endpointLimits = ["v1/a": .init(limit: 2, timeWindow: 10)] }
        tracker.track(url: "https://a.test/x")
        let lines = tracker.snapshotText().components(separatedBy: "\n")
        #expect(lines[0] == "threshold|true|5|30|false|1|0")
        #expect(lines[1] == "ENDPOINT LIMITS")
        #expect(lines[2] == "v1/a — 2 per 10s")
        #expect(lines.last == "No threshold breaches.")
    }

    @Test func settingsRoundTripAsJSON() throws {
        var settings = RequestThresholdTracker.Settings()
        settings.isEnabled = true
        settings.endpointLimits = ["v1/a": .init(limit: 3, timeWindow: 20)]
        let data = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(RequestThresholdTracker.Settings.self, from: data) == settings)
    }
}
