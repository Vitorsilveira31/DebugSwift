import Foundation

/// Requests saved across launches, grouped by app session, kept once for iOS and Android.
///
/// Each launch is a session. Every HTTP request that is not a file download is masked and written to
/// one JSON file, kept for `retentionDays`. The Session History screen lists the sessions, their
/// requests, and can turn a session into Response Modifier rules. Both platforms read and write the
/// same file format, so they keep, mask, cap and expire it the same way.
///
/// Thread-safe and synchronous; writes happen on a background queue.
public final class NetworkSessionHistory: @unchecked Sendable {
    public static let shared = NetworkSessionHistory()

    public static let fileName = "debugswift-session-history.json"
    public static let defaultRetentionDays = 7
    public static let defaultBatchSize = 2
    /// Most requests kept across all sessions; the oldest go first.
    public static let maxRequests = 10_000
    /// Bytes of each body kept on disk. The request's own sizes still say how large it was.
    public static let bodyLimit = 64 * 1024
    /// How long a batch that has not filled waits before it is written anyway.
    public static let partialBatchDelay: TimeInterval = 5

    /// One app session as Session History lists it.
    public struct Session: Codable, Sendable, Equatable, Identifiable {
        public let id: String
        public let startedAtMilliseconds: Int64
        /// When its last request started; nil while it is the running session.
        public let endedAtMilliseconds: Int64?
        public let requestCount: Int
        public let isActive: Bool
    }

    /// A saved request, bodies kept once as bytes.
    struct Entry: Codable, Equatable {
        let sessionID: String
        let id: String
        let url: String
        let method: String
        let statusCode: String
        let startedAtMilliseconds: Int64
        let timestamp: String
        let durationMilliseconds: Int
        let requestHeaders: [String: String]
        let responseHeaders: [String: String]
        let requestBody: Data
        let responseBody: Data
        let decryptedResponseBody: Data
        let mimeType: String
        let error: String
        let graphqlOperation: String
        let source: String
        let requestBytes: Int
        let responseBytes: Int
        /// Whether the saved request body is a cut copy, so it can't be sent again.
        let requestBodyTruncated: Bool
        /// Whether the response the Response Modifier would answer with (decrypted when there is one)
        /// is a cut copy, so it can't become a rule.
        let responseBodyTruncated: Bool
        /// Whether the bodies were saved as UTF-8 text the capture already decoded (Android), not as
        /// the wire bytes in the charset the Content-Type names (iOS).
        let bodiesAreText: Bool

        /// - Parameters:
        ///   - requestBodyCut, responseBodyCut: Whether the capture already kept only part of the body
        ///     (Android cuts long bodies, and a capture can read only part of a stream).
        init(
            sessionID: String,
            request: NetworkInspectorRequest,
            requestBodyCut: Bool = false,
            responseBodyCut: Bool = false,
            bodiesAreText: Bool = false
        ) {
            self.bodiesAreText = bodiesAreText
            func bytes(_ base64: String?, _ text: String) -> Data {
                let data = base64.flatMap { Data(base64Encoded: $0) } ?? Data(text.utf8)
                return NetworkSessionHistory.truncated(data)
            }
            self.sessionID = sessionID
            id = request.id
            url = request.url
            method = request.method
            statusCode = request.statusCode
            startedAtMilliseconds = request.timestampMilliseconds
            timestamp = request.timestamp
            durationMilliseconds = request.durationMilliseconds
            requestHeaders = request.requestHeaders
            responseHeaders = request.responseHeaders
            let fullRequestBody = request.requestBodyBase64.flatMap { Data(base64Encoded: $0) } ?? Data(request.requestBody.utf8)
            requestBody = NetworkSessionHistory.truncated(fullRequestBody)
            requestBodyTruncated = requestBodyCut || requestBody.count < fullRequestBody.count
            let fullResponse = request.responseBodyBase64.flatMap { Data(base64Encoded: $0) } ?? Data(request.responseBody.utf8)
            let fullDecrypted = request.decryptedResponseBodyBase64.flatMap { Data(base64Encoded: $0) }
                ?? Data(request.decryptedResponseBody.utf8)
            responseBody = NetworkSessionHistory.truncated(fullResponse)
            let answer = fullDecrypted.isEmpty ? fullResponse : fullDecrypted
            responseBodyTruncated = responseBodyCut || answer.count > NetworkSessionHistory.bodyLimit
            decryptedResponseBody = bytes(request.decryptedResponseBodyBase64, request.decryptedResponseBody)
            mimeType = request.mimeType
            error = request.error
            graphqlOperation = request.graphqlOperation
            source = request.source
            requestBytes = request.requestBytes
            responseBytes = request.responseBytes
        }

