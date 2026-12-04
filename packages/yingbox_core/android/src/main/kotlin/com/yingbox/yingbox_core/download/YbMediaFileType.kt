package com.yingbox.yingbox_core.download

import java.io.File

/** 下载结果的文件头识别与 HTTP Range 校验（纯 JVM 可测试）。 */
object YbMediaFileType {

    private val ASF_HEADER = byteArrayOf(
        0x30, 0x26, 0xB2.toByte(), 0x75, 0x8E.toByte(), 0x66,
        0xCF.toByte(), 0x11, 0xA6.toByte(), 0xD9.toByte(), 0x00,
        0xAA.toByte(), 0x00, 0x62, 0xCE.toByte(), 0x6C,
    )

    fun isLikelyVideo(file: File): Boolean {
        if (!file.isFile || file.length() < 4L) return false
        return readHeader(file)?.let(::isLikelyVideo) == true
    }

    /** 续传缓存只有存在且大小符合清单记录时才可直接复用。 */
    fun hasCompleteCache(file: File, expectedBytes: Long): Boolean =
        file.isFile &&
            file.length() > 0L &&
            (expectedBytes <= 0L || file.length() == expectedBytes)

    /** 根据文件头返回真实容器扩展名；无法识别时返回 null。 */
    fun detectExtension(file: File): String? {
        if (!file.isFile || file.length() < 4L) return null
        return readHeader(file)?.let(::detectExtension)
    }

    fun isLikelyVideo(header: ByteArray): Boolean = detectExtension(header) != null

    fun detectExtension(header: ByteArray): String? {
        if (header.size < 4) return null
        fun ascii(offset: Int, text: String): Boolean =
            header.size >= offset + text.length &&
                text.indices.all { header[offset + it] == text[it].code.toByte() }

        return when {
            header.size >= 12 && (ascii(4, "ftyp") || ascii(4, "styp")) -> {
                val brand = String(
                    header,
                    8,
                    minOf(4, header.size - 8),
                    Charsets.US_ASCII,
                ).trim()
                when {
                    brand == "qt" -> ".mov"
                    brand.startsWith("3gp") -> ".3gp"
                    else -> ".mp4"
                }
            }
            header.startsWithBytes(byteArrayOf(0x1A, 0x45, 0xDF.toByte(), 0xA3.toByte())) -> {
                val probe = String(
                    header,
                    0,
                    minOf(64, header.size),
                    Charsets.ISO_8859_1,
                ).lowercase()
                if ("webm" in probe) ".webm" else ".mkv"
            }
            header.size >= 12 && ascii(0, "RIFF") && ascii(8, "AVI ") -> ".avi"
            ascii(0, "FLV") -> ".flv"
            header.startsWithBytes(ASF_HEADER) -> ".wmv"
            header.size >= 4 && header[0] == 0x00.toByte() &&
                header[1] == 0x00.toByte() &&
                header[2] == 0x01.toByte() &&
                header[3] in byteArrayOf(
                    0xBA.toByte(), 0xB3.toByte(), 0xB0.toByte(),
                ) -> ".mpg"
            header.size >= 377 && header[0] == 0x47.toByte() &&
                header[188] == 0x47.toByte() && header[376] == 0x47.toByte() -> ".ts"
            header.startsWithBytes(".RMF".toByteArray(Charsets.US_ASCII)) -> ".rm"
            else -> null
        }
    }

    private fun readHeader(file: File): ByteArray? =
        runCatching {
            file.inputStream().use { input ->
                val bytes = ByteArray(512)
                val count = input.read(bytes)
                if (count > 0) bytes.copyOf(count) else ByteArray(0)
            }
        }.getOrNull()

    /** Content-Range: bytes 100-199/200 → 100。非法或缺失返回 null。 */
    fun contentRangeStart(value: String?): Long? {
        val match = Regex("^\\s*bytes\\s+(\\d+)-(\\d+)/(\\d+|\\*)\\s*$", RegexOption.IGNORE_CASE)
            .find(value.orEmpty()) ?: return null
        return match.groupValues[1].toLongOrNull()
    }

    fun contentRangeTotal(value: String?): Long? {
        val match = Regex("^\\s*bytes\\s+(\\d+)-(\\d+)/(\\d+|\\*)\\s*$", RegexOption.IGNORE_CASE)
            .find(value.orEmpty()) ?: return null
        return match.groupValues[3].takeUnless { it == "*" }?.toLongOrNull()
    }

    fun isErrorDocument(contentType: String?): Boolean {
        val type = contentType?.lowercase().orEmpty()
        return type.startsWith("text/") ||
            "json" in type ||
            "xml" in type
    }

    private fun ByteArray.startsWithBytes(prefix: ByteArray): Boolean =
        size >= prefix.size && prefix.indices.all { this[it] == prefix[it] }
}
