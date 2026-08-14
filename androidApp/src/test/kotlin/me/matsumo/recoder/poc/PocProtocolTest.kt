package me.matsumo.recoder.poc

import kotlin.test.Test
import kotlin.test.assertTrue

class PocProtocolTest {
    @Test
    fun rejectsUnknownAndExecutableProtocolValues() {
        val valid = mapOf(
            "PROTOCOL_VERSION" to "1",
            "SIGNAL_ID" to "fixed_pattern",
            "SIGNAL_ASSET_SHA256" to "a".repeat(64),
            "PLAYBACK_VOLUME_PERCENT" to "80",
            "DISTANCE_CM" to "20",
            "EMISSION_INTERVAL_MS" to "5000",
        )
        assertTrue(PocProtocol.parse(valid).isSuccess)
        assertTrue(PocProtocol.parse(valid + ("UNKNOWN" to "x")).isFailure)
        assertTrue(PocProtocol.parse(valid + ("SIGNAL_ID" to "$(touch_bad)")).isFailure)
    }
}
