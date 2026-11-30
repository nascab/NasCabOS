package com.nascabos.tv.modules.video_player

import android.net.Uri
import android.util.Log
import androidx.media3.common.C
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.datasource.HttpDataSource
import androidx.media3.datasource.TransferListener
import com.nascabos.tv.core.api.ApiController
import kotlinx.coroutines.runBlocking
import java.io.IOException

/**
 * 播放器 HTTP 数据源工厂。
 *
 * 每个请求（[open]）都重新读取 [ApiController.accessToken] 生成 Authorization 头，
 * 避免播放器初始化时“捕获一次”token，token 续期后后续请求一直 401。
 * 收到 401 时触发一次 JWT 续期，并用新 token 重试一次；同时替换 URL 中的 accessToken，
 * 兼容只认 query 参数的代理/接口。
 */
class TvPlayerHttpDataSourceFactory : DataSource.Factory {
    override fun createDataSource(): DataSource = TvPlayerHttpDataSource()
}

private const val TAG = "TvVideoPlayer"
private const val CONNECT_TIMEOUT_MS = 30_000
private const val READ_TIMEOUT_MS = 60_000

private class TvPlayerHttpDataSource : DataSource {
    private var delegate: DefaultHttpDataSource? = null
    private val transferListeners = mutableListOf<TransferListener>()

    override fun addTransferListener(transferListener: TransferListener) {
        transferListeners += transferListener
        delegate?.addTransferListener(transferListener)
    }

    override fun open(dataSpec: DataSpec): Long {
        // 记录本次请求使用的 token，401 时只有它仍是当前 token 才续期，避免并发请求互相使旧
        val usedToken = ApiController.accessToken.trim()
        var dataSource = createDelegate()
        var spec = dataSpec
        val length =
            try {
                dataSource.open(spec)
            } catch (e: HttpDataSource.InvalidResponseCodeException) {
                if (e.responseCode != 401 || !refreshToken(usedToken)) {
                    runCatching { dataSource.close() }
                    throw e
                }
                Log.d(TAG, "media request got 401, retry with refreshed token url=${spec.uri.toString().take(80)}...")
                runCatching { dataSource.close() }
                spec = withFreshAccessToken(spec)
                dataSource = createDelegate()
                try {
                    dataSource.open(spec)
                } catch (retryError: IOException) {
                    runCatching { dataSource.close() }
                    throw retryError
                }
            } catch (e: IOException) {
                runCatching { dataSource.close() }
                throw e
            }
        delegate = dataSource
        return length
    }

    override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
        val current = delegate ?: return C.RESULT_END_OF_INPUT
        return current.read(buffer, offset, length)
    }

    override fun getUri(): Uri? = delegate?.uri

    override fun getResponseHeaders(): Map<String, List<String>> = delegate?.responseHeaders ?: emptyMap()

    override fun close() {
        val current = delegate ?: return
        delegate = null
        current.close()
    }

    private fun createDelegate(): DefaultHttpDataSource {
        val factory =
            DefaultHttpDataSource.Factory()
                .setConnectTimeoutMs(CONNECT_TIMEOUT_MS)
                .setReadTimeoutMs(READ_TIMEOUT_MS)
                .setAllowCrossProtocolRedirects(true)
        val token = ApiController.accessToken.trim()
        if (token.isNotEmpty()) {
            factory.setDefaultRequestProperties(mapOf("Authorization" to "Bearer $token"))
        }
        val dataSource = factory.createDataSource()
        for (listener in transferListeners) dataSource.addTransferListener(listener)
        return dataSource
    }

    private fun refreshToken(usedToken: String): Boolean {
        return runCatching {
            runBlocking { ApiController.refreshAccessTokenForPlayer(usedToken) }
        }.getOrDefault(false)
    }

    private fun withFreshAccessToken(spec: DataSpec): DataSpec {
        val token = ApiController.accessToken.trim()
        if (token.isEmpty()) return spec
        val kept =
            spec.uri.encodedQuery
                ?.split('&')
                ?.filter { it.isNotEmpty() && !it.startsWith("accessToken=") }
                .orEmpty()
        val query = (kept + "accessToken=${Uri.encode(token)}").joinToString("&")
        return spec.withUri(spec.uri.buildUpon().encodedQuery(query).build())
    }
}