        var request: NetworkInspectorRequest {
            NetworkInspectorRequest(
                id: id,
                url: url,
                method: method,
                statusCode: statusCode,
                startedAtMilliseconds: startedAtMilliseconds,
                timestamp: timestamp,
                durationMilliseconds: durationMilliseconds,
                requestHeaders: requestHeaders,
                responseHeaders: responseHeaders,
                requestBody: requestBody,
                responseBody: responseBody,
                decryptedResponseBody: decryptedResponseBody,
                mimeType: mimeType,
                error: error,
                source: source,
                graphqlOperation: graphqlOperation,
                requestBytes: requestBytes,
                responseBytes: responseBytes
            )
        }
    }

    private struct File: Codable {
        var version = 1
        var requests: [Entry]
    }

    private let lock = NSLock()
    private let writeQueue = DispatchQueue(label: "DebugSwift.NetworkSessionHistory", qos: .utility)
    private let now: @Sendable () -> Date
    private let partialBatchDelay: TimeInterval
    private var partialWriteScheduled = false
    private var fileURL: URL?
    private var entries: [Entry] = []
    /// The saved ids, kept with `entries`, so a duplicate check needn't walk the list.
    private var ids = Set<String>()
    private var enabled = false
    private var retention = NetworkSessionHistory.defaultRetentionDays
    private var batch = NetworkSessionHistory.defaultBatchSize
    private var pendingWrites = 0
    /// Bumped whenever the entries should reach the file; `writtenGeneration` is the one on disk.
    private var generation = 0
    private var writtenGeneration = 0
    private var writerActive = false
    /// The shortest time between two writes, so a burst of captures is written a few times, not once
    /// per request: each write encodes the whole history.
    private let minimumWriteInterval: TimeInterval
    private var lastWrite: TimeInterval = -.infinity
    /// Deletions made while `open` reads the file, so the merge doesn't bring them back.
    private struct Deletions {
        var all = false
        var sessions = Set<String>()
        var requests = Set<String>()

        func keeps(_ entry: Entry) -> Bool {
            !all && !sessions.contains(entry.sessionID) && !requests.contains(entry.id)
        }
    }
    private var opening = 0
    private var deletions = Deletions()
    /// Whether the file is not read yet: before the first `open` or while one runs. Lock held.
    private var recordsDeletions: Bool { opening > 0 || fileURL == nil }
    private var session = UUID().uuidString

    /// - Parameters:
    ///   - now: The clock retention is measured against.
    ///   - partialBatchDelay: How long requests short of a full batch wait before they are written.
    ///   - minimumWriteInterval: The shortest time between two writes of the file; `flush` and
    ///     `open` write at once regardless.
    public init(
        now: @escaping @Sendable () -> Date = Date.init,
        partialBatchDelay: TimeInterval = NetworkSessionHistory.partialBatchDelay,
        minimumWriteInterval: TimeInterval = 1
    ) {
        self.now = now
        self.partialBatchDelay = partialBatchDelay
        self.minimumWriteInterval = minimumWriteInterval
    }

    // MARK: - Setup

