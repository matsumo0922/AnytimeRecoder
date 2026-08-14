package me.matsumo.recoder.poc

import android.Manifest
import android.app.ActivityManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioRecordingConfiguration
import android.media.AudioTimestamp
import android.media.MediaRecorder
import android.os.Build
import android.os.IBinder
import android.os.Process
import android.os.SystemClock
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import java.io.File
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread
import kotlin.math.max

/** Sticky 再生成と録音証拠を debug variant 内で観測する Service。 */
class StickyAudioPocService : Service() {
    private val stopRequested = AtomicBoolean(false)
    private val cleanupDone = AtomicBoolean(false)

    @Volatile
    private var stopReason = "USER_STOP"

    @Volatile
    private var captureThread: Thread? = null

    @Volatile
    private var recorder: AudioRecord? = null

    @Volatile
    private var currentChunk: CapturedChunk? = null

    @Volatile
    private var state: PocSessionState? = null

    @Volatile
    private var writer: PocEventWriter? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(
        intent: Intent?,
        flags: Int,
        startId: Int,
    ): Int {
        if (intent?.action == ACTION_STOP) {
            stopCapture("USER_STOP")
            return START_NOT_STICKY
        }
        if (stopRequested.get()) return START_NOT_STICKY
        if (captureThread?.isAlive == true) {
            writer?.write("DUPLICATE_START", critical = true)
            return START_STICKY
        }

        if (intent?.action != null && intent.action != ACTION_START) {
            stopSelf()
            return START_NOT_STICKY
        }
        val restored = intent == null
        val requestedState = if (restored) {
            PocStateStore.read(this).getOrNull()
        } else {
            protocol(intent)?.let {
                PocStateStore.new(this, it)
            }
        }
        val now = SystemClock.elapsedRealtimeNanos()
        val validState = requestedState?.active == true &&
            requestedState.bootCount == runCatching { PocStateStore.bootCount(this) }.getOrNull() &&
            requestedState.deadlineNanos > now && existingPcmBytes(requestedState) < requestedState.maxPcmBytes
        if (!validState) {
            Log.w(TAG, "Rejecting start: restored=$restored")
            requestedState?.let { runCatching { PocStateStore.deactivate(this, it) } }
            stopSelf()
            return START_NOT_STICKY
        }

        return runCatching {
            if (!restored) atStage("SESSION_PERSIST") { PocStateStore.write(this, requestedState) }
            startPipeline(requestedState, restored)
            START_STICKY
        }.getOrElse { failure ->
            failClosed(failure.stage(), failure.causeOrSelf(), requestedState)
            START_NOT_STICKY
        }
    }

    override fun onDestroy() {
        if (!stopRequested.get()) releaseRecorderFirst()
        super.onDestroy()
    }

    private fun startPipeline(session: PocSessionState, restored: Boolean) {
        val sessionDir = atStage("EVIDENCE_INIT") {
            session.sessionDir(this).also { check(it.mkdirs() || it.isDirectory) { "Cannot create evidence directory" } }
        }
        val eventWriter = atStage("EVIDENCE_INIT") {
            PocEventWriter(sessionDir, session.sessionId, session.protocol.sha256(), session.bootCount)
        }
        writer = eventWriter
        state = session
        eventWriter.write("SERVICE_START", critical = true, fields = mapOf("nullIntent" to restored))
        writeRecentExitInfo(eventWriter)
        atStage("FOREGROUND_PROMOTION") { promoteForeground(session.sessionId) }
        eventWriter.write("FOREGROUND_PROMOTED", critical = true)

        captureThread = thread(name = "sticky-audio-poc-capture") { capture(session, sessionDir, eventWriter) }
    }

