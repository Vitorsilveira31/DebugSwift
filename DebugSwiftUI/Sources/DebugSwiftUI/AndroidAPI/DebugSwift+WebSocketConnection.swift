#if os(Android)
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension DebugSwift.WebSocket {
    /// A `URLSessionWebSocketTask` that DebugSwift records in the WebSocket Inspector.
    ///
    /// swift-corelibs-foundation has no runtime to swizzle and its `URLProtocol` never sees WebSocket
    /// frames, so on Android a socket is captured when the app drives it through this wrapper. It
    /// forwards every call to the real task and records the connection, each text or binary frame sent
    /// and received, the close code and reason, and any error. iOS captures all sockets already, so
    /// there the same type only forwards; the code is identical on both platforms.
    ///
    ///     let socket = DebugSwift.WebSocket.Connection(url: URL(string: "wss://example.com/chat")!)
    ///     socket.resume()
    ///     try await socket.send(.string("hello"))
    ///     let reply = try await socket.receive()
    ///
    /// The Inspector's Close button cannot close a Swift socket on Android: call `cancel(with:reason:)`.
    public final class Connection: @unchecked Sendable {
        /// The task being driven, for the properties this wrapper does not forward.
        public let task: URLSessionWebSocketTask

        private let id = UUID().uuidString
        private let url: String
        private let lock = NSLock()
        private var announced = false
        private var finished = false

        /// Wraps a task made with `URLSession.webSocketTask(with:)`. Call before `resume()`.
        public init(_ task: URLSessionWebSocketTask) {
            self.task = task
            self.url = task.originalRequest?.url?.absoluteString ?? task.currentRequest?.url?.absoluteString ?? ""
        }

        public convenience init(session: URLSession = .shared, url: URL) {
            self.init(session.webSocketTask(with: url))
        }

        public convenience init(session: URLSession = .shared, request: URLRequest) {
            self.init(session.webSocketTask(with: request))
        }

        public var state: URLSessionTask.State { task.state }
        public var closeCode: URLSessionWebSocketTask.CloseCode { task.closeCode }
        public var closeReason: Data? { task.closeReason }

        public func resume() {
            announce()
            task.resume()
        }

        public func send(
            _ message: URLSessionWebSocketTask.Message,
            completionHandler: @escaping @Sendable (Error?) -> Void,
        ) {
            announce()
            task.send(message) { [self] error in
                if let error {
                    fail(error)
                } else {
                    record("sent", message: message)
                }
                completionHandler(error)
            }
        }

        public func send(_ message: URLSessionWebSocketTask.Message) async throws {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                send(message) { error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                }
            }
        }

        public func receive(
            completionHandler: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void,
        ) {
            announce()
            task.receive { [self] result in
                switch result {
                case let .success(message): record("received", message: message)
                case let .failure(error): fail(error)
                }
                completionHandler(result)
            }
        }

        public func receive() async throws -> URLSessionWebSocketTask.Message {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URLSessionWebSocketTask.Message, Error>) in
                receive { continuation.resume(with: $0) }
            }
        }

        public func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void) {
            announce()
            task.sendPing { [self] error in
                if let error { fail(error) }
                pongReceiveHandler(error)
            }
        }

        public func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
            if markFinished() {
                post("closing", code: closeCode.rawValue, detail: reasonText(reason))
                post("closed", code: closeCode.rawValue, detail: reasonText(reason))
            }
            task.cancel(with: closeCode, reason: reason)
        }

        public func cancel() {
            if markFinished() {
                post("closed", code: URLSessionWebSocketTask.CloseCode.goingAway.rawValue, detail: "Cancelled")
            }
            task.cancel()
        }

        // MARK: Recording

        private func announce() {
            lock.lock()
            let first = !announced
            announced = true
            lock.unlock()
            if first { post("connecting") }
        }

        /// True the first time only, so the end of a socket is recorded once.
        private func markFinished() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if finished { return false }
            finished = true
            return true
        }

        private func fail(_ error: Error) {
            // A socket the server closed reports an error from its pending receive; the close
            // code, when there is one, says it ended cleanly.
            guard markFinished() else { return }
            let code = task.closeCode
            if code != .invalid, code != .noStatusReceived, code != .abnormalClosure {
                post("closed", code: code.rawValue, detail: reasonText(task.closeReason))
            } else {
                post("failed", detail: error.localizedDescription)
            }
        }

        private func record(_ event: String, message: URLSessionWebSocketTask.Message) {
            switch message {
            case let .string(text): post(event, type: "Text", payload: Data(text.utf8))
            case let .data(data): post(event, type: "Binary", payload: data)
            @unknown default: break
            }
        }

        private func reasonText(_ reason: Data?) -> String {
            reason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        }

        private func post(_ event: String, type: String = "", payload: Data = Data(), code: Int = 0, detail: String = "") {
            DebugSwiftWebSocketRecorder.record(
                id: id, url: url, event: event, type: type, payload: payload, code: code, detail: detail,
            )
        }
    }
}

/// Hands one WebSocket event to the Kotlin store behind the WebSocket Inspector as JSON. Frame
/// payloads travel base64 encoded so binary frames survive.
enum DebugSwiftWebSocketRecorder {
    static func record(id: String, url: String, event: String, type: String, payload: Data, code: Int, detail: String) {
        let object: [String: Any] = [
            "id": id,
            "url": url,
            "event": event,
            "type": type,
            "payload": payload.base64EncodedString(),
            "code": code,
            "detail": detail,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let json = String(data: data, encoding: .utf8) else { return }
        DebugSwiftNativeBridge.recordSwiftWebSocket(json)
    }
}
#endif
