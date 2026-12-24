package com.nascabos.tv.core.api

import android.content.Context
import android.content.pm.ApplicationInfo
import android.net.Uri
import android.util.Log
import com.google.gson.Gson
import com.nascabos.tv.core.api.http.ApiHttp
import com.nascabos.tv.core.api.p2p.P2pIcePreference
import com.nascabos.tv.core.api.p2p.P2pTransportKind
import com.nascabos.tv.core.api.p2p.P2pManager
import com.nascabos.tv.core.api.p2p.P2pApiStreamResponse
import com.nascabos.tv.data.storage.ServerStore
import com.nascabos.tv.core.util.ServerVersionUtil
import com.nascabos.tv.modules.video_player.P2pLocalHttpProxy
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.SupervisorJob
import okhttp3.OkHttpClient
import okhttp3.logging.HttpLoggingInterceptor
import java.io.ByteArrayOutputStream
import java.security.SecureRandom
import java.security.cert.X509Certificate
import java.util.UUID
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import javax.net.ssl.HostnameVerifier
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLSocketFactory
import javax.net.ssl.TrustManager
import javax.net.ssl.X509TrustManager

object ApiController {
    private var state: ApiState = ApiState(baseUrl = "")
    private var appContext: Context? = null
    private var p2pManager: P2pManager? = null
    private val gson: Gson = Gson()

    private val _connectChannelRevision = MutableStateFlow(0)
    val connectChannelRevision: StateFlow<Int> = _connectChannelRevision.asStateFlow()

    val baseUrl: String get() = state.baseUrl
    val accessToken: String get() = state.accessToken
    val refreshToken: String get() = state.refreshToken
    /** 服务端版本字符串（登录/刷新返回），与 Flutter ApiController.serverVersion 一致 */
    val serverVersion: String get() = state.serverVersion
    /** 服务端是否支持系统回收站（登录返回 shellSupported），与 Flutter ApiController.state.shellSupported 一致 */
    val shellSupported: Boolean get() = state.shellSupported
    val isP2pMode: Boolean get() = baseUrl.trim() == ApiConfig.p2pBaseUrl
    val p2pTransportKind: P2pTransportKind get() = p2pManager?.transportKind ?: P2pTransportKind.Unknown
    val p2pRelayAddress: String get() = p2pManager?.relayAddress ?: ""

    val connectChannelDisplayValue: String
        get() {
            val isRelay =
                isP2pMode &&
                    (getDevConnectMode() == DevConnectMode.P2pRelay ||
                        p2pTransportKind == P2pTransportKind.Relay)
            val relay = p2pRelayAddress.trim()
            return if (isP2pMode) {
                if (isRelay) {
                    if (relay.isNotEmpty()) "P2P $relay" else "P2P "
                } else {
                    "P2P"
                }
            } else {
                baseUrl
            }
        }

    enum class DevConnectMode {
        Auto,
        Direct,
        P2pDirect,
        P2pRelay,
    }

    private const val PREFS_DEV = "dev_settings"
    private const val KEY_DEV_CONNECT_MODE = "dev_connect_mode"
    private const val PREFS_VIDEO_PLAYER = "video_player"
    private const val KEY_VIDEO_DEVICE_ID = "device_id"

    private val okHttpClient: OkHttpClient by lazy {
        val trustAll = object : X509TrustManager {
            override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) {}

            override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) {}

