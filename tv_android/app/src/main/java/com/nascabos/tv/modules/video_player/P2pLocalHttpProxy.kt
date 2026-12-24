package com.nascabos.tv.modules.video_player

import android.net.Uri
import android.util.Log
import com.nascabos.tv.core.api.ApiConfig
import com.nascabos.tv.core.api.ApiController
import com.nascabos.tv.core.api.p2p.P2pSeekDiagnostics
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import java.io.BufferedOutputStream
import java.io.BufferedReader
import java.io.InputStreamReader
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.io.IOException
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference

object P2pLocalHttpProxy {
    private const val TAG = "P2pProxy"
    /** Bounded video cache for repeated random reads. */
    private const val ENABLE_RANGE_CACHE = true
    private val socketSequence = AtomicLong(0)

    private val scope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private var serverSocket: ServerSocket? = null
    private var acceptJob: Job? = null
    private var stopDelayJob: Job? = null
    @Volatile
    private var port: Int = -1

    @Volatile
    private var p2pActive: Boolean = false

    /** 与 P2P 连接生命周期同步：P2P 连接时启动，切回直连时停止。由 ApiController.setBaseUrl 调用。 */
    fun setP2pActive(active: Boolean) {
        if (p2pActive == active) return
        p2pActive = active
        if (!active) P2pVideoByteCache.clear()
        stopDelayJob?.cancel()
        stopDelayJob = null
        if (active) {
            Log.d(TAG, "p2p active -> ensure start")
            ensureStarted()
        } else {
            Log.d(TAG, "p2p inactive -> schedule stop")
            stopDelayJob = scope.launch {
                delay(800)
                stopDelayJob = null
                if (!p2pActive) stop()
            }
        }
    }

    fun proxyUrlIfNeeded(url: String): String {
        val raw = url.trim()
        if (raw.isEmpty()) return raw
        val uri = runCatching { Uri.parse(raw) }.getOrNull() ?: return raw
        val host = uri.host?.trim().orEmpty()
        val needsProxy = host == "p2p.local" || ApiController.baseUrl.trim() == ApiConfig.p2pBaseUrl
        if (!needsProxy || !p2pActive) return raw
        val p = ensureStarted()
        if (p <= 0) return raw
        return uri.buildUpon().encodedAuthority("127.0.0.1:$p").build().toString()
    }

    fun stop() {
        P2pVideoByteCache.clear()
        stopDelayJob?.cancel()
        stopDelayJob = null
        acceptJob?.cancel()
        acceptJob = null
        runCatching { serverSocket?.close() }
        serverSocket = null
        port = -1
    }

    private fun ensureStarted(): Int {
        if (!p2pActive) return -1
        if (port > 0 && serverSocket != null) return port
        synchronized(this) {
            if (port > 0 && serverSocket != null) return port
            val ss =
                runCatching { ServerSocket(0, 50, InetAddress.getByName("127.0.0.1")) }.getOrNull()
                    ?: return -1
            serverSocket = ss
            port = ss.localPort
            acceptJob?.cancel()
            acceptJob =
                scope.launch {
                    while (isActive) {
                        val s = runCatching { ss.accept() }.getOrNull() ?: break
                        launch { handleSocket(s) }
                    }
                }
            return port
        }
    }

