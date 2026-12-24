package com.nascabos.tv.core.api.p2p

import android.util.Log
import com.google.gson.Gson
import com.google.gson.reflect.TypeToken
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.webrtc.DataChannel
import org.webrtc.IceCandidate
import org.webrtc.PeerConnection
import org.webrtc.PeerConnectionFactory
import org.webrtc.RTCStatsReport
import org.webrtc.SessionDescription
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.charset.Charset
import java.util.Random
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.min

class P2pRtcClient(
    private val sessionId: String,
    private val iceServers: List<Map<String, Any?>>,
    private val iceTransportPolicy: String?,
    private val sendWsJson: (Map<String, Any?>) -> Unit,
    private val factory: PeerConnectionFactory,
    private val gson: Gson = Gson(),
    private val onRtcConnectionLost: (() -> Unit)? = null,
    /** 纯直连探测：本地已滤除 TURN，同时丢弃对端发来的 relay 候选，避免中继对抢跑导致误判。 */
    private val directOnly: Boolean = false,
) {
    private val scope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)

    private val signalLock = Any()
    private val pendingOutgoingSignals = mutableListOf<Map<String, Any?>>()
    @Volatile
    private var offerSent = false
    @Volatile
    private var closedByUs = false
    @Volatile
    private var prewarmAborted = false

    /** 预热废弃标记：session:ready 的 ICE 与预热不一致时在放行 readySignal 前同步调用，避免旧 RTC 抢先发 offer。 */
    fun abortPrewarm() {
        prewarmAborted = true
    }

    private var pc: PeerConnection? = null
    private val remoteLock = Any()
    private var remoteDescriptionSet: Boolean = false
    private val pendingRemoteCandidates = ArrayList<IceCandidate>()
    private val channels: MutableMap<P2pRtcChannel, ChannelState> = ConcurrentHashMap()
    private var heartbeatJob: Job? = null
    private val recoveryRequested = AtomicBoolean(false)
    private val consecutiveApiTimeouts = AtomicInteger(0)

    private fun requestRecovery(reason: String) {
        if (!closedByUs && recoveryRequested.compareAndSet(false, true)) {
            Log.w("P2pRtc", "requesting RTC recovery: $reason")
            runCatching { onRtcConnectionLost?.invoke() }
        }
    }

    private fun recordApiTimeout() {
        val count = consecutiveApiTimeouts.incrementAndGet()
        Log.w("P2pRtc", "API request timed out count=$count")
        if (count >= 3) requestRecovery("consecutive_api_timeouts")
    }
    @Volatile
    private var disconnectedSinceMs: Long = 0L
    private var disconnectWatchJob: Job? = null

    private fun candidateTypeOf(candidate: String): String {
        val marker = " typ "
        val idx = candidate.indexOf(marker)
        if (idx < 0) return ""
        val rest = candidate.substring(idx + marker.length).trim()
        return rest.substringBefore(' ').lowercase()
    }

    private fun sendOrBufferSignal(payload: Map<String, Any?>) {
        synchronized(signalLock) {
            if (offerSent) {
                sendWsJson(payload)
            } else {
                pendingOutgoingSignals.add(payload)
            }
        }
    }

    /**
     * @param readySignal 预热模式的放行信号（如 WS session:ready）。传入时 PC 创建、通道 attach、
     * createOffer、setLocalDescription 立即执行（ICE gather 与 WS 建连并行），offer 与 offer 前
     * 收集到的本地候选等信号到达后再发出。
     */
    suspend fun start(
        wantedChannels: List<P2pRtcChannel>,
        readySignal: CompletableDeferred<Unit>? = null,
    ) {
        val sid = sessionId.trim()
        if (sid.isEmpty()) throw IllegalArgumentException("p2p_session_invalid")
        Log.i(
            "P2pRtc",
            "P2P|rtc start sidLen=${sid.length} channels=${wantedChannels.map { it.name }} " +
                "iceCount=${iceServers.size} policy=${iceTransportPolicy.orEmpty()} directOnly=$directOnly prewarm=${readySignal != null}",
        )

        val rtcIceServers = iceServers.mapNotNull { raw ->
            val urlsAny = raw["urls"]
            val urls: List<String> =
                when (urlsAny) {
                    is String -> listOf(urlsAny)
                    is List<*> -> urlsAny.mapNotNull { it?.toString() }
                    else -> emptyList()
                }.map { it.trim() }.filter { it.isNotEmpty() }
            if (urls.isEmpty()) return@mapNotNull null
            val builder = PeerConnection.IceServer.builder(urls)
            val username = raw["username"]?.toString()?.trim().orEmpty()
            val credential = raw["credential"]?.toString()?.trim().orEmpty()
            if (username.isNotEmpty()) builder.setUsername(username)
            if (credential.isNotEmpty()) builder.setPassword(credential)
            builder.createIceServer()
        }

        val policy = iceTransportPolicy?.trim()?.lowercase().orEmpty()
        val config = PeerConnection.RTCConfiguration(rtcIceServers).apply {
            sdpSemantics = PeerConnection.SdpSemantics.UNIFIED_PLAN
            // 预热候选池：在 createOffer 前预先 gather 候选，减少中继/直连竞速随机性（与 Flutter 对齐）
            iceCandidatePoolSize = 2
            if (policy.isNotEmpty()) {
                this.iceTransportsType =
                    if (policy == "relay") {
                        PeerConnection.IceTransportsType.RELAY
                    } else {
                        PeerConnection.IceTransportsType.ALL
                    }
            }
        }

        val observer = object : PeerConnection.Observer {
            override fun onIceCandidate(candidate: IceCandidate) {
                val c = candidate.sdp
                if (c.isNullOrBlank()) return
                val currentPc = pc ?: return
                val payload = mapOf(
                    "type" to "webrtc:candidate",
                    "sessionId" to sid,
                    "candidate" to mapOf(
                        "candidate" to c,
                        "sdpMid" to candidate.sdpMid,
                        "sdpMLineIndex" to candidate.sdpMLineIndex,
                    ),
                )
                val typ = candidateTypeOf(c)
                if (typ == "relay" && policy != "relay") {
                    // 中继候选延迟发送：优先让直连候选被测试和 nominate；延迟窗口内已直连成功则丢弃
                    scope.launch {
                        delay(RELAY_CANDIDATE_DELAY_MS)
                        if (pc !== currentPc) return@launch
                        if (currentPc.connectionState() == PeerConnection.PeerConnectionState.CONNECTED) {
                            return@launch
                        }
                        sendOrBufferSignal(payload)
                    }
                } else {
                    sendOrBufferSignal(payload)
                }
            }

            override fun onConnectionChange(newState: PeerConnection.PeerConnectionState) {
                Log.i("P2pRtc", "P2P|rtc connectionState=$newState sidLen=${sid.length}")
                when (newState) {
                    PeerConnection.PeerConnectionState.CONNECTED -> {
                        disconnectedSinceMs = 0L
                        disconnectWatchJob?.cancel()
                        disconnectWatchJob = null
                    }
                    PeerConnection.PeerConnectionState.DISCONNECTED -> {
                        val nowMs = System.currentTimeMillis()
                        if (disconnectedSinceMs == 0L) disconnectedSinceMs = nowMs
                        // DISCONNECTED 先给宽限期等待 ICE 自愈；超过宽限期仍未恢复才按断线触发重连
                        if (disconnectWatchJob?.isActive != true) {
                            val currentPc = pc
                            disconnectWatchJob = scope.launch {
                                delay(DISCONNECT_GRACE_MS)
                                if (pc !== currentPc || closedByUs) return@launch
                                if (currentPc?.connectionState() == PeerConnection.PeerConnectionState.DISCONNECTED) {
                                    runCatching { onRtcConnectionLost?.invoke() }
                                }
                            }
                        }
                    }
                    PeerConnection.PeerConnectionState.FAILED,
                    PeerConnection.PeerConnectionState.CLOSED -> {
                        disconnectWatchJob?.cancel()
                        disconnectWatchJob = null
                        scope.launch {
                            val byUs = closedByUs
                            runCatching { close() }
                            if (!byUs) runCatching { onRtcConnectionLost?.invoke() }
                        }
                    }
                    else -> {}
                }
            }

            override fun onSignalingChange(newState: PeerConnection.SignalingState) {}
            override fun onIceConnectionChange(newState: PeerConnection.IceConnectionState) {}
            override fun onIceConnectionReceivingChange(receiving: Boolean) {}
            override fun onIceGatheringChange(newState: PeerConnection.IceGatheringState) {}
            override fun onIceCandidatesRemoved(candidates: Array<IceCandidate>) {}
            override fun onAddStream(stream: org.webrtc.MediaStream) {}
            override fun onRemoveStream(stream: org.webrtc.MediaStream) {}
            override fun onDataChannel(dc: DataChannel) {}
            override fun onRenegotiationNeeded() {}
            override fun onAddTrack(receiver: org.webrtc.RtpReceiver, mediaStreams: Array<org.webrtc.MediaStream>) {}
        }

        val peerConnection = factory.createPeerConnection(config, observer)
            ?: throw IllegalStateException("p2p_pc_create_failed")
        synchronized(remoteLock) {
            remoteDescriptionSet = false
            pendingRemoteCandidates.clear()
        }
        pc = peerConnection

        suspend fun attachChannel(c: P2pRtcChannel) {
            val prefix = prefixForChannel(c)
            val init = DataChannel.Init()
            val dc = peerConnection.createDataChannel(prefix, init)
                ?: throw IllegalStateException("p2p_dc_create_failed")
            val ready = CompletableDeferred<Unit>()
            val st = ChannelState(channel = c, prefix = prefix, dc = dc, ready = ready)
            channels[c] = st
            dc.registerObserver(object : DataChannel.Observer {
                override fun onBufferedAmountChange(previousAmount: Long) {}
                override fun onStateChange() {
                    if (dc.state() == DataChannel.State.CLOSED) {
                        if (!ready.isCompleted) ready.completeExceptionally(IllegalStateException("p2p_dc_closed"))
                        st.failAll(IllegalStateException("p2p_dc_closed"))
                    }
                }

                override fun onMessage(buffer: DataChannel.Buffer) {
                    val nowMs = System.currentTimeMillis()
                    st.rxPackets++
                    st.lastRxAtMs = nowMs
                    if (buffer.binary) {
                        val src = buffer.data
                        val totalSize = src.remaining()
                        if (totalSize <= 0) return
                        val dup = src.duplicate()
                        // 控制帧：mp4 等大包不再整包拷贝，直接按数据类型分发
                        if (totalSize >= 5) {
                            val b0 = dup.get()
                            val b1 = dup.get()
                            val b2 = dup.get()
                            val b3 = dup.get()
                            if (P2pControlBinary.isControlPrefix(b0, b1, b2, b3)) {
                                val data = ByteArray(totalSize)
                                dup.position(0)
                                dup.get(data)
                                st.rxBytes += totalSize.toLong()
                                st.rxBinaryPackets++
                                st.rxBinaryBytes += totalSize.toLong()
                                P2pControlBinary.decodeControl(data, st.prefix)?.let { onChannelMessage(st, it) }
                                return
                            }
                        }
                        val first = dup.get(0)
                        if (first == 0x01.toByte()) {
                            st.rxBytes += totalSize.toLong()
                            st.rxBinaryPackets++
                            st.rxBinaryBytes += totalSize.toLong()
                            // 二进制数据块：解析 id 后仅对 payload 分配一次 ByteArray（避免整包+id+payload 三份拷贝）
                            dup.position(0)
                            handleBinaryChunkView(st, dup)
                            return
                        }
                        val data = ByteArray(totalSize)
                        dup.position(0)
                        dup.get(data)
                        st.rxBytes += totalSize.toLong()
                        st.rxBinaryPackets++
                        st.rxBinaryBytes += totalSize.toLong()
                        val text = runCatching { String(data, Charsets.UTF_8) }.getOrNull().orEmpty()
                        if (text.isEmpty()) return
                        parseJsonMap(text)?.let { onChannelMessage(st, it) }
                        return
                    } else {
                        val data = ByteArray(buffer.data.remaining())
                        buffer.data.get(data)
                        val text = runCatching { String(data, Charsets.UTF_8) }.getOrNull().orEmpty()
                        if (text.isEmpty()) return
                        st.rxBytes += text.length.toLong()
                        st.rxTextPackets++
                        st.rxTextBytes += text.length.toLong()
                        parseJsonMap(text)?.let { onChannelMessage(st, it) }
                    }
                }
            })
        }

        for (c in wantedChannels) {
            attachChannel(c)
        }

        val offer = withContext(Dispatchers.Default) {
            val deferred = CompletableDeferred<SessionDescription>()
            peerConnection.createOffer(object : org.webrtc.SdpObserver {
                override fun onCreateSuccess(desc: SessionDescription) {
                    deferred.complete(desc)
                }

                override fun onCreateFailure(error: String) {
                    deferred.completeExceptionally(IllegalStateException(error))
                }

                override fun onSetSuccess() {}
                override fun onSetFailure(error: String) {}
            }, org.webrtc.MediaConstraints())
            deferred.await()
        }

        withContext(Dispatchers.Default) {
            val deferred = CompletableDeferred<Unit>()
            peerConnection.setLocalDescription(object : org.webrtc.SdpObserver {
                override fun onSetSuccess() {
                    deferred.complete(Unit)
                }

                override fun onSetFailure(error: String) {
                    deferred.completeExceptionally(IllegalStateException(error))
                }

                override fun onCreateSuccess(desc: SessionDescription) {}
                override fun onCreateFailure(error: String) {}
            }, offer)
            deferred.await()
        }

        if (readySignal != null) {
            readySignal.await()
            // 等待期间预热可能被废弃（session:ready 的 iceServers 与预热不一致或已清理）
            if (pc !== peerConnection || closedByUs || prewarmAborted) {
                throw IllegalStateException("p2p_prewarm_aborted")
            }
        }

        val pendingSignals: List<Map<String, Any?>>
        synchronized(signalLock) {
            offerSent = true
            sendWsJson(
                mapOf(
                    "type" to "webrtc:offer",
                    "sessionId" to sid,
                    "offer" to mapOf("type" to offer.type.canonicalForm(), "sdp" to offer.description),
                ),
            )
            pendingSignals = pendingOutgoingSignals.toList()
            pendingOutgoingSignals.clear()
        }
        for (signal in pendingSignals) {
            sendWsJson(signal)
        }
        Log.i("P2pRtc", "P2P|rtc offer sent sidLen=${sid.length} pendingSignals=${pendingSignals.size}")

        // 只 gate api 通道：主连接可用即视为建连成功，其余通道随后陆续 open（与 Flutter 对齐）
        val apiState = channels[P2pRtcChannel.Api]
        if (apiState != null && wantedChannels.contains(P2pRtcChannel.Api)) {
            kotlinx.coroutines.withTimeout(10_000) { apiState.ready.await() }
        }

        heartbeatJob?.cancel()
        heartbeatJob = scope.launch {
            while (isActive) {
                delay(15_000)
                val now = android.os.SystemClock.elapsedRealtime()
                val current = channels.values.toList()
                for (st in current) {
                    if (!st.ready.isCompleted || st.lastPongAtMs == 0L) continue
                    val age = now - st.lastPongAtMs
                    if (age > 45_000L) {
                        Log.w("P2pRtc", "data channel heartbeat timeout channel=${st.prefix} ageMs=$age")
                        requestRecovery("data_channel_heartbeat_timeout_${st.prefix}")
                        return@launch
                    }
                    // Native sends can block. Keep the watchdog independent of them.
                    if (st.pingSending.compareAndSet(false, true)) {
                        scope.launch(Dispatchers.IO) {
                            try {
                                if (st.dc.state() == DataChannel.State.OPEN) {
                                    sendControl(st, P2pControlBinary.ControlType.PING, mapOf("ts" to now))
                                }
                            } catch (e: Exception) {
                                Log.w("P2pRtc", "data channel ping failed channel=${st.prefix}: ${e.message}")
                            } finally {
                                st.pingSending.set(false)
                            }
                        }
                    }
                }
            }
        }
    }

    fun handleWsMessage(msg: Map<String, Any?>) {
        val peerConnection = pc ?: return
        val type = msg["type"]?.toString().orEmpty()
        val sid = msg["sessionId"]?.toString().orEmpty()
        if (sid.isNotEmpty() && sid != sessionId) {
            Log.i("P2pRtc", "P2P|rtc drop signal sid mismatch type=$type")
            return
        }
        if (type == "webrtc:answer") {
            Log.i("P2pRtc", "P2P|rtc answer received sidLen=${sid.length}")
            val a = msg["answer"]
            if (a is Map<*, *>) {
                val t = a["type"]?.toString().orEmpty()
                val sdp = a["sdp"]?.toString().orEmpty()
                if (t.isNotEmpty() && sdp.isNotEmpty()) {
                    val desc = SessionDescription(SessionDescription.Type.fromCanonicalForm(t), sdp)
                    peerConnection.setRemoteDescription(object : org.webrtc.SdpObserver {
                        override fun onSetSuccess() {
                            // 远端描述生效后再提交此前缓存的候选，避免 addIceCandidate 失败丢失
                            val toAdd: List<IceCandidate>
                            synchronized(remoteLock) {
                                if (pc !== peerConnection) return
                                remoteDescriptionSet = true
                                toAdd = pendingRemoteCandidates.toList()
                                pendingRemoteCandidates.clear()
                            }
                            for (cand in toAdd) {
                                runCatching { peerConnection.addIceCandidate(cand) }
                                    .onFailure { Log.w("P2pRtc", "P2P|flush remote candidate failed: $it") }
                            }
                        }

                        override fun onSetFailure(error: String) {
                            Log.d("P2pRtc", "setRemoteDescription failed: $error")
                        }

                        override fun onCreateSuccess(desc: SessionDescription) {}
                        override fun onCreateFailure(error: String) {}
                    }, desc)
                }
            }
            return
        }

        if (type == "webrtc:candidate") {
            val c = msg["candidate"]
            if (c is Map<*, *>) {
                val candidate = c["candidate"]?.toString().orEmpty()
                if (candidate.isEmpty()) return
                if (directOnly && candidate.contains(" typ relay")) {
                    Log.d("P2pRtc", "directOnly: 丢弃对端中继候选")
                    return
                }
                val sdpMid = c["sdpMid"]?.toString()
                val lineIndex = c["sdpMLineIndex"]?.toString()?.toIntOrNull() ?: -1
                val iceCandidate = IceCandidate(sdpMid, lineIndex, candidate)
                var readyToAdd = false
                synchronized(remoteLock) {
                    if (pc !== peerConnection) return
                    if (!remoteDescriptionSet) {
                        // 远端 SDP 尚未设置完成：先缓存，等 setRemoteDescription 成功后统一提交
                        pendingRemoteCandidates.add(iceCandidate)
                    } else {
                        readyToAdd = true
                    }
                }
                if (readyToAdd) {
                    peerConnection.addIceCandidate(iceCandidate)
                }
            }
        }
    }

    suspend fun getTransportStats(): Map<String, String> {
        val peerConnection = pc ?: return emptyMap()
        return withContext(Dispatchers.Default) {
            runCatching {
                val report = getStatsReport(peerConnection)
                val out = mutableMapOf<String, String>()
                val nowMs = System.currentTimeMillis()
                val statsMap = report.statsMap
                val succeededPairs = statsMap.values.filter { it.type == "candidate-pair" && it.members["state"] == "succeeded" }
                val candidatePair =
                    succeededPairs.firstOrNull {
                        val nominated = it.members["nominated"]
                        nominated == true || nominated?.toString() == "true"
                    } ?: succeededPairs.maxByOrNull { pair ->
                        val sent = pair.members["bytesSent"]?.toString()?.toDoubleOrNull() ?: 0.0
                        val received = pair.members["bytesReceived"]?.toString()?.toDoubleOrNull() ?: 0.0
                        sent + received
                    }
                if (candidatePair != null) {
                    val localId = candidatePair.members["localCandidateId"]?.toString().orEmpty()
                    val local = statsMap[localId]
                    val remoteId = candidatePair.members["remoteCandidateId"]?.toString().orEmpty()
                    val remote = statsMap[remoteId]
                    val localType = local?.members?.get("candidateType")?.toString()?.trim()?.lowercase().orEmpty()
                    val remoteType = remote?.members?.get("candidateType")?.toString()?.trim()?.lowercase().orEmpty()
                    // 实际传输类型需同时看两端候选：任一端为 relay 即属于中继路径
                    val effectiveType =
                        when {
                            localType == "relay" || remoteType == "relay" -> "relay"
                            localType.isNotEmpty() -> localType
                            remoteType.isNotEmpty() -> remoteType
                            else -> ""
                        }
                    if (local != null) {
                        out["protocol"] = local.members["protocol"]?.toString().orEmpty()
                    } else if (remote != null) {
                        out["protocol"] = remote.members["protocol"]?.toString().orEmpty()
                    }
                    out["type"] = effectiveType
                    if (localType.isNotEmpty()) out["localType"] = localType
                    if (remoteType.isNotEmpty()) out["remoteType"] = remoteType
                    val rtt = candidatePair.members["currentRoundTripTime"]?.toString()?.toDoubleOrNull()
                    if (rtt != null) out["rttMs"] = (rtt * 1000).toInt().toString()
                    candidatePair.members["bytesSent"]?.toString()?.let { out["bytesSent"] = it }
                    candidatePair.members["bytesReceived"]?.toString()?.let { out["bytesReceived"] = it }
                    candidatePair.members["packetsSent"]?.toString()?.let { out["packetsSent"] = it }
                    candidatePair.members["packetsReceived"]?.toString()?.let { out["packetsReceived"] = it }
                    candidatePair.members["availableOutgoingBitrate"]?.toString()?.let { out["availableOutgoingBitrate"] = it }
                    candidatePair.members["availableIncomingBitrate"]?.toString()?.let { out["availableIncomingBitrate"] = it }

                    fun fill(prefix: String, st: ChannelState?) {
                        if (st == null) return
                        out["${prefix}DcBuffered"] = st.dc.bufferedAmount().toString()
                        out["${prefix}TxPackets"] = st.txPackets.toString()
                        out["${prefix}TxBytes"] = st.txBytes.toString()
                        out["${prefix}RxPackets"] = st.rxPackets.toString()
                        out["${prefix}RxBytes"] = st.rxBytes.toString()
                        out["${prefix}RxBinaryPackets"] = st.rxBinaryPackets.toString()
                        out["${prefix}RxTextPackets"] = st.rxTextPackets.toString()
                        out["${prefix}TxBinaryPackets"] = st.txBinaryPackets.toString()
                        out["${prefix}TxTextPackets"] = st.txTextPackets.toString()
                        if (st.lastRxAtMs > 0) out["${prefix}RxIdleMs"] = (nowMs - st.lastRxAtMs).toString()
                        if (st.lastTxAtMs > 0) out["${prefix}TxIdleMs"] = (nowMs - st.lastTxAtMs).toString()
                    }

                    fill("api", channels[P2pRtcChannel.Api])
                    fill("file", channels[P2pRtcChannel.File])
                    fill("upload", channels[P2pRtcChannel.Upload])
                    fill("download", channels[P2pRtcChannel.Download])
                    fill("video", channels[P2pRtcChannel.Video])
                }
                out
            }.getOrDefault(emptyMap())
        }
    }

    fun openWebSocketChannel(
        channel: P2pRtcChannel,
        path: String,
        headers: Map<String, String> = emptyMap(),
        onClosed: (() -> Unit)? = null,
    ): P2pWsTunnel {
        val st = requireChannel(channel)
        val id = "${System.nanoTime()}_${Random().nextInt(1 shl 30)}"
        val outgoingHeaders = headers.mapKeys { it.key.trim() }.filterKeys { it.isNotEmpty() }
        val ws = P2pWsTunnel(
            id = id,
            prefix = st.prefix,
            sendJson = { payload ->
                if (st.dc.state() != DataChannel.State.OPEN) throw IllegalStateException("p2p_dc_not_open")
                sendText(st, gson.toJson(payload))
            },
            onClose = {
                st.wsTunnels.remove(id)
                runCatching { onClosed?.invoke() }
            },
        )
        st.wsTunnels[id] = ws

        scope.launch {
            try {
                st.ready.await()
                if (st.dc.state() != DataChannel.State.OPEN) throw IllegalStateException("p2p_dc_not_open")
                val safePath = path.trim()
                if (safePath.isEmpty() || !safePath.startsWith("/")) {
                    st.wsTunnels.remove(id)
                    ws.handleOpenError("invalid_path")
                    return@launch
                }
                ws.sendOpen(safePath, outgoingHeaders)
            } catch (e: Exception) {
                st.wsTunnels.remove(id)
                ws.handleOpenError(e.toString())
            }
        }

        return ws
    }

    suspend fun sendRequest(
        channel: P2pRtcChannel,
        method: String,
        path: String,
        headers: Map<String, String>,
        bodyBytes: ByteArray,
        timeoutMs: Long = 5 * 60_000L,
        cancelSignal: CompletableDeferred<Unit>? = null,
    ): P2pApiResponse {
        val st = requireChannel(channel)
        try {
            kotlinx.coroutines.withTimeout(15_000) { st.ready.await() }
        } catch (_: Exception) {
            throw IllegalStateException("p2p_dc_not_open")
        }
        if (st.dc.state() != DataChannel.State.OPEN) throw IllegalStateException("p2p_dc_not_open")

        fun drainLimitBytes(): Long {
            return when (channel) {
                P2pRtcChannel.Api -> 512L * 1024
                P2pRtcChannel.Video -> 4L * 1024 * 1024
                else -> 2L * 1024 * 1024
            }
        }

        suspend fun waitDrain() {
            val limit = drainLimitBytes()
            val startedAt = System.currentTimeMillis()
            while (st.dc.bufferedAmount() > limit) {
                if (cancelSignal?.isCompleted == true) throw IllegalStateException("p2p_canceled")
                if (System.currentTimeMillis() - startedAt > 30_000L) return
                delay(5)
            }
        }

        val id = "${System.nanoTime()}_${Random().nextInt(1 shl 30)}"
        val completer = CompletableDeferred<P2pApiResponse>()
        st.pending[id] = completer

        fun abortLocal(error: Throwable) {
            val removed = st.pending.remove(id) != null
            st.pendingChunks.remove(id)
            if (!completer.isCompleted) completer.completeExceptionally(error)
            if (removed) sendCancelAsync(st, id)
        }

        cancelSignal?.invokeOnCompletion {
            abortLocal(IllegalStateException("p2p_canceled"))
        }

        val safeHeaders = headers.mapKeys { it.key.trim() }
            .filterKeys { it.isNotEmpty() }
            .filterKeys { k -> k.lowercase() != "host" && k.lowercase() != "content-length" }

        try {
            val rawBody = bodyBytes

            if (rawBody.isNotEmpty()) {
                if (cancelSignal?.isCompleted == true) throw IllegalStateException("p2p_canceled")
                waitDrain()

                val beginPayload = mutableMapOf<String, Any?>(
                    "id" to id,
                    "method" to method,
                    "path" to path,
                    "headers" to safeHeaders,
                    "length" to rawBody.size,
                )
                sendControl(st, P2pControlBinary.ControlType.REQ_BEGIN, beginPayload)

                val idBuf = id.toByteArray(Charset.forName("ISO-8859-1"))
                if (idBuf.size > 255) throw IllegalStateException("p2p_req_id_too_long")
                val idLen = idBuf.size

                val chunkSize = 64 * 1024
                val header = ByteArray(2 + idLen)
                header[0] = 0x01
                header[1] = idLen.toByte()
                System.arraycopy(idBuf, 0, header, 2, idLen)

                var offset = 0
                while (offset < rawBody.size) {
                    if (cancelSignal?.isCompleted == true) throw IllegalStateException("p2p_canceled")
                    val end = min(offset + chunkSize, rawBody.size)
                    val piece = rawBody.copyOfRange(offset, end)
                    waitDrain()
                    val packet = ByteArray(header.size + piece.size)
                    System.arraycopy(header, 0, packet, 0, header.size)
                    System.arraycopy(piece, 0, packet, header.size, piece.size)
                    sendBinary(st, packet)
                    offset = end
                }

                if (cancelSignal?.isCompleted == true) throw IllegalStateException("p2p_canceled")
                waitDrain()
                sendControl(st, P2pControlBinary.ControlType.REQ_END, mapOf("id" to id))
            } else {
                if (cancelSignal?.isCompleted == true) throw IllegalStateException("p2p_canceled")
                waitDrain()
                val reqPayload = mutableMapOf<String, Any?>(
                    "id" to id,
                    "method" to method,
                    "path" to path,
                    "headers" to safeHeaders,
                )
                sendControl(st, P2pControlBinary.ControlType.REQ, reqPayload)
            }
        } catch (e: Exception) {
            abortLocal(e)
            throw e
        }

        return try {
            val result = kotlinx.coroutines.withTimeoutOrNull(timeoutMs) { completer.await() }
            if (result == null) {
                if (channel == P2pRtcChannel.Api) recordApiTimeout()
                throw IllegalStateException("p2p_request_timeout")
            }
            if (channel == P2pRtcChannel.Api) consecutiveApiTimeouts.set(0)
            result
        } finally {
            if (st.pending.remove(id) != null) {
                st.pendingChunks.remove(id)
                sendCancelAsync(st, id)
            }
        }
    }

    suspend fun sendRequestStream(
        channel: P2pRtcChannel,
        method: String,
        path: String,
        headers: Map<String, String>,
        bodyBytes: ByteArray,
        timeoutMs: Long = 5 * 60_000L,
        startTimeoutMs: Long = 15_000L,
    ): P2pApiStreamResponse {
        val st = requireChannel(channel)
        val ready = kotlinx.coroutines.withTimeoutOrNull(15_000) {
            st.ready.await()
            true
        } ?: false
        if (!ready) throw IllegalStateException("p2p_dc_not_open")
        if (st.dc.state() != DataChannel.State.OPEN) throw IllegalStateException("p2p_dc_not_open")

        suspend fun waitDrain() {
            val limit = 16L * 1024 * 1024
            val startedAt = System.currentTimeMillis()
            while (st.dc.bufferedAmount() > limit) {
                if (System.currentTimeMillis() - startedAt > 30_000L) return
                delay(5)
            }
        }

        val id = "${System.nanoTime()}_${Random().nextInt(1 shl 30)}"
        // The peer's ACK window bounds in-flight data. Keep the WebRTC callback non-blocking.
        val streamChannel = Channel<ByteArray>(capacity = Channel.UNLIMITED)
        val start = CompletableDeferred<StreamStart>()
        val range = P2pSeekDiagnostics.range(headers.entries.firstOrNull { it.key.equals("Range", true) }?.value)
        val diagnostic = channel == P2pRtcChannel.Video || range != "-"
        val pendingStream = PendingStream(
            channel = streamChannel, start = start, diagnostic = diagnostic,
            startedAtMs = P2pSeekDiagnostics.now(),
        )
        if (diagnostic) P2pSeekDiagnostics.log("rtc_start id=$id channel=${st.prefix} range=$range state=${st.dc.state()} buffered=${st.dc.bufferedAmount()}")
        st.pendingStreams[id] = pendingStream

        val safeHeaders = headers.mapKeys { it.key.trim() }
            .filterKeys { it.isNotEmpty() }
            .filterKeys { k -> k.lowercase() != "host" && k.lowercase() != "content-length" }

        fun cancelInternal() {
            val pst = st.pendingStreams.remove(id) ?: return
            Log.d("P2pRtc", "cancelInternal: channel=${st.prefix} id=$id")
            if (pst.diagnostic) P2pSeekDiagnostics.log(
                "rtc_cancel id=$id ageMs=${P2pSeekDiagnostics.now() - pst.startedAtMs} received=${pst.receivedBytes.get()}",
            )
            if (!pst.start.isCompleted) pst.start.completeExceptionally(IllegalStateException("p2p_canceled"))
            pst.channel.cancel(CancellationException("p2p_canceled"))
            sendCancelAsync(st, id)
        }

        try {
            val rawBody = bodyBytes

            if (rawBody.isNotEmpty()) {
                waitDrain()
                val beginPayload = mutableMapOf<String, Any?>(
                    "id" to id,
                    "method" to method,
                    "path" to path,
                    "headers" to safeHeaders,
                    "length" to rawBody.size,
                )
                sendControl(st, P2pControlBinary.ControlType.REQ_BEGIN, beginPayload)

                val idBuf = id.toByteArray(Charset.forName("ISO-8859-1"))
                if (idBuf.size > 255) throw IllegalStateException("p2p_req_id_too_long")
                val idLen = idBuf.size
                val chunkSize = 64 * 1024

                val header = ByteArray(2 + idLen)
                header[0] = 0x01
                header[1] = idLen.toByte()
                System.arraycopy(idBuf, 0, header, 2, idLen)

                var offset = 0
                while (offset < rawBody.size) {
                    val end = min(offset + chunkSize, rawBody.size)
                    val piece = rawBody.copyOfRange(offset, end)
                    waitDrain()
                    val packet = ByteArray(header.size + piece.size)
                    System.arraycopy(header, 0, packet, 0, header.size)
                    System.arraycopy(piece, 0, packet, header.size, piece.size)
                    sendBinary(st, packet)
                    offset = end
                }
                waitDrain()
                sendControl(st, P2pControlBinary.ControlType.REQ_END, mapOf("id" to id))
            } else {
                waitDrain()
                val reqPayload = mutableMapOf<String, Any?>(
                    "id" to id,
                    "method" to method,
                    "path" to path,
                    "headers" to safeHeaders,
                )
                sendControl(st, P2pControlBinary.ControlType.REQ, reqPayload)
            }
        } catch (e: Exception) {
            cancelInternal()
            throw e
        }

        val responseStartTimeoutMs = min(timeoutMs, startTimeoutMs)
        val started = try {
            val result = kotlinx.coroutines.withTimeoutOrNull(responseStartTimeoutMs) { start.await() }
            if (result == null) {
                if (channel == P2pRtcChannel.Api) recordApiTimeout()
                throw IllegalStateException("p2p_dc_error_start_timeout")
            }
            if (channel == P2pRtcChannel.Api) consecutiveApiTimeouts.set(0)
            result
        } catch (e: Exception) {
            if (diagnostic) P2pSeekDiagnostics.log(
                "rtc_start_failed id=$id ageMs=${P2pSeekDiagnostics.now() - pendingStream.startedAtMs} error=${e.javaClass.simpleName}",
            )
            cancelInternal()
            throw e
        }

        return P2pApiStreamResponse(
            status = started.status,
            headers = started.headers,
            stream = flow {
                try {
                    for (chunk in streamChannel) {
                        emit(chunk)
                        pendingStream.queuedBytes.addAndGet(-chunk.size.toLong())
                        if (st.pendingStreams[id] === pendingStream) {
                            scheduleStreamAck(st, id, chunk.size, pendingStream)
                        }
                    }
                } finally {
                    cancelInternal()
                }
            },
            cancel = ::cancelInternal,
            requestId = id,
        )
    }

    /** 等待指定通道完成应用层握手（`<prefix>:ready`）并处于 OPEN，超时返回 false。 */
    suspend fun waitChannelOpen(
        channel: P2pRtcChannel,
        timeoutMs: Long = 15_000,
    ): Boolean {
        val st = channels[channel] ?: return false
        return try {
            val ready = kotlinx.coroutines.withTimeoutOrNull(timeoutMs) {
                st.ready.await()
                true
            } ?: false
            ready && st.dc.state() == DataChannel.State.OPEN
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            false
        }
    }

    /** 连接是否仍健康：API 通道 OPEN，且不处于 FAILED/CLOSED 或超过宽限期的 DISCONNECTED。 */
    fun isHealthy(disconnectGraceMs: Long = DISCONNECT_GRACE_MS): Boolean {
        val current = pc ?: return false
        if (closedByUs) return false
        if (channels[P2pRtcChannel.Api]?.dc?.state() != DataChannel.State.OPEN) return false
        return when (current.connectionState()) {
            PeerConnection.PeerConnectionState.FAILED,
            PeerConnection.PeerConnectionState.CLOSED -> false
            PeerConnection.PeerConnectionState.DISCONNECTED -> {
                val since = disconnectedSinceMs
                since == 0L || System.currentTimeMillis() - since <= disconnectGraceMs
            }
            else -> true
        }
    }

    /** 主连接上是否存在进行中的请求（用于中继→直连升级探测避让，避免打断在途请求）。 */
    fun hasPendingRequests(): Boolean {
        return channels.values.any {
            it.pending.isNotEmpty() || it.pendingChunks.isNotEmpty() || it.pendingStreams.isNotEmpty()
        }
    }

    suspend fun close() {
        closedByUs = true
        heartbeatJob?.cancel()
        heartbeatJob = null
        disconnectWatchJob?.cancel()
        disconnectWatchJob = null

        synchronized(remoteLock) {
            remoteDescriptionSet = false
            pendingRemoteCandidates.clear()
        }
        val peerConnection = pc
        pc = null

        val snapshot = channels.toMap()
        channels.clear()
        for (st in snapshot.values) {
            runCatching { st.dc.close() }
            if (!st.ready.isCompleted) st.ready.completeExceptionally(IllegalStateException("p2p_closed"))
            st.failAll(IllegalStateException("p2p_closed"))
        }

        if (peerConnection != null) {
            runCatching { peerConnection.close() }
            runCatching { peerConnection.dispose() }
        }
        scope.coroutineContext[Job]?.cancel()
    }

    private fun requireChannel(channel: P2pRtcChannel): ChannelState {
        return channels[channel] ?: throw IllegalStateException("p2p_not_connected")
    }

    private fun prefixForChannel(c: P2pRtcChannel): String =
        when (c) {
            P2pRtcChannel.Api -> "api"
            P2pRtcChannel.File -> "file"
            P2pRtcChannel.Upload -> "upload"
            P2pRtcChannel.Download -> "download"
            P2pRtcChannel.Video -> "video"
        }

    private fun sendText(st: ChannelState, text: String) {
        val bytes = text.toByteArray(Charsets.UTF_8)
        if (!st.dc.send(DataChannel.Buffer(ByteBuffer.wrap(bytes), false))) {
            throw IllegalStateException("p2p_dc_send_failed")
        }
        st.txPackets++
        st.txBytes += bytes.size.toLong()
        st.txTextPackets++
        st.txTextBytes += bytes.size.toLong()
        st.lastTxAtMs = System.currentTimeMillis()
    }

    private fun sendControl(st: ChannelState, type: P2pControlBinary.ControlType, payload: Map<String, Any?>) {
        val bytes = P2pControlBinary.encodeControl(st.prefix, type, payload)
            ?: throw IllegalStateException("p2p_control_encode_failed")
        sendBinary(st, bytes)
    }

    private fun sendBinary(st: ChannelState, bytes: ByteArray) {
        if (!st.dc.send(DataChannel.Buffer(ByteBuffer.wrap(bytes), true))) {
            throw IllegalStateException("p2p_dc_send_failed")
        }
        st.txPackets++
        st.txBytes += bytes.size.toLong()
        st.txBinaryPackets++
        st.txBinaryBytes += bytes.size.toLong()
        st.lastTxAtMs = System.currentTimeMillis()
    }

    private fun parseJsonMap(text: String): Map<String, Any?>? {
        return runCatching {
            val type = object : TypeToken<Map<String, Any?>>() {}.type
            gson.fromJson<Map<String, Any?>>(text, type)
        }.getOrNull()
    }

    companion object {
        /** 中继候选发送延迟：给直连（host/srflx）候选 1.5s 先发优势，避免直连可用仍被中继对抢先 nominate。 */
        private const val RELAY_CANDIDATE_DELAY_MS = 1500L

        /** 断线宽限期：DISCONNECTED 持续超过该时长仍未恢复才触发重连。 */
        private const val DISCONNECT_GRACE_MS = 3000L
        private const val MAX_PENDING_STREAM_BYTES = 16L * 1024 * 1024
    }

    /** Gson 将 JSON 数字解析为 Double，toString() 得到 "200.0"，toIntOrNull() 为 null。需先处理 Number。 */
    private fun parseIntFromJson(value: Any?, default: Int): Int {
        return when (value) {
            is Number -> value.toInt()
            else -> value?.toString()?.toIntOrNull() ?: default
        }
    }

    /**
     * 解析 v1 二进制块：`[0x01][idLen][id][payload]`。
     * id 优先与上次缓存字节逐字节比较，命中则无需分配/解码；payload 只分配一次。
     */
    private fun handleBinaryChunkView(st: ChannelState, bb: ByteBuffer) {
        if (bb.remaining() < 2) return
        val ver = bb.get().toInt() and 0xff
        if (ver != 0x01) return
        val idLen = bb.get().toInt() and 0xff
        if (idLen <= 0 || bb.remaining() < idLen) return
        val idStart = bb.position()
        val cachedBytes = st.cachedChunkIdBytes
        var same = cachedBytes != null && cachedBytes.size == idLen
        if (same) {
            val cache = cachedBytes!!
            for (i in 0 until idLen) {
                if (cache[i] != bb.get(idStart + i)) {
                    same = false
                    break
                }
            }
        }
        val id: String
        if (same) {
            id = st.cachedChunkId.orEmpty()
            bb.position(idStart + idLen)
        } else {
            val idBytes = ByteArray(idLen)
            bb.get(idBytes)
            id = String(idBytes, Charset.forName("ISO-8859-1"))
            st.cachedChunkId = id
            st.cachedChunkIdBytes = idBytes
        }
        if (id.isEmpty()) return
        val payloadSize = bb.remaining()
        if (payloadSize <= 0) return
        val payload = ByteArray(payloadSize)
        bb.get(payload)

        val pendingStream = st.pendingStreams[id]
        if (pendingStream != null) {
            val previous = pendingStream.receivedBytes.getAndAdd(payloadSize.toLong())
            if (previous == 0L && pendingStream.diagnostic) P2pSeekDiagnostics.log(
                "rtc_first_data id=$id ageMs=${P2pSeekDiagnostics.now() - pendingStream.startedAtMs} bytes=$payloadSize",
            )
            val queued = pendingStream.queuedBytes.addAndGet(payloadSize.toLong())
            if (queued > MAX_PENDING_STREAM_BYTES) {
                pendingStream.queuedBytes.addAndGet(-payloadSize.toLong())
                cancelPendingStream(st, id, "p2p_stream_buffer_overflow")
                return
            }
            if (pendingStream.channel.trySend(payload).isFailure) {
                pendingStream.queuedBytes.addAndGet(-payloadSize.toLong())
                cancelPendingStream(st, id, "p2p_stream_controller_error")
                return
            }
            // Credit is returned after the downstream consumer accepts the chunk.
            return
        }

        val pendingChunk = st.pendingChunks[id]
        if (pendingChunk != null) {
            pendingChunk.builder.write(payload)
        }
    }

    private fun onChannelMessage(st: ChannelState, m: Map<String, Any?>) {
        val prefix = st.prefix
        val type = m["type"]?.toString().orEmpty()

        if (type == "$prefix:ready") {
            Log.i("P2pRtc", "P2P|channel ready channel=${st.channel.name} sidLen=${sessionId.trim().length}")
            st.lastPongAtMs = android.os.SystemClock.elapsedRealtime()
            if (!st.ready.isCompleted) st.ready.complete(Unit)
            return
        }

        if (type == "$prefix:ping") {
            scope.launch(Dispatchers.IO) {
                runCatching {
                    if (st.dc.state() == DataChannel.State.OPEN) {
                        sendControl(st, P2pControlBinary.ControlType.PONG, mapOf("ts" to android.os.SystemClock.elapsedRealtime()))
                    }
                }
            }
            return
        }

        if (type == "$prefix:pong") {
            st.lastPongAtMs = android.os.SystemClock.elapsedRealtime()
            return
        }

        if (type == "$prefix:ws:open:ok") {
            val id = m["id"]?.toString().orEmpty()
            if (id.isEmpty()) return
            st.wsTunnels[id]?.handleOpenOk()
            return
        }

        if (type == "$prefix:ws:open:error") {
            val id = m["id"]?.toString().orEmpty()
            if (id.isEmpty()) return
            val err = m["error"]?.toString().orEmpty().ifEmpty { "open_failed" }
            st.wsTunnels.remove(id)?.handleOpenError(err)
            return
        }

        if (type == "$prefix:ws:message") {
            val id = m["id"]?.toString().orEmpty()
            if (id.isEmpty()) return
            val data = m["data"]?.toString().orEmpty()
            st.wsTunnels[id]?.handleMessage(data)
            return
        }

        if (type == "$prefix:ws:error") {
            val id = m["id"]?.toString().orEmpty()
            if (id.isEmpty()) return
            val err = m["error"]?.toString().orEmpty().ifEmpty { "ws_error" }
            st.wsTunnels.remove(id)?.handleRemoteError(err)
            return
        }

        if (type == "$prefix:ws:close") {
            val id = m["id"]?.toString().orEmpty()
            if (id.isEmpty()) return
            val parsed = m["code"]?.let { parseIntFromJson(it, -1) }
            val code = if (parsed != null && parsed >= 0) parsed else null
            val reason = m["reason"]?.toString()
            st.wsTunnels.remove(id)?.handleRemoteClose(code, reason)
            return
        }

        if (type == "$prefix:res:begin") {
            val id = m["id"]?.toString().orEmpty()
            if (id.isEmpty()) return

            val pendingStream = st.pendingStreams[id]
            if (pendingStream != null) {
                val status = parseIntFromJson(m["status"], 500)
                val headers = parseHeadersLowercase(m["headers"])
                if (pendingStream.diagnostic) P2pSeekDiagnostics.log(
                    "rtc_headers id=$id ageMs=${P2pSeekDiagnostics.now() - pendingStream.startedAtMs} status=$status " +
                        "contentRange=${P2pSeekDiagnostics.header(headers["content-range"])} length=${P2pSeekDiagnostics.header(headers["content-length"])} " +
                        "acceptRanges=${P2pSeekDiagnostics.header(headers["accept-ranges"])}",
                )
                if (!pendingStream.start.isCompleted) pendingStream.start.complete(StreamStart(status, headers))
                return
            }

            val c = st.pending[id] ?: return
            if (c.isCompleted) return
            val status = parseIntFromJson(m["status"], 500)
            val headers = parseHeadersLowercase(m["headers"])
            val length = parseIntFromJson(m["length"], 0)
            st.pendingChunks[id] = PendingChunk(
                completer = c,
                status = status,
                headers = headers,
                builder = ByteArrayOutputStream(maxOf(length, 0)),
            )
            return
        }

        if (type == "$prefix:res:end") {
            val id = m["id"]?.toString().orEmpty()
            if (id.isEmpty()) return

            val pendingStream = st.pendingStreams.remove(id)
            if (pendingStream != null) {
                if (pendingStream.diagnostic) P2pSeekDiagnostics.log(
                    "rtc_end id=$id ageMs=${P2pSeekDiagnostics.now() - pendingStream.startedAtMs} received=${pendingStream.receivedBytes.get()}",
                )
                if (!pendingStream.start.isCompleted) {
                    pendingStream.start.complete(StreamStart(200, emptyMap()))
                }
                pendingStream.channel.close()
                return
            }

            val pendingChunk = st.pendingChunks.remove(id) ?: return
            st.pending.remove(id)
            if (pendingChunk.completer.isCompleted) return
            val encoded = pendingChunk.builder.toByteArray()
            scope.launch {
                pendingChunk.completer.complete(P2pApiResponse(pendingChunk.status, pendingChunk.headers, encoded))
            }
            return
        }
    }

    private fun parseHeadersLowercase(raw: Any?): Map<String, String> {
        if (raw !is Map<*, *>) return emptyMap()
        val out = mutableMapOf<String, String>()
        raw.forEach { (k, v) ->
            val key = k?.toString()?.trim().orEmpty()
            if (key.isEmpty()) return@forEach
            out[key.lowercase()] = v?.toString().orEmpty()
        }
        return out
    }

    private fun sendCancelAsync(st: ChannelState, id: String) {
        scope.launch(Dispatchers.IO) {
            runCatching {
                if (st.dc.state() == DataChannel.State.OPEN) {
                    sendControl(st, P2pControlBinary.ControlType.CANCEL, mapOf("id" to id))
                }
            }
        }
    }

    private fun cancelPendingStream(st: ChannelState, id: String, error: String) {
        val pst = st.pendingStreams.remove(id) ?: return
        Log.w("P2pRtc", "cancelPendingStream: channel=${st.prefix} id=$id error=$error")
        if (!pst.start.isCompleted) pst.start.completeExceptionally(IllegalStateException(error))
        pst.channel.cancel(CancellationException(error))
        // This can be called by the WebRTC message callback.
        sendCancelAsync(st, id)
    }

    /** API/file 有在途请求时视为高优先级竞争（与 Flutter 一致）。 */
    private fun hasHighPriorityContention(): Boolean {
        val api = channels[P2pRtcChannel.Api]
        if (api != null && (api.pending.isNotEmpty() || api.pendingChunks.isNotEmpty() || api.pendingStreams.isNotEmpty())) return true
        val file = channels[P2pRtcChannel.File]
        if (file != null && (file.pending.isNotEmpty() || file.pendingChunks.isNotEmpty() || file.pendingStreams.isNotEmpty())) return true
        return false
    }

    private fun hasVideoPriorityContentionFor(channel: P2pRtcChannel): Boolean {
        if (channel != P2pRtcChannel.Download && channel != P2pRtcChannel.Upload) return false
        val video = channels[P2pRtcChannel.Video] ?: return false
        return video.pendingStreams.isNotEmpty()
    }

    /** 与 Flutter `_ackFlushTiming` 对齐：返回 (立即发送阈值, 延迟发送毫秒)。 */
    private fun ackFlushTiming(channel: P2pRtcChannel): Pair<Long, Long> {
        val hp = hasHighPriorityContention()
        return when (channel) {
            P2pRtcChannel.Api -> 96L * 1024 to 15L
            P2pRtcChannel.File -> if (hp) 80L * 1024 to 18L else 192L * 1024 to 45L
            P2pRtcChannel.Video -> if (hp) 24L * 1024 to 12L else 64L * 1024 to 24L
            P2pRtcChannel.Download -> {
                val vp = hasVideoPriorityContentionFor(channel)
                when {
                    hp -> 32L * 1024 to 10L
                    vp -> 128L * 1024 to 36L
                    else -> 64L * 1024 to 12L
                }
            }
            P2pRtcChannel.Upload -> {
                val vp = hasVideoPriorityContentionFor(channel)
                when {
                    hp -> 8L * 1024 to 8L
                    vp -> 12L * 1024 to 10L
                    else -> 24L * 1024 to 18L
                }
            }
        }
    }

    private fun scheduleStreamAck(st: ChannelState, id: String, delta: Int, sst: PendingStream) {
        if (delta <= 0) return
        sst.ackPendingBytes.addAndGet(delta.toLong())
        ensureStreamAckFlushScheduled(st, id, sst)
    }

    private fun ensureStreamAckFlushScheduled(st: ChannelState, id: String, sst: PendingStream) {
        if (!sst.ackScheduled.compareAndSet(false, true)) return
        val (immediateThreshold, delayMs) = ackFlushTiming(st.channel)
        val immediate = st.channel != P2pRtcChannel.Download && sst.ackPendingBytes.get() >= immediateThreshold
        scope.launch(Dispatchers.IO) {
            var credit = 0L
            try {
                if (!immediate) delay(delayMs)
                if (st.pendingStreams[id] !== sst) return@launch
                credit = sst.ackPendingBytes.getAndSet(0)
                if (credit > 0) {
                    sendControl(st, P2pControlBinary.ControlType.ACK, mapOf("id" to id, "delta" to credit))
                    credit = 0L
                }
            } catch (e: Exception) {
                Log.w("P2pRtc", "stream ACK send failed: ${e.message}")
            } finally {
                if (credit > 0) sst.ackPendingBytes.addAndGet(credit)
                sst.ackScheduled.set(false)
                if (st.pendingStreams[id] === sst && sst.ackPendingBytes.get() > 0) {
                    ensureStreamAckFlushScheduled(st, id, sst)
                }
            }
        }
    }


    private fun flushDetachedStreamAck(st: ChannelState, id: String, sst: PendingStream) {
        val credit = sst.ackPendingBytes.getAndSet(0)
        if (credit <= 0) return
        scope.launch(Dispatchers.IO) {
            runCatching {
                if (st.dc.state() == DataChannel.State.OPEN) {
                    sendControl(st, P2pControlBinary.ControlType.ACK, mapOf("id" to id, "delta" to credit))
                }
            }.onFailure { Log.w("P2pRtc", "detached stream ACK send failed: ${it.message}") }
        }
    }

    private suspend fun getStatsReport(pc: PeerConnection): RTCStatsReport {
        val deferred = CompletableDeferred<RTCStatsReport>()
        pc.getStats { report ->
            deferred.complete(report)
        }
        return deferred.await()
    }

    private data class StreamStart(val status: Int, val headers: Map<String, String>)

    private data class PendingChunk(
        val completer: CompletableDeferred<P2pApiResponse>,
        val status: Int,
        val headers: Map<String, String>,
        val builder: ByteArrayOutputStream,
    )

    private class PendingStream(
        val channel: Channel<ByteArray>,
        val start: CompletableDeferred<StreamStart>,
        val diagnostic: Boolean,
        val startedAtMs: Long,
    ) {
        val receivedBytes = AtomicLong(0)
        val queuedBytes = AtomicLong(0)
        val ackPendingBytes = AtomicLong(0)
        val ackScheduled = AtomicBoolean(false)
    }

    private class ChannelState(
        val channel: P2pRtcChannel,
        val prefix: String,
        val dc: DataChannel,
        val ready: CompletableDeferred<Unit>,
    ) {
        val pending: MutableMap<String, CompletableDeferred<P2pApiResponse>> = ConcurrentHashMap()
        val pendingChunks: MutableMap<String, PendingChunk> = ConcurrentHashMap()
        val pendingStreams: MutableMap<String, PendingStream> = ConcurrentHashMap()
        val wsTunnels: MutableMap<String, P2pWsTunnel> = ConcurrentHashMap()

        @Volatile var lastPongAtMs: Long = 0
        val pingSending = AtomicBoolean(false)
        @Volatile var cachedChunkId: String? = null
        @Volatile var cachedChunkIdBytes: ByteArray? = null

        var txPackets: Long = 0
        var txBytes: Long = 0
        var rxPackets: Long = 0
        var rxBytes: Long = 0
        var txBinaryPackets: Long = 0
        var txBinaryBytes: Long = 0
        var txTextPackets: Long = 0
        var txTextBytes: Long = 0
        var rxBinaryPackets: Long = 0
        var rxBinaryBytes: Long = 0
        var rxTextPackets: Long = 0
        var rxTextBytes: Long = 0
        var lastTxAtMs: Long = 0
        var lastRxAtMs: Long = 0

        fun failAll(error: Throwable) {
            pending.values.forEach { if (!it.isCompleted) it.completeExceptionally(error) }
            pending.clear()
            pendingChunks.clear()
            pendingStreams.values.forEach { pst ->
                if (!pst.start.isCompleted) pst.start.completeExceptionally(error)
                pst.channel.cancel(CancellationException("p2p_closed").also { it.initCause(error) })
            }
            pendingStreams.clear()
            wsTunnels.values.forEach { it.handleRemoteClose(1001, "p2p_closed") }
            wsTunnels.clear()
        }
    }
}
