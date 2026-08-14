package me.matsumo.recoder.poc

import android.media.AudioTimestamp
import android.os.Process
import android.os.SystemClock
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.io.RandomAccessFile
import java.time.Instant
import java.util.UUID

internal const val SAMPLE_RATE = 16_000
internal const val BYTES_PER_FRAME = 2
internal const val CHUNK_PCM_BYTES = SAMPLE_RATE * BYTES_PER_FRAME * 10
internal const val MAX_CAPTURE_SECONDS = 900L
internal const val MAX_PCM_BYTES = SAMPLE_RATE * BYTES_PER_FRAME * MAX_CAPTURE_SECONDS

/** AudioTimestamp anchor を端末の単調時刻へ写像する。 */
internal data class FrameAnchor(val framePosition: Long, val bootNanos: Long)

internal fun mapFrameToBootNanos(frame: Long, anchor: FrameAnchor): Long? {
    val deltaFrames = frame - anchor.framePosition
    return anchor.bootNanos + deltaFrames * 1_000_000_000L / SAMPLE_RATE
}

/** 1 回の AudioRecord read を実測 AudioTimestamp に結び付けた範囲。 */
internal data class ReadFrameRange(
    val firstFramePosition: Long?,
    val lastFramePositionExclusive: Long?,
    val captureStartNanos: Long?,
    val captureEndNanos: Long?,
    val mappingStatus: String,
)

internal fun readFrameRange(
    bytesRead: Int,
    timestamp: FrameAnchor?,
    previousLastFrameExclusive: Long?,
): ReadFrameRange {
    require(bytesRead >= 0 && bytesRead % BYTES_PER_FRAME == 0)
    if (timestamp == null) return unavailableRange("UNAVAILABLE")
    val frameCount = bytesRead / BYTES_PER_FRAME
    val firstFrame = timestamp.framePosition - frameCount
    val continuous = firstFrame >= 0 &&
        (previousLastFrameExclusive == null || previousLastFrameExclusive == firstFrame)
    if (!continuous) return unavailableRange("DISCONTINUOUS")

    return ReadFrameRange(
        firstFramePosition = firstFrame,
        lastFramePositionExclusive = timestamp.framePosition,
        captureStartNanos = mapFrameToBootNanos(firstFrame, timestamp),
        captureEndNanos = timestamp.bootNanos,
        mappingStatus = "AVAILABLE",
    )
}

private fun unavailableRange(status: String) = ReadFrameRange(null, null, null, null, status)

internal fun eventFileName(
    pid: Int,
    processStartNanos: Long,
    instanceId: String,
): String {
    require(pid > 0 && processStartNanos >= 0)
    require(runCatching { UUID.fromString(instanceId) }.isSuccess)
    return "events-$pid-$processStartNanos-$instanceId.jsonl"
}

internal fun finalizedWavs(files: List<File>): List<File> = files.filter { it.name.endsWith(".wav") }

internal fun wavHeader(pcmBytes: Int): ByteArray {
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

/** process death と finalized evidence を区別する PCM WAV chunk。 */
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

/** process ごとの append-only JSON Lines writer。 */
internal class PocEventWriter(
    sessionDir: File,
    private val sessionId: String,
    private val protocolHash: String,
    private val bootCount: Int,
) {
    private val processStartNanos = SystemClock.elapsedRealtimeNanos()
    private val processInstanceId = UUID.randomUUID().toString()
    private val output = FileOutputStream(
        File(sessionDir, eventFileName(Process.myPid(), processStartNanos, processInstanceId)),
        false,
    )

    @Synchronized
    fun write(
        type: String,
        critical: Boolean = false,
        fields: Map<String, Any?> = emptyMap(),
    ) {
        val event = JSONObject(fields).apply {
            put("schemaVersion", 1)
            put("sessionId", sessionId)
            put("protocolHash", protocolHash)
            put("eventType", type)
            put("wallTime", Instant.now().toString())
            put("bootCount", bootCount)
            put("elapsedRealtimeNanos", SystemClock.elapsedRealtimeNanos())
            put("pid", Process.myPid())
        }
        output.write((event.toString() + "\n").toByteArray())
        if (critical) output.fd.sync()
    }

    fun anchor(timestamp: AudioTimestamp) = write(
        "AUDIO_TIMESTAMP",
        fields = mapOf("framePosition" to timestamp.framePosition, "nanoTime" to timestamp.nanoTime),
    )

    fun close() = runCatching {
        output.fd.sync()
        output.close()
    }
}
