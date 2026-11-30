//
//  NetworkCustomRequestLoggingTests.swift
//  DebugSwift
//
//  Tests for DebugSwift.Network.logRequest(...) — manual logging of traffic
//  that bypasses URLSession (gRPC, custom sockets, etc.).
//

import DebugSwiftCore
import XCTest
@testable import DebugSwift

final class NetworkCustomRequestLoggingTests: XCTestCase {

    override func setUp() {
        super.setUp()
        HttpDatasource.shared.removeAll()
        DebugSwift.Network.shared.ignoredURLs = []
        DebugSwift.Network.shared.onlyURLs = []
    }

    override func tearDown() {
        HttpDatasource.shared.removeAll()
        DebugSwift.Network.shared.ignoredURLs = []
        DebugSwift.Network.shared.onlyURLs = []
        super.tearDown()
    }

    func testLogRequestStoresEntryWithAllFields() {
        let url = URL(string: "grpc://api.example.com/example.v1.UserService/GetUser")!
        let start = Date(timeIntervalSinceNow: -0.5)

        let stored = DebugSwift.Network.shared.logRequest(
            url: url,
            method: "POST",
            requestHeaders: ["grpc-accept-encoding": "gzip"],
            requestBody: Data("{\"id\":1}".utf8),
            responseStatusCode: 200,
            responseHeaders: ["content-type": "application/grpc"],
            responseBody: Data("{\"name\":\"Test\"}".utf8),
            startTime: start,
            endTime: Date()
        )

        XCTAssertTrue(stored)
        let requests = NetworkCaptureStore.shared.all()
        XCTAssertEqual(requests.count, 1)

        let request = requests[0]
        XCTAssertEqual(request.url, url.absoluteString)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.statusCode, "200")
        XCTAssertEqual(request.mimeType, "application/grpc")
        XCTAssertEqual(request.requestHeaders["grpc-accept-encoding"], "gzip")
        XCTAssertEqual(request.requestBody, "{\"id\":1}")
        XCTAssertEqual(request.responseBody, "{\"name\":\"Test\"}")
        XCTAssertGreaterThan(request.durationMilliseconds, 0)
        XCTAssertEqual(Double(request.timestampMilliseconds), start.timeIntervalSince1970 * 1_000, accuracy: 1)
        XCTAssertEqual(request.harCapture.startedDateTime.timeIntervalSince1970, start.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertTrue(request.isSuccess)
    }

    func testLogRequestMarksFailureWhenErrorProvided() {
        let error = NSError(
            domain: "io.grpc",
            code: 14,
            userInfo: [NSLocalizedDescriptionKey: "unavailable"]
        )

        let stored = DebugSwift.Network.shared.logRequest(
            url: URL(string: "grpc://api.example.com/example.v1.UserService/GetUser")!,
            method: "POST",
            responseStatusCode: 500,
            error: error
        )

        XCTAssertTrue(stored)
        let request = NetworkCaptureStore.shared.all()[0]
        XCTAssertFalse(request.isSuccess)
        XCTAssertEqual(request.statusCode, "500")
    }

    func testLogRequestRespectsIgnoredURLs() {
        DebugSwift.Network.shared.ignoredURLs = ["*ignored.example.com*"]

        let stored = DebugSwift.Network.shared.logRequest(
            url: URL(string: "grpc://ignored.example.com/svc/Method")!
        )

        XCTAssertFalse(stored)
        XCTAssertEqual(NetworkCaptureStore.shared.count(), 0)
    }

    func testLogRequestRespectsOnlyURLs() {
        DebugSwift.Network.shared.onlyURLs = ["*allowed.example.com*"]

        let storedAllowed = DebugSwift.Network.shared.logRequest(
            url: URL(string: "grpc://allowed.example.com/svc/Method")!
        )
        let storedOther = DebugSwift.Network.shared.logRequest(
            url: URL(string: "grpc://other.example.com/svc/Method")!
        )

        XCTAssertTrue(storedAllowed)
        XCTAssertFalse(storedOther)
        XCTAssertEqual(NetworkCaptureStore.shared.count(), 1)
    }

    func testLogRequestPostsReloadNotification() {
        let reload = expectation(
            forNotification: NSNotification.Name("reloadHttp_DebugSwift"),
            object: nil
        )

        DebugSwift.Network.shared.logRequest(
            url: URL(string: "https://api.example.com/v1/ping")!
        )

        wait(for: [reload], timeout: 1)
    }

    func testLogRequestDefaultsToZeroDurationWithoutStartTime() {
        DebugSwift.Network.shared.logRequest(
            url: URL(string: "https://api.example.com/v1/ping")!
        )

        XCTAssertEqual(NetworkCaptureStore.shared.all()[0].durationMilliseconds, 0)
    }
}
