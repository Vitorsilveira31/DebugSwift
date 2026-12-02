//
//  AgentDebugLog.swift
//  DebugSwift
//
//  Aggregates debug data (network, crashes, console, events) into a single
//  NDJSON file an AI agent can pull from the simulator or device.
//  Protocol: https://github.com/DebugSwift/skills/blob/main/skills/swift-agent-debug-log/SKILL.md
//

import DebugSwiftCore
import Foundation
import UIKit

// MARK: - AgentDebugLog

/// Streams debug data as NDJSON lines to a file an AI agent can read.
/// Disabled by default; activated through the `agentDebugLog` beta feature.
/// Path resolution: `AGENT_DEBUG_LOG_PATH` env var when set, otherwise
/// `Documents/agent-debug.ndjson`.
final class AgentDebugLog: @unchecked Sendable {
    static let shared = AgentDebugLog()

    // MARK: - Configuration

    static let defaultFileName = "agent-debug.ndjson"

    enum Field {
        static let sessionId = "sessionId"
        static let location = "location"
        static let message = "message"
        static let data = "data"
        static let hypothesisId = "hypothesisId"
        static let runId = "runId"
        static let timestamp = "timestamp"
        static let kind = "kind"
    }

    /// Source kind for an aggregated entry.
    enum Kind: String {
        case network
        case crash
        case console
        case stderr
        case event
        case lifecycle
    }

    // MARK: - State

    private let lock = NSLock()
    private nonisolated(unsafe) var isEnabled = false
    private nonisolated(unsafe) var eventListenerToken: UUID?
    private nonisolated(unsafe) var mirrorTimer: DispatchSourceTimer?
    private nonisolated(unsafe) var lastSeenConsoleCount = 0
    private nonisolated(unsafe) var lastSeenStderrCount = 0

    private init() {
        // Singleton.
    }

    // MARK: - Lifecycle

    /// Enables aggregation. Idempotent. Records a lifecycle entry so the
    /// agent can see when capture started.
    func enable() {
        lock.lock()
        if isEnabled {
            lock.unlock()
            return
        }
        isEnabled = true
        lock.unlock()

        record(
            kind: .lifecycle,
            location: "AgentDebugLog.enable",
            message: "agent debug log capture started",
            data: ["path": currentLogPath().path]
        )

        let token = EventBusSubscriber.shared.subscribe { [weak self] event in
            self?.record(
                kind: .event,
                location: "EventBus",
                message: event.summary,
                data: [
                    "domain": event.domain.rawValue,
                    "eventId": event.id.uuidString
                ]
            )
        }
        eventListenerToken = token

        startConsoleMirror()
    }

    /// Disables aggregation. Idempotent. Records a lifecycle entry so the
    /// agent can see when capture stopped.
    func disable() {
        lock.lock()
        if let token = eventListenerToken {
            EventBusSubscriber.shared.unsubscribe(token)
        }
        eventListenerToken = nil
        isEnabled = false
        lock.unlock()

        stopConsoleMirror()

        record(
            kind: .lifecycle,
            location: "AgentDebugLog.disable",
            message: "agent debug log capture stopped"
        )
    }

