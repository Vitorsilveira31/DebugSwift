import Foundation
import Testing
@testable import DebugSwiftCore

struct NetworkSessionHistoryTests {
    private static let day: Int64 = 86_400_000

    private func request(
        _ id: String,
        at milliseconds: Int64 = 1_000_000,
        source: String = "http",
        contentType: String = "application/json",
        status: String = "200",
        body: String = #"{"ok":true}"#,
        headers: [String: String] = [:]
    ) -> NetworkInspectorRequest {
        NetworkInspectorRequest(
            id: id,
            url: "https://a.test/\(id)?token=secret",
            method: "GET",
            statusCode: status,
            startedAtMilliseconds: milliseconds,
            durationMilliseconds: 5,
            requestHeaders: headers,
            responseHeaders: ["Content-Type": contentType],
            requestBody: Data(),
            responseBody: Data(body.utf8),
            source: source
        )
    }

    private func history(at milliseconds: Int64 = 1_000_000) -> NetworkSessionHistory {
        let history = NetworkSessionHistory(now: { Date(timeIntervalSince1970: Double(milliseconds) / 1_000) })
        history.configure(isEnabled: true, batchSize: 1)
        return history
    }

    private func directory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    @Test func savesNothingWhileOff() {
        let history = NetworkSessionHistory()
        #expect(!history.add(request("a")))
        #expect(history.sessions().isEmpty)
    }

    @Test func keepsHTTPButNotWebViewOrFiles() {
        let history = history()
        #expect(history.add(request("json")))
        #expect(!history.add(request("page", source: "webview")))
        #expect(!history.add(request("photo", contentType: "image/png")))
        #expect(history.allRequests().map(\.id) == ["json"])
    }

    @Test func groupsRequestsUnderTheRunningSession() throws {
        let history = history()
        history.add(request("a"))
        history.add(request("b", at: 1_000_500))
        let session = try #require(history.sessions().first)
        #expect(session.id == history.activeSessionID)
        #expect(session.isActive)
        #expect(session.endedAtMilliseconds == nil)
        #expect(session.requestCount == 2)
        #expect(history.requests(sessionID: session.id).map(\.id) == ["a", "b"])
    }

    @Test func masksWhatItSaves() throws {
        let history = history()
        history.add(request("a", headers: ["Authorization": "Bearer t"]), sanitizer: .default)
        let saved = try #require(history.request(id: "a"))
        #expect(saved.url == "https://a.test/a?token=%3Credacted%3E")
        #expect(saved.requestHeaders["Authorization"] == NetworkSanitizer.redactedValue)
    }

    @Test func dropsRequestsPastTheRetentionWindow() {
        let now = 30 * Self.day
        let history = history(at: now)
        history.add(request("old", at: now - 8 * Self.day))
        history.add(request("new", at: now - 2 * Self.day))
        #expect(history.allRequests().map(\.id) == ["new"])
        history.configure(retentionDays: 1)
        #expect(history.allRequests().isEmpty)
    }

    @Test func survivesARestartInANewSession() throws {
        let folder = directory()
        let first = history()
        first.open(directory: folder)
        first.add(request("a"))
        first.flush()

        let second = history()
        second.open(directory: folder)
        let sessions = second.sessions()
        #expect(sessions.count == 1)
        #expect(sessions.first?.isActive == false)
        #expect(sessions.first?.id != second.activeSessionID)
        #expect(second.request(id: "a")?.responseBody == #"{"ok":true}"#)
    }

    @Test func writesABatchThatDidNotFillAfterAShortDelay() async throws {
        let folder = directory()
        let first = NetworkSessionHistory(now: { Date(timeIntervalSince1970: 1_000) }, partialBatchDelay: 0.05, minimumWriteInterval: 0)
        first.configure(isEnabled: true, batchSize: 10)
        first.open(directory: folder)
        first.add(request("lonely"))
        try await Task.sleep(nanoseconds: 400_000_000)

        // The request is from 1970, so the reader's clock is too.
        let second = NetworkSessionHistory(now: { Date(timeIntervalSince1970: 1_000) })
        second.open(directory: folder)
        #expect(second.request(id: "lonely") != nil)
    }

