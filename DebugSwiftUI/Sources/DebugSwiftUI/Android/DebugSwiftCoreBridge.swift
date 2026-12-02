#if os(Android)
import DebugSwiftCore
import Foundation
import SkipFuse

/// Kotlin's way into DebugSwiftCore, so the Android runtime uses the same logic as iOS instead of a
/// Kotlin copy. Kotlin calls `DebugSwiftCoreBridge.call(operation, json)` (Skip/DebugSwiftCoreBridge.kt),
/// which lands in the exported function below and answers JSON.
///
/// - `sanitizer.configure`: `{headers?, queryParameters?, bodyKeys?, redactsURLPassword?}`; a list
///   left out keeps its current value.
/// - `sanitizer.defaults`: the default `headers`, `queryParameters` and `bodyKeys`.
/// - `url.matches`: `{url, patterns, full, queryExact}`; whether the URL matches any of the wildcard
///   patterns, as iOS matches injection and rewrite rules: `full` for the whole URL rather than a part,
///   `queryExact` for exactly the pattern's query items rather than at least them.
/// - `graphql.label`: `{body}`; the operation label the inspector lists ("Query: GetUser"), or "".
/// - `har.encode`: `{records: [{method, url, startedAt (ms), durationMs, status, requestHeaders,
///   responseHeaders, requestBody, responseBody}]}`; answers `{json}`, a HAR 1.2 log.
/// - `curl.command`: `{method, url, headers, body}`; a cURL command, credentials masked.
/// - `agent.snapshot`: `{app, device, metrics, network: [{method, url, status, durationMs, error?}],
///   agentLog: {path, enabled, sessionId}}`; answers `{json}`, the `agent-snapshot.json` iOS writes.
/// - `sanitize.record`: `{url, requestHeaders, responseHeaders, requestBody, responseBody,
///   decryptedResponseBody}`, headers as `{name: [values]}`; answers the same fields masked.
/// - `body.text`: `{bytes (Base64), contentType}`; answers `{text}`, the body read as
///   `NetworkSanitizer.decodedText` reads it (the placeholder when it can't be).
/// - `network.rows`: `{records: [{id, url, method, statusCode, startedAt (ms), durationMs,
///   requestHeaders, responseHeaders, requestBody, responseBody, decryptedResponseBody, error,
///   source, graphqlOperation?, requestBytes?, responseBytes?}]}`; answers `{json}`, the network
///   inspector's `{"requests": [...]}`.
/// - `network.log`: `{record}`, one record as for `network.rows`; answers `{text}`, the request log
///   the inspector copies.
/// - `store.add`: `{record}`, one record as for `network.rows`; adds it to `NetworkCaptureStore`, the
///   request list iOS keeps too, and answers `{added}`.
/// - `store.snapshot`: `{featureID}`; answers `{json}`, the inspector's `{"requests": [...]}` for
///   that feature, oldest first.
/// - `store.request`: `{id}`; answers `{record}`, the stored row as the inspector decodes it, or `{}`.
/// - `store.remove`: `{id}`; answers `{removed}`.
/// - `store.clear`: `{featureID}`; removes the rows that feature lists and answers `{count}`.
/// - `store.har`: `{featureID}`; answers `{json}`, a HAR 1.2 log of that feature, or "" when empty.
/// - `store.configure`: `{capacity?, webViewCapacity?}`; how many rows, and WebView rows, are kept.
/// - `history.open`: `{directory, isEnabled?, retentionDays?, batchSize?}`; opens `NetworkSessionHistory`,
///   the Session History iOS keeps too, in that folder and applies the settings.
/// - `history.configure`: `{isEnabled?, retentionDays?, batchSize?}`.
/// - `history.add`: `{record, requestBodyCut?, responseBodyCut?}`, one record as for `network.rows`,
///   already masked, and whether the capture kept only part of a body; answers `{added}`.
/// - `history.sessions`: answers `{json}`, the Session History screen's `{"sessions": [...], "retentionDays": n}`.
/// - `history.requests`: `{sessionID}`; answers `{json}`, that session's `{"requests": [...]}`.
/// - `history.all`: answers `{json}`, every saved request as `{"requests": [...]}`.
/// - `history.request`: `{id}`; answers `{record, requestBodyTruncated}`, the saved row (or `{}`) and
///   whether its request body was cut when it was saved.
/// - `history.remove`: `{id}`; answers `{removed}`. `history.deleteSession`: `{id}`; answers `{deleted}`.
/// - `history.clear`: deletes every saved session. `history.har`: answers `{json}`, a HAR of every saved
///   request, or "" when there is none.
/// - `history.rules`: `{sessionID}`; answers `{rules}`, the Response Modifier rules that session becomes.
/// - `threshold.update`: any of `{isEnabled, limit, timeWindow, shouldBlockRequests, alertEmoji,
///   alertMessage, endpointLimits: {name: {limit, timeWindow}}, setEndpoint: {endpoint, limit,
///   timeWindow}, removeEndpoint, restartCount}`; changes `RequestThresholdTracker`, the tracker iOS uses
///   too (`restartCount` also forgets the counted requests), and
///   answers `{settings}` in the same shape, for Android to save.
/// - `threshold.settings`: answers `{settings}`.
/// - `threshold.track`: `{url}`; counts the request and answers `{breach}` when it passed a limit.
/// - `threshold.shouldBlock`: `{url}`; answers `{blocked}`. Ask before `threshold.track`.
/// - `threshold.count`: `{endpoint?}`; answers `{count}`. `threshold.breaches`: answers `{breaches}`.
/// - `threshold.clear`: forgets the counted requests and breaches. `threshold.snapshot` and
///   `threshold.logs`: answer `{text}`, the Request Threshold screen's text and the exported log.
enum DebugSwiftCoreBridge {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var sanitizer = NetworkSanitizer.default

