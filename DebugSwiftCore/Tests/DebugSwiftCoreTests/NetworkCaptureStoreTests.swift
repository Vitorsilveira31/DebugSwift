import Foundation
import Testing
@testable import DebugSwiftCore

struct NetworkCaptureStoreTests {
    private func request(
        _ id: String,
        source: String = "http",
        body: String = "",
        status: String = "200",
        error: String = ""
    ) -> NetworkInspectorRequest {
        NetworkInspectorRequest(
            id: id,
            url: "https://a.test/\(id)",
            method: body.isEmpty ? "GET" : "POST",
            statusCode: status,
            startedAtMilliseconds: 1_000,
            durationMilliseconds: 42,
            requestHeaders: ["Content-Type": "application/json"],
            responseHeaders: [:],
            requestBody: Data(body.utf8),
            responseBody: Data("ok".utf8),
            error: error,
            source: source
        )
    }

    @Test func ignoresARequestWhoseIdIsAlreadyStored() {
        let store = NetworkCaptureStore()
        #expect(store.add(request("a")))
        #expect(!store.add(request("a")))
        #expect(store.count() == 1)
    }

    @Test func filtersByFeature() {
        let store = NetworkCaptureStore()
        store.add(request("plain"))
        store.add(request("graph", body: #"{"query":"query GetUser { user { id } }"}"#))
        store.add(request("page", source: "webview"))
        #expect(store.requests(featureID: "http").map(\.id) == ["plain", "graph"])
        #expect(store.requests(featureID: "har_export").map(\.id) == ["plain", "graph"])
        #expect(store.requests(featureID: "graphql").map(\.id) == ["graph"])
        #expect(store.requests(featureID: "webview_network").map(\.id) == ["page"])
    }

    @Test func clearsOnlyTheFeaturesRequests() {
        let store = NetworkCaptureStore()
        store.add(request("plain"))
        store.add(request("page", source: "webview"))
        #expect(store.clear(featureID: "http") == 1)
        #expect(store.all().map(\.id) == ["page"])
    }

    @Test func dropsTheOldestPastCapacity() {
        let store = NetworkCaptureStore(capacity: 2)
        ["1", "2", "3"].forEach { store.add(request($0)) }
        #expect(store.all().map(\.id) == ["2", "3"])
        store.capacity = 1
        #expect(store.all().map(\.id) == ["3"])
    }

    @Test func aWebViewRequestNeverPushesOutAnHTTPOne() {
        let store = NetworkCaptureStore(capacity: 10, webViewCapacity: 1)
        store.add(request("http"))
        store.add(request("w1", source: "webview"))
        store.add(request("w2", source: "webview"))
        #expect(store.all().map(\.id) == ["http", "w2"])
    }

    @Test func aWebViewRequestThatFillsTheStoreDropsAWebViewRow() {
        let store = NetworkCaptureStore(capacity: 2, webViewCapacity: 1)
        store.add(request("h1"))
        store.add(request("h2"))
        store.add(request("w1", source: "webview"))
        #expect(store.all().map(\.id) == ["h1", "h2"])
        store.add(request("h3"))
        #expect(store.all().map(\.id) == ["h2", "h3"])
    }

    @Test func keepsWebViewRequestsWhileThereIsRoom() {
        let store = NetworkCaptureStore(capacity: 3, webViewCapacity: 2)
        store.add(request("w1", source: "webview"))
        store.add(request("h1"))
        store.add(request("w2", source: "webview"))
        #expect(store.all().map(\.id) == ["w1", "h1", "w2"])
        store.add(request("h2"))
        #expect(store.all().map(\.id) == ["h1", "w2", "h2"])
    }

    @Test func aRequestThatLeftCanBeAddedAgainAndTheCountsFollow() {
        let store = NetworkCaptureStore(capacity: 2, webViewCapacity: 1)
        store.add(request("a"))
        store.add(request("w1", source: "webview"))
        store.add(request("w2", source: "webview"))
        #expect(store.count(source: "webview") == 1)
        // Full: the WebView row goes first.
        store.add(request("b"))
        #expect(store.all().map(\.id) == ["a", "b"])
        #expect(store.count(source: "webview") == 0)
        // Full again: the oldest goes, and its id can come back.
        store.add(request("c"))
        #expect(!store.contains(id: "a"))
        #expect(store.add(request("a")))
        #expect(store.all().map(\.id) == ["c", "a"])
        store.remove(id: "c")
        #expect(store.add(request("c")))
        store.clear(featureID: "http")
        #expect(store.count() == 0)
        #expect(store.add(request("a")))
    }

    @Test func addingTenThousandRequestsStaysFast() {
        let store = NetworkCaptureStore()
        let started = Date()
        for index in 0 ... 10_000 { store.add(request("r\(index)")) }
        #expect(store.count() == NetworkCaptureStore.defaultCapacity)
        #expect(!store.contains(id: "r0"))
        // Walking the list on every add took about 30 seconds here; a set and a counter take milliseconds.
        #expect(Date().timeIntervalSince(started) < 5)
    }

    @Test func removesOneRequest() {
        let store = NetworkCaptureStore()
        store.add(request("a"))
        #expect(store.remove(id: "a")?.id == "a")
        #expect(store.remove(id: "a") == nil)
        #expect(store.request(id: "a") == nil)
    }

    @Test func exportsTheFeatureAsHARMaskedWhenAskedTo() throws {
        let store = NetworkCaptureStore()
        var sanitizer = NetworkSanitizer.default
        sanitizer.headers = ["Content-Type"]
        store.add(request("a"))
        store.add(request("page", source: "webview"))
        let json = try #require(store.harJSON(featureID: "http", sanitizer: sanitizer))
        let object = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let entries = try #require((object["log"] as? [String: Any])?["entries"] as? [[String: Any]])
        #expect(entries.count == 1)
        let headers = try #require((entries[0]["request"] as? [String: Any])?["headers"] as? [[String: Any]])
        #expect(headers.first?["value"] as? String == NetworkSanitizer.redactedValue)
        #expect(store.harJSON(featureID: "graphql") == nil)
    }

    @Test func aFailedRequestExportsStatusZeroWithoutItsError() {
        let capture = request("a", status: "0", error: "offline").harCapture
        #expect(capture.response.status == 0)
        #expect(capture.response.body == "ok")
        let empty = NetworkInspectorRequest(
            id: "b", url: "https://a.test", method: "GET", statusCode: "0", startedAtMilliseconds: 0,
            durationMilliseconds: 0, requestHeaders: [:], responseHeaders: [:], requestBody: Data(),
            responseBody: Data(), error: "offline"
        )
        #expect(empty.harCapture.response.body == nil)
        #expect(empty.harCapture.time == 0)
    }

    @Test func keepsTheRequestBodyBytesForReplay() {
        let bytes = Data([0xFF, 0x00, 0x01])
        let row = NetworkInspectorRequest(
            id: "b", url: "https://a.test", method: "POST", statusCode: "200", startedAtMilliseconds: 0,
            durationMilliseconds: 0, requestHeaders: [:], responseHeaders: [:], requestBody: bytes,
            responseBody: Data()
        )
        #expect(row.requestBodyData == bytes)
    }
}
