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

    @Volatile
    private var captureThread: Thread? = null

    @Volatile
    private var recorder: AudioRecord? = null

    @Volatile
    private var currentChunk: WavChunk? = null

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
            if (!restored) PocStateStore.write(this, requestedState)
            startPipeline(requestedState, restored)
            START_STICKY
        }.getOrElse { failure ->
            failClosed("START_PIPELINE", failure, requestedState)
            START_NOT_STICKY
        }
    }

    override fun onDestroy() {
        if (!stopRequested.get()) releaseRecorderFirst()
        super.onDestroy()
    }

    private fun startPipeline(session: PocSessionState, restored: Boolean) {
        val sessionDir = session.sessionDir(this)
        check(sessionDir.mkdirs() || sessionDir.isDirectory) { "Cannot create evidence directory" }
        val eventWriter = PocEventWriter(sessionDir, session.sessionId, session.protocol.sha256(), session.bootCount)
        writer = eventWriter
        state = session
        eventWriter.write("SERVICE_START", critical = true, fields = mapOf("nullIntent" to restored))
        writeRecentExitInfo(eventWriter)
        promoteForeground(session.sessionId)
        eventWriter.write("FOREGROUND_PROMOTED", critical = true)

        captureThread = thread(name = "sticky-audio-poc-capture") { capture(session, sessionDir, eventWriter) }
    }

    @Suppress("CyclomaticComplexMethod", "NestedBlockDepth")
    private fun capture(
        session: PocSessionState,
        sessionDir: File,
        eventWriter: PocEventWriter,
    ) {
        try {
            check(ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED)
            val minimum = AudioRecord.getMinBufferSize(SAMPLE_RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
            check(minimum > 0) { "Unsupported AudioRecord buffer: $minimum" }
            val bufferSize = max(minimum, SAMPLE_RATE * BYTES_PER_FRAME / 10).let { it - it % BYTES_PER_FRAME }
            val audioRecord = AudioRecord(
                MediaRecorder.AudioSource.MIC,
                SAMPLE_RATE,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
                bufferSize,
            )
            check(audioRecord.state == AudioRecord.STATE_INITIALIZED)
            recorder = audioRecord
            registerSilencing(audioRecord, eventWriter)
            audioRecord.startRecording()
            eventWriter.write("RECORDER_STARTED", critical = true, fields = mapOf("bufferBytes" to bufferSize))

            val buffer = ByteArray(bufferSize)
            var totalBytes = existingPcmBytes(session)
            var sequence = finalizedWavs(sessionDir.listFiles()?.toList().orEmpty()).size
            var framePosition = totalBytes / BYTES_PER_FRAME
            while (!stopRequested.get()) {
                val read = audioRecord.read(buffer, 0, buffer.size, AudioRecord.READ_BLOCKING)
                if (read < 0) error("AudioRecord.read failed: $read")
                val budget = (session.maxPcmBytes - totalBytes).coerceAtMost(Int.MAX_VALUE.toLong()).toInt()
                if (SystemClock.elapsedRealtimeNanos() >= session.deadlineNanos || budget <= 0) {
                    stopForLimit("CAPTURE_LIMIT")
                    break
                }

                val count = minOf(read, budget) - minOf(read, budget) % BYTES_PER_FRAME
                if (count > 0) {
                    val chunk = currentChunk ?: openChunk(session, sessionDir, sequence++).also { currentChunk = it }
                    chunk.write(buffer, count)
                    totalBytes += count
                    framePosition += count / BYTES_PER_FRAME
                    timestamp(audioRecord)?.let(eventWriter::anchor)
                    if (chunk.pcmBytes >= CHUNK_PCM_BYTES) finalizeChunk(eventWriter, framePosition)
                }
                if (count < read || totalBytes >= session.maxPcmBytes) {
                    stopForLimit("BYTE_LIMIT")
                    break
                }
            }
            if (!stopRequested.get()) stopCapture("CAPTURE_LOOP_ENDED")
        } catch (failure: Throwable) {
            failClosed("CAPTURE", failure, session)
        }
    }

    private fun openChunk(
        session: PocSessionState,
        directory: File,
        sequence: Int,
    ): WavChunk {
        val name = "${session.sessionId}-${session.bootCount}-${SystemClock.elapsedRealtimeNanos()}-${Process.myPid()}-$sequence.wav.part"
        return WavChunk(File(directory, name)).also { writer?.write("CHUNK_OPEN", fields = mapOf("name" to name)) }
    }

    private fun finalizeChunk(eventWriter: PocEventWriter, lastFrame: Long) {
        val chunk = currentChunk ?: return
        currentChunk = null
        val file = chunk.finalizeFile()
        eventWriter.write(
            "CHUNK_FINALIZED",
            critical = true,
            fields = mapOf("name" to file.name, "pcmBytes" to chunk.pcmBytes, "lastFramePosition" to lastFrame),
        )
    }

    private fun stopForLimit(reason: String) {
        stopRequested.set(true)
        stopSelf()
        releaseRecorderFirst()
        state?.let { runCatching { PocStateStore.deactivate(this, it) } }
        runCatching {
            currentChunk?.let { chunk ->
                currentChunk = null
                chunk.finalizeFile()
            }
        }
        writer?.write(reason, critical = true)
        writer?.close()
        stopForeground(STOP_FOREGROUND_REMOVE)
    }

    private fun stopCapture(reason: String) {
        if (!stopRequested.compareAndSet(false, true)) return
        stopSelf()
        releaseRecorderFirst()
        state?.let { runCatching { PocStateStore.deactivate(this, it) } }
        runCatching {
            currentChunk?.let { chunk ->
                currentChunk = null
                chunk.finalizeFile()
            }
        }
        writer?.write(reason, critical = true)
        writer?.close()
        stopForeground(STOP_FOREGROUND_REMOVE)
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
        private const val NOTIFICATION_ID = 29021
        private const val TAG = "StickyAudioPoc"
    }
}
