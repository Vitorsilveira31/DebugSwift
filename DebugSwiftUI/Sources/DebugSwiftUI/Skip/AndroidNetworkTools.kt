package debug.swift.android

import android.content.Context
import android.content.ClipData
import android.os.SystemClock
import android.util.Log
import java.io.File
import java.nio.charset.StandardCharsets
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.UUID
import java.io.IOException
import org.json.JSONArray
import org.json.JSONObject
import okhttp3.Call
import okhttp3.Callback
import okhttp3.MediaType.Companion.toMediaTypeOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import debug.swift.android.AndroidDebugTools.NetworkRecord

// Network capture: records, history, the inspector screens, HAR export and replay.
// Part of AndroidDebugTools: these extensions use the object's state, which lives in AndroidDebugTools.kt.

fun AndroidDebugTools.exportHar(featureID: String = "network_history"): File? {
    val context = appContext ?: return null
    if (featureID != "network_history") {
        // The live list is DebugSwiftCore's, shared with iOS, which writes its HAR too.
        val json = storeCall("store.har", JSONObject().put("featureID", featureID)).optString("json")
        if (json.isEmpty()) return null
        val file = File(context.cacheDir, "debugswift-${System.currentTimeMillis()}.har")
        file.writeText(json)
        publishEvent("resources", "Exported ${capturedRecords(featureID).size} network requests to ${file.name}")
        return file
    }
    // Session History is DebugSwiftCore's too; it writes the HAR of the saved, masked requests.
    val historyJSON = historyCall("history.har").optString("json")
    if (historyJSON.isEmpty()) return null
    val historyFile = File(context.cacheDir, "debugswift-${System.currentTimeMillis()}.har")
    historyFile.writeText(historyJSON)
    publishEvent("resources", "Exported saved network requests to ${historyFile.name}")
    return historyFile
}

internal fun AndroidDebugTools.exportWebSockets(context: Context): File =
    File(context.cacheDir, "debugswift-websocket-${System.currentTimeMillis()}.txt").apply {
        writeText(webSocketConnections.sortedByDescending { it.createdAtMs }.joinToString("\n\n") { connection ->
            buildString {
                appendLine("${connection.url}\nStatus: ${connection.status}")
                appendLine("Started: ${Date(connection.createdAtMs)}")
                appendLine("Last activity: ${Date(connection.lastActivityAtMs)}")
                append(connection.frames.sortedBy { it.timestampMs }.joinToString("\n\n") { frame ->
                    webSocketFrameSnapshot(connection, frame, forExport = true)
                }.ifEmpty { "No frames recorded." })
            }
        }.ifEmpty { webSocketRecords.joinToString("\n\n") })
    }

/** Calls one of DebugSwiftCore's `history.*` operations: Session History, kept the same way on iOS. */
internal fun AndroidDebugTools.historyCall(operation: String, arguments: JSONObject = JSONObject()): JSONObject =
    storeCall(operation, arguments)

/** One saved request, or null when it is gone. */
internal fun AndroidDebugTools.historyRecord(id: String): NetworkRecord? =
    historyCall("history.request", JSONObject().put("id", id)).optJSONObject("record")
        ?.takeIf { it.length() > 0 }?.let { recordFromRow(it) }

/** Every saved request inside the retention window, oldest first. */
internal fun AndroidDebugTools.historyRecords(): List<NetworkRecord> = recordsFromJSON(historyCall("history.all").optString("json"))

/**
 * Opens Session History in the app's files folder. Whether requests are saved is set by the Swift
 * `DebugSwift.setup` from the `.networkSessionPersistence` beta feature, not here. The settings apply
 * at once, so requests captured at launch are kept; the file is read on the persistence executor and
 * merged with them. The file an earlier version wrote is deleted: DebugSwiftCore keeps its own, in the
 * format iOS writes.
 */
internal fun AndroidDebugTools.openNetworkHistory(context: Context, retentionDays: Int) {
    historyCall("history.configure", JSONObject().put("retentionDays", retentionDays))
    persistenceExecutor.execute {
        File(context.filesDir, "debugswift-network-history.json").delete()
        File(context.filesDir, "debugswift-network-history.tmp").delete()
        historyCall("history.open", JSONObject().put("directory", context.filesDir.path))
    }
}