    private suspend fun handleSocket(socket: Socket) {
        socket.soTimeout = 15_000
        socket.tcpNoDelay = true
        runCatching { socket.sendBufferSize = 512 * 1024 }
        val output = BufferedOutputStream(socket.getOutputStream())
        val socketId = socketSequence.incrementAndGet()
        val acceptedAt = P2pSeekDiagnostics.now()
        var diagnostic = false
        var requestId = "-"
        val bytesWritten = AtomicLong(0)
        val writingToClient = AtomicBoolean(false)
        val lastWriteAt = AtomicLong(acceptedAt)
        var outcome = "early_return"
        val respCancel = AtomicReference<(() -> Unit)?>(null)
        var headersSent = false
        var exitedByException = false
        var disconnectMonitor: Job? = null
        var stallMonitor: Job? = null
        val finished = AtomicBoolean(false)
        Log.d(TAG, "handleSocket: start")
        try {
            val reader = BufferedReader(InputStreamReader(socket.getInputStream(), Charsets.ISO_8859_1))
            val requestLine = reader.readLine()?.trim().orEmpty()
            if (requestLine.isEmpty()) {
                writeHttp(output, 400, "Bad Request", emptyMap(), ByteArray(0))
                return
            }
            val parts = requestLine.split(' ')
            val method = parts.getOrNull(0)?.trim()?.uppercase().orEmpty()
            val rawTarget = parts.getOrNull(1)?.trim().orEmpty()
            if (method.isEmpty() || rawTarget.isEmpty()) {
                writeHttp(output, 400, "Bad Request", emptyMap(), ByteArray(0))
                return
            }
            val targetPath =
                if (rawTarget.startsWith("http://") || rawTarget.startsWith("https://")) {
                    val u = runCatching { Uri.parse(rawTarget) }.getOrNull()
                    val p = u?.encodedPath.orEmpty()
                    val q = u?.encodedQuery.orEmpty()
                    if (q.isNotEmpty()) "$p?$q" else p
                } else {
                    rawTarget
                }
            if (targetPath.isEmpty() || targetPath == "*") {
                writeHttp(output, 400, "Bad Request", emptyMap(), ByteArray(0))
                return
            }
            if (!targetPath.startsWith("/")) {
                writeHttp(output, 400, "Bad Request", emptyMap(), ByteArray(0))
                return
            }

            val headers = LinkedHashMap<String, String>()
            while (true) {
                val line = reader.readLine() ?: break
                val l = line.trimEnd()
                if (l.isEmpty()) break
                val idx = l.indexOf(':')
                if (idx <= 0) continue
                val k = l.substring(0, idx).trim()
                val v = l.substring(idx + 1).trim()
                if (k.isNotEmpty()) headers[k] = v
            }

            val range = P2pSeekDiagnostics.range(headers.entries.firstOrNull { it.key.equals("Range", true) }?.value)
            diagnostic = targetPath.startsWith("/api/videoPlayer/") || range != "-"
            if (diagnostic) P2pSeekDiagnostics.log("socket_start socket=$socketId method=$method range=$range")

            // Range seeks close the previous socket while its upstream request may still be waiting.
            // Watch for that close so the upstream request can be cancelled immediately.
            if (method == "GET" || method == "HEAD") {
                val owner = currentCoroutineContext()[Job]
                socket.soTimeout = 0
                disconnectMonitor = scope.launch {
                    try {
                        while (reader.read() >= 0) { /* HTTP response uses Connection: close */ }
                    } catch (_: IOException) {
                        // Socket closed or reset.
                    }
                    if (!finished.get()) {
                        if (diagnostic) P2pSeekDiagnostics.log(
                            "socket_disconnect socket=$socketId id=$requestId ageMs=${P2pSeekDiagnostics.now() - acceptedAt}",
                        )
                        runCatching { socket.close() }
                        owner?.cancel(CancellationException("p2p_proxy_client_disconnected"))
                    }
                }
            }

            val targetUri = Uri.parse("${ApiConfig.p2pBaseUrl}$targetPath")
            val passthroughHeaders = LinkedHashMap<String, String>()
            headers.entries.firstOrNull { it.key.equals("Range", ignoreCase = true) }?.let { passthroughHeaders["Range"] = it.value }
            headers.entries.firstOrNull { it.key.equals("If-Range", ignoreCase = true) }?.let { passthroughHeaders["If-Range"] = it.value }
            if (passthroughHeaders.none { it.key.equals("Authorization", ignoreCase = true) } &&
                !targetPath.contains("accessToken=")
            ) {
                val token = ApiController.accessToken.trim()
                if (token.isNotEmpty()) {
                    passthroughHeaders["Authorization"] = "Bearer $token"
                }
            }

            Log.d(TAG, "request: method=$method range=$range")

            suspend fun fetch(upstreamHeaders: Map<String, String>): com.nascabos.tv.core.api.p2p.P2pApiStreamResponse {
                val response = ApiController.requestP2pStream(
                    uri = targetUri,
                    method = if (method == "HEAD") "GET" else method,
                    headers = upstreamHeaders,
                    body = ByteArray(0),
                    timeoutMs = 5 * 60_000L,
                )
                respCancel.set(response.cancel)
                requestId = response.requestId
                if (diagnostic) P2pSeekDiagnostics.log(
                    "socket_headers socket=$socketId id=$requestId ageMs=${P2pSeekDiagnostics.now() - acceptedAt} status=${response.status}",
                )
                return response
            }

            // Cache only ordinary, open-ended video GETs with no client If-Range.
            val startOffset = if (ENABLE_RANGE_CACHE && method == "GET" && targetUri.path == "/api/videoPlayer/rawFile" &&
                !passthroughHeaders.containsKey("If-Range")
            ) P2pVideoByteCache.offset(passthroughHeaders["Range"]) else null
            val cacheKey = if (startOffset != null) {
                P2pVideoByteCache.Key(targetPath, passthroughHeaders["Authorization"])
            } else null
            val hit = if (cacheKey != null && startOffset != null) {
                P2pVideoByteCache.lookup(cacheKey, startOffset)
            } else null
            var cacheEntry = hit
            var cursor = startOffset ?: 0L
            var response = if (hit == null) fetch(passthroughHeaders) else null
            if (hit != null) {
                P2pSeekDiagnostics.log("cache_hit socket=$socketId offset=$cursor total=${hit.total}")
            } else if (cacheKey != null && startOffset != null && response != null) {
                cacheEntry = P2pVideoByteCache.register(cacheKey, startOffset, response.status, response.headers)
                if (cacheEntry == null) P2pSeekDiagnostics.log(
                    "cache_bypass socket=$socketId status=${response.status} offset=$startOffset",
                )
            }
            val status = response?.status ?: 206
            val responseHeaders = response?.headers ?: hit!!.headersAt(cursor)
            if (status >= 400) Log.e(TAG, "P2P request failed: status=$status")
            val normalizedHeaders = normalizeResponseHeaders(status, responseHeaders).toMutableMap()
            val hasContentLength = normalizedHeaders.entries.any { it.key.equals("Content-Length", ignoreCase = true) }
            val useChunked = !hasContentLength && method != "HEAD"
            normalizedHeaders.entries.removeAll { it.key.equals("Transfer-Encoding", ignoreCase = true) }
            if (useChunked) {
                normalizedHeaders.entries.removeAll { it.key.equals("Content-Length", ignoreCase = true) }
                normalizedHeaders["Transfer-Encoding"] = "chunked"
            }
            writeHttpHeaders(output, status, reasonPhrase(status), normalizedHeaders)
            headersSent = true

            if (method != "HEAD") {
                var chunkCount = 0
                var minChunk = 0
                var maxChunk = 0
                var lastProgressAt = P2pSeekDiagnostics.now()
                var lastProgressBytes = 0L
                fun writeChunk(chunk: ByteArray) {
                    if (chunk.isEmpty()) return
                    chunkCount++
                    if (minChunk == 0 || chunk.size < minChunk) minChunk = chunk.size
                    if (chunk.size > maxChunk) maxChunk = chunk.size
                    writingToClient.set(true)
                    try {
                        if (useChunked) {
                            output.write((Integer.toHexString(chunk.size) + "\r\n").toByteArray(Charsets.ISO_8859_1))
                            output.write(chunk)
                            output.write("\r\n".toByteArray(Charsets.ISO_8859_1))
                        } else {
                            output.write(chunk)
                        }
                        // 与 Flutter 本地代理 bufferOutput=false 对齐：逐块 flush，避免小包/seek 响应被滞留 256KB
                        output.flush()
                        bytesWritten.addAndGet(chunk.size.toLong())
                        lastWriteAt.set(P2pSeekDiagnostics.now())
                    } finally {
                        writingToClient.set(false)
                    }
                    val now = P2pSeekDiagnostics.now()
                    if (diagnostic && chunkCount == 1) P2pSeekDiagnostics.log(
                        "socket_first_write socket=$socketId id=$requestId ageMs=${now - acceptedAt} bytes=${chunk.size}",
                    )
                    if (diagnostic && now - lastProgressAt >= 1000L) {
                        val rateKb = (bytesWritten.get() - lastProgressBytes).coerceAtLeast(0) * 1000 / (now - lastProgressAt) / 1024
                        P2pSeekDiagnostics.log(
                            "socket_progress socket=$socketId id=$requestId ageMs=${now - acceptedAt} " +
                                "bytes=${bytesWritten.get()} rateKBps=$rateKb chunks=$chunkCount " +
                                "chunk[min=$minChunk max=$maxChunk]",
                        )
                        lastProgressAt = now
                        lastProgressBytes = bytesWritten.get()
                    }
                }
                if (diagnostic) {
                    // A blocked socket write is normal player backpressure, especially while paused.
                    lastWriteAt.set(P2pSeekDiagnostics.now())
                    stallMonitor = scope.launch {
                        var reported = false
                        while (isActive && !finished.get()) {
                            delay(1000)
                            val now = P2pSeekDiagnostics.now()
                            if (writingToClient.get()) {
                                lastWriteAt.set(now)
                                reported = false
                                continue
                            }
                            val idleMs = now - lastWriteAt.get()
                            if (idleMs < 4000) reported = false
                            if (idleMs >= 4000 && !reported) {
                                reported = true
                                P2pSeekDiagnostics.log("socket_stalled socket=$socketId id=$requestId idleMs=$idleMs bytes=${bytesWritten.get()}")
                            }
                            if (idleMs >= 8000) {
                                P2pSeekDiagnostics.log("socket_stall_cancel socket=$socketId id=$requestId idleMs=$idleMs bytes=${bytesWritten.get()}")
                                runCatching { respCancel.get()?.invoke() }
                                break
                            }
                        }
                    }
                }

                if (hit != null) {
                    while (cursor < hit.total) {
                        val chunk = P2pVideoByteCache.read(hit, cursor) ?: break
                        writeChunk(chunk)
                        cursor += chunk.size
                    }
                    P2pSeekDiagnostics.log("cache_prefix socket=$socketId bytes=${bytesWritten.get()} next=$cursor")
                    if (cursor < hit.total) {
                        val continuation = passthroughHeaders.toMutableMap()
                        continuation["Range"] = "bytes=$cursor-"
                        continuation["If-Range"] = hit.validator
                        response = fetch(continuation)
                        if (!P2pVideoByteCache.matches(hit, cursor, response.status, response.headers)) {
                            P2pVideoByteCache.clear()
                            throw IOException("p2p_cached_range_changed")
                        }
                    } else {
                        response = null
                    }
                }
                val upstream = response
                if (upstream != null) {
                    val entry = cacheEntry
                    upstream.stream.collect { chunk ->
                        if (chunk.isNotEmpty()) {
                            if (entry != null) P2pVideoByteCache.write(entry, cursor, chunk)
                            writeChunk(chunk)
                            cursor += chunk.size
                        }
                    }
                }
                if (useChunked) output.write("0\r\n\r\n".toByteArray(Charsets.ISO_8859_1))
                output.flush()
            }
            outcome = "complete"
        } catch (e: CancellationException) {
            outcome = "cancelled"
            exitedByException = true
            throw e
        } catch (e: Exception) {
            outcome = e.javaClass.simpleName
            exitedByException = true
            val msg = e.message.orEmpty()
            val isClientAbort =
                msg.contains("Broken pipe", ignoreCase = true) ||
                    msg.contains("Connection reset", ignoreCase = true) ||
                    msg.contains("socket closed", ignoreCase = true)
            if (isClientAbort) {
                Log.d(TAG, "handleSocket client abort: $msg")
            } else {
                Log.w(TAG, "handleSocket exception: ${e.javaClass.simpleName} msg='$msg'", e)
            }
            if (!headersSent && !isClientAbort) {
                runCatching { writeHttp(output, 500, "Internal Server Error", emptyMap(), ByteArray(0)) }
            }
        } finally {
            finished.set(true)
            if (diagnostic) P2pSeekDiagnostics.log(
                "socket_end socket=$socketId id=$requestId ageMs=${P2pSeekDiagnostics.now() - acceptedAt} bytes=${bytesWritten.get()} outcome=$outcome",
            )
            disconnectMonitor?.cancel()
            stallMonitor?.cancel()
            Log.d(TAG, "finally: calling respCancel exitedByException=$exitedByException headersSent=$headersSent")
            runCatching { respCancel.get()?.invoke() }
            runCatching { socket.close() }
        }
    }

