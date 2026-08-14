package me.matsumo.recoder.poc

import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.io.path.createTempDirectory
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue

class PocEvidenceTest {
    @Test
    fun wavHeaderFinalizesPcmLength() {
        val header = wavHeader(3_200)
        assertContentEquals("RIFF".toByteArray(), header.copyOfRange(0, 4))
        assertEquals(3_236, header.intAt(4))
        assertEquals(3_200, header.intAt(40))
    }

    @Test
    fun partialWavIsExcluded() {
        val result = finalizedWavs(listOf(File("ok.wav"), File("partial.wav.part"), File("events.jsonl")))
        assertEquals(listOf("ok.wav"), result.map(File::getName))
    }

    @Test
    fun frameRangeMapsFromBootTimeAnchor() {
        val anchor = FrameAnchor(framePosition = 16_000, bootNanos = 2_000_000_000)
        assertEquals(3_000_000_000, mapFrameToBootNanos(32_000, anchor))
        assertNull(mapFrameToBootNanos(15_999, anchor))
    }

    @Test
    fun partialPcmSampleIsNotWritten() {
        val directory = createTempDirectory("sticky-audio-poc-test").toFile()
        try {
            val chunk = WavChunk(File(directory, "partial.wav.part"))
            chunk.write(byteArrayOf(1, 2, 3), 3)
            val wav = chunk.finalizeFile()
            assertEquals(46, wav.length())
            assertTrue(wav.name.endsWith(".wav"))
        } finally {
            directory.deleteRecursively()
        }
    }

    private fun ByteArray.intAt(offset: Int) = ByteBuffer.wrap(this, offset, 4).order(ByteOrder.LITTLE_ENDIAN).int
}