internal fun AndroidDebugTools.encodeHeaders(headers: Map<String, List<String>>): org.json.JSONObject =
    org.json.JSONObject().also { json -> headers.forEach { (key, values) -> json.put(key, org.json.JSONArray(values)) } }

internal fun AndroidDebugTools.headerValue(headers: Map<String, List<String>>, name: String): String? =
    headers.entries.firstOrNull { it.key.equals(name, ignoreCase = true) }?.value?.firstOrNull()

internal fun AndroidDebugTools.formatHeaders(headers: Map<String, List<String>>): String =
    headers.entries.joinToString("\n") { (name, values) -> "$name: ${values.joinToString(", ")}" }

internal fun AndroidDebugTools.networkSnapshot(featureID: String): String {
    if (featureID == "network_injection") {
        return "Injection enabled: $networkInjectionEnabled\nDelay: ${requestDelayMs}ms\nFail next request: ${failNextRequest.get()}\nHTTP error: ${httpErrorCode.takeIf { it != 0 } ?: "off"}\nResponse rewrites: ${responseRewrites.size}\nBlocked URL patterns: ${blockedURLPatterns.size}"
    }
    if (featureID == "network_thresholds") {
        return thresholdSnapshot()
    }
    if (featureID == "websocket") {
        return webSocketSnapshot()
    }
    if (featureID == "webview_network") {
        val requests = capturedRecords("webview_network").takeLast(30).asReversed()
        return "Observed WebView hosts:\n" + webViewHosts.takeLast(30).joinToString("\n").ifEmpty { "No host app WebViews have reported activity." } +
            "\n\nRecorded navigation/resources:\n" + requests.joinToString("\n") { "${it.method} ${it.url}" }.ifEmpty { "Install DebugSwiftWebViewClient on host WebViews to record navigation and resource requests." }
    }
    if (featureID == "har_export") {
        val count = capturedRecords("har_export").size
        return "Captured requests available for HAR export: $count\nUse Export to write a .har file into the app cache."
    }
    if (featureID == "network_encryption") {
        return "Response decryption: ${if (DebugSwiftNetworkConfig.isDecryptionEnabled()) "enabled" else "disabled"}\nRegistered URL patterns: ${DebugSwiftNetworkConfig.decryptors.size}\nKeys are kept in memory for this process."
    }
    val historyDescription = if (featureID == "network_history") {
        historyCall("history.sessions").optString("json").let { json ->
            val snapshot = runCatching { JSONObject(json) }.getOrElse { JSONObject() }
            val sessions = snapshot.optJSONArray("sessions") ?: JSONArray()
            val requests = (0 until sessions.length()).sumOf { sessions.getJSONObject(it).optInt("requestCount") }
            "Saved HTTP sessions: ${sessions.length()} · requests: $requests\nHistory is retained for the last ${snapshot.optInt("retentionDays", 7)} days.\n"
        }
    } else ""
    val recordsForFeature = if (featureID == "network_history") historyRecords() else capturedRecords(featureID)
    val matchingRecords = recordsForFeature.filter { record ->
        val query = networkFilter.trim().lowercase()
        query.isEmpty() || listOf(record.url, record.method, record.requestBody, record.responseBody, record.graphqlOperation)
            .any { it.lowercase().contains(query) }
    }
    val lines = matchingRecords.takeLast(40).asReversed().mapIndexed { index, record ->
        "#${index + 1} ${record.method} ${record.url}\n  ${record.status} · ${record.durationMs}ms · ${record.responseBytes} bytes" +
            (record.graphqlOperation.takeIf { it.isNotBlank() }?.let { "\n  GraphQL: $it" } ?: "") +
            (record.error.takeIf { it.isNotBlank() }?.let { "\n  Error: $it" } ?: "") +
            (formatHeaders(record.requestHeaders).takeIf { it.isNotBlank() }?.let { "\n  Request headers:\n$it" } ?: "") +
            (record.requestBody.takeIf { it.isNotBlank() }?.let { "\n  Request body: ${it.take(2_000)}" } ?: "") +
            (formatHeaders(record.responseHeaders).takeIf { it.isNotBlank() }?.let { "\n  Response headers:\n$it" } ?: "") +
            (record.decryptedResponseBody.takeIf { it.isNotBlank() }?.let { "\n  Decrypted response: ${it.take(2_000)}" } ?: "") +
            (record.responseBody.takeIf { it.isNotBlank() }?.let { "\n  Response: ${it.take(2_000)}" } ?: "")
    }
    val filterDescription = networkFilter.takeIf { it.isNotBlank() }?.let { "\nFilter: $it · ${matchingRecords.size} matches" }.orEmpty()
    val capturedTitle = when (featureID) {
        "graphql" -> "GraphQL operations"
        "network_history" -> "Saved network requests"
        else -> "HTTP requests"
    }
    return historyDescription + "Captured $capturedTitle: ${recordsForFeature.size}$filterDescription\n" + lines.joinToString("\n\n").ifEmpty { "No matching requests. Add DebugSwiftOkHttpInterceptor to the host OkHttpClient.Builder." }
}

