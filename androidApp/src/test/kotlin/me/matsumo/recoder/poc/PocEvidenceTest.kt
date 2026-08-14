package me.matsumo.recoder.poc

import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.io.path.createTempDirectory
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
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
        assertEquals(1_999_937_500, mapFrameToBootNanos(15_999, anchor))
    }

    @Test
    fun partialPcmSampleIsNotWritten() {
        val directory = createTempDirectory("sticky-audio-poc-test").toFile()
        try {
            val chunk = WavChunk(File(directory, "partial.wav.part"))
            chunk.write(byteArrayOf(1, 2, 3), 0, 3)
            val wav = chunk.finalizeFile()
            assertEquals(46, wav.length())
            assertTrue(wav.name.endsWith(".wav"))
        } finally {
            directory.deleteRecursively()
        }
    }

    @Test
    fun timestampJitterWithinBufferDurationIsAvailable() {
        val tracker = TimestampAnchorTracker(bufferFrameCount = 1_600)
        tracker.observe(FrameAnchor(0, 1_000_000_000), deliveredFrame = 0)
        tracker.observe(FrameAnchor(1_600, 1_101_000_000), deliveredFrame = 1_600)
        assertEquals("AVAILABLE", tracker.status)
        assertEquals("AVAILABLE", tracker.mapEndpoint(1_600, 1_600).status)
    }

    @Test
    fun extremeTimestampSlopeIsDiscontinuous() {
        val tracker = TimestampAnchorTracker(bufferFrameCount = 1_600)
        tracker.observe(FrameAnchor(0, 1_000_000_000), deliveredFrame = 0)
        tracker.observe(FrameAnchor(16_000_000, 1_100_000_000), deliveredFrame = 1_600)
        assertEquals("DISCONTINUOUS", tracker.status)
    }

    @Test
    fun toleratedStepResidualCannotAccumulate() {
        val tracker = TimestampAnchorTracker(bufferFrameCount = 1_600)
        tracker.observe(FrameAnchor(0, 1_000_000_000), deliveredFrame = 0)
        tracker.observe(FrameAnchor(1_600, 1_200_000_000), deliveredFrame = 1_600)
        tracker.observe(FrameAnchor(3_200, 1_400_000_000), deliveredFrame = 3_200)
        assertEquals("DISCONTINUOUS", tracker.status)
    }

    @Test
    fun repeatedTimestampDoesNotRefreshFreshness() {
        val tracker = TimestampAnchorTracker(bufferFrameCount = 1_600)
        val anchor = FrameAnchor(0, 1_000_000_000)
        tracker.observe(anchor, deliveredFrame = 0)
        tracker.observe(anchor, deliveredFrame = 1_600)
        assertEquals("UNAVAILABLE", tracker.mapEndpoint(0, deliveredFrame = 1_601).status)
    }

    @Test
    fun endpointOutsideBufferExtrapolationIsUnavailable() {
        val tracker = TimestampAnchorTracker(bufferFrameCount = 1_600)
        tracker.observe(FrameAnchor(1_600, 1_000_000_000), deliveredFrame = 1_600)
        assertEquals("UNAVAILABLE", tracker.mapEndpoint(3_201, deliveredFrame = 1_600).status)
    }

    @Test
    fun deliveredFrameCursorUsesReadBytesInsteadOfTimestampPosition() {
        assertEquals(10_100L..10_299L, deliveredFrameRange(10_000, 200, 400))
    }

    @Test
    fun wavChunkNeverCrossesTenSecondBoundary() {
        val directory = createTempDirectory("sticky-audio-poc-boundary-test").toFile()
        try {
            val chunk = WavChunk(File(directory, "exact.wav.part"))
            val buffer = ByteArray(CHUNK_PCM_BYTES + 42)
            assertEquals(CHUNK_PCM_BYTES, chunk.write(buffer, 0, buffer.size))
            assertEquals(0, chunk.remainingBytes)
            assertEquals(CHUNK_PCM_BYTES + 44L, chunk.finalizeFile().length())
        } finally {
            directory.deleteRecursively()
        }
    }

    @Test
    fun processInstanceMakesEventFileUniqueWhenPidIsReused() {
        val first = eventFileName(42, 123, "00000000-0000-4000-8000-000000000001")
        val second = eventFileName(42, 123, "00000000-0000-4000-8000-000000000002")
        assertTrue(first != second)
    }

    private fun ByteArray.intAt(offset: Int) = ByteBuffer.wrap(this, offset, 4).order(ByteOrder.LITTLE_ENDIAN).int
}