    /// The rules every captured request is masked with; also set from Swift through
    /// `DebugSwift.Network.shared.sanitizer`, custom body redactor included.
    static var networkSanitizer: NetworkSanitizer {
        get { lock.withLock { sanitizer } }
        set { lock.withLock { sanitizer = newValue } }
    }

    /// Changes the rules under one lock, so two updates of different fields both stay.
    private static func updateSanitizer(_ change: (inout NetworkSanitizer) -> Void) {
        lock.withLock { change(&sanitizer) }
    }

    static func handle(_ operation: String, _ arguments: String) -> String {
        let input = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any] ?? [:]
        let output: [String: Any] = switch operation {
        case "sanitizer.configure": configure(input)
        case "sanitizer.defaults": [
            "headers": NetworkSanitizer.defaultHeaders.sorted(),
            "queryParameters": NetworkSanitizer.defaultQueryParameters.sorted(),
            "bodyKeys": NetworkSanitizer.defaultBodyKeys.sorted()
        ]
        case "sanitize.record": sanitizeRecord(input)
        case "body.text": bodyText(input)
        case "url.matches": ["matches": urlMatches(input)]
        case "graphql.label": ["label": GraphQLInspector.operationLabel(from: input["body"] as? String ?? "")]
        case "har.encode": ["json": HAREncoder.encodeJSON(harCaptures(input)) ?? ""]
        case "curl.command": ["command": curlCommand(input)]
        case "agent.snapshot": ["json": agentSnapshot(input)]
        case "network.rows": ["json": NetworkInspectorRequest.snapshotJSON((input["records"] as? [[String: Any]] ?? []).map(inspectorRequest))]
        case "network.log": ["text": inspectorRequest(input["record"] as? [String: Any] ?? [:]).log]
        case "store.add": ["added": NetworkCaptureStore.shared.add(inspectorRequest(input["record"] as? [String: Any] ?? [:]))]
        case "store.snapshot": ["json": NetworkCaptureStore.shared.snapshotJSON(featureID: input["featureID"] as? String ?? "http")]
        case "store.request": ["record": storedRequest(input["id"] as? String ?? "")]
        case "store.remove": ["removed": NetworkCaptureStore.shared.remove(id: input["id"] as? String ?? "") != nil]
        case "store.clear": ["count": NetworkCaptureStore.shared.clear(featureID: input["featureID"] as? String ?? "http")]
        case "store.har": ["json": NetworkCaptureStore.shared.harJSON(featureID: input["featureID"] as? String ?? "http") ?? ""]
        case "store.configure": configureStore(input)
        case "threshold.update": ["settings": updateThreshold(input)]
        case "threshold.settings": ["settings": thresholdSettings()]
        case "threshold.track": RequestThresholdTracker.shared.track(url: input["url"] as? String ?? "").map { ["breach": breach($0)] } ?? [:]
        case "threshold.shouldBlock": ["blocked": RequestThresholdTracker.shared.shouldBlock(url: input["url"] as? String ?? "")]
        case "threshold.count": ["count": RequestThresholdTracker.shared.currentCount(endpoint: (input["endpoint"] as? String).flatMap { $0.isEmpty ? nil : $0 })]
        case "threshold.breaches": ["breaches": RequestThresholdTracker.shared.breaches().map(breach)]
        case "threshold.clear": clearThresholds()
        case "threshold.snapshot": ["text": RequestThresholdTracker.shared.snapshotText()]
        case "threshold.logs": ["text": RequestThresholdTracker.shared.logs()]
        case "history.open": openHistory(input)
        case "history.configure": configureHistory(input)
        case "history.add": ["added": NetworkSessionHistory.shared.add(
            inspectorRequest(input["record"] as? [String: Any] ?? [:]),
            requestBodyCut: input["requestBodyCut"] as? Bool ?? false,
            responseBodyCut: input["responseBodyCut"] as? Bool ?? false,
            // Android's capture decodes bodies to text before they cross the bridge.
            bodiesAreText: true
        )]
        case "history.sessions": ["json": NetworkSessionHistory.shared.sessionsJSON()]
        case "history.requests": ["json": NetworkSessionHistory.shared.requestsJSON(sessionID: input["sessionID"] as? String ?? "")]
        case "history.all": ["json": NetworkInspectorRequest.snapshotJSON(NetworkSessionHistory.shared.allRequests())]
        case "history.request": historyRequest(input["id"] as? String ?? "")
        case "history.remove": ["removed": NetworkSessionHistory.shared.remove(id: input["id"] as? String ?? "")]
        case "history.deleteSession": ["deleted": NetworkSessionHistory.shared.deleteSession(id: input["id"] as? String ?? "")]
        case "history.clear": clearHistory()
        case "history.har": ["json": historyHAR()]
        case "history.rules": ["rules": historyRules(input["sessionID"] as? String ?? "")]
        default: ["error": "Unknown DebugSwiftCore operation: \(operation)."]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: output),
              let text = String(data: data, encoding: .utf8) else { return #"{"error":"The reply could not be encoded."}"# }
        return text
    }