fun AndroidDebugTools.networkInspectorSnapshotJSON(featureID: String): String {
    if (featureID != "network_history") {
        return storeCall("store.snapshot", JSONObject().put("featureID", featureID)).optString("json", """{"requests":[]}""")
    }
    return historyCall("history.all").optString("json", """{"requests":[]}""")
}

fun AndroidDebugTools.networkSessionHistorySnapshotJSON(): String =
    historyCall("history.sessions").optString("json", """{"sessions":[],"retentionDays":7}""")

fun AndroidDebugTools.networkSessionRequestsSnapshotJSON(sessionID: String): String =
    historyCall("history.requests", JSONObject().put("sessionID", sessionID)).optString("json", """{"requests":[]}""")

fun AndroidDebugTools.performNetworkSessionHistoryAction(actionID: String, sessionID: String): String = when (actionID) {
    "clear_all" -> {
        historyCall("history.clear")
        publishEvent("network", "Saved network sessions cleared")
        "All saved network sessions were cleared."
    }
    "delete_session" -> {
        if (!historyCall("history.deleteSession", JSONObject().put("id", sessionID)).optBoolean("deleted")) {
            "This session is no longer available."
        } else {
            publishEvent("network", "Deleted saved session $sessionID")
            "Network session deleted."
        }
    }
    "import_session" -> importNetworkSessionAsRewriteRules(sessionID)
    else -> "Unknown session history action: $actionID."
}

fun AndroidDebugTools.shareNetworkSessionRequestLog(text: String): String {
    val context = appContext ?: return "Android runtime has not been installed."
    val file = File(context.cacheDir, "debugswift-request-${System.currentTimeMillis()}.txt")
    file.writeText(text)
    return shareExport(file, context)
}

fun AndroidDebugTools.replayNetworkSessionRequest(requestID: String): String {
    // One lookup gives the request and whether DebugSwiftCore saved only part of its body.
    val reply = historyCall("history.request", JSONObject().put("id", requestID))
    val row = reply.optJSONObject("record")?.takeIf { it.length() > 0 } ?: return "This request is no longer available."
    val record = recordFromRow(row)
    if (reply.optBoolean("requestBodyTruncated")) {
        return "This request can't be replayed: Session History kept only part of its body."
    }
    return replayNetworkRecord(record)
}

/** Replaces the Response Modifier rules with the ones DebugSwiftCore builds from the session, as on iOS. */
internal fun AndroidDebugTools.importNetworkSessionAsRewriteRules(sessionID: String): String {
    return synchronized(this) {
        val rules = historyCall("history.rules", JSONObject().put("sessionID", sessionID)).optJSONArray("rules") ?: JSONArray()
        if (rules.length() == 0) return "This session has no requests to import."
        val settings = JSONObject(networkInjectionSettingsJSON())
        val rewrite = settings.optJSONObject("rewrite") ?: JSONObject()
        rewrite.put("isEnabled", true)
            .put("rules", rules)
            .put("shortCircuitEnabled", true)
        settings.put("rewrite", rewrite)
        applyNetworkInjectionSettingsJSON(settings.toString())
        "Replaced existing Response Modifier rules with ${rules.length()} rule(s) from this session. Response Modifier is now active."
    }
}

