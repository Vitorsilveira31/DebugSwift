//
// SharedNetworkSessionHistoryAdapter.swift
// DebugSwift
//
// Session History for the shared panel, read from DebugSwiftCore's NetworkSessionHistory, which
// Android keeps too.
//

import DebugSwiftCore
import Foundation

@MainActor
public extension DebugSwift.Network {
    func sharedSessionHistorySnapshotJSON() async -> String {
        NetworkSessionHistory.shared.sessionsJSON()
    }

    func sharedSessionRequestsSnapshotJSON(sessionID: String) async -> String {
        NetworkSessionHistory.shared.requestsJSON(sessionID: sessionID)
    }

    func performSharedSessionHistoryAction(actionID: String, sessionID: String = "") async -> String {
        let history = NetworkSessionHistory.shared
        switch actionID {
        case "clear_all":
            history.clearAll()
            return "All saved network sessions were cleared."
        case "delete_session":
            guard history.deleteSession(id: sessionID) else { return "This session is no longer available." }
            return "Network session deleted."
        case "import_session":
            let rules = history.rewriteRules(sessionID: sessionID)
            guard !rules.isEmpty else { return "This session has no requests to import." }
            NetworkInjectionManager.shared.replaceRewriteRulesFromSessionHistory(rules)
            return "Replaced existing Response Modifier rules with \(rules.count) rule(s) from this session. Response Modifier is now active."
        default:
            return "Unknown session history action: \(actionID)."
        }
    }

    func shareSharedSessionRequestLog(_ text: String) -> String {
        FileSharingManager.generateFileAndShare(text: text, fileName: "debugswift-request")
        return "Sharing request log."
    }

    /// Sends a saved request again. Saved requests are masked, so masked credentials are not resent.
    func replaySharedSessionRequest(id requestID: String) async -> String {
        guard let request = NetworkSessionHistory.shared.request(id: requestID),
              let url = URL(string: request.url) else { return "This request is no longer available." }
        let body = request.requestBodyData
        guard !NetworkSessionHistory.shared.isRequestBodyTruncated(id: requestID) else {
            return "This request can't be replayed: Session History kept only part of its body."
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.method
        request.requestHeaders.forEach { key, value in
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }
        urlRequest.httpBody = body.isEmpty ? nil : body
        URLSession.shared.dataTask(with: urlRequest).resume()
        return "Request replay started. Its response will appear in the request list. Masked credentials from the saved history are not resent."
    }
}