    private static func storedRequest(_ id: String) -> [String: Any] {
        encoded(NetworkCaptureStore.shared.request(id: id))
    }

    private static func encoded<Value: Encodable>(_ value: Value?) -> [String: Any] {
        guard let value,
              let data = try? JSONEncoder().encode(value),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object
    }

    /// Applies the settings before opening: opening drops what is outside the retention window.
    private static func openHistory(_ input: [String: Any]) -> [String: Any] {
        let settings = configureHistory(input)
        if let directory = input["directory"] as? String {
            NetworkSessionHistory.shared.open(directory: URL(fileURLWithPath: directory, isDirectory: true))
        }
        return settings
    }

    private static func configureHistory(_ input: [String: Any]) -> [String: Any] {
        let history = NetworkSessionHistory.shared
        history.configure(
            isEnabled: input["isEnabled"] as? Bool,
            retentionDays: (input["retentionDays"] as? NSNumber)?.intValue,
            batchSize: (input["batchSize"] as? NSNumber)?.intValue
        )
        return ["isEnabled": history.isEnabled, "retentionDays": history.retentionDays, "batchSize": history.batchSize]
    }

    private static func historyRequest(_ id: String) -> [String: Any] {
        guard let (request, truncated) = NetworkSessionHistory.shared.savedRequest(id: id) else { return ["record": [:]] }
        return ["record": encoded(request), "requestBodyTruncated": truncated]
    }

    private static func clearHistory() -> [String: Any] {
        NetworkSessionHistory.shared.clearAll()
        return ["cleared": true]
    }

