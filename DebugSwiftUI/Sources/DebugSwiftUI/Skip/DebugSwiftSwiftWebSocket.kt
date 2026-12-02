package debug.swift.android

import okhttp3.Request
import okhttp3.WebSocket
import okio.ByteString

/**
 * Stands in for a Swift URLSessionWebSocketTask in the shared WebSocket store, which keys its rows
 * by OkHttp [WebSocket] instance. Swift drives the real socket, so every operation here is refused
 * and the inspector's Close button reports that the client rejected it.
 */
internal class DebugSwiftSwiftWebSocket(url: String) : WebSocket {
    private val request: Request = runCatching {
        Request.Builder().url(url.replaceFirst("ws", "http")).build()
    }.getOrElse { Request.Builder().url("http://invalid/").build() }

    override fun request(): Request = request
    override fun queueSize(): Long = 0L
    override fun send(text: String): Boolean = false
    override fun send(bytes: ByteString): Boolean = false
    override fun close(code: Int, reason: String?): Boolean = false
    override fun cancel() {}
}