    @Suppress("CyclomaticComplexMethod", "LongMethod", "NestedBlockDepth")
    private fun capture(
        session: PocSessionState,
        sessionDir: File,
        eventWriter: PocEventWriter,
    ) {
        try {
            check(ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED)
            val minimum = atStage("AUDIO_RECORD_INIT") {
                AudioRecord.getMinBufferSize(SAMPLE_RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
                    .also { check(it > 0) { "Unsupported AudioRecord buffer: $it" } }
            }
            val bufferSize = max(minimum, SAMPLE_RATE * BYTES_PER_FRAME / 10).let { it - it % BYTES_PER_FRAME }
            val audioRecord = atStage("AUDIO_RECORD_INIT") {
                AudioRecord(
                    MediaRecorder.AudioSource.MIC,
                    SAMPLE_RATE,
                    AudioFormat.CHANNEL_IN_MONO,
                    AudioFormat.ENCODING_PCM_16BIT,
                    bufferSize,
                ).also { check(it.state == AudioRecord.STATE_INITIALIZED) }
            }
            recorder = audioRecord
            registerSilencing(audioRecord, eventWriter)
            atStage("AUDIO_RECORD_START") { audioRecord.startRecording() }
            eventWriter.write("RECORDER_STARTED", critical = true, fields = mapOf("bufferBytes" to bufferSize))

            val buffer = ByteArray(bufferSize)
            var totalBytes = existingPcmBytes(session)
            var sequence = finalizedWavs(sessionDir.listFiles()?.toList().orEmpty()).size
            var deliveredFrameCursor = 0L
            val anchorTracker = TimestampAnchorTracker(bufferSize / BYTES_PER_FRAME)
            while (!stopRequested.get()) {
                val read = try {
                    atStage("AUDIO_RECORD_READ") {
                        audioRecord.read(buffer, 0, buffer.size, AudioRecord.READ_BLOCKING)
                            .also { check(it >= 0) { "AudioRecord.read failed: $it" } }
                    }
                } catch (failure: Throwable) {
                    if (stopRequested.get()) break
                    throw failure
                }
                val budget = (session.maxPcmBytes - totalBytes).coerceAtMost(Int.MAX_VALUE.toLong()).toInt()
                if (SystemClock.elapsedRealtimeNanos() >= session.deadlineNanos || budget <= 0) {
                    stopForLimit("CAPTURE_LIMIT")
                    break
                }

                val count = minOf(read, budget) - minOf(read, budget) % BYTES_PER_FRAME
                if (count > 0) {
                    timestamp(audioRecord)?.also(eventWriter::anchor)?.let {
                        anchorTracker.observe(
                            anchor = FrameAnchor(it.framePosition, it.nanoTime),
                            deliveredFrame = deliveredFrameCursor + count / BYTES_PER_FRAME,
                        )
                    }
                    val readFirstFrame = deliveredFrameCursor
                    var offset = 0
                    while (offset < count) {
                        val chunk = currentChunk ?: openChunk(session, sessionDir, sequence++).also { currentChunk = it }
                        val written = chunk.write(
                            buffer = buffer,
                            offset = offset,
                            count = count - offset,
                            readFrameRange = readFirstFrame until deliveredFrameCursor + count / BYTES_PER_FRAME,
                            anchorTracker = anchorTracker,
                        )
                        check(written > 0)
                        offset += written
                        totalBytes += written
                        if (chunk.remainingBytes == 0) finalizeChunk(eventWriter)
                    }
                    deliveredFrameCursor += count / BYTES_PER_FRAME
                }
                if (count < read || totalBytes >= session.maxPcmBytes) {
                    stopForLimit("BYTE_LIMIT")
                    break
                }
            }
            if (!stopRequested.get()) {
                requestStopFromCapture("CAPTURE_LOOP_ENDED", session)
            } else {
                finishCapture(stopReason)
            }
        } catch (failure: Throwable) {
            if (stopRequested.get()) {
                finishCapture(stopReason)
            } else {
                failClosed(failure.stage(), failure.causeOrSelf(), session)
            }
        } finally {
            captureThread = null
        }
    }

    private fun openChunk(
        session: PocSessionState,
        directory: File,
        sequence: Int,
    ): CapturedChunk {
        val name = "${session.sessionId}-${session.bootCount}-${SystemClock.elapsedRealtimeNanos()}-${Process.myPid()}-$sequence.wav.part"
        return atStage("EVIDENCE_INIT") { CapturedChunk(WavChunk(File(directory, name))) }
            .also { writer?.write("CHUNK_OPEN", fields = mapOf("name" to name)) }
    }

    private fun finalizeChunk(eventWriter: PocEventWriter) {
        val chunk = currentChunk ?: return
        currentChunk = null
        val file = atStage("WAV_FINALIZE") { chunk.finalizeFile() }
        eventWriter.write(
            "CHUNK_FINALIZED",
            critical = true,
            fields = chunk.evidence(file.name),
        )
    }

    private fun stopForLimit(reason: String) {
        stopReason = reason
        stopRequested.set(true)
        stopSelf()
        releaseRecorderFirst()
        val session = persistedState()
        session?.let { runCatching { PocStateStore.deactivate(this, it) } }
        finishCapture(reason)
    }

    private fun requestStopFromCapture(reason: String, session: PocSessionState) {
        stopReason = reason
        stopRequested.set(true)
        stopSelf()
        releaseRecorderFirst()
        runCatching { PocStateStore.deactivate(this, session) }
        finishCapture(reason)
    }

    private fun finishCapture(reason: String) {
        if (!cleanupDone.compareAndSet(false, true)) return
        val finalizeFailure = runCatching {
            currentChunk?.let { chunk ->
                currentChunk = null
                val file = chunk.finalizeFile()
                writer?.write("CHUNK_FINALIZED", critical = true, fields = chunk.evidence(file.name))
            }
        }.exceptionOrNull()
        if (finalizeFailure != null) {
            failClosed("WAV_FINALIZE", finalizeFailure, state)
            return
        }
        writer?.write(reason, critical = true)
        writer?.close()
        stopForeground(STOP_FOREGROUND_REMOVE)
    }

    private fun stopCapture(reason: String) {
        if (!stopRequested.compareAndSet(false, true)) return
        stopReason = reason
        stopSelf()
        releaseRecorderFirst()
        val session = persistedState()?.takeIf { stopState ->
            stopState.active && stopState.bootCount == runCatching { PocStateStore.bootCount(this) }.getOrNull()
        }
        session?.let { runCatching { PocStateStore.deactivate(this, it) } }
        if (writer == null && session != null) {
            writer = runCatching {
                PocEventWriter(session.sessionDir(this), session.sessionId, session.protocol.sha256(), session.bootCount)
            }.getOrNull()
            state = session
        }
        val thread = captureThread
        if (thread != null && thread !== Thread.currentThread()) {
            thread.join(CAPTURE_JOIN_MILLIS)
            if (thread.isAlive) {
                Log.e(TAG, "Capture thread did not stop; leaving partial evidence for recovery")
                return
            }
        } else {
            finishCapture(reason)
        }
    }

    private fun failClosed(
        stage: String,
        failure: Throwable,
        session: PocSessionState?,
    ) {
        Log.e(TAG, "PoC failure at $stage", failure)
        stopRequested.set(true)
        stopSelf()
        releaseRecorderFirst()
        session?.let { runCatching { PocStateStore.deactivate(this, it) } }
        currentChunk?.closePartial()
        writer?.write("FAILURE", critical = true, fields = mapOf("stage" to stage, "exception" to failure.javaClass.name))
        writer?.close()
        stopForeground(STOP_FOREGROUND_REMOVE)
    }

    private fun releaseRecorderFirst() {
        val value = recorder
        recorder = null
        runCatching { value?.stop() }
        value?.release()
    }

    private fun persistedState(): PocSessionState? = state ?: PocStateStore.read(this).getOrNull()

    private fun promoteForeground(sessionId: String) {
        val manager = getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(NotificationChannel(CHANNEL_ID, "Sticky audio PoC", NotificationManager.IMPORTANCE_DEFAULT))
        val stopIntent = Intent(this, StickyAudioPocService::class.java).setAction(ACTION_STOP)
        val pendingStop = PendingIntent.getService(this, 0, stopIntent, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        val notification: Notification = NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_btn_speak_now)
            .setContentTitle("Sticky audio PoC recording")
            .setContentText(sessionId)
            .setOngoing(true)
            .addAction(0, "Stop", pendingStop)
            .build()
        val type = if (Build.VERSION.SDK_INT >= 29) ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE else 0
        ServiceCompat.startForeground(this, NOTIFICATION_ID, notification, type)
    }

    private fun registerSilencing(audioRecord: AudioRecord, eventWriter: PocEventWriter) {
        if (Build.VERSION.SDK_INT < 29) {
            eventWriter.write("CLIENT_SILENCED", fields = mapOf("value" to "UNSUPPORTED"))
            return
        }
        audioRecord.registerAudioRecordingCallback(
            mainExecutor,
            object : AudioManager.AudioRecordingCallback() {
                override fun onRecordingConfigChanged(configs: MutableList<AudioRecordingConfiguration>) {
                    val matching = configs.firstOrNull { it.clientAudioSessionId == audioRecord.audioSessionId }
                    eventWriter.write("CLIENT_SILENCED", fields = mapOf("value" to (matching?.isClientSilenced ?: "UNAVAILABLE")))
                }
            },
        )
    }

    private fun writeRecentExitInfo(eventWriter: PocEventWriter) {
        if (Build.VERSION.SDK_INT < 30) {
            eventWriter.write("EXIT_INFO", fields = mapOf("value" to "UNSUPPORTED"))
            return
        }
        val records = getSystemService(ActivityManager::class.java).getHistoricalProcessExitReasons(packageName, 0, 5)
        records.forEach { info ->
            eventWriter.write(
                "EXIT_INFO",
                fields = mapOf("reason" to info.reason, "status" to info.status, "timestamp" to info.timestamp),
            )
        }
    }

    private fun timestamp(audioRecord: AudioRecord): AudioTimestamp? {
        val timestamp = AudioTimestamp()
        return timestamp.takeIf { audioRecord.getTimestamp(timestamp, AudioTimestamp.TIMEBASE_BOOTTIME) == AudioRecord.SUCCESS }
    }

    private fun existingPcmBytes(session: PocSessionState): Long =
        session.sessionDir(this).listFiles().orEmpty().sumOf { file ->
            when {
                file.name.endsWith(".wav") -> (file.length() - 44).coerceAtLeast(0)
                file.name.endsWith(".wav.part") -> (file.length() - 44).coerceAtLeast(0)
                else -> 0
            }
        }

    private fun protocol(intent: Intent): PocProtocol? {
        val values = PocProtocol.keys.associateWith { key -> intent.getStringExtra(key).orEmpty() }
        return PocProtocol.parse(values).getOrNull()
    }

    companion object {
        const val ACTION_START = "me.matsumo.recoder.poc.START"
        const val ACTION_STOP = "me.matsumo.recoder.poc.STOP"
        const val CHANNEL_ID = "sticky-audio-poc"
        private const val CAPTURE_JOIN_MILLIS = 5_000L
        private const val NOTIFICATION_ID = 29021
        private const val TAG = "StickyAudioPoc"
    }
}

private class PocStageFailure(val stageName: String, cause: Throwable) : RuntimeException(cause)

private inline fun <T> atStage(stage: String, block: () -> T): T = try {
    block()
} catch (failure: PocStageFailure) {
    throw failure
} catch (failure: Throwable) {
    throw PocStageFailure(stage, failure)
}

private fun Throwable.stage(): String = (this as? PocStageFailure)?.stageName ?: "CAPTURE"

private fun Throwable.causeOrSelf(): Throwable = (this as? PocStageFailure)?.cause ?: this

/** WAV chunk と実測 frame/time range を同じ寿命で保持する。 */
private class CapturedChunk(private val wav: WavChunk) {
    private var firstFramePosition: Long? = null
    private var lastFramePositionExclusive: Long? = null
    private var mappingStatus = "UNAVAILABLE"
    private var captureStartNanos: Long? = null
    private var captureEndNanos: Long? = null
    private var toleranceFrames = 0
    private var toleranceNanos = 0L
    private var startMapping: EndpointMapping? = null
    private var endMapping: EndpointMapping? = null

