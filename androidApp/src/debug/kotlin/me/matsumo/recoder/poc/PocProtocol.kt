package me.matsumo.recoder.poc

import java.security.MessageDigest

/** 既知信号の固定試行条件。 */
internal data class PocProtocol(
    val version: Int,
    val signalId: String,
    val signalAssetSha256: String,
    val playbackVolumePercent: Int,
    val distanceCm: Int,
    val emissionIntervalMs: Int,
) {
    fun normalized(): String = sortedMapOf(
        "DISTANCE_CM" to distanceCm.toString(),
        "EMISSION_INTERVAL_MS" to emissionIntervalMs.toString(),
        "PLAYBACK_VOLUME_PERCENT" to playbackVolumePercent.toString(),
        "PROTOCOL_VERSION" to version.toString(),
        "SIGNAL_ASSET_SHA256" to signalAssetSha256,
        "SIGNAL_ID" to signalId,
    ).entries.joinToString(separator = "", transform = { "${it.key}=${it.value}\n" })

    fun sha256(): String = MessageDigest.getInstance("SHA-256")
        .digest(normalized().toByteArray())
        .joinToString("") { "%02x".format(it) }

    companion object {
        val keys = setOf(
            "PROTOCOL_VERSION",
            "SIGNAL_ID",
            "SIGNAL_ASSET_SHA256",
            "PLAYBACK_VOLUME_PERCENT",
            "DISTANCE_CM",
            "EMISSION_INTERVAL_MS",
        )

        fun parse(values: Map<String, String>): Result<PocProtocol> = runCatching {
            require(values.keys == keys) { "Protocol keys must match the allowlist" }
            require(values.getValue("PROTOCOL_VERSION") == "1") { "Unsupported protocol version" }
            require(values.getValue("SIGNAL_ID").matches(Regex("[A-Za-z0-9_-]{1,64}"))) { "Invalid signal ID" }
            require(values.getValue("SIGNAL_ASSET_SHA256").matches(Regex("[0-9a-f]{64}"))) { "Invalid asset hash" }

            val volume = values.getValue("PLAYBACK_VOLUME_PERCENT").strictInt(1..100)
            val distance = values.getValue("DISTANCE_CM").strictInt(1..500)
            val interval = values.getValue("EMISSION_INTERVAL_MS").strictInt(1_000..60_000)

            PocProtocol(1, values.getValue("SIGNAL_ID"), values.getValue("SIGNAL_ASSET_SHA256"), volume, distance, interval)
        }
    }
}

private fun String.strictInt(range: IntRange): Int {
    require(matches(Regex("[0-9]+"))) { "Expected an unsigned decimal" }
    return toInt().also { require(it in range) { "Value outside $range" } }
}
