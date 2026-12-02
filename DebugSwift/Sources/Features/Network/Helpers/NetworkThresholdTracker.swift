//
//  NetworkThresholdTracker.swift
//  DebugSwift
//
//  Created by DebugSwift on 03/06/25.
//

import DebugSwiftCore
import Foundation
import UIKit

/// iOS side of DebugSwiftCore's `RequestThresholdTracker`, which Android uses too: it saves the
/// settings in `UserDefaults` and reports a breach in the app (notification, floating button, log).
public final class NetworkThresholdTracker: @unchecked Sendable {
    static let shared = NetworkThresholdTracker()

    /// UserDefaults keys, as earlier versions saved them.
    private enum UserDefaultsKeys {
        static let isEnabled = "DebugSwift.NetworkThreshold.isEnabled"
        static let limit = "DebugSwift.NetworkThreshold.limit"
        static let timeWindow = "DebugSwift.NetworkThreshold.timeWindow"
        static let shouldBlockRequests = "DebugSwift.NetworkThreshold.shouldBlockRequests"
        static let alertEmoji = "DebugSwift.NetworkThreshold.alertEmoji"
        static let alertMessage = "DebugSwift.NetworkThreshold.alertMessage"
        static let endpointThresholds = "DebugSwift.NetworkThreshold.endpointThresholds"
    }

    /// Request threshold configuration, as the settings screen and `DebugSwift.Network` read it.
    struct ThresholdConfig: Codable {
        var limit: Int = 1000
        var timeWindow: TimeInterval = 60.0
        var isEnabled: Bool = false
        var shouldBlockRequests: Bool = false
        var alertEmoji: String = RequestThresholdTracker.defaultAlertEmoji
        var alertMessage: String = RequestThresholdTracker.defaultAlertMessage
    }

    /// Threshold breach record
    public struct ThresholdBreach: Sendable {
        public let timestamp: Date
        public let requestCount: Int
        public let threshold: Int
        public let endpoint: String?
        public let message: String
    }

    private let core: RequestThresholdTracker
    private let userDefaults = UserDefaults.standard
    /// Holds a change and its save together, so a slower caller can't save older settings last.
    private let saveLock = NSLock()

    private init(core: RequestThresholdTracker = .shared) {
        self.core = core
        core.load(loadSettings())
    }

    // MARK: - Settings

    func setThreshold(_ limit: Int, timeWindow: TimeInterval = 60.0) {
        change { $0.limit = limit; $0.timeWindow = timeWindow }
    }

    func setTrackingEnabled(_ enabled: Bool) {
        change { $0.isEnabled = enabled }
    }

    func configureAlert(emoji: String, message: String) {
        change { $0.alertEmoji = emoji; $0.alertMessage = message }
    }

    func setEndpointThreshold(_ endpoint: String, limit: Int, timeWindow: TimeInterval = 60.0) {
        change { $0.endpointLimits[endpoint] = .init(limit: limit, timeWindow: timeWindow) }
    }

    func setRequestBlocking(_ enabled: Bool) {
        change { $0.shouldBlockRequests = enabled }
    }

    func removeEndpointThreshold(_ endpoint: String) {
        change { $0.endpointLimits.removeValue(forKey: endpoint) }
    }

    func clearEndpointThresholds() {
        change { $0.endpointLimits.removeAll() }
    }

    func getConfig() -> ThresholdConfig {
        let settings = core.settings
        return ThresholdConfig(
            limit: settings.limit,
            timeWindow: settings.timeWindow,
            isEnabled: settings.isEnabled,
            shouldBlockRequests: settings.shouldBlockRequests,
            alertEmoji: settings.alertEmoji,
            alertMessage: settings.alertMessage
        )
    }

    func getEndpointThresholds() -> [String: ThresholdConfig] {
        core.settings.endpointLimits.mapValues { limit in
            ThresholdConfig(limit: limit.limit, timeWindow: limit.timeWindow, isEnabled: true)
        }
    }

    // MARK: - Requests

    /// Counts a request; a breach is reported in the app.
    func trackRequest(url: URL) {
        guard let breach = core.track(url: url.absoluteString) else { return }
        triggerAlert(breach)
    }