            override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
        }
        val sslContext = SSLContext.getInstance("TLS")
        sslContext.init(null, arrayOf<TrustManager>(trustAll), SecureRandom())
        val sslSocketFactory: SSLSocketFactory = sslContext.socketFactory
        val verifier = HostnameVerifier { _, _ -> true }

        val logger = HttpLoggingInterceptor().apply {
            level = HttpLoggingInterceptor.Level.BASIC
        }
        OkHttpClient.Builder()
            .sslSocketFactory(sslSocketFactory, trustAll)
            .hostnameVerifier(verifier)
            .addInterceptor(logger)
            .connectTimeout(8, TimeUnit.SECONDS)
            .readTimeout(20, TimeUnit.SECONDS)
            .writeTimeout(20, TimeUnit.SECONDS)
            .build()
    }

    val http: ApiHttp by lazy { ApiHttp(okHttpClient) }

    /** refreshJwt 失败或刷新接口 401 时回调（由当前 Activity 在 onResume 注册，见 JwtSessionExpiredUi） */
    var onJwtSessionExpired: (() -> Unit)? = null

    private val jwtRefreshMutex = Mutex()
    private val sessionExpiredNotified = AtomicBoolean(false)
    private val authScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private var proactiveRefreshJob: Job? = null

    fun init(appContext: Context) {
        if (this.appContext != null) return
        this.appContext = appContext.applicationContext
        this.p2pManager = P2pManager(this.appContext!!)
        P2pLocalHttpProxy.setP2pActive(baseUrl.trim() == ApiConfig.p2pBaseUrl)
    }

    private var p2pRelayConnectedCallback: (() -> Unit)? = null

    /** 设置 P2P 中继连上后的回调（如升级检测）。应在 init 之后、首次 P2P 连接前调用。 */
    fun setP2pRelayConnectedCallback(callback: (() -> Unit)?) {
        p2pRelayConnectedCallback = callback
        p2pManager?.onRelayConnected = callback
    }

    fun getOrCreateVideoDeviceId(appContext: Context? = null): String {
        val ctx = appContext ?: this.appContext ?: return ""
        val prefs = ctx.getSharedPreferences(PREFS_VIDEO_PLAYER, Context.MODE_PRIVATE)
        val existing = prefs.getString(KEY_VIDEO_DEVICE_ID, null)?.trim().orEmpty()
        if (existing.isNotEmpty()) return existing
        val id = UUID.randomUUID().toString()
        prefs.edit().putString(KEY_VIDEO_DEVICE_ID, id).apply()
        return id
    }

    fun isDebuggable(): Boolean {
        val ctx = appContext ?: return false
        val flags = ctx.applicationInfo.flags
        return (flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0
    }

    fun getDevConnectMode(): DevConnectMode {
        val ctx = appContext ?: return DevConnectMode.Auto
        val raw = ctx.getSharedPreferences(PREFS_DEV, Context.MODE_PRIVATE)
            .getString(KEY_DEV_CONNECT_MODE, null)
            ?.trim()
            .orEmpty()
        return runCatching { DevConnectMode.valueOf(raw) }.getOrNull() ?: DevConnectMode.Auto
    }

    fun setDevConnectMode(mode: DevConnectMode) {
        val ctx = appContext ?: return
        ctx.getSharedPreferences(PREFS_DEV, Context.MODE_PRIVATE)
            .edit()
            .putString(KEY_DEV_CONNECT_MODE, mode.name)
            .apply()
        _connectChannelRevision.value = _connectChannelRevision.value + 1
    }

    private fun requireP2p(): P2pManager {
        val p = p2pManager
        require(p != null) { "ApiController.init(context) not called" }
        return p
    }

    fun setBaseUrl(baseUrl: String) {
        val normalized = baseUrl.trim()
        Log.i(
            "ApiController",
            "P2P|setBaseUrl old='${state.baseUrl}' new='$normalized' isP2p=${normalized == ApiConfig.p2pBaseUrl}",
        )
        // 切换到 HTTP 直连服务器或清空地址：统一作废旧 P2P 的连接、重连和升级任务
        if (normalized != ApiConfig.p2pBaseUrl) {
            p2pManager?.abandonForNonP2pTarget()
        }
        state = state.copy(baseUrl = normalized)
        _connectChannelRevision.value = _connectChannelRevision.value + 1
        P2pLocalHttpProxy.setP2pActive(normalized == ApiConfig.p2pBaseUrl)
    }

    /**
     * 与 Flutter [ApiController.isServerVersionAtLeast] 一致：未知版本时默认视为满足（避免误拦老会话）。
     */
    fun isServerVersionAtLeast(
        majorVersion: Int,
        unknownAsSupported: Boolean = true,
    ): Boolean =
        ServerVersionUtil.isAtLeast(
            serverVersion.trim().takeIf { it.isNotEmpty() },
            majorVersion,
            unknownAsSupported = unknownAsSupported,
        )

    fun setTokens(
        accessToken: String,
        refreshToken: String,
        accessTokenExpiresAtEpochSec: Long? = null,
        serverVersion: String? = null,
        shellSupported: Boolean? = null,
    ) {
        proactiveRefreshJob?.cancel()
        sessionExpiredNotified.set(false)
        val cleared = accessToken.isEmpty() && refreshToken.isEmpty()
        val expires =
            when {
                cleared -> null
                accessTokenExpiresAtEpochSec != null && accessTokenExpiresAtEpochSec > 0L ->
                    accessTokenExpiresAtEpochSec
                else -> null
            }
        state =
            state.copy(
                accessToken = accessToken,
                refreshToken = refreshToken,
                accessTokenExpiresAtEpochSec = expires,
                serverVersion =
                    when {
                        cleared -> ""
                        serverVersion != null -> serverVersion.trim()
                        else -> state.serverVersion
                    },
                // 登出清空时一并复位；其余情况显式传入才覆盖
                shellSupported = if (cleared) false else (shellSupported ?: state.shellSupported),
            )
        restartProactiveJwtRefreshIfNeeded()
    }

    fun validatePairCodeText(value: String?): PairCodeError? {
        val s = value?.trim().orEmpty()
        if (s.isEmpty()) return PairCodeError.Empty
        if (s.length < 4) return PairCodeError.Invalid
        if (s.length > 32) return PairCodeError.Invalid
        return null
    }

    /**
     * 建立 P2P 连接。
     * @return 本次操作新建连接的独立所有权标识（复用已有连接时为 0），调用方取消/失败时仅可按该标识清理。
     */
    suspend fun connectP2pByPairCode(
        pairCode: String,
        icePreference: P2pIcePreference = P2pIcePreference.Auto,
        applyBaseUrl: Boolean = true,
    ): Int {
        val p2p = requireP2p()
        val epochBefore = p2p.currentCancelEpoch()
        var ownedConnId = 0
        Log.i("ApiController", "P2P|connectP2pByPairCode start pref=$icePreference applyBaseUrl=$applyBaseUrl epoch=$epochBefore")
        try {
            withContext(Dispatchers.IO) {
                ownedConnId = p2p.connectByPairCode(pairCode, preference = icePreference)
            }
        } catch (e: CancellationException) {
            // 若建连实际上已完成但协程恰在返回前被取消：仅清理本次操作自己创建的那条连接
            Log.e("ApiController", "P2P|connectP2pByPairCode cancelled ownedConnId=$ownedConnId", e)
            cleanupOwnedP2pConnection(p2p, ownedConnId)
            throw e
        } catch (e: Exception) {
            Log.e(
                "ApiController",
                "P2P|connectP2pByPairCode failed mapped='${formatP2pConnectError(e)}' ownedConnId=$ownedConnId err='$e'",
                e,
            )
            throw e
        }
        // 建连期间被取消（如直连竞速胜出）：不切换 baseUrl，并清理本次操作的连接，避免遗留
        if (epochBefore != p2p.currentCancelEpoch()) {
            Log.e(
                "ApiController",
                "P2P|connectP2pByPairCode epoch changed (cancelled), ownedConnId=$ownedConnId " +
                    "epochBefore=$epochBefore epochNow=${p2p.currentCancelEpoch()}",
            )
            cleanupOwnedP2pConnection(p2p, ownedConnId)
            throw IllegalStateException("p2p_connect_cancelled")
        }
        Log.i("ApiController", "P2P|connectP2pByPairCode success ownedConnId=$ownedConnId connId=${p2p.currentConnectionId()}")
        if (applyBaseUrl) {
            setBaseUrl(ApiConfig.p2pBaseUrl)
        }
        return ownedConnId
    }

    private suspend fun cleanupOwnedP2pConnection(p2p: P2pManager, ownedConnId: Int) {
        if (ownedConnId <= 0) return
        withContext(NonCancellable) {
            runCatching { p2p.disconnectIfConnectionId(ownedConnId) }
        }
    }

    /** 作废在途 P2P 建连尝试（用于直连竞速胜出），不阻塞等待其在下一个检查点自行清理。 */
    fun cancelP2pConnect() {
        Log.i("ApiController", "P2P|cancelP2pConnect epoch=${p2pManager?.currentCancelEpoch()}")
        p2pManager?.cancelPendingConnect()
    }

    /** 当前活跃 P2P 连接代次；无连接为 0。 */
    fun p2pConnectionId(): Int = p2pManager?.currentConnectionId() ?: 0

    /** 仅当指定连接仍是当前活跃连接时才断开，供竞速失败分支清理自己建立的 P2P。 */
    suspend fun disconnectP2pIfConnectionId(connectionId: Int) {
        withContext(Dispatchers.IO) {
            p2pManager?.disconnectIfConnectionId(connectionId)
        }
    }

    suspend fun disconnectP2p() {
        withContext(Dispatchers.IO) {
            requireP2p().disconnect()
        }
    }

    suspend fun ensureP2pConnected(timeoutMs: Long = 15_000): Boolean {
        return withContext(Dispatchers.IO) {
            requireP2p().ensureConnected(timeoutMs = timeoutMs)
        }
    }

    /** P2P 模式下预连接 video 通道，供播放器使用。在打开播放器前调用，避免首包超时（与 Apple TV LocalPlaybackProxy 预启动行为一致）。 */
    suspend fun ensureP2pPlaybackReady(timeoutMs: Long = 15_000): Boolean {
        if (!isP2pMode) return true
        return withContext(Dispatchers.IO) {
            val ok = ensureP2pConnected(timeoutMs)
            if (!ok) return@withContext false
            requireP2p().ensureVideoLinkReady(timeoutMs = timeoutMs)
        }
    }

    fun formatP2pConnectError(e: Throwable): String {
        return runCatching { requireP2p().formatConnectError(e) }.getOrElse { e.toString() }
    }

    suspend fun requestJsonMap(
        baseUrl: String,
        path: String,
        timeoutSeconds: Long,
        headers: Map<String, String> = emptyMap(),
    ): Map<String, Any?> {
        return executeJsonMapWithJwtRetry(
            isGet = true,
            baseUrl = baseUrl,
            path = path,
            body = null,
            timeoutSeconds = timeoutSeconds,
            headers = headers,
        )
    }

    suspend fun postJsonMap(
        baseUrl: String,
        path: String,
        body: Any?,
        timeoutSeconds: Long,
        headers: Map<String, String> = emptyMap(),
    ): Map<String, Any?> {
        return executeJsonMapWithJwtRetry(
            isGet = false,
            baseUrl = baseUrl,
            path = path,
            body = body,
            timeoutSeconds = timeoutSeconds,
            headers = headers,
        )
    }

    suspend fun requestBytes(
        baseUrl: String,
        path: String,
        timeoutSeconds: Long = 8,
        headers: Map<String, String> = emptyMap(),
    ): ByteArray {
        val trimmed = baseUrl.trim()
        val effectiveHeaders = mergeDefaultBearerHeaders(headers)
        val normPath = if (path.startsWith("/")) path else "/$path"
        if (trimmed == ApiConfig.p2pBaseUrl) {
            return withContext(Dispatchers.IO) {
                val ok = ensureP2pConnected(timeoutMs = 15_000)
                if (!ok) throw IllegalStateException("p2p_not_connected")
                val uri = Uri.parse("${ApiConfig.p2pBaseUrl}$normPath")
                val timeoutMs = (timeoutSeconds.coerceAtLeast(3) * 1000L)
                suspend fun loadOnce(h: Map<String, String>): Pair<Int, ByteArray> {
                    val res =
                        requireP2p().sendRequestStream(
                            uri = uri,
                            method = "GET",
                            headers = h,
                            body = ByteArray(0),
                            timeoutMs = timeoutMs,
                        )
                    val code = res.status
                    if (code == 401) {
                        runCatching { res.cancel() }
                        return code to ByteArray(0)
                    }
                    return code to readP2pStreamFully(res, timeoutMs)
                }
                var (code, bytes) = loadOnce(effectiveHeaders)
                if (code == 401 && !isRefreshJwtPath(normPath) && hasRefreshToken()) {
                    val refreshed = jwtRefreshMutex.withLock { refreshJwtUnsafe() }
                    if (refreshed) {
                        val second = loadOnce(mergeBearerFromState(effectiveHeaders))
                        code = second.first
                        bytes = second.second
                    }
                }
                if (code == 401 && isRefreshJwtPath(normPath)) {
                    notifyJwtSessionExpiredOnce()
                }
                bytes
            }
        }
        var (code, bytes) = http.getBytesWithHttpCode(trimmed, normPath, timeoutSeconds, effectiveHeaders)
        if (code == 401 && !isRefreshJwtPath(normPath) && hasRefreshToken()) {
            val refreshed = jwtRefreshMutex.withLock { refreshJwtUnsafe() }
            if (refreshed) {
                val second = http.getBytesWithHttpCode(trimmed, normPath, timeoutSeconds, mergeBearerFromState(effectiveHeaders))
                code = second.first
                bytes = second.second
            }
        }
        if (code == 401 && isRefreshJwtPath(normPath)) {
            notifyJwtSessionExpiredOnce()
        }
        return bytes
    }

    private fun restartProactiveJwtRefreshIfNeeded() {
        proactiveRefreshJob?.cancel()
        val exp = state.accessTokenExpiresAtEpochSec
        if (state.accessToken.isBlank() || state.refreshToken.isBlank() || exp == null || exp <= 0L) {
            return
        }
        proactiveRefreshJob =
            authScope.launch {
                while (isActive) {
                    delay(60_000L)
                    val e = state.accessTokenExpiresAtEpochSec ?: break
                    val now = System.currentTimeMillis() / 1000L
                    if (e - now <= 300L) {
                        jwtRefreshMutex.withLock { refreshJwtUnsafe() }
                    }
                }
            }
    }

    /**
     * 播放前确保 accessToken 可用：本地可判断已过期/即将过期时先续期一次。
     * 返回 true 表示 token 非空且（可判断时）仍有效，或续期成功。
     */
    suspend fun ensureAccessTokenValid(minValidSeconds: Long = 60L): Boolean {
        val token = state.accessToken.trim()
        if (token.isEmpty()) return false
        val exp = accessTokenExpirySeconds(token) ?: return true
        if (exp - System.currentTimeMillis() / 1000L > minValidSeconds) return true
        if (!hasRefreshToken()) return false
        return jwtRefreshMutex.withLock {
            val current = state.accessToken.trim()
            val currentExp = accessTokenExpirySeconds(current)
            val now = System.currentTimeMillis() / 1000L
            if (current.isNotEmpty() && currentExp != null && currentExp - now > minValidSeconds) {
                return@withLock true
            }
            refreshJwtUnsafe()
        }
    }

    /**
     * 播放器数据源收到 401 时调用：仅当当前 token 仍是这次请求使用的旧 token 时才续期，
     * 避免并发请求重复轮换 token 互相使旧。
     */
    suspend fun refreshAccessTokenForPlayer(staleAccessToken: String): Boolean {
        if (!hasRefreshToken()) return false
        return jwtRefreshMutex.withLock {
            val current = state.accessToken.trim()
            if (current.isEmpty()) return@withLock false
            if (current != staleAccessToken.trim()) return@withLock true
            refreshJwtUnsafe()
        }
    }

    /** 优先用登录/刷新返回的过期时间；缺失时从 JWT payload 的 exp 解析。 */
    private fun accessTokenExpirySeconds(token: String): Long? {
        val fromState = state.accessTokenExpiresAtEpochSec
        if (fromState != null && fromState > 0L) return fromState
        val payload = token.split('.').getOrNull(1)?.takeIf { it.isNotEmpty() } ?: return null
        return runCatching {
            val bytes =
                android.util.Base64.decode(
                    payload,
                    android.util.Base64.URL_SAFE or android.util.Base64.NO_PADDING or android.util.Base64.NO_WRAP,
                )
            val map = gson.fromJson(String(bytes, Charsets.UTF_8), Map::class.java) as? Map<*, *>
            (map?.get("exp") as? Number)?.toLong()
        }.getOrNull()
    }

    private fun notifyJwtSessionExpiredOnce() {
        if (!sessionExpiredNotified.compareAndSet(false, true)) return
        val cb = onJwtSessionExpired ?: return
        cb.invoke()
    }

    private fun hasRefreshToken() = state.refreshToken.isNotBlank()

    private fun isRefreshJwtPath(path: String): Boolean = path.contains("/api/auth/refreshJwt")

    private fun isTwofaRequiredBody(map: Map<String, Any?>): Boolean =
        map["code"]?.toString() == "twofa.TWO_FACTOR_REQUIRED"

    private fun mergeBearerFromState(headers: Map<String, String>): Map<String, String> {
        val t = state.accessToken.trim()
        if (t.isEmpty()) return headers
        val out = headers.toMutableMap()
        out["Authorization"] = "Bearer $t"
        return out
    }

    /** 缩略图等请求未显式带 Authorization 时自动补 Bearer，与移动端一致 */
    private fun mergeDefaultBearerHeaders(headers: Map<String, String>): Map<String, String> {
        if (headers.keys.any { it.equals("Authorization", ignoreCase = true) }) return headers
        val t = state.accessToken.trim()
        if (t.isEmpty()) return headers
        return headers + ("Authorization" to "Bearer $t")
    }

    private fun normalizeJsonBusinessCodes(map: Map<String, Any?>): Map<String, Any?> {
        val code = map["code"]?.toString() ?: return map
        if (code != "service.NASCAB_SESSION_EXPIRED") return map
        val ctx = appContext ?: return map
        val msg =
            runCatching {
                ctx.getString(com.nascabos.tv.R.string.service_nascab_session_expired)
            }.getOrNull() ?: return map
        val out = map.toMutableMap()
        out["message"] = msg
        return out
    }

    private suspend fun executeJsonMapWithJwtRetry(
        isGet: Boolean,
        baseUrl: String,
        path: String,
        body: Any?,
        timeoutSeconds: Long,
        headers: Map<String, String>,
    ): Map<String, Any?> {
        val trimmed = baseUrl.trim()
        val normPath = if (path.startsWith("/")) path else "/$path"

        suspend fun directOnce(h: Map<String, String>): Pair<Int, Map<String, Any?>> {
            return if (trimmed == ApiConfig.p2pBaseUrl) {
                if (isGet) {
                    p2pGetJsonWithHttpCode(normPath, timeoutSeconds, h)
                } else {
                    p2pPostJsonWithHttpCode(normPath, body ?: emptyMap<String, Any?>(), timeoutSeconds, h)
                }
            } else {
                if (isGet) {
                    http.getJsonMapWithHttpCode(trimmed, normPath, timeoutSeconds, h)
                } else {
                    http.postJsonMapWithHttpCode(trimmed, normPath, body, timeoutSeconds, h)
                }
            }
        }

        var (code, map) = directOnce(headers)
        map = normalizeJsonBusinessCodes(map)
        if (code == 401 && !isRefreshJwtPath(normPath) && !isTwofaRequiredBody(map) && hasRefreshToken()) {
            val refreshed = jwtRefreshMutex.withLock { refreshJwtUnsafe() }
            if (refreshed) {
                val second = directOnce(mergeBearerFromState(headers))
                code = second.first
                map = normalizeJsonBusinessCodes(second.second)
            }
        }
        if (code == 401 && isRefreshJwtPath(normPath)) {
            notifyJwtSessionExpiredOnce()
        }
        return map
    }

    private suspend fun p2pGetJsonWithHttpCode(
        path: String,
        timeoutSeconds: Long,
        headers: Map<String, String>,
    ): Pair<Int, Map<String, Any?>> {
        return withContext(Dispatchers.IO) {
            val ok = ensureP2pConnected(timeoutMs = 15_000)
            if (!ok) throw IllegalStateException("p2p_not_connected")
            val uri = Uri.parse("${ApiConfig.p2pBaseUrl}$path")
            val res =
                requireP2p().sendRequest(
                    uri = uri,
                    method = "GET",
                    headers = headers,
                    body = ByteArray(0),
                    timeoutMs = timeoutSeconds * 1000L,
                )
            val bodyText = String(res.bodyBytes, Charsets.UTF_8)
            @Suppress("UNCHECKED_CAST")
            val parsed = gson.fromJson(bodyText, Map::class.java) as? Map<String, Any?> ?: emptyMap()
            res.status to parsed
        }
    }

    private suspend fun p2pPostJsonWithHttpCode(
        path: String,
        body: Any?,
        timeoutSeconds: Long,
        headers: Map<String, String>,
    ): Pair<Int, Map<String, Any?>> {
        return withContext(Dispatchers.IO) {
            val ok = ensureP2pConnected(timeoutMs = 15_000)
            if (!ok) throw IllegalStateException("p2p_not_connected")
            val uri = Uri.parse("${ApiConfig.p2pBaseUrl}$path")
            val payload = gson.toJson(body)
            val res =
                requireP2p().sendRequest(
                    uri = uri,
                    method = "POST",
                    headers = headers + mapOf("Content-Type" to "application/json"),
                    body = payload.toByteArray(Charsets.UTF_8),
                    timeoutMs = timeoutSeconds * 1000L,
                )
            val respBody = String(res.bodyBytes, Charsets.UTF_8)
            @Suppress("UNCHECKED_CAST")
            val parsed = gson.fromJson(respBody, Map::class.java) as? Map<String, Any?> ?: emptyMap()
            res.status to parsed
        }
    }

    /**
     * 使用 refreshToken 刷新 JWT；调用方需持有 [jwtRefreshMutex]（或由 [jwtRefreshMutex.withLock] 包裹）。
     * 不走 [postJsonMap]，避免 401 递归。
     */
    private suspend fun refreshJwtUnsafe(): Boolean {
        val rt = state.refreshToken.trim()
        if (rt.isEmpty()) return false
        val prevAccess = state.accessToken
        val base = state.baseUrl.trim()
        val path = "/api/auth/refreshJwt"
        val payload = mapOf("refreshToken" to rt)
        val (code, rawMap) =
            if (base == ApiConfig.p2pBaseUrl) {
                p2pPostJsonWithHttpCode(path, payload, timeoutSeconds = 15, headers = emptyMap())
            } else {
                http.postJsonMapWithHttpCode(base, path, payload, timeoutSeconds = 15, headers = emptyMap())
            }
        val map = normalizeJsonBusinessCodes(rawMap)
        if (code == 401) {
            notifyJwtSessionExpiredOnce()
            return false
        }
        val lr = AuthApiService.parseLoginResponse(map)
        val newAccess = lr.accessToken?.trim().orEmpty()
        val newRefresh = lr.refreshToken?.trim().orEmpty()
        if (!lr.success || newAccess.isEmpty() || newRefresh.isEmpty()) {
            return false
        }
        val newServerVersion = lr.serverVersion?.trim().orEmpty()
        state =
            state.copy(
                accessToken = newAccess,
                refreshToken = newRefresh,
                accessTokenExpiresAtEpochSec = lr.expiresIn?.takeIf { it > 0L },
                serverVersion = if (newServerVersion.isNotEmpty()) newServerVersion else state.serverVersion,
                shellSupported = lr.shellSupported ?: state.shellSupported,
            )
        sessionExpiredNotified.set(false)
        persistRefreshedTokens(prevAccess, lr)
        restartProactiveJwtRefreshIfNeeded()
        return true
    }

    private suspend fun persistRefreshedTokens(
        oldAccessToken: String,
        lr: LoginResponse,
    ) {
        val ctx = appContext ?: return
        val store = ServerStore(ctx, gson)
        val last = runCatching { store.lastSelectedFlow.first() }.getOrNull() ?: return
        if (last.accessToken != oldAccessToken) return
        val exp = lr.expiresIn?.takeIf { it > 0L } ?: 0L
        val v = lr.serverVersion?.trim().orEmpty()
        val updated =
            last.copy(
                accessToken = lr.accessToken.orEmpty(),
                refreshToken = lr.refreshToken.orEmpty(),
                accessTokenExpiresAtEpochSec = exp,
                serverVersion = if (v.isNotEmpty()) v else last.serverVersion,
                shellSupported = lr.shellSupported ?: last.shellSupported,
            )
        store.setLastSelected(updated)
        store.upsert(updated)
    }

    suspend fun requestP2pStream(
        uri: Uri,
        method: String,
        headers: Map<String, String>,
        body: ByteArray,
        timeoutMs: Long = 5 * 60_000L,
    ): P2pApiStreamResponse {
        return withContext(Dispatchers.IO) {
            val ok = ensureP2pConnected(timeoutMs = 15_000)
            if (!ok) throw IllegalStateException("p2p_not_connected")
            requireP2p().sendRequestStream(uri = uri, method = method, headers = headers, body = body, timeoutMs = timeoutMs)
        }
    }

    private suspend fun readP2pStreamFully(
        res: P2pApiStreamResponse,
        timeoutMs: Long,
    ): ByteArray {
        val maxBytes = 60L * 1024 * 1024
        val bos = ByteArrayOutputStream()
        var total = 0L
        try {
            withTimeout(timeoutMs) {
                res.stream.collect { chunk ->
                    if (chunk.isEmpty()) return@collect
                    total += chunk.size.toLong()
                    if (total > maxBytes) throw IllegalStateException("p2p_body_too_large")
                    bos.write(chunk)
                }
            }
        } finally {
            runCatching { res.cancel() }
        }
        return bos.toByteArray()
    }
}

enum class PairCodeError { Empty, Invalid }