    val pcmBytes: Int
        get() = wav.pcmBytes

    val remainingBytes: Int
        get() = wav.remainingBytes

    fun write(
        buffer: ByteArray,
        offset: Int,
        count: Int,
        readFrameRange: LongRange,
        anchorTracker: TimestampAnchorTracker,
    ): Int {
        val written = wav.write(buffer, offset, count)
        if (written == 0) return 0
        val frameRange = deliveredFrameRange(readFrameRange.first, offset, written)
        val pieceFirst = frameRange.first
        val pieceLast = frameRange.last + 1
        val readEndFrame = readFrameRange.last + 1
        val previousLast = lastFramePositionExclusive
        check(previousLast == null || previousLast == pieceFirst)
        if (firstFramePosition == null) {
            firstFramePosition = pieceFirst
            val start = anchorTracker.mapEndpoint(pieceFirst, readEndFrame)
            captureStartNanos = start.bootNanos
            mappingStatus = start.status
            startMapping = start
        }
        lastFramePositionExclusive = pieceLast
        val end = anchorTracker.mapEndpoint(pieceLast, readEndFrame)
        captureEndNanos = end.bootNanos
        endMapping = end
        if (mappingStatus == "AVAILABLE" || end.status == "DISCONTINUOUS") mappingStatus = end.status
        toleranceFrames = anchorTracker.bufferFrameCount
        toleranceNanos = anchorTracker.toleranceNanos
        return written
    }