    private fun normalizeResponseHeaders(
        status: Int,
        raw: Map<String, String>,
    ): Map<String, String> {
        val out = LinkedHashMap<String, String>()
        for ((k, v) in raw) {
            out[k] = v
        }
        if (out.entries.none { it.key.equals("Content-Type", ignoreCase = true) }) {
            out["Content-Type"] = "application/octet-stream"
        }
        val hasContentLength = out.entries.any { it.key.equals("Content-Length", ignoreCase = true) }
        if (!hasContentLength) {
            val cr = out.entries.firstOrNull { it.key.equals("Content-Range", ignoreCase = true) }?.value?.trim().orEmpty()
            if (status == 206 && cr.startsWith("bytes", ignoreCase = true)) {
                val bytesPart = cr.substringAfter("bytes", "").trim()
                val rangePart = bytesPart.substringBefore('/').trim()
                val dash = rangePart.indexOf('-')
                if (dash > 0) {
                    val start = rangePart.substring(0, dash).trim().toLongOrNull()
                    val end = rangePart.substring(dash + 1).trim().toLongOrNull()
                    if (start != null && end != null && end >= start) {
                        out["Content-Length"] = (end - start + 1).toString()
                    }
                }
            }
        }
        return out
    }

    private fun writeHttpHeaders(
        out: BufferedOutputStream,
        status: Int,
        reason: String,
        headers: Map<String, String>,
    ) {
        val statusLine = "HTTP/1.1 $status $reason\r\n"
        out.write(statusLine.toByteArray(Charsets.ISO_8859_1))
        for ((k, v) in headers) {
            val lk = k.trim().lowercase()
            if (lk == "connection") continue
            out.write("$k: $v\r\n".toByteArray(Charsets.ISO_8859_1))
        }
        out.write("Connection: close\r\n\r\n".toByteArray(Charsets.ISO_8859_1))
        out.flush()
    }

    private fun writeHttp(
        out: BufferedOutputStream,
        status: Int,
        reason: String,
        headers: Map<String, String>,
        body: ByteArray,
    ) {
        val hdrs = LinkedHashMap(headers)
        hdrs["Content-Length"] = body.size.toString()
        writeHttpHeaders(out, status, reason, hdrs)
        if (body.isNotEmpty()) {
            out.write(body)
            out.flush()
        }
    }

    private fun reasonPhrase(status: Int): String {
        return when (status) {
            200 -> "OK"
            206 -> "Partial Content"
            301 -> "Moved Permanently"
            302 -> "Found"
            304 -> "Not Modified"
            400 -> "Bad Request"
            401 -> "Unauthorized"
            403 -> "Forbidden"
            404 -> "Not Found"
            416 -> "Range Not Satisfiable"
            500 -> "Internal Server Error"
            503 -> "Service Unavailable"
            else -> "OK"
        }
    }
}
