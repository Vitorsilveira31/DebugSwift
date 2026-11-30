//
//  NetworkSessionHistorySettings.swift
//  DebugSwift
//
//  iOS settings for DebugSwiftCore's NetworkSessionHistory, the Session History Android keeps too.
//

import DebugSwiftCore
import Foundation

enum NetworkSessionHistorySettings {
    private enum Key {
        static let enabled = "DebugSwift.Network.SessionPersistence.Enabled"
        static let retentionDays = "DebugSwift.Network.SessionPersistence.RetentionDays"
        static let batchSize = "DebugSwift.Network.SessionPersistence.BatchSize"
    }

    static var history: NetworkSessionHistory { .shared }

    static var isEnabledPreference: Bool {
        UserDefaults.standard.bool(forKey: Key.enabled)
    }

    static var retentionDaysPreference: Int {
        let saved = UserDefaults.standard.integer(forKey: Key.retentionDays)
        return saved > 0 ? saved : NetworkSessionHistory.defaultRetentionDays
    }

    static var batchSizePreference: Int {
        let saved = UserDefaults.standard.integer(forKey: Key.batchSize)
        return saved > 0 ? saved : NetworkSessionHistory.defaultBatchSize
    }

    /// Opens the history file once, from Application Support/DebugSwift, and applies the saved settings.
    static func activate() {
        // Settings first: opening drops what is outside the retention window.
        history.configure(
            isEnabled: isEnabledPreference,
            retentionDays: retentionDaysPreference,
            batchSize: batchSizePreference
        )
        // Reading the file can take a while; requests captured meanwhile are kept when it lands.
        DispatchQueue.global(qos: .utility).async { _ = opened }
    }

    /// Turns saving on or off, as the `.networkSessionPersistence` beta feature asks.
    static func setEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: Key.enabled)
        activate()
    }

    static func configure(retentionDays: Int, batchSize: Int) {
        UserDefaults.standard.set(max(1, retentionDays), forKey: Key.retentionDays)
        UserDefaults.standard.set(max(1, batchSize), forKey: Key.batchSize)
        history.configure(retentionDays: retentionDaysPreference, batchSize: batchSizePreference)
    }

    private static let opened: Void = {
        let fileManager = FileManager.default
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let directory = base.appendingPathComponent("DebugSwift", isDirectory: true)
        removeSwiftDataStore(in: directory)
        history.open(directory: directory)
    }()

    /// Deletes the SwiftData store earlier versions saved Session History in. It held requests
    /// unmasked; the Core history masks what it saves.
    private static func removeSwiftDataStore(in directory: URL) {
        let store = directory.appendingPathComponent("DebugSwiftNetworkSessions.store").path
        for path in [store, store + "-shm", store + "-wal"] {
            try? FileManager.default.removeItem(atPath: path)
        }
    }
}
