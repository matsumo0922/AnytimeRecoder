package me.matsumo.recoder.poc

import android.content.Context
import android.provider.Settings
import android.util.AtomicFile
import org.json.JSONObject
import java.io.File
import java.util.UUID

/** Sticky 再生成に必要な最小セッション状態。 */
internal data class PocSessionState(
    val sessionId: String,
    val active: Boolean,
    val bootCount: Int,
    val startedElapsedRealtimeNanos: Long,
    val deadlineNanos: Long,
    val maxPcmBytes: Long,
    val protocol: PocProtocol,
) {
    fun sessionDir(context: Context): File = File(PocStateStore.root(context), sessionId).canonicalFile.also {
        check(it.parentFile == PocStateStore.root(context).canonicalFile) { "Session escaped root" }
    }
}

/** no-backup 領域の active session を AtomicFile で管理する。 */
internal object PocStateStore {
    fun root(context: Context) = File(context.noBackupFilesDir, "sticky-audio-poc")
    private fun file(context: Context) = AtomicFile(File(root(context), "session-state.json"))

    fun new(context: Context, protocol: PocProtocol): PocSessionState {
        val startedNanos = android.os.SystemClock.elapsedRealtimeNanos()
        return PocSessionState(
            sessionId = UUID.randomUUID().toString(),
            active = true,
            bootCount = bootCount(context),
            startedElapsedRealtimeNanos = startedNanos,
            deadlineNanos = startedNanos + MAX_CAPTURE_SECONDS * 1_000_000_000L,
            maxPcmBytes = MAX_PCM_BYTES,
            protocol = protocol,
        )
    }

    fun write(context: Context, state: PocSessionState) {
        root(context).mkdirs().also { check(it || root(context).isDirectory) }
        val atomic = file(context)
        val stream = atomic.startWrite()
        try {
            stream.write(state.json().toString().toByteArray())
            atomic.finishWrite(stream)
        } catch (failure: Throwable) {
            atomic.failWrite(stream)
            throw failure
        }
    }

    fun read(context: Context): Result<PocSessionState> = runCatching {
        val json = file(context).openRead().bufferedReader().use { JSONObject(it.readText()) }
        val protocolJson = json.getJSONObject("protocol")
        val protocol = PocProtocol.parse(PocProtocol.keys.associateWith(protocolJson::getString)).getOrThrow()
        val sessionId = json.getString("sessionId")
        require(runCatching { UUID.fromString(sessionId).toString() == sessionId }.getOrDefault(false))

        PocSessionState(
            sessionId = sessionId,
            active = json.getBoolean("active"),
            bootCount = json.getInt("bootCount"),
            startedElapsedRealtimeNanos = json.getLong("startedElapsedRealtimeNanos"),
            deadlineNanos = json.getLong("deadlineNanos"),
            maxPcmBytes = json.getLong("maxPcmBytes"),
            protocol = protocol,
        )
    }

    fun deactivate(context: Context, state: PocSessionState) = write(context, state.copy(active = false))

    fun bootCount(context: Context): Int = Settings.Global.getInt(context.contentResolver, Settings.Global.BOOT_COUNT)
}

private fun PocSessionState.json() = JSONObject().apply {
    put("sessionId", sessionId)
    put("active", active)
    put("bootCount", bootCount)
    put("startedElapsedRealtimeNanos", startedElapsedRealtimeNanos)
    put("deadlineNanos", deadlineNanos)
    put("maxPcmBytes", maxPcmBytes)
    put("sampleRate", SAMPLE_RATE)
    put("bytesPerFrame", BYTES_PER_FRAME)
    put(
        "protocol",
        JSONObject(
            protocol.normalized().lineSequence().filter(String::isNotEmpty).associate {
                val (key, value) = it.split('=', limit = 2)
                key to value
            },
        ),
    )
}