    fun finalizeFile(): File = wav.finalizeFile()

    fun closePartial() = wav.closePartial()

    fun evidence(name: String): Map<String, Any?> {
        val firstFrame = firstFramePosition
        val lastFrame = lastFramePositionExclusive
        return mapOf(
            "name" to name,
            "pcmBytes" to pcmBytes,
            "frameAxis" to "DELIVERED_PCM_SINCE_RECORDER_START",
            "firstFramePosition" to firstFrame,
            "lastFramePositionExclusive" to lastFrame,
            "captureStartNanos" to captureStartNanos,
            "captureEndNanos" to captureEndNanos,
            "mappingStatus" to mappingStatus,
            "mappingToleranceFrames" to toleranceFrames,
            "mappingUncertaintyNanos" to toleranceNanos,
            "mappingStartAnchorFramePosition" to startMapping?.anchor?.framePosition,
            "mappingStartAnchorBootNanos" to startMapping?.anchor?.bootNanos,
            "mappingStartExtrapolationFrames" to startMapping?.extrapolationFrames,
            "mappingStartFreshnessFrames" to startMapping?.freshnessFrames,
            "mappingEndAnchorFramePosition" to endMapping?.anchor?.framePosition,
            "mappingEndAnchorBootNanos" to endMapping?.anchor?.bootNanos,
            "mappingEndExtrapolationFrames" to endMapping?.extrapolationFrames,
            "mappingEndFreshnessFrames" to endMapping?.freshnessFrames,
        )
    }
}
