import Foundation

/// The requests the network inspector lists, kept once for iOS and Android.
///
/// Each platform captures with its own stack (a `URLProtocol` and WKWebView on iOS, OkHttp, WebView
/// and Foundation on Android), builds a `NetworkInspectorRequest` and adds it here. The inspector
/// screens, HAR export, cURL, the request log, the agent snapshot and the floating button's count all
/// read this store, so both platforms filter, cap, delete and export the same way.
///
/// Thread-safe and synchronous: capture callbacks and the panel call it from any thread.
public final class NetworkCaptureStore: @unchecked Sendable {
    public static let shared = NetworkCaptureStore()

    /// Requests kept when nothing else is configured; older ones are dropped first.
    public static let defaultCapacity = 10_000
    /// WebView requests kept when nothing else is configured, within `capacity`.
    public static let defaultWebViewCapacity = 1_000

    public static let httpSource = "http"
    public static let webViewSource = "webview"

    private let lock = NSLock()
    private var requests: [NetworkInspectorRequest] = []
    private var storedCapacity: Int
    private var storedWebViewCapacity: Int

    public init(
        capacity: Int = NetworkCaptureStore.defaultCapacity,
        webViewCapacity: Int = NetworkCaptureStore.defaultWebViewCapacity
    ) {
        storedCapacity = max(1, capacity)
        storedWebViewCapacity = max(1, webViewCapacity)
    }

    /// Most recent requests kept, across sources. Lowering it drops the oldest at once.
    public var capacity: Int {
        get { lock.withLock { storedCapacity } }
        set { lock.withLock { storedCapacity = max(1, newValue); trim() } }
    }

    /// Most recent WebView requests kept. A WebView request never pushes out an HTTP one.
    public var webViewCapacity: Int {
        get { lock.withLock { storedWebViewCapacity } }
        set { lock.withLock { storedWebViewCapacity = max(1, newValue); trim() } }
    }

    /// Adds a captured request. Answers false when a request with the same id is already stored.
    @discardableResult
    public func add(_ request: NetworkInspectorRequest) -> Bool {
        lock.withLock {
            guard !requests.contains(where: { $0.id == request.id }) else { return false }
            requests.append(request)
            trim()
            return true
        }
    }

    public func contains(id: String) -> Bool {
        lock.withLock { requests.contains { $0.id == id } }
    }

    /// Every stored request, oldest first.
    public func all() -> [NetworkInspectorRequest] {
        lock.withLock { requests }
    }

    /// The requests a feature lists, oldest first. See `belongs(_:to:)`.
    public func requests(featureID: String) -> [NetworkInspectorRequest] {
        lock.withLock { requests.filter { Self.belongs($0, to: featureID) } }
    }

    public func request(id: String) -> NetworkInspectorRequest? {
        lock.withLock { requests.first { $0.id == id } }
    }

    public func count(source: String? = nil) -> Int {
        lock.withLock { source.map { source in requests.count { $0.source == source } } ?? requests.count }
    }

    /// Removes one request. Answers the removed request, nil when it was not stored.
    @discardableResult
    public func remove(id: String) -> NetworkInspectorRequest? {
        lock.withLock {
            guard let index = requests.firstIndex(where: { $0.id == id }) else { return nil }
            return requests.remove(at: index)
        }
    }

    /// Removes the requests a feature lists and answers how many went.
    @discardableResult
    public func clear(featureID: String) -> Int {
        lock.withLock {
            let before = requests.count
            requests.removeAll { Self.belongs($0, to: featureID) }
            return before - requests.count
        }
    }

    public func removeAll() {
        lock.withLock { requests.removeAll() }
    }

    /// The inspector's `{"requests": [...]}` for a feature, oldest first.
    public func snapshotJSON(featureID: String) -> String {
        NetworkInspectorRequest.snapshotJSON(requests(featureID: featureID))
    }

    /// A HAR 1.2 log of the requests a feature lists, masked with `sanitizer` when one is given.
    public func harJSON(featureID: String, sanitizer: NetworkSanitizer? = nil) -> String? {
        let captures = requests(featureID: featureID).map { request in
            sanitizer.map { $0.sanitize(request.harCapture) } ?? request.harCapture
        }
        guard !captures.isEmpty else { return nil }
        return HAREncoder.encodeJSON(captures)
    }

    /// Which requests a feature lists: WebView traffic under `webview_network`, the rest under `http`
    /// and `har_export`, and of those the ones with a GraphQL operation under `graphql`.
    public static func belongs(_ request: NetworkInspectorRequest, to featureID: String) -> Bool {
        switch featureID {
        case "webview_network":
            request.source == webViewSource
        case "graphql":
            request.source != webViewSource && !request.graphqlOperation.isEmpty
        default:
            request.source != webViewSource
        }
    }

    /// Drops WebView requests past their limit first, so they never push out an HTTP request, then
    /// the oldest of all past `capacity`. Call with the lock held.
    private func trim() {
        let webViewCount = requests.count { $0.source == Self.webViewSource }
        if webViewCount > storedWebViewCapacity {
            var excess = webViewCount - storedWebViewCapacity
            requests.removeAll { request in
                guard excess > 0, request.source == Self.webViewSource else { return false }
                excess -= 1
                return true
            }
        }
        if requests.count > storedCapacity {
            requests.removeFirst(requests.count - storedCapacity)
        }
    }
}

public extension NetworkInspectorRequest {
    /// The HAR view of this request. A request without a response exports as status 0 with the
    /// error as body.
    var harCapture: HARCapture {
        let requestBody = requestBodyBase64.flatMap { Data(base64Encoded: $0) }
        let responseBody = responseBodyBase64.flatMap { Data(base64Encoded: $0) }
        let status = Int(statusCode) ?? 0
        return HARCapture(
            request: HARRequest(
                method: method,
                url: url,
                headers: requestHeaders,
                body: Self.harBody(text: self.requestBody, data: requestBody)
            ),
            response: HARResponse(
                status: status,
                headers: responseHeaders,
                body: Self.harBody(text: self.responseBody, data: responseBody) ?? (error.isEmpty ? nil : error)
            ),
            startedDateTime: Date(timeIntervalSince1970: Double(timestampMilliseconds) / 1_000),
            time: Double(durationMilliseconds)
        )
    }

    /// The request body as captured, for resending it.
    var requestBodyData: Data {
        requestBodyBase64.flatMap { Data(base64Encoded: $0) } ?? Data(requestBody.utf8)
    }

    private static func harBody(text: String, data: Data?) -> String? {
        if !text.isEmpty { return text }
        guard let data, !data.isEmpty else { return nil }
        return "<binary>"
    }
}
