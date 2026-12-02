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
        let date: Date
        let endpoint: String
    }

    private let lock = NSLock()
    private let now: @Sendable () -> Date
    private var stored = Settings()
    private var requests: [Request] = []
    private var breachList: [Breach] = []

    public init(now: @escaping @Sendable () -> Date = Date.init) {
        self.now = now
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
    public func update(_ change: (inout Settings) -> Void) {
        lock.withLock {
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
        let path = components.percentEncodedPath.split(separator: "/").filter { !$0.isEmpty }.prefix(2)
            .map { $0.removingPercentEncoding ?? String($0) }
        if !path.isEmpty { return path.joined(separator: "/") }
        return components.host ?? "unknown"
    }

    /// Whether blocking is on and the request's limit is already reached, so it should not be sent.
    /// Call before `track`: the request being decided on isn't counted yet.
    public func shouldBlock(url: String) -> Bool {
        lock.withLock {
            guard stored.isEnabled, stored.shouldBlockRequests else { return false }
            let (limit, window, endpoint) = rule(for: Self.endpoint(for: url))
            return count(endpoint: endpoint, window: window, at: now()) >= limit
        }
    }

    /// Decides whether to block a request and counts it, under one lock, so requests starting at
    /// the same time can't all see room under the limit. The request is counted either way.
    public func admit(url: String) -> (blocked: Bool, breach: Breach?) {
        lock.withLock {
            guard stored.isEnabled else { return (false, nil) }
            let (limit, window, endpoint) = rule(for: Self.endpoint(for: url))
            let blocked = stored.shouldBlockRequests && count(endpoint: endpoint, window: window, at: now()) >= limit
            return (blocked, trackLocked(url: url))
        }
    }

    /// Counts a request. Answers the breach when it takes its limit past the threshold.
    @discardableResult
    public func track(url: String) -> Breach? {
        lock.withLock { trackLocked(url: url) }
    }

    /// `track` with the lock held.
    private func trackLocked(url: String) -> Breach? {
        guard stored.isEnabled else { return nil }
        let date = now()
        let endpoint = Self.endpoint(for: url)
        requests.append(Request(date: date, endpoint: endpoint))
        let keep = ([stored.timeWindow, Self.minimumHistory] + stored.endpointLimits.values.map(\.timeWindow)).max() ?? Self.minimumHistory
        requests.removeAll { date.timeIntervalSince($0.date) > keep }

        let (limit, window, limitedEndpoint) = rule(for: endpoint)
        let count = count(endpoint: limitedEndpoint, window: window, at: date)
        guard count > limit else { return nil }
        let emoji = limitedEndpoint == nil ? stored.alertEmoji : Self.defaultAlertEmoji
        let text = limitedEndpoint == nil ? stored.alertMessage : Self.defaultAlertMessage
        let breach = Breach(
            timestamp: date,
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
            guard let endpoint else { return count(endpoint: nil, window: stored.timeWindow, at: now()) }
            let window = stored.endpointLimits[endpoint]?.timeWindow ?? stored.timeWindow
            return count(endpoint: endpoint, window: window, at: now())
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
        let settings = settings
        let count = currentCount()
        let breaches = breaches()
        let endpoints = settings.endpointLimits.sorted { $0.key < $1.key }
            .map { "\($0.key) — \($0.value.limit) per \(Int($0.value.timeWindow))s" }
            .joined(separator: "\n")
        let recent = breaches.suffix(5).reversed()
            .map { "\(Self.timeFormatter.string(from: $0.timestamp)) · \($0.message)" }
            .joined(separator: "\n")
        return "threshold|\(settings.isEnabled)|\(settings.limit)|\(Int(settings.timeWindow))|\(settings.shouldBlockRequests)|\(count)|\(breaches.count)\n"
            + "ENDPOINT LIMITS\n\(endpoints.isEmpty ? "No endpoint limits configured." : endpoints)\n\n"
            + "RECENT BREACHES\n\(recent.isEmpty ? "No threshold breaches." : recent)"
    }

    /// The text Export Logs shares.
    public func logs() -> String {
        let settings = settings
        var text = "=== Network Request Threshold Logs ===\n\n"
        text += "Configuration:\n"
        text += "- Global Threshold: \(settings.limit) requests per \(Int(settings.timeWindow))s\n"
        text += "- Tracking Enabled: \(settings.isEnabled)\n"
        text += "- Request Blocking: \(settings.shouldBlockRequests)\n\n"
        text += "Endpoint Thresholds:\n"
        for (endpoint, limit) in settings.endpointLimits.sorted(by: { $0.key < $1.key }) {
            text += "- \(endpoint): \(limit.limit) per \(Int(limit.timeWindow))s\n"
        }
        text += "\nCurrent Request Count: \(currentCount())\n\n"
        text += "Breach History:\n"
        for breach in breaches().suffix(10) {
            text += "- \(Self.timeFormatter.string(from: breach.timestamp)): \(breach.message)\n"
        }
        return text
    }

    // MARK: - Private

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
    private func count(endpoint: String?, window: TimeInterval, at date: Date) -> Int {
        requests.count { request in
            date.timeIntervalSince(request.date) <= window && (endpoint == nil || request.endpoint == endpoint)
        }
    }
}