/** A record as DebugSwiftCore's `NetworkInspectorRequest` reads it, for the `network.*` operations. */
internal fun AndroidDebugTools.inspectorRecordJSON(record: NetworkRecord): JSONObject = JSONObject()
    .put("id", record.id)
    .put("url", record.url)
    .put("method", record.method)
    .put("statusCode", record.status.toString())
    .put("startedAt", record.timestamp)
    .put("durationMs", record.durationMs)
    .put("requestHeaders", encodeHeaders(record.requestHeaders))
    .put("responseHeaders", encodeHeaders(record.responseHeaders))
    .put("requestBody", record.requestBody)
    .put("responseBody", record.responseBody)
    .put("decryptedResponseBody", record.decryptedResponseBody)
    .put("error", record.error)
    .put("source", record.source)
    // Captured from the whole bodies, before they were cut to what a record keeps.
    .put("graphqlOperation", record.graphqlOperation)
    .put("requestBytes", record.requestBytes)
    .put("responseBytes", record.responseBytes)

/** The inspector's `{"requests": [...]}` for these records, built by DebugSwiftCore as on iOS. */
internal fun AndroidDebugTools.inspectorRowsJSON(records: List<NetworkRecord>): String {
    val input = JSONObject().put("records", JSONArray().apply { records.forEach { put(inspectorRecordJSON(it)) } })
    return JSONObject(DebugSwiftCoreBridge.call("network.rows", input.toString())).optString("json", """{"requests":[]}""")
}

fun AndroidDebugTools.performNetworkInspectorAction(featureID: String, actionID: String, requestID: String): String {
    val context = appContext ?: return "Android runtime has not been installed."
    if (actionID == "copy_text") return copyToClipboard(context, "DebugSwift", requestID)
    if (actionID == "clear") return clear(featureID)
    if (actionID == "export_har") {
        val file = exportHar(featureID) ?: return "There are no requests to export."
        return shareExport(file, context)
    }

    val record = (if (featureID == "network_history") historyRecord(requestID)
        else capturedRecords(featureID).firstOrNull { it.id == requestID })
        ?: return "This request is no longer available."

    return when (actionID) {
        "copy_url" -> copyToClipboard(context, "Request URL", record.url)
        "copy_log" -> copyToClipboard(context, "Request log", networkRecordLog(record))
        "copy_curl" -> copyToClipboard(context, "cURL", networkRecordCurl(record))
        "share_log" -> {
            val file = File(context.cacheDir, "debugswift-request-${record.id.take(8)}.txt")
            file.writeText(networkRecordLog(record))
            shareExport(file, context)
        }
        "delete" -> {
            if (featureID == "network_history") {
                if (!historyCall("history.remove", JSONObject().put("id", record.id)).optBoolean("removed")) {
                    return "This request is no longer available."
                }
            } else if (!storeCall("store.remove", JSONObject().put("id", record.id)).optBoolean("removed")) {
                return "This request is no longer available."
            }
            publishEvent("network", "Removed ${record.method} ${record.url}")
            "Request removed."
        }
        // A saved request may have only part of its body; that check lives in the history replay.
        "replay" -> if (featureID == "network_history") replayNetworkSessionRequest(record.id) else replayNetworkRecord(record)
        else -> "Unknown network action: $actionID."
    }
}

internal fun AndroidDebugTools.copyToClipboard(context: Context, label: String, text: String): String {
    val clipboard = context.getSystemService(Context.CLIPBOARD_SERVICE) as? android.content.ClipboardManager
        ?: return "Android clipboard is unavailable."
    clipboard.setPrimaryClip(ClipData.newPlainText(label, text))
    return "$label copied."
}

internal fun AndroidDebugTools.networkRecordLog(record: NetworkRecord): String {
    val input = JSONObject().put("record", inspectorRecordJSON(record))
    return JSONObject(DebugSwiftCoreBridge.call("network.log", input.toString())).optString("text")
}

