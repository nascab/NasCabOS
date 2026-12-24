package com.nascabos.tv.modules.video_player

import java.util.BitSet
import java.util.LinkedHashMap

/** A bounded, in-memory cache for validated open-ended video ranges. */
internal object P2pVideoByteCache {
    private const val BLOCK_SIZE = 64 * 1024
    private const val MAX_BLOCKS = 512
    private const val VALID_FOR_MS = 30_000L
    private val contentRange = Regex("(?i)bytes (\\d+)-(\\d+)/(\\d+)")
    private val requestRange = Regex("(?i)bytes=(\\d+)-")
    private var current: Entry? = null

    data class Key(val target: String, val authorization: String?)

    class Entry internal constructor(
        internal val key: Key,
        val total: Long,
        val validator: String,
        private val originalHeaders: Map<String, String>,
        internal var validatedAt: Long,
    ) {
        internal var active = true
        internal val blocks = LinkedHashMap<Long, Block>(16, 0.75f, true)

        fun headersAt(offset: Long): Map<String, String> {
            val headers = originalHeaders.filterKeys {
                !it.equals("Content-Range", true) &&
                    !it.equals("Content-Length", true) &&
                    !it.equals("Transfer-Encoding", true) &&
                    !it.equals("Connection", true)
            }.toMutableMap()
            headers["Content-Range"] = "bytes $offset-${total - 1}/$total"
            headers["Content-Length"] = (total - offset).toString()
            return headers
        }
    }

    internal class Block {
        val data = ByteArray(BLOCK_SIZE)
        val valid = BitSet(BLOCK_SIZE)
    }

    fun offset(range: String?): Long? =
        range?.trim()?.let { requestRange.matchEntire(it)?.groupValues?.get(1)?.toLongOrNull() }

    private fun now() = System.nanoTime() / 1_000_000L

    private fun header(headers: Map<String, String>, name: String): String? =
        headers.entries.firstOrNull { it.key.equals(name, true) }?.value?.trim()

    private data class Description(val total: Long, val validator: String)

    private fun describe(status: Int, headers: Map<String, String>, offset: Long): Description? {
        if (status != 206 || offset < 0) return null
        val directives = header(headers, "Cache-Control").orEmpty().split(',').map { it.trim().substringBefore('=').lowercase() }
        if ("no-store" in directives || "no-cache" in directives) return null
        val encoding = header(headers, "Content-Encoding")
        if (!encoding.isNullOrEmpty() && !encoding.equals("identity", true)) return null
        val parts = contentRange.matchEntire(header(headers, "Content-Range").orEmpty())?.groupValues ?: return null
        val start = parts[1].toLongOrNull() ?: return null
        val end = parts[2].toLongOrNull() ?: return null
        val total = parts[3].toLongOrNull() ?: return null
        if (start != offset || total <= start || end != total - 1) return null
        if (header(headers, "Content-Length")?.toLongOrNull() != total - start) return null
        val etag = header(headers, "ETag")
        val validator = if (etag != null && etag.startsWith("\"") && etag.endsWith("\"")) {
            etag
        } else {
            header(headers, "Last-Modified")?.takeIf { it.isNotEmpty() } ?: return null
        }
        return Description(total, validator)
    }

    @Synchronized
    fun lookup(key: Key, offset: Long): Entry? {
        val entry = current ?: return null
        if (!entry.active || entry.key != key || offset >= entry.total || now() - entry.validatedAt > VALID_FOR_MS) return null
        return if (hasByte(entry, offset)) entry else null
    }

    @Synchronized
    fun register(key: Key, offset: Long, status: Int, headers: Map<String, String>): Entry? {
        val description = describe(status, headers, offset)
        if (description == null) {
            if (current?.key == key) clear()
            return null
        }
        val old = current
        if (old != null && old.key == key && old.total == description.total && old.validator == description.validator) {
            old.validatedAt = now()
            return old
        }
        clear()
        return Entry(key, description.total, description.validator, headers.toMap(), now()).also { current = it }
    }

    fun matches(entry: Entry, offset: Long, status: Int, headers: Map<String, String>): Boolean {
        val description = describe(status, headers, offset) ?: return false
        return entry.total == description.total && entry.validator == description.validator
    }

    private fun hasByte(entry: Entry, offset: Long): Boolean {
        if (offset < 0 || offset >= entry.total) return false
        val block = entry.blocks[offset / BLOCK_SIZE] ?: return false
        return block.valid[(offset % BLOCK_SIZE).toInt()]
    }

    @Synchronized
    fun read(entry: Entry, offset: Long): ByteArray? {
        if (!entry.active || offset < 0 || offset >= entry.total) return null
        val block = entry.blocks[offset / BLOCK_SIZE] ?: return null
        val within = (offset % BLOCK_SIZE).toInt()
        if (!block.valid[within]) return null
        val end = minOf(block.valid.nextClearBit(within), BLOCK_SIZE, within + minOf(entry.total - offset, BLOCK_SIZE.toLong()).toInt())
        return block.data.copyOfRange(within, end)
    }

    @Synchronized
    fun write(entry: Entry, offset: Long, data: ByteArray) {
        if (!entry.active || offset < 0 || offset >= entry.total || data.size.toLong() > entry.total - offset) return
        var source = 0
        while (source < data.size) {
            val position = offset + source
            val index = position / BLOCK_SIZE
            val within = (position % BLOCK_SIZE).toInt()
            val block = entry.blocks.getOrPut(index) { Block() }
            val count = minOf(BLOCK_SIZE - within, data.size - source)
            data.copyInto(block.data, within, source, source + count)
            block.valid.set(within, within + count)
            source += count
            while (entry.blocks.size > MAX_BLOCKS) {
                val iterator = entry.blocks.entries.iterator()
                iterator.next()
                iterator.remove()
            }
        }
    }

    @Synchronized
    fun clear() {
        current?.let {
            it.active = false
            it.blocks.clear()
        }
        current = null
    }
}
