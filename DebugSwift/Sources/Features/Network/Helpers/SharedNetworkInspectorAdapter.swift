//
//  SharedNetworkInspectorAdapter.swift
//  DebugSwift
//
//  Platform adapter used by the Skip SwiftUI network inspector.
//

import DebugSwiftCore
import Foundation
import UIKit

public extension DebugSwift.Network {
    /// Encodes captured requests for the shared SwiftUI network inspector, from the store Android
    /// fills as well.
    @MainActor
    func sharedInspectorSnapshotJSON(featureID: String) -> String {
        NetworkCaptureStore.shared.snapshotJSON(featureID: featureID)
    }

    /// Performs a platform action for one captured request or a whole feature.
    @MainActor
    func performSharedInspectorAction(featureID: String, actionID: String, requestID: String = "") -> String {
        let store = NetworkCaptureStore.shared
        let request = store.requests(featureID: featureID).first { $0.id == requestID }

        switch actionID {
        case "clear":
            store.clear(featureID: featureID)
            Self.postReload()
            return "Request history cleared."
        case "delete":
            guard let request, store.remove(id: request.id) != nil else { return "This request is no longer available." }
            Self.postReload()
            return "Request removed."
        case "copy_url":
            guard let request, !request.url.isEmpty else { return "This request is no longer available." }
            UIPasteboard.general.string = request.url
            return "URL copied."
        case "copy_log":
            guard let request else { return "This request is no longer available." }
            UIPasteboard.general.string = request.log
            return "Request log copied."
        case "share_log":
            guard let request else { return "This request is no longer available." }
            FileSharingManager.generateFileAndShare(text: request.log, fileName: "debugswift-request")
            return "Sharing request log."
        case "copy_curl":
            guard let request else { return "This request is no longer available." }
            var capture = request.harCapture
            if redactCurlCredentials {
                capture = sanitizer.sanitize(capture)
            }
            UIPasteboard.general.string = HAREncoder.curlCommand(for: capture)
            return "cURL copied."
        case "export_har":
            guard let json = store.harJSON(featureID: featureID, sanitizer: sanitizer) else {
                return "There are no requests to export."
            }
            FileSharingManager.generateFileAndShare(text: json, fileName: "debugswift-export.har")
            return "Sharing HAR export."
        case "replay":
            guard let request, let url = URL(string: request.url) else { return "This request is no longer available." }
            var urlRequest = URLRequest(url: url)
            urlRequest.httpMethod = request.method
            request.requestHeaders.forEach { key, value in
                urlRequest.setValue(value, forHTTPHeaderField: key)
            }
            let body = request.requestBodyData
            urlRequest.httpBody = body.isEmpty ? nil : body
            URLSession.shared.dataTask(with: urlRequest).resume()
            return "Request replay started. Its response will appear in the request list."
        default:
            return "Unknown network action: \(actionID)."
        }
    }

    private static func postReload() {
        NotificationCenter.default.post(name: NSNotification.Name("reloadHttp_DebugSwift"), object: nil)
    }
}