/** DebugSwiftCore's cURL command for the request, credentials masked, as on iOS. */
internal fun AndroidDebugTools.networkRecordCurl(record: NetworkRecord): String {
    val input = JSONObject().put("method", record.method).put("url", record.url)
        .put("headers", headersJSON(record.requestHeaders)).put("body", record.requestBody)
    return JSONObject(DebugSwiftCoreBridge.call("curl.command", input.toString())).optString("command")
}

internal fun AndroidDebugTools.headersJSON(headers: Map<String, List<String>>): JSONObject =
    JSONObject().also { json -> headers.forEach { (name, values) -> json.put(name, org.json.JSONArray(values)) } }

internal fun AndroidDebugTools.replayNetworkRecord(record: NetworkRecord): String {
    val method = record.method.uppercase(Locale.ROOT)
    // Records loaded from the history file only have masked values, so their credentials are not resent.
    val original = replayRequest(record)
    val replayUrl = original?.url ?: record.url
    val replayHeaders = original?.headers ?: record.requestHeaders
    val replayBody = original?.body ?: record.requestBody
    val requestBody = if (method == "GET" || method == "HEAD") null else
        replayBody.toRequestBody(headerValue(replayHeaders, "Content-Type")?.toMediaTypeOrNull())
    val request = runCatching {
        Request.Builder().url(replayUrl).apply {
            replayHeaders.forEach { (name, values) -> values.forEach { addHeader(name, it) } }
        }.method(method, requestBody).build()
    }.getOrElse { return "Could not replay request: ${it.message ?: "invalid request"}" }
    val started = SystemClock.elapsedRealtime()
    networkReplayClient.newCall(request).enqueue(object : Callback {
        override fun onFailure(call: Call, error: IOException) {
            recordNetwork(
                method = method,
                url = replayUrl,
                status = 0,
                durationMs = SystemClock.elapsedRealtime() - started,
                requestBytes = replayBody.toByteArray(StandardCharsets.UTF_8).size.toLong(),
                responseBytes = 0,
                requestBody = replayBody,
                responseBody = "",
                error = error.localizedMessage ?: "Replay failed",
                requestHeaders = replayHeaders,
                source = record.source
            )
        }

        override fun onResponse(call: Call, response: Response) {
            response.use {
                val bytes = it.body?.bytes() ?: ByteArray(0)
                recordNetwork(
                    method = method,
                    url = replayUrl,
                    status = it.code,
                    durationMs = SystemClock.elapsedRealtime() - started,
                    requestBytes = replayBody.toByteArray(StandardCharsets.UTF_8).size.toLong(),
                    responseBytes = bytes.size.toLong(),
                    requestBody = replayBody,
                    responseBody = String(bytes, StandardCharsets.UTF_8),
                    requestHeaders = replayHeaders,
                    responseHeaders = it.headers.toMultimap(),
                    source = record.source
                )
            }
        }
    })
    val note = if (original == null) " Masked credentials from the saved history are not resent." else ""
    if (!networkAccepts(replayUrl)) {
        return "Request replay started. The app's ignoredURLs or onlyURLs filters leave this URL out, so its response will not appear in the request list.$note"
    }
    return "Request replay started. Its response will appear in the request list.$note"
}

