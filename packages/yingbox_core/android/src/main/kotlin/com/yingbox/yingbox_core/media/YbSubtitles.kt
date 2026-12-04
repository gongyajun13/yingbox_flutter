package com.yingbox.yingbox_core.media

import android.content.ContentUris
import android.content.Context
import android.net.Uri
import android.provider.MediaStore
import java.nio.ByteBuffer
import androidx.media3.extractor.text.SubtitleParser
import androidx.media3.extractor.text.ttml.TtmlParser
import java.nio.charset.CharacterCodingException
import java.nio.charset.Charset
import java.nio.charset.CodingErrorAction

/**
 * 外挂字幕：同目录同名匹配 + 文本解码。
 *
 * 只做只读访问，不修改源文件。字幕渲染在 Flutter 侧完成，
 * 因此硬解与软解两套内核都能挂同一份字幕。
 */
object YbSubtitles {

    private val EXTENSIONS = setOf("srt", "vtt", "ttml", "dfxp")
    private val ZH_HINTS = listOf("zh", "chs", "cht", "简", "繁", "中文", "中字")

    /** 用于区分 GB18030 与 Big5 的常用字（命中的字数越多越像简体/繁体中文） */
    private val COMMON = "的一是不了在人有我他这们中来上大为和国地到以说时".toSet()

    data class Found(val uri: String, val name: String, val label: String)

    /** 视频同目录、与视频同名的字幕，按「中文标识 → srt → 文件名」排序。 */
    fun findFor(context: Context, videoUri: Uri): List<Found> {
        val dirAndBase = dirAndBase(context, videoUri) ?: return emptyList()
        val dir = dirAndBase.first
        val base = dirAndBase.second
        val collection = MediaStore.Files.getContentUri("external")
        val projection = arrayOf(
            MediaStore.MediaColumns._ID,
            MediaStore.MediaColumns.DISPLAY_NAME,
        )
        val found = mutableListOf<Found>()
        runCatching {
            context.contentResolver.query(
                collection,
                projection,
                "${MediaStore.MediaColumns.RELATIVE_PATH}=?",
                arrayOf(dir),
                null,
            )?.use { cursor ->
                val idIndex = cursor.getColumnIndexOrThrow(MediaStore.MediaColumns._ID)
                val nameIndex = cursor.getColumnIndexOrThrow(MediaStore.MediaColumns.DISPLAY_NAME)
                while (cursor.moveToNext()) {
                    val name = cursor.getString(nameIndex) ?: continue
                    val ext = name.substringAfterLast('.', "").lowercase()
                    if (ext !in EXTENSIONS) continue
                    if (!matchesBase(name, base)) continue
                    val uri = ContentUris.withAppendedId(collection, cursor.getLong(idIndex))
                    found.add(Found(uri.toString(), name, "外挂：$name"))
                }
            }
        }
        return found.sortedWith(
            compareBy(
                { if (hasChineseHint(it.name)) 0 else 1 },
                { if (it.name.endsWith(".srt", ignoreCase = true)) 0 else 1 },
                { it.name },
            ),
        )
    }

    private fun matchesBase(name: String, base: String): Boolean {
        val stem = name.substringBeforeLast('.')
        if (stem.equals(base, ignoreCase = true)) return true
        // 兼容 movie.zh.srt / movie.chs.ass 这类带语言后缀的变体
        val beforeVariant = stem.substringBeforeLast('.', "")
        return beforeVariant.equals(base, ignoreCase = true)
    }

    private fun hasChineseHint(name: String): Boolean {
        val lower = name.lowercase()
        return ZH_HINTS.any { lower.contains(it) }
    }

    /** 视频的目录（MediaStore 相对路径）与不含扩展名的文件名。 */
    private fun dirAndBase(context: Context, videoUri: Uri): Pair<String, String>? =
        runCatching {
            context.contentResolver.query(
                videoUri,
                arrayOf(
                    MediaStore.Video.Media.RELATIVE_PATH,
                    MediaStore.Video.Media.DISPLAY_NAME,
                ),
                null,
                null,
                null,
            )?.use { cursor ->
                if (!cursor.moveToFirst()) {
                    null
                } else {
                    val dir = cursor.getString(0)
                    val name = cursor.getString(1)
                    if (dir.isNullOrBlank() || name.isNullOrBlank()) null
                    else dir to name.substringBeforeLast('.')
                }
            }
        }.getOrNull()

