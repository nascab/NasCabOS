package com.nascabos.tv.core.api.p2p

import android.content.Context
import android.net.ConnectivityManager
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.util.Log
import com.google.gson.Gson
import com.google.gson.reflect.TypeToken
import com.nascabos.tv.core.api.ApiConfig
import com.nascabos.tv.core.api.ApiController
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.async
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import okhttp3.Call
import okhttp3.Callback
import okhttp3.Dns
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import java.io.IOException
import java.net.Inet4Address
import java.util.Random
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

enum class P2pIcePreference { Auto, DirectOnly, RelayOnly }

enum class P2pTransportKind { Unknown, Direct, Relay }

private class ConnectCancelledException : Exception("p2p_connect_cancelled")

class P2pManager(
    private val appContext: Context,
    private val gson: Gson = Gson(),
) {
    /** 中继连接成功后回调（用于触发升级检测等），由外部设置。 */
    var onRelayConnected: (() -> Unit)? = null
    private val scope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val connectMutex = Mutex()

    private val httpClient: OkHttpClient by lazy { buildSignalClient() }

    private var ws: WebSocket? = null
    private val wsStateLock = Any()

    /** WS 回调代次：每次建连/清理递增，旧 WS 的迟到回调据此直接忽略。 */
    @Volatile
    private var wsSeq: Int = 0
    private var wsReady: CompletableDeferred<Unit>? = null
    private var heartbeatJob: Job? = null

    private var pairCode: String = ""
    private var sessionId: String = ""
    private var iceServers: List<Map<String, Any?>> = emptyList()
    private var rtc: P2pRtcClient? = null

    /** 取消令牌：断开或直连竞速胜出时递增，作废在途建连尝试。 */
    private val connectCancelEpoch = AtomicInteger(0)

    /** 活跃连接代次标识：用于按连接身份清理（避免误清新连接）。 */
    private val connectionSeq = AtomicInteger(0)
    @Volatile
    private var activeConnectionId: Int = 0

    /** 服务器/配对码意图代次：切换服务器时递增，作废旧服务器的升级探测与重连。 */
    private val serverEpoch = AtomicInteger(0)

    /** 顶层建连意图代次：每次用户主动的 connectByPairCode 递增，用于让延后的放弃/清理任务失效。 */
    private val connectIntentSeq = AtomicInteger(0)

    /** 当前目标已被切换为非 P2P（直连/清空）：阻止后台任务重新启动旧 P2P，直到显式发起新的 P2P 建连。 */
    @Volatile
    private var nonP2pAbandoned: Boolean = false

    /** 请求引用计数锁：用于连接切换前确认旧 RTC 已排空（无在途请求），并原子切换 rtc 字段。 */
    private val trafficLock = Any()
    private var inFlightRequests: Int = 0

    // Only applies to the RTC connection on which the video channel timed out.
    @Volatile
    private var videoApiFallback: Pair<P2pRtcClient, Long>? = null

    // 关键流程日志不依赖 debuggable：用于定位 P2P 无法连接问题（logcat 过滤 P2pManager/P2P|）
    private fun logKey(msg: String) {
        Log.i("P2pManager", "P2P|$msg")
    }

    private fun logKeyError(msg: String, e: Throwable? = null) {
        if (e != null) Log.e("P2pManager", "P2P|$msg err=$e", e) else Log.e("P2pManager", "P2P|$msg")
    }

    private fun maskPair(code: String): String =
        if (code.length <= 2) "*".repeat(code.length) else code.take(1) + "***" + code.takeLast(1)

    @Volatile
    private var prewarmIceServers: List<Map<String, Any?>>? = null
    @Volatile
    private var prewarmIceMatched: Boolean = false
    @Volatile
    private var prewarmAborted: Boolean = false

    @Volatile
    var isReady: Boolean = false
        private set

    @Volatile
    var lastConnectError: Throwable? = null
        private set

    /** 调用方/用户意图的 ICE 偏好（如 Auto）：自动回退中继时保持不变，用于后续直连升级判断。 */
    @Volatile
    var requestedIcePreference: P2pIcePreference = P2pIcePreference.Auto
        private set

    /** 本次实际连接策略（自动回退中继时会变为 RelayOnly）。 */
    @Volatile
    var icePreference: P2pIcePreference = P2pIcePreference.Auto
        private set

    @Volatile
    var activeIcePreference: P2pIcePreference = P2pIcePreference.Auto
        private set

    @Volatile
    var transportKind: P2pTransportKind = P2pTransportKind.Unknown
        private set

    @Volatile
    var relayAddress: String = ""
        private set

    private var reconnectAttempts: Int = 0
    @Volatile
    private var allowReconnect: Boolean = false
    private var reconnectJob: Job? = null
    private var nextConnectAllowedAtMs: Long = 0L
    private val jitterRandom = Random()

    @Volatile
    private var lastPongAtMs: Long = 0L

    private var connectivityCallback: ConnectivityManager.NetworkCallback? = null
    private var autoSwitchInProgress: Boolean = false
    private var lastAutoSwitchAttemptAtMs: Long = 0
    private var lastAutoSwitchProbeAtMs: Long = 0
    private var autoSwitchDebounceJob: Job? = null
    private var autoSwitchProbeJob: Job? = null
    private var autoSwitchRetryJob: Job? = null
    private var autoSwitchRetryCount: Int = 0

    fun currentCancelEpoch(): Int = connectCancelEpoch.get()

    /** 当前活跃 P2P 连接的代次标识；无连接返回 0。 */
    fun currentConnectionId(): Int = activeConnectionId

    /** 递增取消令牌，使在途建连尝试在下一个检查点中止并清理（用于直连竞速胜出等场景）。 */
    fun cancelPendingConnect() {
        connectCancelEpoch.incrementAndGet()
        // 唤醒正在等待 session:ready 的建连，使其立即走取消清理路径
        synchronized(wsStateLock) {
            wsReady?.completeExceptionally(ConnectCancelledException())
        }
    }

    /** 仅当指定连接仍是当前活跃连接时才断开，避免误清后续建立的新连接。 */
    suspend fun disconnectIfConnectionId(connectionId: Int) {
        if (connectionId <= 0) return
        connectMutex.withLock {
            if (isReady && activeConnectionId == connectionId) {
                connectCancelEpoch.incrementAndGet()
                cleanup(disableReconnect = true)
            }
        }
    }

    suspend fun connectByPairCode(
        code: String,
        preference: P2pIcePreference = P2pIcePreference.Auto,
        resetReconnectAttempts: Boolean = true,
    ): Int {
        return connectByPairCodeInternal(
            code = code,
            preference = preference,
            resetReconnectAttempts = resetReconnectAttempts,
            userInitiated = true,
        )
    }

    /** 后台建连（ensureConnected/forceReconnect）：不提升意图代次，锁内校验原始意图代次，避免复活已作废的旧 P2P。 */
    private suspend fun connectByPairCodeBackground(
        code: String,
        preference: P2pIcePreference,
        resetReconnectAttempts: Boolean,
    ): Int {
        return connectByPairCodeInternal(
            code = code,
            preference = preference,
            resetReconnectAttempts = resetReconnectAttempts,
            userInitiated = false,
        )
    }

    private suspend fun connectByPairCodeInternal(
        code: String,
        preference: P2pIcePreference,
        resetReconnectAttempts: Boolean,
        userInitiated: Boolean,
    ): Int {
        val trimmed = code.trim()
        val intentAtStart: Int
        val serverEpochAtStart: Int
        val cancelEpochAtStart: Int
        val storedPairAtStart: String
        logKey(
            "connect start pair='${maskPair(trimmed)}' pref=$preference userInitiated=$userInitiated " +
                "ready=$isReady nonP2pAbandoned=$nonP2pAbandoned intent=${connectIntentSeq.get()} " +
                "serverEpoch=${serverEpoch.get()} cancelEpoch=${connectCancelEpoch.get()}",
        )
        if (userInitiated) {
            // 显式建连意图：重新允许 P2P，并让之前延后的放弃清理任务失效
            nonP2pAbandoned = false
            connectIntentSeq.incrementAndGet()
            // 切换服务器/配对码：在等待连接锁前就作废旧服务器的升级探测与重连意图
            if (trimmed.isNotEmpty() && pairCode.isNotEmpty() && pairCode != trimmed) {
                invalidateServerIntents()
            }
            intentAtStart = connectIntentSeq.get()
            serverEpochAtStart = serverEpoch.get()
            cancelEpochAtStart = connectCancelEpoch.get()
            storedPairAtStart = pairCode.trim()
        } else {
            intentAtStart = connectIntentSeq.get()
            serverEpochAtStart = serverEpoch.get()
            cancelEpochAtStart = connectCancelEpoch.get()
            storedPairAtStart = pairCode.trim()
            // 锁外快速拒绝明显已作废的后台任务
            if (isIntentInvalid(trimmed, intentAtStart, serverEpochAtStart, cancelEpochAtStart, storedPairAtStart, userInitiated)) return -1
        }
        return connectMutex.withLock {
            // 等待锁期间可能已切换直连/断开/更换服务器：锁内再次校验意图代次与取消令牌
            if (isIntentInvalid(trimmed, intentAtStart, serverEpochAtStart, cancelEpochAtStart, storedPairAtStart, userInitiated)) {
                logKey(
                    "connect aborted inside lock userInitiated=$userInitiated nonP2pAbandoned=$nonP2pAbandoned " +
                        "intent=${connectIntentSeq.get()} (start=$intentAtStart) " +
                        "serverEpoch=${serverEpoch.get()} (start=$serverEpochAtStart) " +
                        "cancelEpoch=${connectCancelEpoch.get()} (start=$cancelEpochAtStart) " +
                        "pairNow='${maskPair(pairCode.trim())}' (start='${maskPair(storedPairAtStart)}')",
                )
                if (userInitiated) throw ConnectCancelledException()
                return@withLock -1
            }
            connectByPairCodeLocked(
                code = code,
                preference = preference,
                resetReconnectAttempts = resetReconnectAttempts,
                allowRelayFallback = true,
            )
        }
    }

    private fun isIntentInvalid(
        trimmedCode: String,
        intentAtStart: Int,
        serverEpochAtStart: Int,
        cancelEpochAtStart: Int,
        storedPairAtStart: String,
        userInitiated: Boolean,
    ): Boolean {
        if (nonP2pAbandoned ||
            intentAtStart != connectIntentSeq.get() ||
            serverEpochAtStart != serverEpoch.get() ||
            cancelEpochAtStart != connectCancelEpoch.get()
        ) {
            return true
        }
        val currentPair = pairCode.trim()
        return if (storedPairAtStart.isNotEmpty()) {
            currentPair != storedPairAtStart
        } else {
            // 首次建连前 pairCode 为空：后台任务要求配对码仍等于目标码
            !userInitiated && currentPair != trimmedCode
        }
    }

    private fun invalidateServerIntents() {
        serverEpoch.incrementAndGet()
        autoSwitchProbeJob?.cancel()
        autoSwitchProbeJob = null
        autoSwitchDebounceJob?.cancel()
        autoSwitchDebounceJob = null
        cancelAutoSwitchRetry(resetCount = true)
        reconnectJob?.cancel()
        reconnectJob = null
    }

    private fun cancelAutoSwitchRetry(resetCount: Boolean = false) {
        autoSwitchRetryJob?.cancel()
        autoSwitchRetryJob = null
        if (resetCount) autoSwitchRetryCount = 0
    }

    /** 切换至 HTTP 直连或清空服务器地址时统一调用：同步作废意图，再在连接锁内按代次清理资源。 */
    fun abandonForNonP2pTarget() {
        nonP2pAbandoned = true
        connectCancelEpoch.incrementAndGet()
        serverEpoch.incrementAndGet()
        val abandonSeq = connectIntentSeq.incrementAndGet()
        allowReconnect = false
        synchronized(wsStateLock) {
            wsReady?.completeExceptionally(ConnectCancelledException())
        }
        autoSwitchProbeJob?.cancel()
        autoSwitchProbeJob = null
        autoSwitchDebounceJob?.cancel()
        autoSwitchDebounceJob = null
        cancelAutoSwitchRetry(resetCount = true)
        reconnectJob?.cancel()
        reconnectJob = null
        scope.launch {
            connectMutex.withLock {
                // 若期间已有新的建连意图，不再清理，交由新连接自己的清理/建连流程处理
                if (abandonSeq == connectIntentSeq.get()) {
                    cleanup(disableReconnect = true)
                }
            }
        }
    }

    private suspend fun connectByPairCodeLocked(
        code: String,
        preference: P2pIcePreference,
        resetReconnectAttempts: Boolean,
        allowRelayFallback: Boolean,
        requestedPreference: P2pIcePreference = preference,
        skipReuse: Boolean = false,
    ): Int {
        val trimmed = code.trim()
        if (trimmed.isEmpty()) throw IllegalArgumentException("pair_code_empty")

        val epoch = connectCancelEpoch.get()

        // 切换服务器/配对码（含等待锁期间发生的切换）：再次递增服务器意图代次，覆盖锁外窗口
        if (pairCode.isNotEmpty() && pairCode != trimmed) {
            invalidateServerIntents()
        }

        if (resetReconnectAttempts) {
            reconnectAttempts = 0
            reconnectJob?.cancel()
            reconnectJob = null
            nextConnectAllowedAtMs = 0L
            lastAutoSwitchAttemptAtMs = 0
            lastAutoSwitchProbeAtMs = 0
        }

        val sameIntent = requestedIcePreference == requestedPreference

        // 按用户意图与连接健康度判断复用：Auto 回退到中继后再次请求 Auto 时沿用现有中继连接，不重建；
        // 探测类内部调用通过 skipReuse 绕过复用
        if (!skipReuse &&
            isReady &&
            pairCode == trimmed &&
            sameIntent &&
            (activeIcePreference == preference || requestedPreference == P2pIcePreference.Auto) &&
            rtc?.isHealthy() == true
        ) {
            // 复用已有连接：本次操作没有创建新资源，所有权标识返回 0
            logKey("connect reuse existing connId=$activeConnectionId transport=$transportKind actual=$activeIcePreference")
            return 0
        }

        requestedIcePreference = requestedPreference
        icePreference = preference
        transportKind = when (preference) {
            P2pIcePreference.RelayOnly -> P2pTransportKind.Relay
            P2pIcePreference.DirectOnly -> P2pTransportKind.Direct
            else -> P2pTransportKind.Unknown
        }

        allowReconnect = true
        pairCode = trimmed

        try {
            logKey("connect locked start pair='${maskPair(trimmed)}' pref=$preference requested=$requestedPreference allowRelayFallback=$allowRelayFallback")
            cleanup(disableReconnect = false)

            val created = try {
                createSession(trimmed)
            } catch (e: CancellationException) {
                if (!currentCoroutineContext().isActive) throw e
                val err = IllegalStateException("p2p_session_create_timeout")
                logKeyError("createSession timeout", e)
                finishConnectFailure(err)
                throw err
            } catch (e: Exception) {
                ensureNotCancelled(epoch)
                logKeyError("createSession failed", e)
                finishConnectFailure(e)
                throw e
            }
            ensureNotCancelled(epoch)
            val wsUrl = created.wsUrl
            val sid = created.sessionId
            if (wsUrl.isBlank() || sid.isBlank()) {
                val err = IllegalStateException("pair_session_invalid")
                logKeyError("createSession invalid response wsUrlEmpty=${wsUrl.isBlank()} sidEmpty=${sid.isBlank()}")
                finishConnectFailure(err)
                throw err
            }
            logKey("createSession ok wsHost=${runCatching { android.net.Uri.parse(wsUrl).host }.getOrNull()} sidLen=${sid.length} iceCount=${created.iceServers.size}")

            sessionId = sid
            isReady = false
            val readyDeferred = CompletableDeferred<Unit>()

            val policy = iceTransportPolicyFor(preference)
            val factory = P2pWebRtc.getFactory(appContext)

            // 预热：session/create 响应已带 iceServers，立即创建 PC 并提前 start（ICE gather 与 WS 建连并行），
            // offer 等 session:ready 放行后再发，与 Flutter 对齐
            val prewarmIce =
                created.iceServers.takeIf { it.isNotEmpty() }?.let { raw ->
                    runCatching { applyIcePreference(raw, preference) }.getOrNull()
                }
            // 预热 ICE 在 openWs 前登记：即使 session:ready 早到也能做一致性校验
            prewarmIceServers = prewarmIce
            prewarmIceMatched = false
            prewarmAborted = false

            logKey("openWs prewarmIceCount=${prewarmIce?.size ?: -1} policy=$policy")
            val socket = openWs(wsUrl, readyDeferred)
            logKey("openWs requested wsSeq=$wsSeq")
            startHeartbeat()

            var prewarmClient: P2pRtcClient? = null
            var prewarmStart: Deferred<Result<Unit>>? = null
            if (prewarmIce != null && !prewarmAborted) {
                try {
                    var prewarmRef: P2pRtcClient? = null
                    val client = P2pRtcClient(
                        sessionId = sid,
                        iceServers = prewarmIce,
                        iceTransportPolicy = policy,
                        directOnly = preference == P2pIcePreference.DirectOnly,
                        // 信令绑定本次连接的 WS 实例，避免旧 RTC 的迟到候选发到新连接上
                        sendWsJson = { payload -> sendOnSocket(socket, payload) },
                        factory = factory,
                        gson = gson,
                        onRtcConnectionLost = { handleRtcConnectionLost(prewarmRef) },
                    )
                    prewarmRef = client
                    relayAddress = extractTurnServerAddress(prewarmIce)
                    rtc = client
                    prewarmClient = client
                    prewarmStart = scope.async {
                        runCatching { client.start(wantedChannels = MAIN_CHANNELS, readySignal = readyDeferred) }
                    }
                } catch (e: Exception) {
                    logKeyError("prewarm RTC init failed, fallback to post-ready connect", e)
                    prewarmIceServers = null
                    prewarmIceMatched = false
                    if (rtc === prewarmClient) rtc = null
                    runCatching { prewarmClient?.close() }
                    prewarmClient = null
                    prewarmStart = null
                }
            }

            try {
                logKey("wait session:ready seq=$wsSeq prewarm=$prewarmIceMatched")
                withTimeout(20_000) { readyDeferred.await() }
                logKey("session:ready received seq=$wsSeq prewarmMatched=$prewarmIceMatched iceCount=${iceServers.size}")
            } catch (e: Exception) {
                // 外部取消（协程被取消）：交给外层 CancellationException 清理，不调度重连
                if (e is CancellationException) {
                    if (!currentCoroutineContext().isActive) {
                        logKey("wait session:ready coroutine cancelled")
                        throw e
                    }
                    // 内部 withTimeout 超时：转成普通异常，避免被外层/调用方当作协程取消处理
                    val err = IllegalStateException("p2p_ws_ready_timeout")
                    logKeyError("wait session:ready timeout seq=$wsSeq", e)
                    ensureNotCancelled(epoch)
                    finishConnectFailure(err)
                    throw err
                }
                logKeyError("wait session:ready failed seq=$wsSeq", e)
                ensureNotCancelled(epoch)
                finishConnectFailure(e)
                throw e
            }

            ensureNotCancelled(epoch)

            val usePrewarm = prewarmClient != null && prewarmStart != null && prewarmIceMatched && !prewarmAborted
            logKey("rtc start usePrewarm=$usePrewarm prewarmClient=${prewarmClient != null} aborted=$prewarmAborted")
            try {
                if (usePrewarm) {
                    relayAddress = extractTurnServerAddress(iceServers)
                    withTimeout(10_000) { prewarmStart!!.await().getOrThrow() }
                } else {
                    // 预热不可用/不一致：先同步废弃预热（阻止其发 offer），再退回 ready 后建连路径
                    if (prewarmClient != null) {
                        if (rtc === prewarmClient) rtc = null
                        prewarmClient.abortPrewarm()
                        prewarmStart?.cancel()
                        runCatching { prewarmClient.close() }
                    }
                    prewarmIceServers = null
                    var clientRef: P2pRtcClient? = null
                    val client = P2pRtcClient(
                        sessionId = sessionId,
                        iceServers = iceServers,
                        iceTransportPolicy = policy,
                        directOnly = preference == P2pIcePreference.DirectOnly,
                        sendWsJson = { payload -> sendOnSocket(socket, payload) },
                        factory = factory,
                        gson = gson,
                        onRtcConnectionLost = { handleRtcConnectionLost(clientRef) },
                    )
                    clientRef = client
                    relayAddress = extractTurnServerAddress(iceServers)
                    rtc = client
                    withTimeout(10_000) { client.start(wantedChannels = MAIN_CHANNELS) }
                }
                logKey("rtc start success transportPending=true iceCount=${iceServers.size}")
            } catch (e: ConnectCancelledException) {
                logKey("rtc start cancelled by ConnectCancelledException")
                throw e
            } catch (e: Exception) {
                if (e is CancellationException && !currentCoroutineContext().isActive) throw e
                logKeyError("rtc start failed pref=$icePreference allowRelayFallback=$allowRelayFallback", e)
                prewarmStart?.cancel()
                lastConnectError = e
                ensureNotCancelled(epoch)
                if (allowRelayFallback && icePreference == P2pIcePreference.Auto) {
                    // auto 打洞失败：立即以 relayOnly 回退重连一次，避免等退避后再重来一轮；
                    // 保留用户 Auto 意图（requestedIcePreference），回退后仍可做直连升级探测
                    cleanup(disableReconnect = false)
                    icePreference = P2pIcePreference.RelayOnly
                    transportKind = P2pTransportKind.Relay
                    relayAddress = ""
                    logKey("auto connect failed, fallback RelayOnly pair='${maskPair(trimmed)}'")
                    return connectByPairCodeLocked(
                        code = trimmed,
                        preference = P2pIcePreference.RelayOnly,
                        resetReconnectAttempts = resetReconnectAttempts,
                        allowRelayFallback = false,
                        requestedPreference = requestedIcePreference,
                    )
                }
                finishConnectFailure(e)
                throw IllegalStateException("p2p_rtc_init_failed_$e")
            }

            ensureNotCancelled(epoch)

            isReady = true
            activeConnectionId = connectionSeq.incrementAndGet()
            activeIcePreference = icePreference
            lastConnectError = null
            prewarmIceServers = null
            startAutoSwitchMonitor()
            logKey(
                "connect success connId=$activeConnectionId pair='${maskPair(trimmed)}' " +
                    "requested=$requestedIcePreference actual=$activeIcePreference transport=$transportKind iceCount=${iceServers.size}",
            )

            val connectedRtc = rtc
            if (connectedRtc != null) {
                scheduleTransportKindDetection(connectedRtc)
            }
            // 本次建连新建的连接所有权标识，供调用方取消时只清理自己创建的资源
            return activeConnectionId
        } catch (e: ConnectCancelledException) {
            logKey("connect cancelled (ConnectCancelledException), cleaning up")
            prewarmIceServers = null
            cleanup(disableReconnect = true)
            throw e
        } catch (e: CancellationException) {
            prewarmIceServers = null
            val isInternalTimeout =
                e is TimeoutCancellationException || e.cause is TimeoutCancellationException
            if (isInternalTimeout) {
                // 调用方 withTimeout 导致的建连超时：保留配对码与重连能力，按网络失败继续重试
                logKeyError("connect timeout, keep reconnect enabled", e)
                finishConnectFailure(IllegalStateException("p2p_connect_timeout", e))
            } else {
                // 结构性取消/主动取消：清理本次连接并停止后台重连
                logKey("connect cancelled, cleanup disableReconnect=true")
                cleanup(disableReconnect = true)
            }
            throw e
        }
    }

    private fun ensureNotCancelled(epoch: Int) {
        if (epoch != connectCancelEpoch.get()) throw ConnectCancelledException()
    }

    /** 统一失败收尾：记录错误、清理本次尝试资源并按错误类型调度重连（410 由 scheduleReconnect 内部停止）。 */
    private fun finishConnectFailure(e: Throwable) {
        logKeyError("connect failure mapped=${formatConnectError(e)}", e)
        lastConnectError = e
        cleanup(disableReconnect = false)
        scheduleReconnect()
    }

    /** 信令发送绑定到所属 WS 实例：连接被清理/替换后旧 RTC 的迟到信令直接丢弃。 */
    private fun sendOnSocket(socket: WebSocket, payload: Map<String, Any?>) {
        if (ws !== socket) return
        runCatching {
            P2pSignalingBinary.encodeSignaling(payload)?.let { socket.send(ByteString.of(*it)) }
        }
    }

    /** 探测连接的独立信令发送：不依赖当前全局 ws 字段。 */
    private fun sendPayloadToSocket(socket: WebSocket, payload: Map<String, Any?>) {
        runCatching {
            P2pSignalingBinary.encodeSignaling(payload)?.let { socket.send(ByteString.of(*it)) }
        }
    }

    /** 与 Flutter 对齐：连接成功后短轮询 stats 确认实际传输类型；中继确认后延迟触发直连升级探测。 */
    private fun scheduleTransportKindDetection(connectedRtc: P2pRtcClient) {
        scope.launch {
            var type = ""
            for (i in 0 until 8) {
                delay(250)
                if (rtc !== connectedRtc) return@launch
                val stats = runCatching { connectedRtc.getTransportStats() }.getOrNull().orEmpty()
                type = stats["type"]?.trim()?.lowercase().orEmpty()
                if (type.isNotEmpty()) break
            }
            if (rtc !== connectedRtc) return@launch
            logKey("transport detected type='${type.ifEmpty { "unknown" }}'")
            when (type) {
                "relay" -> {
                    transportKind = P2pTransportKind.Relay
                    onRelayConnected?.let { cb ->
                        Handler(Looper.getMainLooper()).post { cb() }
                    }
                    scheduleAutoSwitchProbe(delayMs = 1500, ignoreThrottle = true)
                }
                "host", "srflx", "prflx" -> transportKind = P2pTransportKind.Direct
            }
        }
    }

    /** RTC 断连回调：携带所属 RTC 身份，锁内重新校验后才清理，避免误清已被替换的新连接。 */
    private fun handleRtcConnectionLost(lostRtc: P2pRtcClient?) {
        if (lostRtc == null) return
        scope.launch {
            connectMutex.withLock {
                if (rtc === lostRtc) {
                    cleanup(disableReconnect = false)
                    scheduleReconnect()
                }
            }
        }
    }

    private suspend fun waitReady(timeoutMs: Long) {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (!isReady && System.currentTimeMillis() < deadline) {
            delay(50)
        }
    }

    suspend fun ensureConnected(timeoutMs: Long = 15_000): Boolean {
        if (nonP2pAbandoned) return false
        if (isReady) {
            val existing = rtc
            if (existing != null && existing.isHealthy()) return true
            // 已有连接不健康：在连接锁内按连接身份校验后清理，避免误清其他请求刚建立的新连接
            var healthyUnderLock = false
            connectMutex.withLock {
                if (isReady) {
                    val current = rtc
                    if (current != null && current.isHealthy()) {
                        healthyUnderLock = true
                    } else {
                        val currentId = activeConnectionId
                        if (rtc === current && activeConnectionId == currentId) {
                            cleanup(disableReconnect = false)
                        }
                    }
                }
            }
            if (healthyUnderLock) return true
        }
        val code = pairCode.trim()
        if (code.isEmpty()) return false
        if (reconnectJob != null || System.currentTimeMillis() < nextConnectAllowedAtMs) {
            val nowMs = System.currentTimeMillis()
            val remaining = nextConnectAllowedAtMs - nowMs
            val waitMs =
                when {
                    remaining > 1000 -> 1000L
                    remaining > 0 -> remaining
                    else -> 1000L
                }
            waitReady(waitMs)
            return isReady
        }
        try {
            withTimeout(timeoutMs) {
                connectByPairCodeBackground(
                    code = code,
                    preference = preferredIcePreference(),
                    resetReconnectAttempts = false,
                )
            }
        } catch (_: Exception) {}
        return isReady
    }

    suspend fun forceReconnect(timeoutMs: Long = 15_000): Boolean {
        if (nonP2pAbandoned) return false
        val code = pairCode.trim()
        if (code.isEmpty()) return false
        try {
            withTimeout(timeoutMs) {
                connectByPairCodeBackground(
                    code = code,
                    preference = preferredIcePreference(),
                    resetReconnectAttempts = false,
                )
            }
        } catch (_: Exception) {}
        return isReady
    }

    suspend fun disconnect() {
        connectCancelEpoch.incrementAndGet()
        lastAutoSwitchAttemptAtMs = 0
        lastAutoSwitchProbeAtMs = 0
        connectMutex.withLock {
            cleanup(disableReconnect = true)
        }
    }

    /** 预连接 video 通道，供播放器在 P2P 模式下使用。在打开播放器前调用，避免首包超时。 */
    suspend fun ensureVideoLinkReady(timeoutMs: Long = 15_000): Boolean {
        if (!isReady) {
            val ok = ensureConnected(timeoutMs)
            if (!ok) return false
        }
        val client = rtc ?: return false
        return client.waitChannelOpen(P2pRtcChannel.Video, timeoutMs)
    }

    /**
     * 为一次请求登记引用计数并绑定当前 RTC：连接升级切换时据此判断旧 RTC 是否已排空，
     * 计数归零前不会切换/关闭旧连接；新请求要么在切换前登记（阻止切换），要么在切换后拿到新 RTC。
     */
    private suspend fun <T> withP2pClient(
        channel: P2pRtcChannel,
        timeoutMs: Long = 15_000,
        block: suspend (P2pRtcClient) -> T,
    ): T {
        val client = synchronized(trafficLock) {
            val c = rtc ?: throw IllegalStateException("p2p_not_connected")
            inFlightRequests += 1
            c
        }
        try {
            if (channel != P2pRtcChannel.Api) {
                if (!client.waitChannelOpen(channel, timeoutMs)) {
                    throw IllegalStateException("p2p_dc_not_open")
                }
            }
            return block(client)
        } finally {
            synchronized(trafficLock) {
                if (inFlightRequests > 0) inFlightRequests -= 1
            }
        }
    }

    suspend fun sendRequest(
        uri: android.net.Uri,
        method: String,
        headers: Map<String, String>,
        body: ByteArray,
        timeoutMs: Long = 5_000,
    ): P2pApiResponse {
        val ok = ensureConnected(timeoutMs = 15_000)
        if (!ok) throw IllegalStateException("p2p_not_connected")
        val resolved = P2pChannelUtil.resolve(uri)
        return withP2pClient(resolved.channel) { client ->
            client.sendRequest(resolved.channel, method, resolved.path, headers, body, timeoutMs = timeoutMs)
        }
    }

    suspend fun sendRequestStream(
        uri: android.net.Uri,
        method: String,
        headers: Map<String, String>,
        body: ByteArray,
        timeoutMs: Long = 5 * 60_000L,
    ): P2pApiStreamResponse {
        val ok = ensureConnected(timeoutMs = 15_000)
        if (!ok) throw IllegalStateException("p2p_not_connected")
        val resolved = P2pChannelUtil.resolve(uri)
        if (resolved.channel == P2pRtcChannel.Video) {
            // 视频首请求前若直连升级探测在途，短暂等待结果：视频流开始后有在途请求会阻塞升级提交
            awaitRelayUpgradeBeforeVideo()
        }
        // Keep the RTC pinned until the response body is consumed or cancelled.
        val client = synchronized(trafficLock) {
            val c = rtc ?: throw IllegalStateException("p2p_not_connected")
            inFlightRequests += 1
            c
        }
        val released = AtomicBoolean(false)
        fun release() {
            if (released.compareAndSet(false, true)) {
                synchronized(trafficLock) {
                    if (inFlightRequests > 0) inFlightRequests -= 1
                }
            }
        }
        try {
            val channelWaitAt = P2pSeekDiagnostics.now()
            val canFallback = resolved.channel == P2pRtcChannel.Video &&
                resolved.path.substringBefore('?') == "/api/videoPlayer/rawFile" &&
                method.uppercase() in setOf("GET", "HEAD") && body.isEmpty()
            val fallback = videoApiFallback
            var useApi = canFallback && fallback?.let {
                it.first === client && SystemClock.elapsedRealtime() < it.second
            } == true
            fun markVideoFallback() {
                videoApiFallback = client to (SystemClock.elapsedRealtime() + 60_000L)
                useApi = true
                logKey("video channel unavailable, trying api channel for video")
            }
            if (!useApi && resolved.channel != P2pRtcChannel.Api &&
                !client.waitChannelOpen(resolved.channel, if (canFallback) 3_000 else 15_000)
            ) {
                if (canFallback) {
                    markVideoFallback()
                } else {
                    if (resolved.channel == P2pRtcChannel.Video) P2pSeekDiagnostics.log(
                        "channel_wait_failed channel=video ageMs=${P2pSeekDiagnostics.now() - channelWaitAt}",
                    )
                    throw IllegalStateException("p2p_dc_not_open")
                }
            }
            if (resolved.channel == P2pRtcChannel.Video && P2pSeekDiagnostics.now() - channelWaitAt >= 50L) {
                P2pSeekDiagnostics.log("channel_wait channel=video ageMs=${P2pSeekDiagnostics.now() - channelWaitAt}")
            }
            suspend fun requestOn(channel: P2pRtcChannel): P2pApiStreamResponse =
                client.sendRequestStream(
                    channel = channel,
                    method = method,
                    path = resolved.path,
                    headers = headers,
                    bodyBytes = body,
                    timeoutMs = timeoutMs,
                    startTimeoutMs = if (canFallback && channel == P2pRtcChannel.Video) 7_000L else 15_000L,
                )
            val response = if (useApi) {
                requestOn(P2pRtcChannel.Api)
            } else {
                try {
                    requestOn(resolved.channel)
                } catch (e: IllegalStateException) {
                    if (!canFallback || (e.message != "p2p_dc_error_start_timeout" &&
                            e.message != "p2p_dc_not_open")) throw e
                    markVideoFallback()
                    requestOn(P2pRtcChannel.Api)
                }
            }
            if (resolved.channel == P2pRtcChannel.Video) P2pSeekDiagnostics.log(
                "transport id=${response.requestId} kind=$transportKind",
            )
            fun finish() {
                try {
                    response.cancel()
                } finally {
                    release()
                }
            }
            return response.copy(
                stream = flow {
                    try {
                        response.stream.collect { emit(it) }
                    } finally {
                        finish()
                    }
                },
                cancel = ::finish,
            )
        } catch (e: Throwable) {
            release()
            throw e
        }
    }

    /** 中继连接下，视频请求前短暂等待在途的直连升级探测完成，避免整段播放停留在中继。 */
    private suspend fun awaitRelayUpgradeBeforeVideo() {
        if (!shouldAutoUpgradeRelayToDirect()) return
        val deadline = System.currentTimeMillis() + 2500L
        while (System.currentTimeMillis() < deadline) {
            if (transportKind != P2pTransportKind.Relay) return
            val job = autoSwitchProbeJob
            if (job == null || !job.isActive) return
            delay(25)
        }
        logKey("video start while auto upgrade still probing, continue on relay")
    }

    fun openWebSocketTunnel(uri: android.net.Uri): P2pWsTunnel {
        val resolved = P2pChannelUtil.resolve(uri)
        val client = synchronized(trafficLock) {
            val c = rtc ?: throw IllegalStateException("p2p_not_connected")
            inFlightRequests += 1
            c
        }
        return try {
            client.openWebSocketChannel(
                channel = resolved.channel,
                path = resolved.path,
                onClosed = {
                    synchronized(trafficLock) {
                        if (inFlightRequests > 0) inFlightRequests -= 1
                    }
                },
            )
        } catch (e: Throwable) {
            synchronized(trafficLock) {
                if (inFlightRequests > 0) inFlightRequests -= 1
            }
            throw e
        }
    }

    fun formatConnectError(e: Throwable): String {
        val s = e.toString()
        if (s.contains("pair_code_empty")) return "pair_code_empty"
        if (s.contains("pair_session_http_404")) return "pair_server_unreachable"
        if (s.contains("pair_session_http_")) return "pair_code_invalid"
        if (s.contains("pair_session_invalid")) return "p2p_session_invalid"
        if (s.contains("pair_ws_url_invalid")) return "p2p_ws_url_invalid"
        if (s.contains("p2p_relay_not_available")) return "p2p_relay_not_available"
        if (s.contains("p2p_ws_error") || s.contains("p2p_ws_closed")) return "p2p_channel_failed"
        return s
    }

    private fun preferredIcePreference(): P2pIcePreference {
        return when (ApiController.getDevConnectMode()) {
            ApiController.DevConnectMode.P2pDirect -> P2pIcePreference.DirectOnly
            ApiController.DevConnectMode.P2pRelay -> P2pIcePreference.RelayOnly
            else -> P2pIcePreference.Auto
        }
    }

    private fun iceTransportPolicyFor(pref: P2pIcePreference): String? =
        if (pref == P2pIcePreference.RelayOnly) "relay" else null

    private fun nextReconnectDelaySeconds(attempt: Int, error: Throwable?): Int {
        val s = error?.toString()?.lowercase().orEmpty()
        if (s.contains("pair_session_http_404") || s.contains("pair_session_http_403")) {
            // 信令侧失败（服务器离线/鉴权失败）：15s 起指数退避至 120s 上限
            val exp = min(attempt, 3)
            val base = min(15 * (1 shl exp), 120)
            val jitter = 0.8 + jitterRandom.nextDouble() * 0.4
            return max(15, (base * jitter).roundToInt())
        }
        val exp = min(attempt, 5)
        val base = min(2 * (1 shl exp), 30)
        val jitter = 0.8 + jitterRandom.nextDouble() * 0.4
        return max(1, (base * jitter).roundToInt())
    }

    private fun scheduleReconnect() {
        if (!allowReconnect) {
            logKey("scheduleReconnect skipped allowReconnect=false")
            return
        }
        val code = pairCode.trim()
        if (code.isEmpty()) {
            logKey("scheduleReconnect skipped pairCode empty")
            return
        }
        if (reconnectJob != null) return

        val errText = lastConnectError?.toString()?.lowercase().orEmpty()
        if (errText.contains("pair_session_http_410")) {
            // 会话已被服务端终结：停止后台重试，等待用户手动重连
            logKey("scheduleReconnect stopped: HTTP 410 session terminated")
            allowReconnect = false
            return
        }

        val attempt = reconnectAttempts
        val seconds = nextReconnectDelaySeconds(attempt, lastConnectError)
        logKey("scheduleReconnect attempt=$attempt delay=${seconds}s err='${lastConnectError?.message ?: lastConnectError}'")
        nextConnectAllowedAtMs = System.currentTimeMillis() + seconds * 1000L
        reconnectAttempts = attempt + 1
        val expectedServerEpoch = serverEpoch.get()
        val expectedCode = code

        reconnectJob = scope.launch {
            delay(seconds * 1000L)
            reconnectJob = null
            try {
                val connectedId = connectMutex.withLock {
                    // 获取连接锁后再次校验服务器意图/配对码：切换服务器后旧重连任务直接作废
                    if (!allowReconnect ||
                        expectedServerEpoch != serverEpoch.get() ||
                        pairCode.trim() != expectedCode
                    ) {
                        return@withLock -1
                    }
                    connectByPairCodeLocked(
                        code = expectedCode,
                        preference = preferredIcePreference(),
                        resetReconnectAttempts = false,
                        allowRelayFallback = true,
                    )
                }
                if (connectedId < 0) {
                    logKey("reconnect job skipped: intent/server changed")
                    return@launch
                }
                reconnectAttempts = 0
                nextConnectAllowedAtMs = 0L
                logKey("reconnect success connId=$connectedId")
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                if (allowReconnect &&
                    expectedServerEpoch == serverEpoch.get() &&
                    pairCode.trim() == expectedCode
                ) {
                    scheduleReconnect()
                }
            }
        }
    }

    private fun startHeartbeat() {
        heartbeatJob?.cancel()
        heartbeatJob = scope.launch {
            while (isActive) {
                delay(15_000)
                val nowMs = System.currentTimeMillis()
                if (lastPongAtMs > 0L && nowMs - lastPongAtMs > 45_000L) {
                    if (ApiController.isDebuggable()) {
                        Log.d("P2pManager", "heartbeat: no pong for ${nowMs - lastPongAtMs}ms, scheduling reconnect")
                    }
                    val staleWs = ws
                    connectMutex.withLock {
                        if (staleWs != null && ws === staleWs) {
                            cleanup(disableReconnect = false)
                            scheduleReconnect()
                        }
                    }
                    return@launch
                }
                val current = ws ?: continue
                val bytes = P2pSignalingBinary.encodeSignaling(mapOf("type" to "ping", "ts" to nowMs))
                runCatching { bytes?.let { current.send(ByteString.of(*it)) } }
            }
        }
    }

    private fun openWs(wsUrl: String, readyDeferred: CompletableDeferred<Unit>): WebSocket {
        val seq: Int
        synchronized(wsStateLock) {
            wsSeq += 1
            seq = wsSeq
            wsReady = readyDeferred
        }
        val request =
            Request.Builder()
                .url(wsUrl)
                .header("Origin", ApiConfig.signalApiBaseUrl)
                .build()
        val listener = object : WebSocketListener() {
            private fun isCurrent(): Boolean = seq == wsSeq

            override fun onOpen(webSocket: WebSocket, response: Response) {
                if (!isCurrent()) return
                logKey("ws onOpen seq=$seq http=${response.code} msg='${response.message}'")
                if (ApiController.isDebuggable()) {
                    Log.d("P2pManager", "ws: onOpen http=${response.code} msg='${response.message}'")
                }
            }

            override fun onMessage(webSocket: WebSocket, text: String) {
                if (!isCurrent()) return
                handleWsMessage(seq, text.toByteArray(Charsets.UTF_8))
            }

            override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                if (!isCurrent()) return
                handleWsMessage(seq, bytes.toByteArray())
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                // 旧 WS 的迟到回调不得清理/重连已经建立的新连接
                if (!isCurrent()) return
                logKeyError("ws onFailure seq=$seq currentSeq=$wsSeq http=${response?.code}", t)
                if (ApiController.isDebuggable()) {
                    Log.d("P2pManager", "ws: onFailure http=${response?.code} err='$t'")
                }
                handleWsTerminated(seq, t)
            }

            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                if (!isCurrent()) return
                logKey("ws onClosed seq=$seq currentSeq=$wsSeq code=$code reason='${reason.trim()}'")
                if (ApiController.isDebuggable()) {
                    Log.d("P2pManager", "ws: onClosed code=$code reason='${reason.trim()}'")
                }
                handleWsTerminated(seq, IllegalStateException("p2p_ws_closed"))
            }
        }
        val socket = httpClient.newWebSocket(request, listener)
        val assigned =
            synchronized(wsStateLock) {
                if (seq != wsSeq) {
                    false
                } else {
                    ws = socket
                    true
                }
            }
        if (!assigned) {
            runCatching { socket.cancel() }
            throw ConnectCancelledException()
        }
        return socket
    }

    /**
     * WS 终止统一收尾：同步唤醒等待 session:ready 的建连，再在连接锁内按 WS 代次重新校验后清理/重连，
     * 避免旧回调在身份检查后与替换操作竞争而误清新连接。
     */
    private fun handleWsTerminated(seq: Int, error: Throwable) {
        synchronized(wsStateLock) {
            if (seq != wsSeq) {
                logKey("ws terminated ignored (stale seq=$seq current=$wsSeq) err='${error.message}'")
                return
            }
            logKeyError("ws terminated seq=$seq current=$wsSeq", error)
            lastConnectError = error
            wsReady?.completeExceptionally(error)
        }
        scope.launch {
            connectMutex.withLock {
                if (seq != wsSeq) return@withLock
                lastConnectError = error
                cleanup(disableReconnect = false)
                scheduleReconnect()
            }
        }
    }

    private fun handleWsMessage(seq: Int, raw: ByteArray) {
        if (seq != wsSeq) return
        if (raw.isEmpty()) return
        val msg =
            P2pSignalingBinary.decodeSignaling(raw) ?: run {
                if (ApiController.isDebuggable()) {
                    val preview = String(raw, Charsets.UTF_8).trim().replace("\n", " ").take(240)
                    if (preview.isNotEmpty()) {
                        Log.d("P2pManager", "ws: onMessage decodeFailed preview='$preview'")
                    }
                }
                return
            }
        val type = msg["type"]?.toString().orEmpty()
        if (type == "pong") {
            if (seq != wsSeq) return
            lastPongAtMs = System.currentTimeMillis()
            Log.d("P2pManager", "heartbeat: pong ok")
            return
        }
        if (type.startsWith("webrtc:")) {
            // 代次校验与目标 RTC 获取放在同一临界区，避免旧 WS 信令被路由到新连接
            val target = synchronized(wsStateLock) {
                if (seq != wsSeq) return
                rtc
            }
            target?.handleWsMessage(msg)
            return
        }
        if (ApiController.isDebuggable() && type.isNotEmpty()) {
            Log.d("P2pManager", "ws: onMessage type='$type' keys=${msg.keys.take(20)}")
        }
        if (type == "error") {
            val code = msg["code"]?.toString() ?: msg["errorCode"]?.toString() ?: "P2P_ERROR"
            logKeyError("ws error message seq=$seq code=$code msg='${msg["message"] ?: msg["msg"]}'")
            handleWsTerminated(seq, IllegalStateException("p2p_ws_error_$code"))
            return
        }
        if (type == "session:ready") {
            logKey("ws session:ready seq=$seq msgKeys=${msg.keys.take(20)}")
            var staleToClose: P2pRtcClient? = null
            // 代次校验与全部共享状态更新放在同一临界区，旧 WS 的迟到 session:ready 不会误改/误废弃新连接
            synchronized(wsStateLock) {
                if (seq != wsSeq) return
                lastPongAtMs = System.currentTimeMillis()
                val sid = msg["sessionId"]?.toString().orEmpty()
                if (sid.isNotEmpty()) sessionId = sid
                val iceRaw = msg["iceServers"]
                iceServers = applyIcePreference(parseIceServers(iceRaw), icePreference)
                // 预热用的 HTTP iceServers 与 session:ready 下发不一致时废弃预热 PC，退回旧路径重建
                val prewarm = prewarmIceServers
                if (prewarm != null) {
                    val matched = iceServersEqual(iceServers, prewarm)
                    prewarmIceMatched = matched
                    if (!matched) {
                        if (ApiController.isDebuggable()) {
                            Log.d("P2pManager", "session:ready ICE 与预热不一致，废弃预热 PC")
                        }
                        // 先同步标记废弃（阻止预热 RTC 在 readySignal 放行后发 offer），再异步关闭
                        prewarmAborted = true
                        val stale = rtc
                        rtc = null
                        prewarmIceServers = null
                        stale?.abortPrewarm()
                        staleToClose = stale
                    }
                }
                relayAddress = extractTurnServerAddress(iceServers)
                wsReady?.complete(Unit)
            }
            staleToClose?.let { stale ->
                scope.launch { runCatching { stale.close() } }
            }
            return
        }
        if (type == "session:closed") {
            logKey("ws session:closed seq=$seq")
            handleWsTerminated(seq, IllegalStateException("p2p_ws_closed"))
            return
        }
    }

    private fun iceServersEqual(
        a: List<Map<String, Any?>>,
        b: List<Map<String, Any?>>,
    ): Boolean {
        return runCatching { gson.toJson(a) == gson.toJson(b) }.getOrDefault(false)
    }

    private fun cleanup(disableReconnect: Boolean) {
        logKey("cleanup disableReconnect=$disableReconnect ready=$isReady connId=$activeConnectionId rtc=${rtc != null} wsSeq=$wsSeq")
        videoApiFallback = null
        stopAutoSwitchMonitor()
        cancelAutoSwitchRetry(resetCount = true)
        isReady = false
        activeConnectionId = 0
        lastPongAtMs = 0L
        sessionId = ""
        relayAddress = ""
        transportKind = P2pTransportKind.Unknown
        activeIcePreference = P2pIcePreference.Auto
        prewarmIceServers = null
        prewarmIceMatched = false
        prewarmAborted = true

        if (disableReconnect) {
            allowReconnect = false
            pairCode = ""
            reconnectAttempts = 0
            nextConnectAllowedAtMs = 0L
            requestedIcePreference = P2pIcePreference.Auto
            reconnectJob?.cancel()
            reconnectJob = null
            autoSwitchProbeJob?.cancel()
            autoSwitchProbeJob = null
        }

        heartbeatJob?.cancel()
        heartbeatJob = null

        // 递增 WS 代次并清空 WS/ready：之前所有 WS 的迟到回调全部失效
        val closingWs: WebSocket?
        synchronized(wsStateLock) {
            wsSeq += 1
            wsReady?.cancel()
            wsReady = null
            closingWs = ws
            ws = null
        }
        runCatching { closingWs?.close(1000, "close") }

        val oldRtc = rtc
        rtc = null
        oldRtc?.abortPrewarm()
        scope.launch { runCatching { oldRtc?.close() } }
    }

    private fun parseIceServers(raw: Any?): List<Map<String, Any?>> {
        if (raw !is List<*>) return emptyList()
        val out = ArrayList<Map<String, Any?>>()
        for (e in raw) {
            if (e is Map<*, *>) {
                @Suppress("UNCHECKED_CAST")
                out += e.entries.associate { it.key.toString() to it.value } as Map<String, Any?>
            }
        }
        return out
    }

    private fun applyIcePreference(
        servers: List<Map<String, Any?>>,
        pref: P2pIcePreference,
    ): List<Map<String, Any?>> {
        if (pref == P2pIcePreference.Auto) return servers
        val out = ArrayList<Map<String, Any?>>()
        for (s in servers) {
            val urlsAny = s["urls"]
            val urlList = when (urlsAny) {
                is String -> listOf(urlsAny.trim()).filter { it.isNotEmpty() }
                is List<*> -> urlsAny.mapNotNull { it?.toString()?.trim() }.filter { it.isNotEmpty() }
                else -> emptyList()
            }
            val hasTurn = urlList.any { isTurnUrl(it) }
            if (pref == P2pIcePreference.DirectOnly) {
                if (hasTurn) {
                    val nextUrls = urlList.filterNot { isTurnUrl(it) }
                    if (nextUrls.isEmpty()) continue
                    out += s.toMutableMap().also { it["urls"] = if (nextUrls.size == 1) nextUrls[0] else nextUrls }
                } else {
                    out += s
                }
            } else if (pref == P2pIcePreference.RelayOnly) {
                if (!hasTurn) continue
                val nextUrls = urlList.filter { isTurnUrl(it) }
                if (nextUrls.isEmpty()) continue
                out += s.toMutableMap().also { it["urls"] = if (nextUrls.size == 1) nextUrls[0] else nextUrls }
            }
        }
        if (pref == P2pIcePreference.RelayOnly) {
            val hasAnyTurn = out.any { s ->
                val urlsAny = s["urls"]
                val urls = when (urlsAny) {
                    is String -> listOf(urlsAny)
                    is List<*> -> urlsAny.mapNotNull { it?.toString() }
                    else -> emptyList()
                }
                urls.any { isTurnUrl(it) }
            }
            if (!hasAnyTurn) throw IllegalStateException("p2p_relay_not_available")
        }
        if (pref == P2pIcePreference.DirectOnly) {
            // 仅有 TURN 配置时返回空列表（仅使用 host 候选），不得退回原始含 TURN 的服务器列表
            return out
        }
        return if (out.isEmpty()) servers else out
    }

    private fun isTurnUrl(url: String): Boolean {
        val s = url.trim().lowercase()
        return s.startsWith("turn:") || s.startsWith("turns:")
    }

    private fun extractTurnServerAddress(servers: List<Map<String, Any?>>): String {
        for (s in servers) {
            val urlsAny = s["urls"]
            val urlList = when (urlsAny) {
                is String -> listOf(urlsAny.trim()).filter { it.isNotEmpty() }
                is List<*> -> urlsAny.mapNotNull { it?.toString()?.trim() }.filter { it.isNotEmpty() }
                else -> emptyList()
            }
            for (u in urlList) {
                if (!isTurnUrl(u)) continue
                val noScheme = u.replace(Regex("^turns?:", RegexOption.IGNORE_CASE), "")
                val atSplit = noScheme.split("@")
                val hostPart = (if (atSplit.size == 2) atSplit[1] else atSplit[0]).trim()
                val qIndex = hostPart.indexOf("?")
                return (if (qIndex >= 0) hostPart.substring(0, qIndex) else hostPart).trim()
            }
        }
        return ""
    }

    private data class CreatedSession(
        val wsUrl: String,
        val sessionId: String,
        val iceServers: List<Map<String, Any?>>,
    )

    private suspend fun createSession(pairCode: String): CreatedSession {
        val url = "${ApiConfig.signalApiBaseUrl}/api/p2p/pair/session/create"
        val bodyMap = mutableMapOf<String, Any?>("pairCode" to pairCode)
        if (ApiController.isDebuggable()) {
            val masked = if (pairCode.length <= 2) "*".repeat(pairCode.length) else pairCode.take(1) + "***" + pairCode.takeLast(1)
            Log.d("P2pManager", "createSession: start url='$url' pairCode='$masked'")
        }
        val jsonBody = gson.toJson(bodyMap).toRequestBody("application/json".toMediaType())
        val builder = Request.Builder().url(url).post(jsonBody)
        val token = ApiController.accessToken.trim()
        if (token.isNotEmpty()) {
            builder.header("Authorization", "Bearer $token")
        }
        return suspendCancellableCoroutine { cont ->
            val call = httpClient.newCall(builder.build())
            // 为 createSession 单独设置有限的 callTimeout，避免 HTTP 读超时无限时永久卡住建连流程
            call.timeout().timeout(SESSION_CREATE_TIMEOUT_SECONDS, TimeUnit.SECONDS)
            cont.invokeOnCancellation { runCatching { call.cancel() } }
            call.enqueue(
                object : Callback {
                    override fun onFailure(call: Call, e: IOException) {
                        if (!cont.isActive) return
                        cont.resumeWithException(e)
                    }

                    override fun onResponse(call: Call, response: Response) {
                        try {
                            response.use { res ->
                                if (res.code < 200 || res.code >= 300) {
                                    if (cont.isActive) {
                                        cont.resumeWithException(IllegalStateException("pair_session_http_${res.code}"))
                                    }
                                    return
                                }
                                val raw = res.body?.string().orEmpty()
                                val decoded = parseJsonMap(raw) ?: throw IllegalStateException("pair_session_invalid_response")
                                val dataAny = decoded["data"]
                                val data = if (dataAny is Map<*, *>) {
                                    dataAny.entries.associate { e -> e.key.toString() to e.value }
                                } else {
                                    decoded
                                }
                                val wsUrl = data["wsUrl"]?.toString().orEmpty()
                                val sessionId = data["sessionId"]?.toString().orEmpty()
                                val ice = parseIceServers(data["iceServers"])
                                if (ApiController.isDebuggable()) {
                                    Log.d(
                                        "P2pManager",
                                        "createSession: ok http=${res.code} wsUrlLen=${wsUrl.trim().length} sessionIdLen=${sessionId.trim().length} iceCount=${ice.size} keys=${data.keys.take(20)}",
                                    )
                                }
                                val result = CreatedSession(wsUrl, sessionId, ice)
                                if (cont.isActive) cont.resume(result)
                            }
                        } catch (e: Exception) {
                            if (cont.isActive) cont.resumeWithException(e)
                        }
                    }
                },
            )
        }
    }

    private fun parseJsonMap(text: String): Map<String, Any?>? {
        return runCatching {
            val type = object : TypeToken<Map<String, Any?>>() {}.type
            gson.fromJson<Map<String, Any?>>(text, type)
        }.getOrNull()
    }

    private fun buildSignalClient(): OkHttpClient {
        val ipv4FirstDns =
            object : Dns {
                override fun lookup(hostname: String): List<java.net.InetAddress> {
                    val all = Dns.SYSTEM.lookup(hostname)
                    val v4 = all.filterIsInstance<Inet4Address>()
                    val rest = all.filterNot { it is Inet4Address }
                    return v4 + rest
                }
            }
        // 信令通道会携带 Bearer Token / 配对码 / TURN 凭据：使用系统证书链与主机名校验，不跳过 TLS
        return OkHttpClient.Builder()
            .dns(ipv4FirstDns)
            .connectTimeout(10, TimeUnit.SECONDS)
            .readTimeout(0, TimeUnit.MILLISECONDS)
            .writeTimeout(0, TimeUnit.MILLISECONDS)
            .build()
    }

    private fun startAutoSwitchMonitor() {
        if (connectivityCallback != null) return
        val cm = appContext.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
        val cb = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                onNetworkChangedForAutoSwitch()
            }

            override fun onCapabilitiesChanged(network: Network, networkCapabilities: NetworkCapabilities) {
                onNetworkChangedForAutoSwitch()
            }
        }
        connectivityCallback = cb
        val req = NetworkRequest.Builder().build()
        runCatching { cm.registerNetworkCallback(req, cb) }
        scheduleAutoSwitchDebounced()
    }

    /** 网络变化：重置重试次数与探测节流并重新探测，避免达到重试上限后网络恢复仍长期停留在中继。 */
    private fun onNetworkChangedForAutoSwitch() {
        autoSwitchRetryCount = 0
        cancelAutoSwitchRetry()
        lastAutoSwitchAttemptAtMs = 0L
        lastAutoSwitchProbeAtMs = 0L
        scheduleAutoSwitchDebounced()
    }

    private fun stopAutoSwitchMonitor() {
        autoSwitchDebounceJob?.cancel()
        autoSwitchDebounceJob = null
        val cb = connectivityCallback ?: return
        connectivityCallback = null
        val cm = appContext.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
        runCatching { cm.unregisterNetworkCallback(cb) }
    }

    private fun shouldAutoUpgradeRelayToDirect(): Boolean {
        if (!isReady) return false
        if (nonP2pAbandoned) return false
        if (transportKind != P2pTransportKind.Relay) return false
        // 以用户意图偏好为准：auto 打洞失败自动回退中继后仍保留 Auto 意图，允许后续直连升级
        if (requestedIcePreference != P2pIcePreference.Auto) return false
        return true
    }

    private fun scheduleAutoSwitchDebounced() {
        if (!shouldAutoUpgradeRelayToDirect()) return
        autoSwitchDebounceJob?.cancel()
        // 防抖计时任务只负责延时并派发独立探测任务，避免探测内 cleanup() 取消正在执行的自身
        autoSwitchDebounceJob = scope.launch {
            delay(800)
            scheduleAutoSwitchProbe(delayMs = 0, ignoreThrottle = false)
        }
    }

    /** 调度升级探测任务（独立 Job，断开时在 cleanup 中取消）。 */
    private fun scheduleAutoSwitchProbe(delayMs: Long, ignoreThrottle: Boolean) {
        if (!shouldAutoUpgradeRelayToDirect()) return
        // 已有探测在运行时不取消它：否则网络事件触发的重调度会让新探测被节流跳过、且旧探测来不及安排重试
        if (autoSwitchProbeJob?.isActive == true) return
        autoSwitchProbeJob = scope.launch {
            if (delayMs > 0) delay(delayMs)
            runAutoSwitchProbe(ignoreThrottle = ignoreThrottle)
        }
    }

    /** 请求繁忙/探测失败时的退避重试调度：避免长期停留在中继无法再次触发升级。 */
    private fun scheduleAutoSwitchRetry() {
        if (autoSwitchRetryCount >= 8) return
        val attempt = autoSwitchRetryCount
        autoSwitchRetryCount = attempt + 1
        val delayMs =
            when {
                attempt <= 0 -> 5_000L
                attempt <= 2 -> 10_000L
                attempt <= 4 -> 20_000L
                attempt <= 6 -> 30_000L
                else -> 60_000L
            }
        autoSwitchRetryJob?.cancel()
        autoSwitchRetryJob = scope.launch {
            delay(delayMs)
            autoSwitchRetryJob = null
            if (!shouldAutoUpgradeRelayToDirect()) return@launch
            lastAutoSwitchAttemptAtMs = 0L
            lastAutoSwitchProbeAtMs = 0L
            scheduleAutoSwitchProbe(delayMs = 0, ignoreThrottle = true)
        }
    }

    /** @param ignoreThrottle 为 true 时跳过 10s 节流，用于中继连上后立即做一次升级探测（与 Flutter 一致） */
    private suspend fun runAutoSwitchProbe(ignoreThrottle: Boolean = false) {
        if (!shouldAutoUpgradeRelayToDirect()) return
        val nowMs = System.currentTimeMillis()
        if (!ignoreThrottle && nowMs - lastAutoSwitchProbeAtMs < 10_000) return
        lastAutoSwitchProbeAtMs = nowMs
        attemptUpgradeRelayToDirect()
    }

    private suspend fun attemptUpgradeRelayToDirect() {
        if (!shouldAutoUpgradeRelayToDirect()) return
        if (autoSwitchInProgress) return
        // 有在途请求时跳过本次探测，但安排带退避的主动重试，避免长期停留在中继
        if (rtc?.hasPendingRequests() == true) {
            scheduleAutoSwitchRetry()
            return
        }
        val nowMs = System.currentTimeMillis()
        if (nowMs - lastAutoSwitchAttemptAtMs < 20_000) return
        lastAutoSwitchAttemptAtMs = nowMs

        val code = pairCode.trim()
        if (code.isEmpty()) return

        // 连接代次 + 服务器意图代次：断开/竞速/重连/切换服务器都会推进，探测全程校验
        val probeEpoch = connectCancelEpoch.get()
        val probeServerEpoch = serverEpoch.get()
        val baseRtc = rtc
        val baseConnId = activeConnectionId
        fun stillValid(): Boolean =
            !nonP2pAbandoned &&
                probeEpoch == connectCancelEpoch.get() &&
                probeServerEpoch == serverEpoch.get() &&
                allowReconnect &&
                requestedIcePreference == P2pIcePreference.Auto &&
                isReady &&
                pairCode.trim() == code

        autoSwitchInProgress = true
        var probe: DirectProbeHandle? = null
        var committed = false
        var oldRtcToClose: P2pRtcClient? = null
        var oldWsToClose: WebSocket? = null
        try {
            logKey("auto upgrade start pair='${maskPair(code)}' baseConnId=$baseConnId pending=${baseRtc?.hasPendingRequests()}")
            // 独立 WS/RTC 探测直连：探测期间保留当前中继连接，避免在途请求失败
            probe = probeDirectConnection(code)
            if (probe == null) {
                logKey("auto upgrade probe failed, keep relay connection")
                if (stillValid()) scheduleAutoSwitchRetry()
                return
            }
            val activeProbe = probe
            connectMutex.withLock {
                val canCommit =
                    stillValid() &&
                        rtc === baseRtc &&
                        activeConnectionId == baseConnId &&
                        baseRtc?.hasPendingRequests() != true
                if (!canCommit) {
                    logKey(
                        "auto upgrade commit skipped: stillValid=${stillValid()} rtcSame=${rtc === baseRtc} " +
                            "connSame=${activeConnectionId == baseConnId} pending=${baseRtc?.hasPendingRequests()}",
                    )
                    return@withLock
                }
                // 请求引用计数锁内原子完成“排空检查 + 切换 rtc/ws”：有新请求登记则放弃本次切换
                synchronized(trafficLock) {
                    if (inFlightRequests > 0) return@synchronized
                    if (!stillValid() || rtc !== baseRtc || activeConnectionId != baseConnId) {
                        return@synchronized
                    }
                    if (baseRtc?.hasPendingRequests() == true) return@synchronized
                    val oldRtc = rtc
                    val oldWs = ws
                    val newSeq: Int
                    var swapped = false
                    // wsSeq/ws/rtc 在同一临界区更新，保证信令路由不会在切换间隙落到旧 RTC；
                    // 同时复核探测连接是否已终止/失活，避免提升已断开的探测连接
                    synchronized(wsStateLock) {
                        if (!activeProbe.terminated.get() && activeProbe.rtc.isHealthy()) {
                            wsSeq += 1
                            newSeq = wsSeq
                            oldRtcToClose = oldRtc
                            oldWsToClose = oldWs
                            ws = activeProbe.ws
                            wsReady = null
                            rtc = activeProbe.rtc
                            // 探测 WS 从此切换为当前连接监听（后续回调走统一处理/代次校验）
                            activeProbe.promotedSeq.set(newSeq)
                            sessionId = activeProbe.sessionId
                            iceServers = activeProbe.iceServers
                            relayAddress = activeProbe.relayAddress
                            transportKind = P2pTransportKind.Direct
                            icePreference = P2pIcePreference.DirectOnly
                            activeIcePreference = P2pIcePreference.DirectOnly
                            requestedIcePreference = P2pIcePreference.Auto
                            prewarmIceServers = null
                            prewarmIceMatched = false
                            prewarmAborted = false
                            lastConnectError = null
                            lastPongAtMs = System.currentTimeMillis()
                            isReady = true
                            activeConnectionId = connectionSeq.incrementAndGet()
                            swapped = true
                        }
                    }
                    committed = swapped
                }
                // 接管后的生命周期更新在连接锁内完成，避免锁外窗口内发生断开而遗留后台任务
                if (committed) {
                    logKey("auto upgrade committed to Direct connId=$activeConnectionId")
                    heartbeatJob?.cancel()
                    heartbeatJob = null
                    startHeartbeat()
                    startAutoSwitchMonitor()
                    cancelAutoSwitchRetry(resetCount = true)
                    runCatching { oldWsToClose?.close(1000, "upgrade_direct") }
                    oldRtcToClose?.abortPrewarm()
                    scope.launch { runCatching { oldRtcToClose?.close() } }
                } else {
                    logKey("auto upgrade not committed (busy or probe unhealthy)")
                }
            }
            if (!committed && stillValid()) {
                scheduleAutoSwitchRetry()
            }
        } catch (e: CancellationException) {
            if (!currentCoroutineContext().isActive) throw e
        } catch (_: Exception) {
            // 探测失败：保留现有中继连接不动，稍后带退避重试
            if (stillValid()) scheduleAutoSwitchRetry()
        } finally {
            autoSwitchInProgress = false
            val pendingProbe = probe
            if (pendingProbe != null && !committed) {
                withContext(NonCancellable) {
                    runCatching { pendingProbe.ws.close(1000, "probe_abort") }
                    runCatching { pendingProbe.rtc.close() }
                }
            }
        }
    }

    private class DirectProbeHandle(
        val ws: WebSocket,
        val rtc: P2pRtcClient,
        val sessionId: String,
        val iceServers: List<Map<String, Any?>>,
        val relayAddress: String,
        val promotedSeq: AtomicInteger,
        val terminated: AtomicBoolean,
    )

    /**
     * 使用独立 session/WS/RTC 探测纯直连连通性，完全不触碰当前连接状态；
     * 成功后由调用方在连接锁内校验并切换，失败则关闭探测资源。
     */
    private suspend fun probeDirectConnection(code: String): DirectProbeHandle? {
        val created =
            runCatching { createSession(code) }.getOrNull() ?: run {
                logKeyError("probe createSession failed")
                return null
            }
        val sid = created.sessionId
        logKey("probe session created sidLen=${sid.length} wsHost=${runCatching { android.net.Uri.parse(created.wsUrl).host }.getOrNull()}")
        val promotedSeq = AtomicInteger(0)
        val ready = CompletableDeferred<Unit>()
        val sessionIceRef = AtomicReference<List<Map<String, Any?>>?>(null)
        val rtcRef = AtomicReference<P2pRtcClient?>(null)
        val terminated = AtomicBoolean(false)
        fun noteProbeTerminated(err: Throwable) {
            var promoted = 0
            // 与接管时的 wsStateLock 临界区互斥：要么接管前记录终止（接管被拒），要么接管后转交统一收尾
            synchronized(wsStateLock) {
                terminated.set(true)
                promoted = promotedSeq.get()
            }
            if (promoted > 0) {
                handleWsTerminated(promoted, err)
            } else {
                ready.completeExceptionally(err)
            }
        }
        val request =
            Request.Builder()
                .url(created.wsUrl)
                .header("Origin", ApiConfig.signalApiBaseUrl)
                .build()
        val listener = object : WebSocketListener() {
            private fun consume(raw: ByteArray) {
                val promoted = promotedSeq.get()
                if (promoted > 0) {
                    handleWsMessage(promoted, raw)
                    return
                }
                if (terminated.get()) return
                val msg = P2pSignalingBinary.decodeSignaling(raw) ?: return
                val type = msg["type"]?.toString().orEmpty()
                when {
                    type == "session:ready" -> {
                        // 以 session:ready 下发的 ICE 为准（HTTP 创建响应可能缺少 STUN/TURN 配置）
                        val ice =
                            if (msg.containsKey("iceServers")) {
                                parseIceServers(msg["iceServers"])
                            } else {
                                created.iceServers
                            }
                        sessionIceRef.set(ice)
                        ready.complete(Unit)
                    }
                    type == "error" || type == "session:closed" ->
                        // 设置终止标记并通知 ready，避免此前 ready 已完成时仍接管失效连接
                        noteProbeTerminated(IllegalStateException("p2p_probe_ws_$type"))
                    type.startsWith("webrtc:") -> rtcRef.get()?.handleWsMessage(msg)
                }
            }

            override fun onMessage(webSocket: WebSocket, text: String) {
                consume(text.toByteArray(Charsets.UTF_8))
            }

            override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                consume(bytes.toByteArray())
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                noteProbeTerminated(t)
            }

            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                noteProbeTerminated(IllegalStateException("p2p_ws_closed"))
            }
        }
        val socket = runCatching { httpClient.newWebSocket(request, listener) }.getOrNull() ?: return null
        var rtc: P2pRtcClient? = null
        try {
            withTimeout(10_000) { ready.await() }
            logKey("probe session:ready received")
            val rawIce = sessionIceRef.get() ?: created.iceServers
            val directIce =
                runCatching { applyIcePreference(rawIce, P2pIcePreference.DirectOnly) }.getOrNull()
                    ?: throw IllegalStateException("p2p_direct_ice_unavailable")
            logKey("probe directIceCount=${directIce.size} rawIceCount=${rawIce.size}")
            val factory =
                runCatching { P2pWebRtc.getFactory(appContext) }.getOrNull()
                    ?: throw IllegalStateException("p2p_factory_unavailable")
            val client = P2pRtcClient(
                sessionId = sid,
                iceServers = directIce,
                iceTransportPolicy = iceTransportPolicyFor(P2pIcePreference.DirectOnly),
                sendWsJson = { payload ->
                    if (promotedSeq.get() > 0) {
                        sendOnSocket(socket, payload)
                    } else {
                        sendPayloadToSocket(socket, payload)
                    }
                },
                factory = factory,
                gson = gson,
                directOnly = true,
                onRtcConnectionLost = { handleRtcConnectionLost(rtcRef.get()) },
            )
            rtc = client
            rtcRef.set(client)
            withTimeout(15_000) {
                client.start(wantedChannels = MAIN_CHANNELS)
            }
            logKey("probe rtc api channel ready, waiting all channels")
            // 接管前确认全部通道（含视频/上传/下载）已就绪，避免切换后首次使用超时
            withTimeout(8_000) {
                for (ch in MAIN_CHANNELS) {
                    if (!client.waitChannelOpen(ch, 8_000)) {
                        throw IllegalStateException("p2p_probe_channel_not_open_${ch.name}")
                    }
                }
            }
            // 探测 WS 在 session:ready 后、接管前可能已断开：必须校验终止标记与 RTC 健康度
            if (terminated.get() || !client.isHealthy()) {
                throw IllegalStateException("p2p_probe_unhealthy")
            }
            logKey("probe ready allChannelsOpen=true")
            return DirectProbeHandle(
                ws = socket,
                rtc = client,
                sessionId = sid,
                iceServers = directIce,
                relayAddress = extractTurnServerAddress(directIce),
                promotedSeq = promotedSeq,
                terminated = terminated,
            )
        } catch (e: CancellationException) {
            logKeyError("probe cancelled", e)
            runCatching { socket.close(1000, "probe_cancelled") }
            runCatching { rtc?.close() }
            if (!currentCoroutineContext().isActive) throw e
            return null
        } catch (e: Exception) {
            logKeyError("probe failed", e)
            runCatching { socket.close(1000, "probe_failed") }
            runCatching { rtc?.close() }
            return null
        }
    }

    companion object {
        /** createSession HTTP 总超时（秒）：覆盖 DNS/连接/读写，避免 WS 用的无限读超时拖死建连。 */
        private const val SESSION_CREATE_TIMEOUT_SECONDS = 10L

        /** 主连接一次性挂满全部通道，避免 upload/download/video 首次使用再走一次独立 P2P 握手（与 Flutter 对齐）。 */
        private val MAIN_CHANNELS =
            listOf(
                P2pRtcChannel.Api,
                P2pRtcChannel.File,
                P2pRtcChannel.Upload,
                P2pRtcChannel.Download,
                P2pRtcChannel.Video,
            )
    }
}