    /// Reads the saved requests from `directory`, drops the expired ones and rewrites the file.
    /// Call at launch, after `configure`, whose retention decides what expired, off the main thread:
    /// it reads and decodes the whole file. Requests added before or while it runs are kept. Opening
    /// again writes what is pending first, then reads the file back; the session stays the same.
    public func open(directory: URL) {
        lock.withLock {
            if pendingWrites > 0 { scheduleWriteLocked() }
            opening += 1
        }
        writeQueue.sync { writeUntilCurrent() }
        let url = directory.appendingPathComponent(Self.fileName, isDirectory: false)
        let saved = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(File.self, from: $0) }
        lock.withLock {
            fileURL = url
            let loaded = (saved?.requests ?? []).filter(deletions.keeps)
            opening -= 1
            if opening == 0 { deletions = Deletions() }
            let loadedIDs = Set(loaded.map(\.id))
            // Requests added while the file was being read are not in it yet.
            entries = (loaded + entries.filter { !loadedIDs.contains($0.id) })
                .sorted { $0.startedAtMilliseconds < $1.startedAtMilliseconds }
            ids = Set(entries.map(\.id))
            // Rewritten at once: what expired or was deleted must leave the file now.
            scheduleWriteLocked(immediately: true)
        }
    }

    /// Saving on or off, how many days are kept and after how many new requests the file is written.
    /// Turning saving off writes what is pending; it does not delete saved sessions.
    public func configure(isEnabled: Bool? = nil, retentionDays: Int? = nil, batchSize: Int? = nil) {
        lock.withLock {
            if let isEnabled {
                if enabled, !isEnabled, pendingWrites > 0 { scheduleWriteLocked() }
                enabled = isEnabled
            }
            if let retentionDays {
                retention = max(1, retentionDays)
                if pruneLocked() { scheduleWriteLocked(immediately: true) }
            }
            if let batchSize { batch = max(1, batchSize) }
        }
    }

    public var isEnabled: Bool { lock.withLock { enabled } }
    public var retentionDays: Int { lock.withLock { retention } }
    public var batchSize: Int { lock.withLock { batch } }
    /// The session requests added now belong to.
    public var activeSessionID: String { lock.withLock { session } }

    // MARK: - Capture

    /// Whether Session History keeps a request: HTTP traffic that is not a file or media download.
    public static func isPersistable(_ request: NetworkInspectorRequest) -> Bool {
        guard request.source == NetworkCaptureStore.httpSource else { return false }
        func header(_ name: String) -> String {
            request.responseHeaders.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value.lowercased() ?? ""
        }
        let types = [request.mimeType.lowercased(), header("Content-Type")]
        let fileMarkers = [
            "image/", "video/", "audio/", "application/pdf", "application/zip",
            "application/x-zip-compressed", "application/octet-stream", "multipart/form-data",
            "application/vnd.ms-excel", "application/vnd.openxmlformats-officedocument",
            "application/msword", "application/vnd.ms-powerpoint"
        ]
        let isFile = types.contains { type in fileMarkers.contains { type.contains($0) } }
        return !isFile && !header("Content-Disposition").contains("attachment")
    }

    /// Saves a captured request in the running session, masked with `sanitizer` when one is given.
    /// Answers false when saving is off or the request is not kept.
    /// - Parameters:
    ///   - requestBodyCut: The capture kept only part of the request body, so it can't be replayed.
    ///   - responseBodyCut: The capture kept only part of the response the Response Modifier would
    ///     answer with (decrypted when there is one), so it can't become a rule.
    ///   - bodiesAreText: The bodies are UTF-8 text the capture already decoded, though the
    ///     Content-Type may still name the wire charset; otherwise they are the wire bytes.
    @discardableResult
    public func add(
        _ request: NetworkInspectorRequest,
        sanitizer: NetworkSanitizer? = nil,
        requestBodyCut: Bool = false,
        responseBodyCut: Bool = false,
        bodiesAreText: Bool = false
    ) -> Bool {
        // Masking parses the bodies: skip it while saving is off or for what is not kept.
        guard Self.isPersistable(request), isEnabled else { return false }
        // The response is saved as UTF-8 text, read from the wire bytes in their charset, so masking
        // (which writes UTF-8) and the Content-Type's charset can't disagree later. Bytes no charset
        // reads stay as they are.
        var source = request
        var responseIsText = bodiesAreText
        if !bodiesAreText, let text = Self.wireResponseText(request) {
            source = request.replacingResponseBody(Data(text.utf8))
            responseIsText = true
        }
        let clean = sanitizer.map { $0.sanitize(source, responseIsText: responseIsText) } ?? source
        return lock.withLock {
            guard enabled, !ids.contains(clean.id) else { return false }
            // Kept in start order: requests can finish in another order than they started.
            let entry = Entry(
                sessionID: session,
                request: clean,
                requestBodyCut: requestBodyCut,
                responseBodyCut: responseBodyCut,
                bodiesAreText: responseIsText
            )
            let index = entries.lastIndex { $0.startedAtMilliseconds <= entry.startedAtMilliseconds }.map { $0 + 1 } ?? 0
            entries.insert(entry, at: index)
            ids.insert(entry.id)
            capLocked()
            pendingWrites += 1
            if pendingWrites >= batch {
                scheduleWriteLocked()
            } else {
                schedulePartialWriteLocked()
            }
            return true
        }
    }

    // MARK: - Reading

    /// Saved sessions, newest first.
    public func sessions() -> [Session] {
        lock.withLock {
            pruneLocked()
            let grouped = Dictionary(grouping: entries, by: \.sessionID)
            return grouped.map { id, requests in
                let started = requests.map(\.startedAtMilliseconds).min() ?? 0
                let active = id == session
                return Session(
                    id: id,
                    startedAtMilliseconds: started,
                    endedAtMilliseconds: active ? nil : requests.map(\.startedAtMilliseconds).max() ?? started,
                    requestCount: requests.count,
                    isActive: active
                )
            }
            .sorted { $0.startedAtMilliseconds > $1.startedAtMilliseconds }
        }
    }

    /// A session's requests, oldest first.
    public func requests(sessionID: String) -> [NetworkInspectorRequest] {
        lock.withLock {
            pruneLocked()
            return entries.filter { $0.sessionID == sessionID }
                .sorted { $0.startedAtMilliseconds < $1.startedAtMilliseconds }
        }
        .map(\.request)
    }

    /// Every saved request, oldest first.
    public func allRequests() -> [NetworkInspectorRequest] {
        lock.withLock {
            pruneLocked()
            return entries
        }
        .map(\.request)
    }

    public func request(id: String) -> NetworkInspectorRequest? {
        lock.withLock { entries.first { $0.id == id } }?.request
    }

    /// The Session History screen's `{"sessions": [...], "retentionDays": n}`.
    public func sessionsJSON() -> String {
        struct Snapshot: Encodable {
            let sessions: [Session]
            let retentionDays: Int
        }
        let snapshot = Snapshot(sessions: sessions(), retentionDays: retentionDays)
        guard let data = try? JSONEncoder().encode(snapshot), let json = String(data: data, encoding: .utf8) else {
            return #"{"sessions":[],"retentionDays":\#(Self.defaultRetentionDays)}"#
        }
        return json
    }

    /// The inspector's `{"requests": [...]}` for one session.
    public func requestsJSON(sessionID: String) -> String {
        NetworkInspectorRequest.snapshotJSON(requests(sessionID: sessionID))
    }

    /// Response Modifier rules that answer each distinct request of a session as it was answered,
    /// matching its exact URL and method. Left out: URLs with a masked value (a credential in the
    /// query), methods the matcher can't name, responses saved only in part or unreadable.
    public func rewriteRules(sessionID: String) -> [ResponseBodyRewriteRule] {
        // A response saved only in part would answer with broken content; it makes no rule.
        let complete: [(request: NetworkInspectorRequest, bodiesAreText: Bool)] = lock.withLock {
            pruneLocked()
            return entries.filter { $0.sessionID == sessionID && !$0.responseBodyTruncated }
        }
        .map { ($0.request, $0.bodiesAreText) }
        let masked = [NetworkSanitizer.redactedValue, "%3Credacted%3E", "%3credacted%3e"]
        var seen = Set<String>()
        return complete.compactMap { request, bodiesAreText in
            let url = request.url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !url.isEmpty,
                  // A saved URL with a masked value can't match the real request exactly, and a
                  // wildcard could answer one user's request with another's response.
                  !masked.contains(where: { url.contains($0) }),
                  // A method the matcher can't name would become "any method".
                  let method = HTTPMethod(rawValue: request.method.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()),
                  // A body that can't be read would answer with nothing.
                  let body = Self.answerText(request, bodiesAreText: bodiesAreText)
            else { return nil }
            let status = Int(request.statusCode.trimmingCharacters(in: .whitespacesAndNewlines))
            let key = [url, method.rawValue, status.map(String.init) ?? "", body].joined(separator: "\u{1F}")
            guard seen.insert(key).inserted else { return nil }
            return ResponseBodyRewriteRule(
                urlPattern: url,
                responseBody: body,
                responseStatusCode: status,
                httpMethod: method,
                isEnabled: true,
                matchType: .exact
            )
        }
    }

    // MARK: - Changes

    /// Removes one saved request. Answers whether it was saved.
    @discardableResult
    public func remove(id: String) -> Bool {
        lock.withLock {
            if recordsDeletions { deletions.requests.insert(id) }
            guard ids.contains(id), let index = entries.firstIndex(where: { $0.id == id }) else { return recordsDeletions }
            entries.remove(at: index)
            ids.remove(id)
            scheduleWriteLocked(immediately: true)
            return true
        }
    }

    /// Deletes a session and its requests. Deleting the running session starts a new one.
    @discardableResult
    public func deleteSession(id: String) -> Bool {
        lock.withLock {
            if recordsDeletions { deletions.sessions.insert(id) }
            let before = entries.count
            entries.removeAll { entry in
                guard entry.sessionID == id else { return false }
                ids.remove(entry.id)
                return true
            }
            if id == session { session = UUID().uuidString }
            guard entries.count != before || recordsDeletions else { return false }
            scheduleWriteLocked(immediately: true)
            return true
        }
    }

    /// Deletes every saved session and starts a new one.
    public func clearAll() {
        lock.withLock {
            if recordsDeletions { deletions.all = true }
            entries.removeAll()
            ids.removeAll()
            session = UUID().uuidString
            scheduleWriteLocked(immediately: true)
        }
    }

    /// Writes what is pending and waits for the file to hold it. Captures that keep arriving during
    /// five writes in a row are written by the scheduled writer instead.
    public func flush() {
        lock.withLock { if pendingWrites > 0 { scheduleWriteLocked() } }
        writeQueue.sync { writeUntilCurrent() }
    }

    /// A saved request and whether its body was kept only in part, so replaying it would send part
    /// of it; nil when it is gone. One lookup, so the two can't disagree. Recorded at save time:
    /// masking can change a body's length.
    public func savedRequest(id: String) -> (request: NetworkInspectorRequest, requestBodyTruncated: Bool)? {
        lock.withLock { entries.first { $0.id == id } }.map { ($0.request, $0.requestBodyTruncated) }
    }

    // MARK: - Private

    /// The response's wire bytes read as text in their declared or detected charset; nil when empty
    /// or unreadable.
    static func wireResponseText(_ request: NetworkInspectorRequest) -> String? {
        let bytes = request.responseBodyBase64.flatMap { Data(base64Encoded: $0) } ?? Data(request.responseBody.utf8)
        guard !bytes.isEmpty else { return nil }
        let contentType = request.responseHeaders.first { $0.key.caseInsensitiveCompare("Content-Type") == .orderedSame }?.value
        return NetworkSanitizer.decodedText(of: bytes, contentType: contentType)
    }

    /// The text a rule answers with: the decrypted body when there is one, else the response as text:
    /// as saved when the capture already decoded it, otherwise its wire bytes read in their declared or
    /// detected encoding. Nil when the response has bytes but no readable text.
    static func answerText(_ request: NetworkInspectorRequest, bodiesAreText: Bool) -> String? {
        if !request.decryptedResponseBody.isEmpty { return request.decryptedResponseBody }
        let bytes = request.responseBodyBase64.flatMap { Data(base64Encoded: $0) } ?? Data(request.responseBody.utf8)
        if bytes.isEmpty { return "" }
        if bodiesAreText { return String(data: bytes, encoding: .utf8) }
        let contentType = request.responseHeaders.first { $0.key.caseInsensitiveCompare("Content-Type") == .orderedSame }?.value
        return NetworkSanitizer.decodedText(of: bytes, contentType: contentType)
    }

    /// At most `bodyLimit` bytes. A UTF-8 text body is cut at the end of its last whole character, so
    /// what is kept still reads as text; other bytes are cut where the limit falls.
    static func truncated(_ data: Data) -> Data {
        guard data.count > bodyLimit else { return data }
        var cut = Data(data.prefix(bodyLimit))
        guard String(data: data, encoding: .utf8) != nil else { return cut }
        // A character is at most 4 bytes, so at most 3 trailing bytes belong to a cut one.
        for _ in 0 ..< 3 where String(data: cut, encoding: .utf8) == nil {
            cut.removeLast()
        }
        return cut
    }

    /// Drops requests older than the retention window, then the oldest past `maxRequests`. Answers
    /// whether any went. Lock held.
    @discardableResult
    private func pruneLocked() -> Bool {
        let cutoff = Int64((now().timeIntervalSince1970 - Double(retention) * 86_400) * 1_000)
        let before = entries.count
        // Entries are in start order: the expired ones are a prefix, and usually there are none.
        if let first = entries.first, first.startedAtMilliseconds < cutoff {
            let expired = entries.firstIndex { $0.startedAtMilliseconds >= cutoff } ?? entries.count
            entries[..<expired].forEach { ids.remove($0.id) }
            entries.removeFirst(expired)
        }
        capLocked()
        return entries.count != before
    }

    /// Drops the oldest requests past `maxRequests`; entries are in start order. Lock held.
    private func capLocked() {
        if entries.count > Self.maxRequests {
            let dropped = entries.count - Self.maxRequests
            entries[..<dropped].forEach { ids.remove($0.id) }
            entries.removeFirst(dropped)
        }
    }

    /// Writes a batch that has not filled after `partialBatchDelay`, so the last requests of a launch
    /// reach the file even when the app is closed before another request comes. Lock held.
    private func schedulePartialWriteLocked() {
        guard !partialWriteScheduled else { return }
        partialWriteScheduled = true
        writeQueue.asyncAfter(deadline: .now() + partialBatchDelay) { [weak self] in
            guard let self else { return }
            self.lock.withLock {
                self.partialWriteScheduled = false
                if self.pendingWrites > 0 { self.scheduleWriteLocked() }
            }
        }
    }

    /// Writes the current entries in the background, replacing the file whole, expired ones left out.
    /// Lock held.
    ///
    /// One writer runs at a time and writes the latest entries when it runs, so a burst of captures
    /// queues one write, not a snapshot each. A failed write leaves the requests pending, so the
    /// next capture, `flush` or `open` tries again.
    /// - Parameter immediately: Write without waiting for the interval, as a deletion does, so what
    ///   the person deleted leaves the file at once.
    private func scheduleWriteLocked(immediately: Bool = false) {
        // Before `open` there is no file yet; the requests stay pending and `open` writes them.
        guard fileURL != nil else { return }
        pendingWrites = 0
        generation += 1
        if immediately {
            writeQueue.async { [weak self] in self?.writeIfBehind() }
        }
        guard !writerActive else { return }
        writerActive = true
        let wait = max(0, lastWrite + minimumWriteInterval - ProcessInfo.processInfo.systemUptime)
        writeQueue.asyncAfter(deadline: .now() + wait) { [weak self] in self?.drainWrites() }
    }

    /// Runs on `writeQueue`: writes the latest entries, then, if captures changed them meanwhile,
    /// comes back after `minimumWriteInterval`. A failed write leaves the requests pending.
    private func drainWrites() {
        // A flush or open may have written since this drain was scheduled: keep the interval from then.
        let remaining = lock.withLock {
            max(0, lastWrite + minimumWriteInterval - ProcessInfo.processInfo.systemUptime)
        }
        guard remaining == 0 else {
            writeQueue.asyncAfter(deadline: .now() + remaining) { [weak self] in self?.drainWrites() }
            return
        }
        let saved = writeIfBehind()
        lock.withLock {
            guard saved else {
                pendingWrites = max(pendingWrites, 1)
                writerActive = false
                return
            }
            guard writtenGeneration != generation else {
                writerActive = false
                return
            }
            writeQueue.asyncAfter(deadline: .now() + minimumWriteInterval) { [weak self] in self?.drainWrites() }
        }
    }

    /// Runs on `writeQueue`: writes until the file has the latest entries, so a change made during a
    /// write is on disk too when `flush` or `open` returns. Stops at a failed write, and after five
    /// passes: captures that keep arriving during every write are left to the scheduled writer, so
    /// `flush` can't loop for as long as traffic continues.
    private func writeUntilCurrent() {
        for _ in 0 ..< 5 {
            let behind = lock.withLock {
                // A capture that arrived during the last write is pending, not yet a generation.
                if pendingWrites > 0 { scheduleWriteLocked() }
                return writtenGeneration != generation && fileURL != nil
            }
            guard behind, writeIfBehind() else { return }
        }
    }

    /// Runs on `writeQueue`: writes the entries when the file is behind them. Answers false when a
    /// write failed.
    @discardableResult
    private func writeIfBehind() -> Bool {
        let (url, file, generation): (URL?, File?, Int) = lock.withLock {
            guard writtenGeneration != self.generation, fileURL != nil else { return (nil, nil, self.generation) }
            pruneLocked()
            return (fileURL, File(requests: entries), self.generation)
        }
        guard let url, let file else { return true }
        let saved = (try? JSONEncoder().encode(file)).map { data in
            (try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)) != nil
                && (try? data.write(to: url, options: .atomic)) != nil
        } ?? false
        lock.withLock {
            lastWrite = ProcessInfo.processInfo.systemUptime
            if saved { writtenGeneration = max(writtenGeneration, generation) }
        }
        return saved
    }
}