    @Test func aCutTextBodyEndsOnAWholeCharacter() throws {
        let history = history()
        let text = String(repeating: "x", count: NetworkSessionHistory.bodyLimit - 1) + "é tail"
        history.add(request("accent", contentType: "text/plain", body: text))
        let saved = try #require(history.request(id: "accent"))
        #expect(saved.responseBody == String(repeating: "x", count: NetworkSessionHistory.bodyLimit - 1))
    }

    @Test func writingLeavesOutRequestsThatExpiredSinceTheyWereAdded() async throws {
        // The writer reads the clock on its own queue, so reads and the advance share a lock.
        final class Clock: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Int64 = 30 * 86_400_000
            var milliseconds: Int64 { lock.withLock { value } }
            func advance(by milliseconds: Int64) { lock.withLock { value += milliseconds } }
        }
        let clock = Clock()
        let folder = directory()
        let history = NetworkSessionHistory(now: { Date(timeIntervalSince1970: Double(clock.milliseconds) / 1_000) })
        history.configure(isEnabled: true, retentionDays: 1, batchSize: 1)
        history.open(directory: folder)
        history.add(request("first", at: clock.milliseconds))
        clock.advance(by: 2 * Self.day)
        history.add(request("second", at: clock.milliseconds))
        history.flush()