    /** 读取字幕文件并按 BOM/内容推断字符集解码。 */
    fun read(context: Context, uri: Uri, name: String?): Map<String, Any?>? {
        val (text, charset) = readText(context, uri) ?: return null
        val format = name?.substringAfterLast('.')?.lowercase()
        if (format !in setOf("ttml", "dfxp") && !Regex("""<(?:[\w.-]+:)?tt(?:\s|>)""").containsMatchIn(text.take(2048))) {
            return mapOf("text" to text, "charset" to charset)
        }
        // XML 的 encoding 指声明解码前的字节流。这里已经转换为 UTF-8。
        val bytes = text.replaceFirst(Regex("""^\s*<\?xml[^?]*\?>"""), "").toByteArray()
        val cues = mutableListOf<Map<String, Any>>()
        TtmlParser().parse(bytes, SubtitleParser.OutputOptions.allCues()) { group ->
            val line = group.cues.mapNotNull { it.text?.toString() }.joinToString("\n")
            if (line.isNotBlank() && group.startTimeUs >= 0 && group.endTimeUs > group.startTimeUs) {
                cues.add(mapOf(
                    "startMs" to group.startTimeUs / 1000,
                    "endMs" to group.endTimeUs / 1000,
                    "text" to line,
                ))
            }
        }
        return mapOf("charset" to charset, "cues" to cues)
    }

    private fun readText(context: Context, uri: Uri): Pair<String, String>? {
        val bytes = runCatching {
            context.contentResolver.openInputStream(uri)?.use { it.readBytes() }
        }.getOrNull() ?: return null
        return decode(bytes)
    }

    fun decode(bytes: ByteArray): Pair<String, String> {
        if (bytes.isEmpty()) return "" to "UTF-8"
        when {
            startsWith(bytes, UTF8_BOM) -> {
                val text = strictDecode(bytes, 3, Charsets.UTF_8) ?: ""
                return text.removePrefix("\uFEFF") to "UTF-8"
            }
            startsWith(bytes, UTF16_LE_BOM) -> {
                val text = strictDecode(bytes, 2, Charset.forName("UTF-16LE")) ?: ""
                return text.removePrefix("\uFEFF") to "UTF-16 LE"
            }
            startsWith(bytes, UTF16_BE_BOM) -> {
                val text = strictDecode(bytes, 2, Charset.forName("UTF-16BE")) ?: ""
                return text.removePrefix("\uFEFF") to "UTF-16 BE"
            }
        }

        utf16WithoutBom(bytes)?.let { charset ->
            strictDecode(bytes, 0, charset)?.let {
                return it.removePrefix("\uFEFF") to charset.name()
            }
        }

        strictDecode(bytes, 0, Charsets.UTF_8)?.let {
            return it.removePrefix("\uFEFF") to "UTF-8"
        }

        val candidates = listOf(
            "GB18030" to Charset.forName("GB18030"),
            "Big5" to Charset.forName("Big5"),
        ).mapNotNull { (name, charset) ->
            strictDecode(bytes, 0, charset)
                ?.takeIf { text -> text.isNotBlank() }
                ?.let { text -> text.removePrefix("\uFEFF") to name }
        }
        if (candidates.isNotEmpty()) {
            var best = candidates.first()
            for (candidate in candidates) {
                if (score(candidate.first) > score(best.first)) best = candidate
            }
            return best
        }

        // 极短或损坏的字幕：保留可读内容，不让解码失败拖垮播放
        return String(bytes, Charsets.UTF_8).removePrefix("\uFEFF") to "UTF-8"
    }

    private fun strictDecode(bytes: ByteArray, offset: Int, charset: Charset): String? =
        try {
            charset.newDecoder()
                .onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT)
                .decode(ByteBuffer.wrap(bytes, offset, bytes.size - offset))
                .toString()
        } catch (_: CharacterCodingException) {
            null
        } catch (_: Exception) {
            null
        }

    /** 无 BOM 的 UTF-16：整段几乎每隔一个字节就是 0 */
    private fun utf16WithoutBom(bytes: ByteArray): Charset? {
        if (bytes.size < 8 || bytes.size % 2 != 0) return null
        var evenZeros = 0
        var oddZeros = 0
        val sample = minOf(bytes.size, 2048)
        var i = 0
        while (i < sample - 1) {
            if (bytes[i].toInt() == 0) evenZeros++
            if (bytes[i + 1].toInt() == 0) oddZeros++
            i += 2
        }
        val pairs = sample / 2
        return when {
            oddZeros > pairs * 0.3 -> Charset.forName("UTF-16LE")
            evenZeros > pairs * 0.3 -> Charset.forName("UTF-16BE")
            else -> null
        }
    }

    private fun score(text: String): Int {
        var hit = 0
        for (ch in text) {
            if (ch in COMMON) hit++
        }
        return hit
    }

    private fun startsWith(bytes: ByteArray, prefix: ByteArray): Boolean {
        if (bytes.size < prefix.size) return false
        for (i in prefix.indices) {
            if (bytes[i] != prefix[i]) return false
        }
        return true
    }

    private val UTF8_BOM = byteArrayOf(0xEF.toByte(), 0xBB.toByte(), 0xBF.toByte())
    private val UTF16_LE_BOM = byteArrayOf(0xFF.toByte(), 0xFE.toByte())
    private val UTF16_BE_BOM = byteArrayOf(0xFE.toByte(), 0xFF.toByte())
}
