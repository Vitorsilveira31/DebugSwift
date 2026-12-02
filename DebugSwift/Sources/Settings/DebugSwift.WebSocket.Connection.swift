//
//  DebugSwift.WebSocket.Connection.swift
//  DebugSwift
//

import Foundation

extension DebugSwift.WebSocket {
    /// A `URLSessionWebSocketTask` driven through the same wrapper on iOS and Android.
    ///
    /// iOS captures every WebSocket by itself (method swizzling), so here this only forwards each call
    /// to the task. On Android there is nothing to swizzle, and the wrapper is what records the
    /// connection and its frames in the WebSocket Inspector; using it on both platforms keeps the
    /// app's code identical.
    ///
    ///     let socket = DebugSwift.WebSocket.Connection(url: URL(string: "wss://example.com/chat")!)
    ///     socket.resume()
    ///     try await socket.send(.string("hello"))
    ///     let reply = try await socket.receive()
    public final class Connection: @unchecked Sendable {
        /// The task being driven, for the properties this wrapper does not forward.
        public let task: URLSessionWebSocketTask

        /// Wraps a task made with `URLSession.webSocketTask(with:)`. Call before `resume()`.
        public init(_ task: URLSessionWebSocketTask) {
            self.task = task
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
            task.resume()
        }

        public func send(
            _ message: URLSessionWebSocketTask.Message,
            completionHandler: @escaping @Sendable (Error?) -> Void
        ) {
            task.send(message, completionHandler: completionHandler)
        }

        public func send(_ message: URLSessionWebSocketTask.Message) async throws {
            try await task.send(message)
        }

        public func receive(
            completionHandler: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void
        ) {
            task.receive(completionHandler: completionHandler)
        }

        public func receive() async throws -> URLSessionWebSocketTask.Message {
            try await task.receive()
        }

        public func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void) {
            task.sendPing(pongReceiveHandler: pongReceiveHandler)
        }

        public func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
            task.cancel(with: closeCode, reason: reason)
        }

        public func cancel() {
            task.cancel()
        }
    }
}