    private static func historyHAR() -> String {
        let captures = NetworkSessionHistory.shared.allRequests().map(\.harCapture)
        guard !captures.isEmpty else { return "" }
        return HAREncoder.encodeJSON(captures) ?? ""
    }

    /// Rules in the shape the Android injection settings read: an `id` each and explicit nulls.
    private static func historyRules(_ sessionID: String) -> [[String: Any]] {
        NetworkSessionHistory.shared.rewriteRules(sessionID: sessionID).map { rule in
            [
                "id": UUID().uuidString,
                "urlPattern": rule.urlPattern,
                "responseBody": rule.responseBody,
                "responseStatusCode": rule.responseStatusCode.map { $0 as Any } ?? NSNull(),
                "httpMethod": rule.httpMethod.map { $0.rawValue as Any } ?? NSNull(),
                "isEnabled": rule.isEnabled,
                "matchType": rule.matchType.rawValue
            ]
        }
    }

    private static func updateThreshold(_ input: [String: Any]) -> [String: Any] {
        func number(_ key: String) -> Double? { (input[key] as? NSNumber)?.doubleValue }
        RequestThresholdTracker.shared.update(restartCount: input["restartCount"] as? Bool ?? false) { settings in
            if let value = input["isEnabled"] as? Bool { settings.isEnabled = value }
            if let value = number("limit") { settings.limit = Int(value) }
            if let value = number("timeWindow") { settings.timeWindow = value }
            if let value = input["shouldBlockRequests"] as? Bool { settings.shouldBlockRequests = value }
            if let value = input["alertEmoji"] as? String { settings.alertEmoji = value }
            if let value = input["alertMessage"] as? String { settings.alertMessage = value }
            if let limits = input["endpointLimits"] as? [String: [String: Any]] {
                settings.endpointLimits = limits.compactMapValues { limit in
                    guard let count = (limit["limit"] as? NSNumber)?.intValue, count > 0 else { return nil }
                    return .init(limit: count, timeWindow: (limit["timeWindow"] as? NSNumber)?.doubleValue ?? 60)
                }
            }
            if let endpoint = input["setEndpoint"] as? [String: Any],
               let name = endpoint["endpoint"] as? String, !name.isEmpty,
               let count = (endpoint["limit"] as? NSNumber)?.intValue, count > 0 {
                settings.endpointLimits[name] = .init(limit: count, timeWindow: (endpoint["timeWindow"] as? NSNumber)?.doubleValue ?? 60)
            }
            if let name = input["removeEndpoint"] as? String { settings.endpointLimits.removeValue(forKey: name) }
        }
        return thresholdSettings()
    }

    private static func thresholdSettings() -> [String: Any] {
        let settings = RequestThresholdTracker.shared.settings
        return [
            "isEnabled": settings.isEnabled,
            "limit": settings.limit,
            "timeWindow": settings.timeWindow,
            "shouldBlockRequests": settings.shouldBlockRequests,
            "alertEmoji": settings.alertEmoji,
            "alertMessage": settings.alertMessage,
            "endpointLimits": settings.endpointLimits.mapValues { ["limit": $0.limit, "timeWindow": $0.timeWindow] }
        ]
    }

    private static func breach(_ breach: RequestThresholdTracker.Breach) -> [String: Any] {
        [
            "timestamp": Int64(breach.timestamp.timeIntervalSince1970 * 1_000),
            "requestCount": breach.requestCount,
            "threshold": breach.threshold,
            "endpoint": breach.endpoint.map { $0 as Any } ?? NSNull(),
            "message": breach.message
        ]
    }

    private static func clearThresholds() -> [String: Any] {
        RequestThresholdTracker.shared.clearHistory()
        return ["cleared": true]
    }

    private static func configureStore(_ input: [String: Any]) -> [String: Any] {
        let store = NetworkCaptureStore.shared
        if let capacity = (input["capacity"] as? NSNumber)?.intValue { store.capacity = capacity }
        if let capacity = (input["webViewCapacity"] as? NSNumber)?.intValue { store.webViewCapacity = capacity }
        return ["capacity": store.capacity, "webViewCapacity": store.webViewCapacity]
    }

