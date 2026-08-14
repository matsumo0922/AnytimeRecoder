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
import kotlin.math.abs

internal const val SAMPLE_RATE = 16_000
internal const val BYTES_PER_FRAME = 2
internal const val CHUNK_PCM_BYTES = SAMPLE_RATE * BYTES_PER_FRAME * 10
internal const val MAX_CAPTURE_SECONDS = 900L
internal const val MAX_PCM_BYTES = SAMPLE_RATE * BYTES_PER_FRAME * MAX_CAPTURE_SECONDS

/** AudioTimestamp anchor を端末の単調時刻へ写像する。 */
internal data class FrameAnchor(val framePosition: Long, val bootNanos: Long)

internal fun mapFrameToBootNanos(frame: Long, anchor: FrameAnchor): Long {
    val deltaFrames = frame - anchor.framePosition
    return anchor.bootNanos + deltaFrames * 1_000_000_000L / SAMPLE_RATE
}

private fun FrameAnchor.isNonNegative() = framePosition >= 0 && bootNanos >= 0

private fun FrameAnchor.matches(other: FrameAnchor) =
    framePosition == other.framePosition && bootNanos == other.bootNanos

private fun FrameAnchor.advancesFrom(other: FrameAnchor) =
    framePosition > other.framePosition && bootNanos > other.bootNanos

private fun FrameAnchor.slopeResidualFrom(other: FrameAnchor): Long {
    val frameNanos = (framePosition - other.framePosition) * 1_000_000_000L / SAMPLE_RATE
    return abs(bootNanos - other.bootNanos - frameNanos)
}

/** AudioTimestamp の実 anchor を read size と独立に検証する。 */
internal data class EndpointMapping(
    val bootNanos: Long?,
    val status: String,
    val anchor: FrameAnchor? = null,
    val extrapolationFrames: Long? = null,
    val freshnessFrames: Long? = null,
)

internal class TimestampAnchorTracker(val bufferFrameCount: Int) {
    init {
        require(bufferFrameCount > 0)
    }

    val toleranceNanos = bufferFrameCount * 1_000_000_000L / SAMPLE_RATE
    var latest: FrameAnchor? = null
        private set
    var status = "UNAVAILABLE"
        private set
    private var reference: FrameAnchor? = null
    private var lastAdvanceDeliveredFrame = 0L

    fun observe(anchor: FrameAnchor, deliveredFrame: Long) {
        require(deliveredFrame >= 0)
        val previous = latest
        val sameAnchor = previous?.let(anchor::matches) == true
        val bothAdvance = previous?.let(anchor::advancesFrom) == true
        val stepResidual = previous?.takeIf { bothAdvance }?.let(anchor::slopeResidualFrom) ?: 0L
        val stable = reference
        val referenceResidual = stable?.takeIf { bothAdvance }?.let(anchor::slopeResidualFrom) ?: 0L
        val validSequence = previous == null || sameAnchor || bothAdvance
        val residualsValid = stepResidual <= toleranceNanos && referenceResidual <= toleranceNanos
        val valid = anchor.isNonNegative() && validSequence && residualsValid
        if (!valid) {
            status = "DISCONTINUOUS"
            return
        }
        if (sameAnchor) return
        latest = anchor
        if (reference == null) reference = anchor
        lastAdvanceDeliveredFrame = deliveredFrame
        if (status != "DISCONTINUOUS") status = "AVAILABLE"
    }

    fun mapEndpoint(frame: Long, deliveredFrame: Long): EndpointMapping {
        val anchor = latest ?: return EndpointMapping(null, "UNAVAILABLE")
        if (status != "AVAILABLE") return EndpointMapping(null, status, anchor)
        val extrapolation = abs(frame - anchor.framePosition)
        val age = deliveredFrame - lastAdvanceDeliveredFrame
        val withinBuffer = extrapolation <= bufferFrameCount && age in 0..bufferFrameCount.toLong()
        if (!withinBuffer) return EndpointMapping(null, "UNAVAILABLE", anchor, extrapolation, age)
        return EndpointMapping(mapFrameToBootNanos(frame, anchor), "AVAILABLE", anchor, extrapolation, age)
    }
}

internal fun deliveredFrameRange(
    readFirstFrame: Long,
    byteOffset: Int,
    byteCount: Int,
): LongRange {
    require(readFirstFrame >= 0 && byteOffset >= 0 && byteCount > 0)
    require(byteOffset % BYTES_PER_FRAME == 0 && byteCount % BYTES_PER_FRAME == 0)
    val first = readFirstFrame + byteOffset / BYTES_PER_FRAME
    return first until first + byteCount / BYTES_PER_FRAME
}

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
    private var closed = false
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
        if (closed) return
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

    @Synchronized
    fun close() = runCatching {
        if (!closed) {
            closed = true
            output.fd.sync()
            output.close()
        }
    }
}
