package me.matsumo.recoder.poc

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.media.AudioFormat
import android.media.AudioRecord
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

/** Sticky 再生成後も PCM WAV の保存を継続する debug-only Service。 */
class StickyAudioPocService : Service() {
    private val stopRequested = AtomicBoolean(false)
    private val cleanupDone = AtomicBoolean(false)

    @Volatile
    private var captureThread: Thread? = null

    @Volatile
    private var recorder: AudioRecord? = null

    @Volatile
    private var currentChunk: WavChunk? = null

    @Volatile
    private var state: PocSessionState? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(
        intent: Intent?,
        flags: Int,
        startId: Int,
    ): Int {
        if (intent?.action == ACTION_STOP) {
            stopCapture()
            return START_NOT_STICKY
        }
        if (stopRequested.get()) return START_NOT_STICKY
        if (captureThread?.isAlive == true) return START_STICKY

        if (intent?.action != null && intent.action != ACTION_START) {
            stopSelf()
            return START_NOT_STICKY
        }
        val restored = intent == null
        val requestedState = if (restored) {
            PocStateStore.read(this).getOrNull()
        } else {
            PocStateStore.new(this)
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
            startPipeline(requestedState)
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

    private fun startPipeline(session: PocSessionState) {
        val sessionDir = atStage("STORAGE_INIT") {
            session.sessionDir(this).also { check(it.mkdirs() || it.isDirectory) { "Cannot create evidence directory" } }
        }
        state = session
        atStage("FOREGROUND_PROMOTION") { promoteForeground(session.sessionId) }

        captureThread = thread(name = "sticky-audio-poc-capture") { capture(session, sessionDir) }
    }

    @Suppress("CyclomaticComplexMethod", "LongMethod", "NestedBlockDepth")
    private fun capture(session: PocSessionState, sessionDir: File) {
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
            atStage("AUDIO_RECORD_START") { audioRecord.startRecording() }

            val buffer = ByteArray(bufferSize)
            var totalBytes = existingPcmBytes(session)
            var sequence = finalizedWavs(sessionDir.listFiles()?.toList().orEmpty()).size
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
                    stopForLimit()
                    break
                }

                val count = minOf(read, budget) - minOf(read, budget) % BYTES_PER_FRAME
                if (count > 0) {
                    var offset = 0
                    while (offset < count) {
                        val chunk = currentChunk ?: openChunk(session, sessionDir, sequence++).also { currentChunk = it }
                        val written = chunk.write(buffer, offset, count - offset)
                        check(written > 0)
                        offset += written
                        totalBytes += written
                        if (chunk.remainingBytes == 0) finalizeChunk()
                    }
                }
                if (count < read || totalBytes >= session.maxPcmBytes) {
                    stopForLimit()
                    break
                }
            }
            if (!stopRequested.get()) {
                requestStopFromCapture(session)
            } else {
                finishCapture()
            }
        } catch (failure: Throwable) {
            if (stopRequested.get()) {
                finishCapture()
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
    ): WavChunk {
        val name = "${session.sessionId}-${session.bootCount}-${SystemClock.elapsedRealtimeNanos()}-${Process.myPid()}-$sequence.wav.part"
        return atStage("STORAGE_INIT") { WavChunk(File(directory, name)) }
    }

    private fun finalizeChunk() {
        val chunk = currentChunk ?: return
        currentChunk = null
        atStage("WAV_FINALIZE") { chunk.finalizeFile() }
    }

    private fun stopForLimit() {
        stopRequested.set(true)
        stopSelf()
        releaseRecorderFirst()
        val session = persistedState()
        session?.let { runCatching { PocStateStore.deactivate(this, it) } }
        finishCapture()
    }

    private fun requestStopFromCapture(session: PocSessionState) {
        stopRequested.set(true)
        stopSelf()
        releaseRecorderFirst()
        runCatching { PocStateStore.deactivate(this, session) }
        finishCapture()
    }

    private fun finishCapture() {
        if (!cleanupDone.compareAndSet(false, true)) return
        val finalizeFailure = runCatching {
            currentChunk?.let { chunk ->
                currentChunk = null
                chunk.finalizeFile()
            }
        }.exceptionOrNull()
        if (finalizeFailure != null) {
            failClosed("WAV_FINALIZE", finalizeFailure, state)
            return
        }
        stopForeground(STOP_FOREGROUND_REMOVE)
    }

    private fun stopCapture() {
        if (!stopRequested.compareAndSet(false, true)) return
        stopSelf()
        releaseRecorderFirst()
        val session = persistedState()?.takeIf(PocSessionState::active)
        session?.let { runCatching { PocStateStore.deactivate(this, it) } }
        val thread = captureThread
        if (thread != null && thread !== Thread.currentThread()) {
            thread.join(CAPTURE_JOIN_MILLIS)
            if (thread.isAlive) {
                Log.e(TAG, "Capture thread did not stop; leaving the partial WAV")
                return
            }
        } else {
            finishCapture()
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

    private fun existingPcmBytes(session: PocSessionState): Long =
        session.sessionDir(this).listFiles().orEmpty().sumOf { file ->
            when {
                file.name.endsWith(".wav") -> (file.length() - 44).coerceAtLeast(0)
                file.name.endsWith(".wav.part") -> (file.length() - 44).coerceAtLeast(0)
                else -> 0
            }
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