public extension NetworkSanitizer {
    /// The request with its URL, headers and bodies masked, sizes and labels kept.
    /// - Parameter responseIsText: The response body is UTF-8 text already decoded, whatever charset
    ///   its Content-Type names, so it is masked as text and not read again in that charset.
    func sanitize(_ request: NetworkInspectorRequest, responseIsText: Bool = false) -> NetworkInspectorRequest {
        func contentType(_ headers: [String: String]) -> String? {
            headers.first { $0.key.caseInsensitiveCompare("Content-Type") == .orderedSame }?.value
        }
        func bytes(_ base64: String?, _ text: String) -> Data {
            base64.flatMap { Data(base64Encoded: $0) } ?? Data(text.utf8)
        }
        let requestBody = bytes(request.requestBodyBase64, request.requestBody)
        let responseBody = bytes(request.responseBodyBase64, request.responseBody)
        let decrypted = request.decryptedResponseBody
        return NetworkInspectorRequest(
            id: request.id,
            url: sanitize(url: request.url),
            method: request.method,
            statusCode: request.statusCode,
            startedAtMilliseconds: request.timestampMilliseconds,
            timestamp: request.timestamp,
            durationMilliseconds: request.durationMilliseconds,
            requestHeaders: sanitize(headers: request.requestHeaders),
            responseHeaders: sanitize(headers: request.responseHeaders),
            requestBody: requestBody.isEmpty ? requestBody : sanitize(body: requestBody, contentType: contentType(request.requestHeaders)),
            responseBody: responseBody.isEmpty ? responseBody
                : responseIsText ? Data(sanitize(text: String(decoding: responseBody, as: UTF8.self), contentType: contentType(request.responseHeaders)).utf8)
                : sanitize(body: responseBody, contentType: contentType(request.responseHeaders)),
            decryptedResponseBody: decrypted.isEmpty ? Data() : Data(sanitize(unformattedText: decrypted).utf8),
            mimeType: request.mimeType,
            error: request.error,
            source: request.source,
            graphqlOperation: request.graphqlOperation,
            requestBytes: request.requestBytes,
            responseBytes: request.responseBytes
        )
    }
}

extension NetworkInspectorRequest {
    /// The same request with another response body; sizes and labels kept.
    func replacingResponseBody(_ body: Data) -> NetworkInspectorRequest {
        NetworkInspectorRequest(
            id: id,
            url: url,
            method: method,
            statusCode: statusCode,
            startedAtMilliseconds: timestampMilliseconds,
            timestamp: timestamp,
            durationMilliseconds: durationMilliseconds,
            requestHeaders: requestHeaders,
            responseHeaders: responseHeaders,
            requestBody: requestBodyData,
            responseBody: body,
            decryptedResponseBody: Data(decryptedResponseBody.utf8),
            mimeType: mimeType,
            error: error,
            source: source,
            graphqlOperation: graphqlOperation,
            requestBytes: requestBytes,
            responseBytes: responseBytes
        )
    }
}
