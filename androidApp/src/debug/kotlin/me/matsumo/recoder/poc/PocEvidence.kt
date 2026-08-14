package me.matsumo.recoder.poc

import java.io.File
import java.io.FileOutputStream
import java.io.RandomAccessFile

internal const val SAMPLE_RATE = 16_000
internal const val BYTES_PER_FRAME = 2
internal const val CHUNK_PCM_BYTES = SAMPLE_RATE * BYTES_PER_FRAME * 10
internal const val MAX_CAPTURE_SECONDS = 900L
internal const val MAX_PCM_BYTES = SAMPLE_RATE * BYTES_PER_FRAME * MAX_CAPTURE_SECONDS

internal fun finalizedWavs(files: List<File>): List<File> = files.filter { it.name.endsWith(".wav") }

private fun wavHeader(pcmBytes: Int): ByteArray {
    require(pcmBytes >= 0 && pcmBytes % BYTES_PER_FRAME == 0)
    val header = ByteArray(44)
    fun ascii(offset: Int, value: String) =
        value.forEachIndexed { index, char -> header[offset + index] = char.code.toByte() }
    fun le(
        offset: Int,
        value: Int,
        bytes: Int,
    ) = repeat(bytes) { index -> header[offset + index] = (value ushr (index * 8)).toByte() }
    ascii(0, "RIFF")
    le(4, pcmBytes + 36, 4)
    ascii(8, "WAVEfmt ")
    le(16, 16, 4)
    le(20, 1, 2)
    le(22, 1, 2)
    le(24, SAMPLE_RATE, 4)
    le(28, SAMPLE_RATE * BYTES_PER_FRAME, 4)
    le(32, BYTES_PER_FRAME, 2)
    le(34, 16, 2)
    ascii(36, "data")
    le(40, pcmBytes, 4)
    return header
}

/** 書き込み中の PCM を停止時または10秒ごとに確定する WAV chunk。 */
internal class WavChunk(private val part: File) {
    private val stream = FileOutputStream(part).apply { write(ByteArray(44)) }
    var pcmBytes = 0
        private set

    val remainingBytes: Int
        get() = CHUNK_PCM_BYTES - pcmBytes

    fun write(
        buffer: ByteArray,
        offset: Int,
        count: Int,
    ): Int {
        require(offset >= 0 && count >= 0 && offset + count <= buffer.size)
        val evenCount = minOf(count, remainingBytes) - minOf(count, remainingBytes) % BYTES_PER_FRAME
        if (evenCount == 0) return 0
        stream.write(buffer, offset, evenCount)
        pcmBytes += evenCount
        return evenCount
    }

    fun finalizeFile(): File {
        stream.fd.sync()
        stream.close()
        RandomAccessFile(part, "rw").use { file ->
            file.write(wavHeader(pcmBytes))
            file.fd.sync()
        }
        val finalFile = File(part.path.removeSuffix(".part"))
        check(part.renameTo(finalFile)) { "Unable to promote WAV" }
        return finalFile
    }

    fun closePartial() = runCatching {
        stream.fd.sync()
        stream.close()
    }
}