    var enabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isEnabled
    }

    // MARK: - Path resolution

    /// Resolves the active log path: `AGENT_DEBUG_LOG_PATH` env var when
    /// set and non-empty, otherwise `Documents/agent-debug.ndjson`.
    func currentLogPath() -> URL {
        if let path = Self.environment("AGENT_DEBUG_LOG_PATH"), !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        return documentsURL().appendingPathComponent(Self.defaultFileName)
    }

    /// Sandbox-safe Documents directory URL, falling back to NSTemporaryDirectory.
    func documentsURL() -> URL {
        if let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            return url
        }
        return URL(fileURLWithPath: NSTemporaryDirectory())
    }

    /// Human-readable description shown in the UI and copyable to an AI agent.
    var agentDescription: String {
        let path = currentLogPath().path
        let sessionId = Self.environment("AGENT_DEBUG_SESSION_ID") ?? "(none)"
        let bundleId = Bundle.main.bundleIdentifier ?? "(unknown)"
        return """
        DebugSwift Agent Debug Log

        Capture is \(enabled ? "ON" : "OFF").

        Log file:
          \(path)

        Bundle id:
          \(bundleId)

        Agent session id:
          \(sessionId)

        Snapshot (current state, written on demand):
          \(currentLogPath().deletingLastPathComponent().appendingPathComponent(AgentSnapshot.fileName).path)
          Schema: Documentation/AGENT-SNAPSHOT.md in the DebugSwift repository.

        Each line is an NDJSON object with fields:
          sessionId, location, message, data, kind,
          hypothesisId, runId, timestamp (ms since epoch).

        Simulator pull (from the host):
          xcrun simctl get_app_container <device> <bundle-id> data
          # then copy Documents/agent-debug.ndjson
        Or, with XcodeBazelMCP:
          bazel_ios_agent_debug_log_pull { "bundleId": "\(bundleId)" }

        Cursor DEBUG MODE override:
          Set AGENT_DEBUG_LOG_PATH (host path) and
          AGENT_DEBUG_SESSION_ID via launchEnv / SIMCTL_CHILD_*.

        Skill:
          https://github.com/DebugSwift/skills/blob/main/skills/swift-agent-debug-log/SKILL.md
        """
    }

    // MARK: - Recording

    /// One environment variable, read with `getenv`: `ProcessInfo.environment` copies the whole
    /// environment on every call, which was most of the cost of a line.
    static func environment(_ name: String) -> String? {
        getenv(name).map { String(cString: $0) }
    }

    /// Appends a single NDJSON line to the resolved log file. Lines are written in batches on a
    /// background queue; a crash line is written at once, with everything pending before it, since
    /// the app may not live to write it later. `flush()` waits for the batches.
    func record(
        kind: Kind,
        location: String,
        message: String,
        data: [String: Any] = [:],
        hypothesisId: String = "",
        runId: String = "debugswift"
    ) {
        let sessionId = Self.environment("AGENT_DEBUG_SESSION_ID") ?? ""
        var payload: [String: Any] = [
            Field.sessionId: sessionId,
            Field.location: location,
            Field.message: message,
            Field.kind: kind.rawValue,
            Field.hypothesisId: hypothesisId,
            Field.runId: runId,
            Field.timestamp: Int(Date().timeIntervalSince1970 * 1000)
        ]
        if !data.isEmpty {
            payload[Field.data] = data
        }

        guard JSONSerialization.isValidJSONObject(payload),
              let lineData = try? JSONSerialization.data(withJSONObject: payload),
              var line = String(data: lineData, encoding: .utf8) else {
            return
        }
        line += "\n"

        let url = currentLogPath()

        if kind == .crash {
            flush()
            appendLine(line, to: url)
            return
        }
        Self.enqueue(line, to: url)
    }

    /// Waits until every recorded line is in the file.
    func flush() {
        Self.writeQueue.sync { Self.drain() }
    }

    private static let writeQueue = DispatchQueue(label: "com.debugswift.agentdebuglog.write", qos: .utility)
    private static let pendingLock = NSLock()
    private nonisolated(unsafe) static var pending: [(url: URL, line: String)] = []
    private nonisolated(unsafe) static var drainScheduled = false

    /// Queues a line; one background pass writes everything queued by then.
    private static func enqueue(_ line: String, to url: URL) {
        pendingLock.lock()
        pending.append((url, line))
        let schedule = !drainScheduled
        drainScheduled = true
        pendingLock.unlock()
        if schedule {
            writeQueue.async { drain() }
        }
    }

    /// Writes the queued lines, one append per file. Runs on `writeQueue`.
    private static func drain() {
        pendingLock.lock()
        let batch = pending
        pending.removeAll()
        drainScheduled = false
        pendingLock.unlock()
        guard !batch.isEmpty else { return }
        // Grouped in order: a path change between lines keeps each line in its own file.
        var groups: [(url: URL, text: String)] = []
        for item in batch {
            if let last = groups.last, last.url == item.url {
                groups[groups.count - 1].text += item.line
            } else {
                groups.append((item.url, item.line))
            }
        }
        for group in groups {
            shared.appendLine(group.text, to: group.url)
        }
    }

    private static let writeLock = NSLock()

    /// Appends a single UTF-8 line to `url`, creating the file if needed.
    /// Serialized so concurrent callers never interleave or truncate.
    private func appendLine(_ line: String, to url: URL) {
        Self.writeLock.lock()
        defer { Self.writeLock.unlock() }

        let fileManager = FileManager.default
        if !fileManager.fileExists(atPath: url.path) {
            guard let data = line.data(using: .utf8) else { return }
            fileManager.createFile(atPath: url.path, contents: data)
            return
        }

        guard let handle = try? FileHandle(forWritingTo: url) else {
            let fallback = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent(Self.defaultFileName)
            if !fileManager.fileExists(atPath: fallback.path) {
                guard let data = line.data(using: .utf8) else { return }
                fileManager.createFile(atPath: fallback.path, contents: data)
                return
            }
            try? line.write(to: fallback, atomically: true, encoding: .utf8)
            if let fallbackHandle = try? FileHandle(forWritingTo: fallback) {
                fallbackHandle.seekToEndOfFile()
                fallbackHandle.write(Data(line.utf8))
                try? fallbackHandle.close()
            }
            return
        }

        handle.seekToEndOfFile()
        handle.write(Data(line.utf8))
        try? handle.close()
    }

    /// Clears the log file.
    func clear() {
        flush()
        let url = currentLogPath()
        try? FileManager.default.removeItem(at: url)
    }

    /// Reads the raw NDJSON contents.
    func contents() -> String {
        flush()
        let url = currentLogPath()
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    // MARK: - Snapshot

    /// Writes `agent-snapshot.json` next to the NDJSON log: app, device, current CPU and memory,
    /// and the latest requests with sanitized URLs. Schema: `Documentation/AGENT-SNAPSHOT.md`.
    @MainActor
    @discardableResult
    func writeSnapshot() throws -> URL {
        // The snapshot names the log file but doesn't read it, so it doesn't wait for queued lines.
        let logPath = currentLogPath()
        let info = Bundle.main.infoDictionary ?? [:]
        let sanitizer = DebugSwift.Network.shared.sanitizer
        let requests = NetworkCaptureStore.shared.all().suffix(AgentSnapshot.defaultRequestLimit).map { request in
            AgentSnapshot.Request(
                method: request.method,
                url: sanitizer.sanitize(url: request.url),
                status: Int(request.statusCode) ?? 0,
                durationMs: request.durationMilliseconds,
                error: request.error.isEmpty ? nil : request.error
            )
        }
        var metrics: [String: Double] = ["cpuPercent": BatteryMonitor.currentCPUUsage()]
        if let memory = Self.residentMemoryBytes() {
            metrics["memoryBytes"] = memory
        }
        metrics["activeLeaks"] = Double(PerformanceLeakDetector.shared.leaks.filter(\.isActive).count)
        let snapshot = AgentSnapshot(
            platform: "ios",
            app: [
                "bundleId": Bundle.main.bundleIdentifier ?? "",
                "version": info["CFBundleShortVersionString"] as? String ?? "",
                "build": info["CFBundleVersion"] as? String ?? ""
            ],
            device: [
                "model": UIDevice.current.model,
                "osVersion": "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
            ],
            metrics: metrics,
            network: Array(requests),
            agentLog: AgentSnapshot.AgentLog(
                path: logPath.path,
                enabled: enabled,
                sessionId: Self.environment("AGENT_DEBUG_SESSION_ID") ?? ""
            )
        )
        let url = try snapshot.write(toDirectory: logPath.deletingLastPathComponent())
        record(
            kind: .lifecycle,
            location: "AgentDebugLog.writeSnapshot",
            message: "agent snapshot written",
            data: ["path": url.path]
        )
        return url
    }

    /// `HttpModel.totalDuration` reads like "0.1234 (s)".
    static func milliseconds(fromDuration text: String?) -> Int {
        let number = text?.split(separator: " ").first.flatMap { Double($0) } ?? 0
        return Int((number * 1000).rounded())
    }

    private static func residentMemoryBytes() -> Double? {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.resident_size) : nil
    }

    // MARK: - Console mirror

    private func startConsoleMirror() {
        let queue = DispatchQueue(label: "com.debugswift.agentdebuglog.mirror", qos: .utility)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in
            self?.mirrorConsoleOnce()
        }
        timer.resume()
        mirrorTimer = timer
    }

    private func stopConsoleMirror() {
        mirrorTimer?.cancel()
        mirrorTimer = nil
    }

    private func mirrorConsoleOnce() {
        let console = ConsoleOutput.shared.getPrintAndNSLogOutput()
        let stderr = ConsoleOutput.shared.getErrorOutput()

        if console.count > lastSeenConsoleCount {
            let start = max(0, lastSeenConsoleCount)
            for line in console[start..<console.count] {
                record(
                    kind: .console,
                    location: "ConsoleOutput",
                    message: line,
                    data: ["source": "stdout"]
                )
            }
            lastSeenConsoleCount = console.count
        }

        if stderr.count > lastSeenStderrCount {
            let start = max(0, lastSeenStderrCount)
            for line in stderr[start..<stderr.count] {
                record(
                    kind: .stderr,
                    location: "StderrCapture",
                    message: line,
                    data: ["source": "stderr"]
                )
            }
            lastSeenStderrCount = stderr.count
        }
    }
}