    private static func configure(_ input: [String: Any]) -> [String: Any] {
        let headers = input["headers"] as? [String]
        let query = input["queryParameters"] as? [String]
        let keys = input["bodyKeys"] as? [String]
        let password = input["redactsURLPassword"] as? Bool
        updateSanitizer { sanitizer in
            if let headers { sanitizer.headers = Set(headers) }
            if let query { sanitizer.queryParameters = Set(query) }
            if let keys { sanitizer.bodyKeys = Set(keys) }
            if let password { sanitizer.redactsURLPassword = password }
        }
        return [:]
    }

    /// Headers as Core keeps them: one value per name, several joined as HTTP does.
    private static func joined(_ value: Any?) -> [String: String] {
        (value as? [String: [String]] ?? [:]).mapValues { $0.joined(separator: ", ") }
    }

    private static func harCaptures(_ input: [String: Any]) -> [HARCapture] {
        (input["records"] as? [[String: Any]] ?? []).map { record in
            let requestBody = record["requestBody"] as? String ?? ""
            let responseBody = record["responseBody"] as? String ?? ""
            let started = (record["startedAt"] as? NSNumber)?.doubleValue ?? 0
            return HARCapture(
                request: HARRequest(
                    method: record["method"] as? String ?? "GET",
                    url: record["url"] as? String ?? "",
                    headers: joined(record["requestHeaders"]),
                    body: requestBody.isEmpty ? nil : requestBody
                ),
                response: HARResponse(
                    status: record["status"] as? Int ?? 0,
                    headers: joined(record["responseHeaders"]),
                    body: responseBody.isEmpty ? nil : responseBody
                ),
                startedDateTime: Date(timeIntervalSince1970: started / 1000),
                time: (record["durationMs"] as? NSNumber)?.doubleValue ?? 0
            )
        }
    }

    private static func inspectorRequest(_ record: [String: Any]) -> NetworkInspectorRequest {
        NetworkInspectorRequest(
            id: record["id"] as? String ?? "",
            url: record["url"] as? String ?? "",
            method: record["method"] as? String ?? "GET",
            statusCode: record["statusCode"] as? String ?? "0",
            startedAtMilliseconds: (record["startedAt"] as? NSNumber)?.int64Value ?? 0,
            durationMilliseconds: (record["durationMs"] as? NSNumber)?.intValue ?? 0,
            requestHeaders: joined(record["requestHeaders"]),
            responseHeaders: joined(record["responseHeaders"]),
            requestBody: Data((record["requestBody"] as? String ?? "").utf8),
            responseBody: Data((record["responseBody"] as? String ?? "").utf8),
            decryptedResponseBody: Data((record["decryptedResponseBody"] as? String ?? "").utf8),
            error: record["error"] as? String ?? "",
            source: record["source"] as? String ?? "http",
            // Kotlin keeps a truncated copy of large bodies: the label and the sizes it captured
            // from the whole body win over what the copy would give.
            graphqlOperation: record["graphqlOperation"] as? String,
            requestBytes: (record["requestBytes"] as? NSNumber)?.intValue,
            responseBytes: (record["responseBytes"] as? NSNumber)?.intValue
        )
    }

    private static func curlCommand(_ input: [String: Any]) -> String {
        let body = input["body"] as? String ?? ""
        let request = HARRequest(
            method: input["method"] as? String ?? "GET",
            url: input["url"] as? String ?? "",
            headers: HAREncoder.redactHeaders(joined(input["headers"])),
            body: body.isEmpty ? nil : body
        )
        return HAREncoder.curlCommand(for: HARCapture(request: request, response: HARResponse(status: 0, headers: [:])))
    }