internal fun AndroidDebugTools.selectNetworkRequest(featureID: String, value: String): String {
    if (featureID !in setOf("http", "graphql", "network_history")) {
        return "Request details are not available for $featureID."
    }
    val records = if (featureID == "network_history") historyRecords() else capturedRecords(featureID)
    val matching = records.filter { record ->
        val query = networkFilter.trim().lowercase()
        query.isEmpty() || listOf(record.url, record.method, record.requestBody, record.responseBody, record.graphqlOperation)
            .any { it.lowercase().contains(query) }
    }.takeLast(40).asReversed()
    val index = value.trim().toIntOrNull()
    val selected = if (index != null) matching.getOrNull(index - 1) else {
        val query = value.trim()
        matching.firstOrNull { it.url.contains(query, ignoreCase = true) || it.graphqlOperation.contains(query, ignoreCase = true) }
    }
    if (selected == null) {
        return if (index != null) "No request at position $index. Refresh the list; request numbers start at 1 with the newest request."
        else "Enter a request number from the list, or a URL/GraphQL operation name to search."
    }
    return buildString {
        appendLine("${selected.method} ${selected.url}")
        appendLine("Status: ${selected.status}")
        appendLine("Duration: ${selected.durationMs}ms")
        appendLine("Started: ${Date(selected.timestamp)}")
        appendLine("Request size: ${formatBytes(selected.requestBytes)}")
        appendLine("Response size: ${formatBytes(selected.responseBytes)}")
        selected.graphqlOperation.takeIf { it.isNotBlank() }?.let { appendLine("GraphQL operation: $it") }
        selected.error.takeIf { it.isNotBlank() }?.let { appendLine("Error: $it") }
        appendLine("\nRequest headers\n${formatHeaders(selected.requestHeaders).ifBlank { "(none)" }}")
        appendLine("\nRequest body\n${selected.requestBody.ifBlank { "(none)" }}")
        appendLine("\nResponse headers\n${formatHeaders(selected.responseHeaders).ifBlank { "(none)" }}")
        appendLine("\nResponse body\n${selected.responseBody.ifBlank { "(none)" }}")
        if (selected.decryptedResponseBody.isNotBlank() && selected.decryptedResponseBody != selected.responseBody) {
            appendLine("\nDecrypted response body\n${selected.decryptedResponseBody}")
        }
    }
}

/** Calls one of DebugSwiftCore's `store.*` operations, the request list iOS keeps too. */
internal fun AndroidDebugTools.storeCall(operation: String, arguments: JSONObject): JSONObject =
    runCatching { JSONObject(DebugSwiftCoreBridge.call(operation, arguments.toString())) }.getOrElse { JSONObject() }

/** The captured requests a feature lists, oldest first, read from DebugSwiftCore's `NetworkCaptureStore`. */
internal fun AndroidDebugTools.capturedRecords(featureID: String): List<NetworkRecord> =
    recordsFromJSON(storeCall("store.snapshot", JSONObject().put("featureID", featureID)).optString("json"))

/** The records in an inspector `{"requests": [...]}`. */
internal fun AndroidDebugTools.recordsFromJSON(json: String): List<NetworkRecord> {
    val rows = runCatching { JSONObject(json).optJSONArray("requests") }.getOrNull() ?: return emptyList()
    return (0 until rows.length()).map { recordFromRow(rows.getJSONObject(it)) }
}

/** A stored row as the Kotlin tools read records. Core keeps one value per header name. */
internal fun AndroidDebugTools.recordFromRow(row: JSONObject): NetworkRecord {
    fun headers(json: JSONObject?): Map<String, List<String>> =
        json?.keys()?.asSequence()?.associateWith { listOf(json.optString(it)) }.orEmpty()
    return NetworkRecord(
        timestamp = row.optLong("timestampMilliseconds"),
        method = row.optString("method"),
        url = row.optString("url"),
        status = row.optString("statusCode").toIntOrNull() ?: 0,
        durationMs = row.optLong("durationMilliseconds"),
        requestBytes = row.optLong("requestBytes"),
        responseBytes = row.optLong("responseBytes"),
        requestHeaders = headers(row.optJSONObject("requestHeaders")),
        responseHeaders = headers(row.optJSONObject("responseHeaders")),
        requestBody = row.optString("requestBody"),
        responseBody = row.optString("responseBody"),
        decryptedResponseBody = row.optString("decryptedResponseBody"),
        error = row.optString("error"),
        graphqlOperation = row.optString("graphqlOperation"),
        source = row.optString("source", "http"),
        id = row.optString("id")
    )
}

/**
 * Whether a request passes the host's `ignoredURLs` and `onlyURLs` filters. As on iOS, where such
 * a request never reaches DebugSwift, one left out is not captured, counted, blocked or injected.
 */
fun AndroidDebugTools.networkAccepts(url: String): Boolean {
    if (networkIgnoredURLs.any { it.isNotEmpty() && url.contains(it) }) return false
    val only = networkOnlyURLs.filter { it.isNotEmpty() }
    return only.isEmpty() || only.any { url.contains(it) }
}
