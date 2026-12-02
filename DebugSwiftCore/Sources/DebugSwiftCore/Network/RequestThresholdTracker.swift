import Foundation

/// Counts requests in a time window, records when a limit is exceeded and, when asked to, says which
/// requests to block. Kept once for iOS and Android: both count, block, report and export the same way.
///
/// A request is counted against its endpoint's limit when one is set, otherwise against the global
/// limit. The endpoint is the URL's first two path components, or its host when it has no path.
/// Thread-safe and synchronous. Each platform saves `settings` where it keeps its preferences.
public final class RequestThresholdTracker: @unchecked Sendable {
    public static let shared = RequestThresholdTracker()

    /// Breaches kept, newest last.
    public static let maxBreaches = 1_000
    /// Requests are kept at least this long, so a longer window set later still has them.
    public static let minimumHistory: TimeInterval = 300
    public static let defaultAlertEmoji = "⚠️"
    public static let defaultAlertMessage = "Request limit exceeded!"

    public struct EndpointLimit: Codable, Sendable, Equatable {
        public var limit: Int
        public var timeWindow: TimeInterval

        public init(limit: Int, timeWindow: TimeInterval = 60) {
            self.limit = max(1, limit)
            self.timeWindow = max(1, timeWindow)
        }
    }

    public struct Settings: Codable, Sendable, Equatable {
        public var isEnabled = false
        public var limit = 1_000
        public var timeWindow: TimeInterval = 60
        public var shouldBlockRequests = false
        public var alertEmoji = RequestThresholdTracker.defaultAlertEmoji
        public var alertMessage = RequestThresholdTracker.defaultAlertMessage
        public var endpointLimits: [String: EndpointLimit] = [:]

        public init() {}
    }

    public struct Breach: Codable, Sendable, Equatable {
        public let timestamp: Date
        public let requestCount: Int
        public let threshold: Int
        /// The endpoint whose own limit was exceeded; nil for the global limit.
        public let endpoint: String?
        public let message: String
    }

    private struct Request {
        /// Seconds on the monotonic clock: a change to the device's clock doesn't move a window.
        let time: TimeInterval
        let endpoint: String
    }

    private let lock = NSLock()
    /// The wall clock, for the date a breach shows.
    private let now: @Sendable () -> Date
    /// A clock that only moves forward, for the windows.
    private let uptime: @Sendable () -> TimeInterval
    private var stored = Settings()
    private var requests: [Request] = []
    private var breachList: [Breach] = []

    /// Seconds on `ContinuousClock`, which only moves forward and keeps counting while the device
    /// sleeps (as Android's `elapsedRealtime` does), so a window can expire during sleep.
    @Sendable public static func continuousSeconds() -> TimeInterval {
        let elapsed = ContinuousClock.now - continuousStart
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    }

    private static let continuousStart = ContinuousClock.now

    /// - Parameters:
    ///   - now: The wall clock breaches are dated with.
    ///   - uptime: Seconds that only move forward, which the windows are measured in.
    public init(
        now: @escaping @Sendable () -> Date = Date.init,
        uptime: @escaping @Sendable () -> TimeInterval = RequestThresholdTracker.continuousSeconds
    ) {
        self.now = now
        self.uptime = uptime
    }

    // MARK: - Settings

    public var settings: Settings {
        lock.withLock { stored }
    }

    /// Replaces the settings, as a platform does when it loads its saved preferences.
    public func load(_ settings: Settings) {
        update { $0 = settings }
    }

    /// Changes the settings under one lock. Limits stay at least 1 and windows at least 1 second;
    /// turning tracking on or off starts the count again (breaches stay).
    /// - Parameter restartCount: Also forget the counted requests, as turning tracking on does on
    ///   Android even when it was on already.
    public func update(restartCount: Bool = false, _ change: (inout Settings) -> Void) {
        lock.withLock {
            if restartCount { requests.removeAll() }
            let wasEnabled = stored.isEnabled
            change(&stored)
            stored.limit = max(1, stored.limit)
            stored.timeWindow = max(1, stored.timeWindow)
            stored.endpointLimits = stored.endpointLimits
                .filter { !$0.key.isEmpty }
                .mapValues { EndpointLimit(limit: $0.limit, timeWindow: $0.timeWindow) }
            if stored.isEnabled != wasEnabled || !stored.isEnabled { requests.removeAll() }
        }
    }