    /// Decides whether to block a request and counts it in one step, so concurrent requests can't
    /// all get under the limit. A breach is reported in the app.
    func admitRequest(url: URL) -> Bool {
        let (blocked, breach) = core.admit(url: url.absoluteString)
        if let breach { triggerAlert(breach) }
        return blocked
    }

    /// Whether blocking is on and this request's limit is already reached. Ask before `trackRequest`.
    func shouldBlockRequest(url: URL) -> Bool {
        core.shouldBlock(url: url.absoluteString)
    }

    func getCurrentRequestCount(endpoint: String? = nil) -> Int {
        core.currentCount(endpoint: endpoint)
    }

    func getBreachHistory() -> [ThresholdBreach] {
        core.breaches().map {
            ThresholdBreach(
                timestamp: $0.timestamp,
                requestCount: $0.requestCount,
                threshold: $0.threshold,
                endpoint: $0.endpoint,
                message: $0.message
            )
        }
    }

    func clearHistory() {
        core.clearHistory()
    }

    func getDetailedLogs() -> String {
        core.logs()
    }

    // MARK: - Private

    private func change(_ edit: (inout RequestThresholdTracker.Settings) -> Void) {
        saveLock.withLock {
            core.update(edit)
            saveSettings(core.settings)
        }
    }

    private func triggerAlert(_ breach: RequestThresholdTracker.Breach) {
        let info: [String: Any] = [
            "timestamp": breach.timestamp,
            "requestCount": breach.requestCount,
            "threshold": breach.threshold,
            "endpoint": breach.endpoint ?? "",
            "message": breach.message
        ]
        let message = breach.message
        nonisolated(unsafe) let userInfo = info
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .networkThresholdExceeded, object: nil, userInfo: userInfo)
            FloatViewManager.animate(success: false)
            Debug.print("🚨 Network Threshold Alert: \(message)")
        }
    }

    private func loadSettings() -> RequestThresholdTracker.Settings {
        var settings = RequestThresholdTracker.Settings()
        if let limit = userDefaults.object(forKey: UserDefaultsKeys.limit) as? Int { settings.limit = limit }
        if let window = userDefaults.object(forKey: UserDefaultsKeys.timeWindow) as? TimeInterval { settings.timeWindow = window }
        if let enabled = userDefaults.object(forKey: UserDefaultsKeys.isEnabled) as? Bool { settings.isEnabled = enabled }
        if let block = userDefaults.object(forKey: UserDefaultsKeys.shouldBlockRequests) as? Bool { settings.shouldBlockRequests = block }
        if let emoji = userDefaults.string(forKey: UserDefaultsKeys.alertEmoji) { settings.alertEmoji = emoji }
        if let message = userDefaults.string(forKey: UserDefaultsKeys.alertMessage) { settings.alertMessage = message }
        if let data = userDefaults.data(forKey: UserDefaultsKeys.endpointThresholds),
           let saved = try? JSONDecoder().decode([String: ThresholdConfig].self, from: data) {
            settings.endpointLimits = saved.mapValues { .init(limit: $0.limit, timeWindow: $0.timeWindow) }
        }
        return settings
    }

    private func saveSettings(_ settings: RequestThresholdTracker.Settings) {
        userDefaults.set(settings.limit, forKey: UserDefaultsKeys.limit)
        userDefaults.set(settings.timeWindow, forKey: UserDefaultsKeys.timeWindow)
        userDefaults.set(settings.isEnabled, forKey: UserDefaultsKeys.isEnabled)
        userDefaults.set(settings.shouldBlockRequests, forKey: UserDefaultsKeys.shouldBlockRequests)
        userDefaults.set(settings.alertEmoji, forKey: UserDefaultsKeys.alertEmoji)
        userDefaults.set(settings.alertMessage, forKey: UserDefaultsKeys.alertMessage)
        let endpoints = settings.endpointLimits.mapValues {
            ThresholdConfig(limit: $0.limit, timeWindow: $0.timeWindow, isEnabled: true)
        }
        if let data = try? JSONEncoder().encode(endpoints) {
            userDefaults.set(data, forKey: UserDefaultsKeys.endpointThresholds)
        }
    }
}

// MARK: - Notification Names

extension Notification.Name {
    static let networkThresholdExceeded = Notification.Name("networkThresholdExceeded_DebugSwift")
    static let networkThresholdUpdated = Notification.Name("networkThresholdUpdated_DebugSwift")
}
