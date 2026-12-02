//
//  HTTP.Datasource.swift
//  DebugSwift
//
//  Created by Matheus Gois on 15/12/23.
//  Copyright © 2023 apple. All rights reserved.
//

import DebugSwiftCore
import Foundation

/// Takes captured `HttpModel`s through the iOS-only steps (URL filters, decryption, the event bus and
/// Session History) and stores them as rows in DebugSwiftCore's `NetworkCaptureStore`, the list
/// Android fills as well.
final class HttpDatasource: @unchecked Sendable {
    static let shared = HttpDatasource()

    /// The captured requests, shared with Android.
    var store: NetworkCaptureStore { .shared }

    func passesURLFilters(_ url: URL) -> Bool {
        if !DebugSwift.Network.shared.onlyURLs.isEmpty {
            return url.matchesAny(
                wildcardPatterns: DebugSwift.Network.shared.onlyURLs,
                strategy: .contains,
                queryStrategy: .subset
            )
        }
        return !url.matchesAny(
            wildcardPatterns: DebugSwift.Network.shared.ignoredURLs,
            strategy: .contains,
            queryStrategy: .subset
        )
    }

    func addHttpRequest(_ model: HttpModel) -> Bool {
        guard let modelUrl = model.url, passesURLFilters(modelUrl) else {
            return false
        }
        
        if model.requestId == nil {
            model.requestId = UUID().uuidString
        }
        // Detect repeated
        guard let requestId = model.requestId, !store.contains(id: requestId) else {
            return false
        }
        model.index = store.count()
        
        // Check if decryption is enabled and try to decrypt response
        if DebugSwift.Network.shared.isDecryptionEnabled, let responseData = model.responseData {
            let encryptionService = DebugSwift.Network.shared.encryptionService
            model.isEncrypted = encryptionService.isEncrypted(responseData)
            
            if model.isEncrypted {
                // Try custom decryptor first
                model.decryptedResponseData = encryptionService.customDecrypt(responseData, for: model.url)
            }

            // Registered AES keys are URL-scoped, so try them even when the response is
            // base64 text whose entropy is lower than the binary encrypted payload.
            if model.decryptedResponseData == nil,
               let decryptionKey = encryptionService.getDecryptionKey(for: model.url) {
                model.decryptedResponseData = encryptionService.decrypt(responseData, using: decryptionKey)
                if model.decryptedResponseData != nil { model.isEncrypted = true }
            }
        }
        
        if model.isWebView {
            store.webViewCapacity = Self.webViewCapacity(total: store.capacity)
        }
        let row = model.inspectorRequest
        guard store.add(row) else { return false }
        EventBusSubscriber.shared.publish(DebugEvent(
            timestamp: Date(),
            domain: .network,
            summary: "\(model.method ?? "GET") \(model.url?.path ?? model.url?.host ?? "unknown")"
        ))

        // Session History masks what it saves, as on Android.
        NetworkSessionHistory.shared.add(row, sanitizer: DebugSwift.Network.shared.sanitizer)
        return true
    }

    func removeAll() {
        store.removeAll()
    }

    /// `DebugSwift.WKWebView.maxStoredRequests`, with an explicit 0 read as documented: no WebView
    /// limit beyond the store's own capacity.
    private static func webViewCapacity(total: Int) -> Int {
        let saved = UserDefaults.standard.object(forKey: "DebugSwift.WKWebView.maxStoredRequests") as? Int
        return saved == 0 ? total : DebugSwift.WKWebView.shared.maxStoredRequests
    }
}

extension HttpModel {
    /// Whether WKWebView capture recorded this request.
    var isWebView: Bool {
        responseHeaderFields?.first { $0.key.caseInsensitiveCompare("X-DebugSwift-Source") == .orderedSame }?.value as? String == "WKWebView"
    }

    /// The row DebugSwiftCore stores and the shared inspector lists, built as Android builds its rows.
    var inspectorRequest: NetworkInspectorRequest {
        let duration = Double((totalDuration ?? "0").replacingOccurrences(of: " (s)", with: "")) ?? 0
        return NetworkInspectorRequest(
            id: requestId ?? UUID().uuidString,
            url: url?.absoluteString ?? "",
            method: method ?? "GET",
            statusCode: statusCode ?? "0",
            startedAtMilliseconds: startedAtMilliseconds,
            timestamp: startTime ?? "",
            durationMilliseconds: Self.milliseconds(seconds: duration),
            requestHeaders: Self.stringHeaders(requestHeaderFields),
            responseHeaders: Self.stringHeaders(responseHeaderFields),
            requestBody: requestData ?? Data(),
            responseBody: responseData ?? Data(),
            decryptedResponseBody: decryptedResponseData ?? Data(),
            mimeType: mineType,
            error: errorLocalizedDescription ?? errorDescription ?? "",
            source: isWebView ? NetworkCaptureStore.webViewSource : NetworkCaptureStore.httpSource
        )
    }

    /// Milliseconds as an `Int`; a duration no `Int` holds (a page can report any number) reads as 0.
    private static func milliseconds(seconds: Double) -> Int {
        Int(exactly: (seconds * 1_000).rounded()) ?? 0
    }

    private static func stringHeaders(_ headers: [String: Any]?) -> [String: String] {
        (headers ?? [:]).mapValues { String(describing: $0) }
    }

    /// The start as milliseconds since 1970: `startDate` when capture set it, else `startTime` read
    /// in the formats capture and Session History write, else now, the moment it was stored.
    private var startedAtMilliseconds: Int64 {
        let date = startDate ?? startTime.flatMap(Self.date(from:)) ?? Date()
        return Int64((date.timeIntervalSince1970 * 1_000).rounded())
    }

    private static func date(from text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        if let date = formatter.date(from: text) { return date }
        return try? Date(text, strategy: Date.FormatStyle())
    }
}

extension URLRequest {
    private enum AssociatedKeys {
        static let requestId = "requestId"
        static let startTime = "startTime"
    }

    var requestId: String {
        get {
            if let id = objc_getAssociatedObject(self, AssociatedKeys.requestId) as? String {
                return id
            }
            let newValue = UUID().uuidString
            objc_setAssociatedObject(
                self, AssociatedKeys.requestId, newValue, .OBJC_ASSOCIATION_COPY_NONATOMIC
            )
            return newValue
        }
        set {
            objc_setAssociatedObject(
                self, AssociatedKeys.requestId, newValue, .OBJC_ASSOCIATION_COPY_NONATOMIC
            )
        }
    }

    var startTime: NSNumber? {
        get {
            objc_getAssociatedObject(self, AssociatedKeys.startTime) as? NSNumber
        }
        set {
            objc_setAssociatedObject(
                self, AssociatedKeys.startTime, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC
            )
        }
    }
}