    // MARK: - Requests

    /// The endpoint a URL counts under: its first two path components, else its host.
    public static func endpoint(for url: String) -> String {
        guard let components = URLComponents(string: url) else { return "unknown" }
        // Split the encoded path first, then decode each segment, as iOS's `pathComponents` and
        // Android's `pathSegments` did: an encoded `/` (`%2F`) stays inside its segment.
        let path = components.percentEncodedPath.split(separator: "/")
            .map { $0.removingPercentEncoding ?? String($0) }
            // A segment that decodes to blank (`%20`) is skipped, as Android's `pathSegments` reading did.
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .prefix(2)
        if !path.isEmpty { return path.joined(separator: "/") }
        return components.host ?? "unknown"
    }

    /// Whether blocking is on and the request's limit is already reached, so it should not be sent.
    /// Call before `track`: the request being decided on isn't counted yet.
    public func shouldBlock(url: String) -> Bool {
        lock.withLock {
            guard stored.isEnabled, stored.shouldBlockRequests else { return false }
            let (limit, window, endpoint) = rule(for: Self.endpoint(for: url))
            return count(endpoint: endpoint, window: window, at: uptime()) >= limit
        }
    }

    /// Decides whether to block a request and counts it, under one lock, so requests starting at
    /// the same time can't all see room under the limit. The request is counted either way.
    public func admit(url: String) -> (blocked: Bool, breach: Breach?) {
        lock.withLock {
            guard stored.isEnabled else { return (false, nil) }
            let time = uptime()
            let (limit, window, endpoint) = rule(for: Self.endpoint(for: url))
            let blocked = stored.shouldBlockRequests && count(endpoint: endpoint, window: window, at: time) >= limit
            return (blocked, trackLocked(url: url, at: time))
        }
    }

    /// Counts a request. Answers the breach when it takes its limit past the threshold.
    @discardableResult
    public func track(url: String) -> Breach? {
        lock.withLock { trackLocked(url: url, at: uptime()) }
    }

    /// `track` with the lock held.
    private func trackLocked(url: String, at time: TimeInterval) -> Breach? {
        guard stored.isEnabled else { return nil }
        let endpoint = Self.endpoint(for: url)
        requests.append(Request(time: time, endpoint: endpoint))
        let keep = ([stored.timeWindow, Self.minimumHistory] + stored.endpointLimits.values.map(\.timeWindow)).max() ?? Self.minimumHistory
        requests.removeAll { time - $0.time > keep }

        let (limit, window, limitedEndpoint) = rule(for: endpoint)
        let count = count(endpoint: limitedEndpoint, window: window, at: time)
        guard count > limit else { return nil }
        let emoji = limitedEndpoint == nil ? stored.alertEmoji : Self.defaultAlertEmoji
        let text = limitedEndpoint == nil ? stored.alertMessage : Self.defaultAlertMessage
        let breach = Breach(
            timestamp: now(),
            requestCount: count,
            threshold: limit,
            endpoint: limitedEndpoint,
            message: "\(emoji) \(text) (\(count)/\(limit))"
        )
        breachList.append(breach)
        if breachList.count > Self.maxBreaches {
            breachList.removeFirst(breachList.count - Self.maxBreaches)
        }
        return breach
    }

    /// Requests in the window: an endpoint's own window when it has a limit, else the global one.
    /// Without an endpoint, every request in the global window.
    public func currentCount(endpoint: String? = nil) -> Int {
        lock.withLock {
            guard stored.isEnabled else { return 0 }
            guard let endpoint else { return count(endpoint: nil, window: stored.timeWindow, at: uptime()) }
            let window = stored.endpointLimits[endpoint]?.timeWindow ?? stored.timeWindow
            return count(endpoint: endpoint, window: window, at: uptime())
        }
    }