        let file = try String(contentsOf: folder.appendingPathComponent(NetworkSessionHistory.fileName), encoding: .utf8)
        #expect(!file.contains("first"))
        #expect(file.contains("second"))
    }

    @Test func reopeningKeepsRequestsTheFileDoesNotHaveYet() {
        let folder = directory()
        let history = history()
        history.open(directory: folder)
        history.configure(batchSize: 100)
        history.add(request("kept"))
        // Opening writes what is pending first; a request the file lacks must still survive.
        history.open(directory: folder)
        #expect(history.request(id: "kept") != nil)
    }

    @Test func keepsRequestsAddedBeforeTheFileOpens() throws {
        let folder = directory()
        let history = history()
        history.add(request("early"))
        history.open(directory: folder)
        history.flush()
        let file = try String(contentsOf: folder.appendingPathComponent(NetworkSessionHistory.fileName), encoding: .utf8)
        #expect(file.contains("early"))
    }

    @Test func aClearDuringOpenIsNotUndoneByTheFile() async throws {
        let folder = directory()
        let writer = history()
        writer.configure(batchSize: 10_000)
        writer.open(directory: folder)
        (0 ..< 2_000).forEach { writer.add(request("r\($0)")) }
        writer.flush()

        let reader = history()
        let opened = Task.detached { reader.open(directory: folder) }
        // Clear before or while the file is read: either way the saved requests stay gone.
        reader.clearAll()
        await opened.value
        #expect(reader.allRequests().isEmpty)
    }

    @Test func masksNothingWhileOff() {
        final class Calls: @unchecked Sendable { var count = 0 }
        let calls = Calls()
        var sanitizer = NetworkSanitizer.default
        sanitizer.customBodyRedactor = { body, _ in calls.count += 1; return body }
        let history = NetworkSessionHistory()
        history.add(request("a"), sanitizer: sanitizer)
        #expect(calls.count == 0)
    }

    @Test func keepsRequestsInStartOrderAndDropsTheOldestStarted() {
        let history = history()
        history.add(request("late", at: 1_000_200))
        history.add(request("early", at: 1_000_100))
        #expect(history.allRequests().map(\.id) == ["early", "late"])
    }

    @Test func wireBytesAreReadInTheirDeclaredCharsetEvenWhenTheyAreValidUTF8() throws {
        // C3 A9 is "é" in UTF-8 but "Ã©" in ISO-8859-1, the charset the response declares.
        let history = history()
        history.add(NetworkInspectorRequest(
            id: "latin1", url: "https://a.test/latin1", method: "GET", statusCode: "200", startedAtMilliseconds: 1_000_000,
            durationMilliseconds: 1, requestHeaders: [:], responseHeaders: ["Content-Type": "text/plain; charset=iso-8859-1"],
            requestBody: Data(), responseBody: Data([0xC3, 0xA9])
        ))
        let rule = try #require(history.rewriteRules(sessionID: history.activeSessionID).first)
        #expect(rule.responseBody == "Ã©")
    }

    @Test func aMaskedUTF16ResponseKeepsReadableTextInItsRule() throws {
        let history = history()
        let json = #"{"password":"secret","ok":true}"#
        history.add(NetworkInspectorRequest(
            id: "u16masked", url: "https://a.test/login", method: "POST", statusCode: "200", startedAtMilliseconds: 1_000_000,
            durationMilliseconds: 1, requestHeaders: [:], responseHeaders: ["Content-Type": "application/json; charset=utf-16le"],
            requestBody: Data(), responseBody: try #require(json.data(using: .utf16LittleEndian))
        ), sanitizer: .default)
        let rule = try #require(history.rewriteRules(sessionID: history.activeSessionID).first)
        let object = try #require(JSONSerialization.jsonObject(with: Data(rule.responseBody.utf8)) as? [String: Any])
        #expect(object["password"] as? String == NetworkSanitizer.redactedValue)
        #expect(object["ok"] as? Bool == true)
    }

    @Test func aMaskedURLOrAnUnnamedMethodBecomesNoRule() {
        let history = history()
        history.add(request("a"), sanitizer: .default)
        history.add(NetworkInspectorRequest(
            id: "dav", url: "https://a.test/dav", method: "PROPFIND", statusCode: "207",
            startedAtMilliseconds: 1_000_100, durationMilliseconds: 1, requestHeaders: [:],
            responseHeaders: ["Content-Type": "application/json"], requestBody: Data(), responseBody: Data("{}".utf8)
        ))
        #expect(history.rewriteRules(sessionID: history.activeSessionID).isEmpty)
    }

    @Test func aBodyTheCaptureCutCountsAsCut() {
        let history = history()
        history.add(request("cut"), requestBodyCut: true, responseBodyCut: true)
        #expect(history.savedRequest(id: "cut")?.requestBodyTruncated == true)
        #expect(history.rewriteRules(sessionID: history.activeSessionID).isEmpty)
    }

    @Test func aUTF16ResponseBecomesARuleWithItsText() throws {
        let history = history()
        history.add(NetworkInspectorRequest(
            id: "u16", url: "https://a.test/u16", method: "GET", statusCode: "200", startedAtMilliseconds: 1_000_000,
            durationMilliseconds: 1, requestHeaders: [:], responseHeaders: ["Content-Type": "application/json; charset=utf-16le"],
            requestBody: Data(), responseBody: try #require(#"{"ok":true}"#.data(using: .utf16LittleEndian))
        ), sanitizer: .default)
        let rule = try #require(history.rewriteRules(sessionID: history.activeSessionID).first)
        #expect(rule.responseBody == #"{"ok":true}"#)
    }

    @Test func textAlreadyDecodedKeepsItsCharsetLabelWithoutBeingReadAgain() throws {
        // What Android stores: the capture decoded the UTF-16 body; the header still names UTF-16.
        let history = history()
        history.add(NetworkInspectorRequest(
            id: "decoded", url: "https://a.test/decoded", method: "GET", statusCode: "200", startedAtMilliseconds: 1_000_000,
            durationMilliseconds: 1, requestHeaders: [:], responseHeaders: ["Content-Type": "application/json; charset=utf-16le"],
            requestBody: Data(), responseBody: Data(#"{"ok":false}"#.utf8)
        ), bodiesAreText: true)
        let rule = try #require(history.rewriteRules(sessionID: history.activeSessionID).first)
        #expect(rule.responseBody == #"{"ok":false}"#)
    }

    @Test func recordsWhetherItCutTheRequestBody() {
        let history = history()
        func post(_ id: String, _ body: String) -> NetworkInspectorRequest {
            NetworkInspectorRequest(
                id: id, url: "https://a.test/\(id)", method: "POST", statusCode: "200", startedAtMilliseconds: 1_000_000,
                durationMilliseconds: 1, requestHeaders: ["Content-Type": "application/json"],
                responseHeaders: ["Content-Type": "application/json"], requestBody: Data(body.utf8), responseBody: Data()
            )
        }
        // Masking makes this body longer than the limit though the captured one was shorter.
        let grows = "[" + Array(repeating: #"{"password":""}"#, count: 4_000).joined(separator: ",") + "]"
        history.add(post("grows", grows), sanitizer: .default)
        history.add(post("masked", #"{"password":"a-very-long-secret-value"}"#), sanitizer: .default)
        #expect(history.savedRequest(id: "grows")?.requestBodyTruncated == true)
        #expect(history.savedRequest(id: "masked")?.requestBodyTruncated == false)
        #expect(history.savedRequest(id: "gone") == nil)
    }

    @Test func aDeletionReachesTheFileWithoutWaitingForTheWriteInterval() async throws {
        let folder = directory()
        let history = NetworkSessionHistory(now: { Date(timeIntervalSince1970: 1_000) }, minimumWriteInterval: 60)
        history.configure(isEnabled: true, batchSize: 1)
        history.open(directory: folder)
        history.add(request("kept", at: 1_000_000))
        history.add(request("gone", at: 1_000_001))
        history.flush()
        #expect(history.remove(id: "gone"))
        // Poll for up to 5 seconds: well under the 60-second interval a throttled delete would wait.
        let url = folder.appendingPathComponent(NetworkSessionHistory.fileName)
        var file = ""
        for _ in 0 ..< 100 {
            file = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            if !file.contains("gone") { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(!file.contains("gone"))
        #expect(file.contains("kept"))
    }

    @Test func opensWithTheConfiguredRetention() {
        let now = 30 * Self.day
        let folder = directory()
        let first = history(at: now)
        first.configure(retentionDays: 30)
        first.open(directory: folder)
        first.add(request("tenDaysOld", at: now - 10 * Self.day))
        first.flush()

        let second = history(at: now)
        second.configure(retentionDays: 30)
        second.open(directory: folder)
        second.flush()
        let third = history(at: now)
        third.configure(retentionDays: 30)
        third.open(directory: folder)
        #expect(third.allRequests().map(\.id) == ["tenDaysOld"])
    }

    @Test func deletingTheRunningSessionStartsANewOne() {
        let history = history()
        history.add(request("a"))
        let running = history.activeSessionID
        #expect(history.deleteSession(id: running))
        #expect(history.activeSessionID != running)
        #expect(history.allRequests().isEmpty)
        history.add(request("b"))
        history.clearAll()
        #expect(history.sessions().isEmpty)
    }

    @Test func turnsASessionIntoDistinctExactRules() throws {
        let history = history()
        history.add(request("a", status: "201", body: #"{"id":1}"#))
        history.add(NetworkInspectorRequest(
            id: "again", url: "https://a.test/a?token=secret", method: "get", statusCode: "201",
            startedAtMilliseconds: 1_000_100, durationMilliseconds: 1, requestHeaders: [:],
            responseHeaders: ["Content-Type": "application/json"], requestBody: Data(),
            responseBody: Data(#"{"id":1}"#.utf8)
        ))
        let rules = history.rewriteRules(sessionID: history.activeSessionID)
        let rule = try #require(rules.first)
        #expect(rules.count == 1)
        #expect(rule.urlPattern == "https://a.test/a?token=secret")
        #expect(rule.httpMethod == .get)
        #expect(rule.responseStatusCode == 201)
        #expect(rule.matchType == .exact)
    }

    @Test func keepsTheCapturedSizesWhenItCutsALargeBody() throws {
        let history = history()
        let large = String(repeating: "x", count: NetworkSessionHistory.bodyLimit + 10)
        history.add(request("big", contentType: "text/plain", body: large))
        let saved = try #require(history.request(id: "big"))
        #expect(saved.responseBody.utf8.count == NetworkSessionHistory.bodyLimit)
        #expect(saved.responseBytes == NetworkSessionHistory.bodyLimit + 10)
    }
}