    private static func agentSnapshot(_ input: [String: Any]) -> String {
        let requests = (input["network"] as? [[String: Any]] ?? []).suffix(AgentSnapshot.defaultRequestLimit).map { request in
            AgentSnapshot.Request(
                method: request["method"] as? String ?? "",
                url: request["url"] as? String ?? "",
                status: (request["status"] as? NSNumber)?.intValue ?? 0,
                durationMs: (request["durationMs"] as? NSNumber)?.intValue ?? 0,
                error: (request["error"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            )
        }
        let log = input["agentLog"] as? [String: Any]
        let snapshot = AgentSnapshot(
            platform: "android",
            app: input["app"] as? [String: String] ?? [:],
            device: input["device"] as? [String: String] ?? [:],
            metrics: (input["metrics"] as? [String: NSNumber] ?? [:]).mapValues(\.doubleValue),
            network: Array(requests),
            agentLog: log.map {
                AgentSnapshot.AgentLog(
                    path: $0["path"] as? String ?? "",
                    enabled: $0["enabled"] as? Bool ?? false,
                    sessionId: $0["sessionId"] as? String ?? ""
                )
            }
        )
        return (try? snapshot.jsonData()).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }

    private static func urlMatches(_ input: [String: Any]) -> Bool {
        let text = input["url"] as? String ?? ""
        let patterns = input["patterns"] as? [String] ?? []
        let strategy: URLPatternMatchStrategy = (input["full"] as? Bool ?? false) ? .full : .contains
        let query: URLQueryPatternMatchStrategy = (input["queryExact"] as? Bool ?? false) ? .exact : .subset
        guard let url = URL(string: text) else {
            return text.matchesAny(wildcardPatterns: patterns, strategy: strategy)
        }
        return url.matchesAny(wildcardPatterns: patterns, strategy: strategy, queryStrategy: query)
    }

    /// A captured body's text as Core reads raw bodies; the placeholder when its declared encoding
    /// can't be read.
    private static func bodyText(_ input: [String: Any]) -> [String: Any] {
        let body = Data(base64Encoded: input["bytes"] as? String ?? "") ?? Data()
        let text = NetworkSanitizer.decodedText(of: body, contentType: input["contentType"] as? String)
        return ["text": text ?? NetworkSanitizer.redactedValue]
    }

    private static func sanitizeRecord(_ input: [String: Any]) -> [String: Any] {
        let sanitizer = networkSanitizer
        let requestHeaders = input["requestHeaders"] as? [String: [String]] ?? [:]
        let responseHeaders = input["responseHeaders"] as? [String: [String]] ?? [:]
        func body(_ key: String, _ headers: [String: [String]]) -> String {
            let text = input[key] as? String ?? ""
            guard !text.isEmpty else { return text }
            let type = headers.first { $0.key.lowercased() == "content-type" }?.value.first
            // Kotlin already decoded the body: the header's charset must not be applied again.
            return sanitizer.sanitize(text: text, contentType: type)
        }
        return [
            "url": sanitizer.sanitize(url: input["url"] as? String ?? ""),
            "requestHeaders": sanitize(requestHeaders, with: sanitizer),
            "responseHeaders": sanitize(responseHeaders, with: sanitizer),
            "requestBody": body("requestBody", requestHeaders),
            "responseBody": body("responseBody", responseHeaders),
            "decryptedResponseBody": sanitizer.sanitize(unformattedText: input["decryptedResponseBody"] as? String ?? "")
        ]
    }

    /// Headers keep all their values; a masked name has its values replaced by one placeholder.
    private static func sanitize(_ headers: [String: [String]], with sanitizer: NetworkSanitizer) -> [String: [String]] {
        let masked = sanitizer.sanitize(headers: headers.mapValues { $0.joined(separator: ",") })
        return headers.reduce(into: [:]) { result, pair in
            let value = masked[pair.key] ?? ""
            result[pair.key] = value == NetworkSanitizer.redactedValue ? [value] : pair.value
        }
    }
}

/// `DebugSwiftCoreBridge.call(operation: String, arguments: String): String` in Kotlin.
@_cdecl("Java_debug_swift_android_DebugSwiftCoreBridge_call")
public func DebugSwiftCoreBridge_call(
    _ env: JNIEnvPointer,
    _ target: JavaObjectPointer?,
    _ operation: JavaString?,
    _ arguments: JavaString?
) -> JavaString? {
    let operation = String?.fromJavaObject(operation, options: []) ?? ""
    let arguments = String?.fromJavaObject(arguments, options: []) ?? "{}"
    return DebugSwiftCoreBridge.handle(operation, arguments).toJavaObject(options: [])
}
#endif