    public func breaches() -> [Breach] {
        lock.withLock { breachList }
    }

    /// Forgets the counted requests and the breaches; settings stay.
    public func clearHistory() {
        lock.withLock {
            requests.removeAll()
            breachList.removeAll()
        }
    }

    // MARK: - Text

    /// The Request Threshold screen's text: a `threshold|enabled|limit|window|blocking|count|breaches`
    /// line, then the endpoint limits and the five newest breaches.
    public func snapshotText() -> String {
        let (settings, count, breaches) = report()
        let endpoints = settings.endpointLimits.sorted { $0.key < $1.key }
            .map { "\($0.key) — \($0.value.limit) per \(Self.seconds($0.value.timeWindow))s" }
            .joined(separator: "\n")
        let recent = breaches.suffix(5).reversed()
            .map { "\(Self.timeFormatter.string(from: $0.timestamp)) · \($0.message)" }
            .joined(separator: "\n")
        // The screen reads whole seconds on this line.
        let window = Int(exactly: settings.timeWindow.rounded()) ?? 60
        return "threshold|\(settings.isEnabled)|\(settings.limit)|\(window)|\(settings.shouldBlockRequests)|\(count)|\(breaches.count)\n"
            + "ENDPOINT LIMITS\n\(endpoints.isEmpty ? "No endpoint limits configured." : endpoints)\n\n"
            + "RECENT BREACHES\n\(recent.isEmpty ? "No threshold breaches." : recent)"
    }

    /// The text Export Logs shares.
    public func logs() -> String {
        let (settings, count, breaches) = report()
        var text = "=== Network Request Threshold Logs ===\n\n"
        text += "Configuration:\n"
        text += "- Global Threshold: \(settings.limit) requests per \(Self.seconds(settings.timeWindow))s\n"
        text += "- Tracking Enabled: \(settings.isEnabled)\n"
        text += "- Request Blocking: \(settings.shouldBlockRequests)\n\n"
        text += "Endpoint Thresholds:\n"
        for (endpoint, limit) in settings.endpointLimits.sorted(by: { $0.key < $1.key }) {
            text += "- \(endpoint): \(limit.limit) per \(Self.seconds(limit.timeWindow))s\n"
        }
        text += "\nCurrent Request Count: \(count)\n\n"
        text += "Breach History:\n"
        for breach in breaches.suffix(10) {
            text += "- \(Self.timeFormatter.string(from: breach.timestamp)): \(breach.message)\n"
        }
        return text
    }

    // MARK: - Private

    /// Settings, the current count and the breaches read together, so a report can't mix states.
    private func report() -> (settings: Settings, count: Int, breaches: [Breach]) {
        lock.withLock {
            let count = stored.isEnabled ? count(endpoint: nil, window: stored.timeWindow, at: uptime()) : 0
            return (stored, count, breachList)
        }
    }

    /// A window as written: whole seconds without a fraction, otherwise as the number is.
    static func seconds(_ value: TimeInterval) -> String {
        if let whole = Int(exactly: value) { return String(whole) }
        return String(value)
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    /// The limit a request counts against: its endpoint's (with that endpoint) or the global one
    /// (endpoint nil, every request counts). Lock held.
    private func rule(for endpoint: String) -> (limit: Int, window: TimeInterval, endpoint: String?) {
        if let own = stored.endpointLimits[endpoint] { return (own.limit, own.timeWindow, endpoint) }
        return (stored.limit, stored.timeWindow, nil)
    }

    /// Requests within `window` of `date`, of one endpoint or of all. Lock held.
    private func count(endpoint: String?, window: TimeInterval, at time: TimeInterval) -> Int {
        requests.count { request in
            time - request.time <= window && (endpoint == nil || request.endpoint == endpoint)
        }
    }
}
