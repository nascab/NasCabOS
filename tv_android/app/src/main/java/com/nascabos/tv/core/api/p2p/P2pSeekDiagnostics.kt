package com.nascabos.tv.core.api.p2p

import android.os.SystemClock
import android.util.Log

/** Seek diagnostics contain timings and byte offsets only. */
internal object P2pSeekDiagnostics {
    const val TAG = "P2pSeekDiag"
    fun now(): Long = SystemClock.elapsedRealtime()
    fun log(message: String) = Log.i(TAG, message)
    fun header(value: String?): String {
        val raw = value?.trim().orEmpty()
        return if (raw.length in 1..80 && raw.all { it.isLetterOrDigit() || it in " /-*=" }) raw else "-"
    }
    fun range(value: String?): String {
        val raw = value?.trim().orEmpty()
        return if (raw.length <= 80 && raw.matches(Regex("(?i)bytes=[0-9]*-[0-9]*"))) raw else "-"
    }
}
