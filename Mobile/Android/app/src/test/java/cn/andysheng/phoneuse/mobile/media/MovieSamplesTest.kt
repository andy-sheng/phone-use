package cn.andysheng.phoneuse.mobile.media

import cn.andysheng.phoneuse.mobile.media.MovieWriter.Start
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.ByteBuffer

class MovieSamplesTest {
    @Test
    fun avccBecomesAnnexB() {
        val data = byteArrayOf(7, 7) + byteArrayOf(0, 0, 0, 2, 0x09, 0x10) + byteArrayOf(0, 0, 0, 3, 0x65, 1, 2)
        assertArrayEquals(
            byteArrayOf(0, 0, 0, 1, 0x09, 0x10, 0, 0, 0, 1, 0x65, 1, 2),
            H264Samples.annexB(data, 2),
        )
    }

    @Test
    fun malformedAccessUnitsAreRefused() {
        // A length past the end, a zero length, a length that overflows, and nothing at all.
        assertNull(H264Samples.annexB(byteArrayOf(0, 0, 0, 5, 1, 2), 0))
        assertNull(H264Samples.annexB(byteArrayOf(0, 0, 0, 0, 1), 0))
        assertNull(H264Samples.annexB(byteArrayOf(0xFF.toByte(), 0xFF.toByte(), 0xFF.toByte(), 0xFF.toByte(), 1), 0))
        assertNull(H264Samples.annexB(byteArrayOf(1, 2), 2))
    }

    @Test
    fun writingIntoABufferThatIsTooSmallWritesNothing() {
        val buffer = ByteBuffer.allocate(5)
        assertFalse(H264Samples.writeAnnexB(byteArrayOf(0, 0, 0, 2, 1, 2), 0, buffer))
        assertEquals(0, buffer.position())

        val broken = ByteBuffer.allocate(32)
        assertFalse(H264Samples.writeAnnexB(byteArrayOf(0, 0, 0, 1, 9, 0, 0, 0, 7, 1), 0, broken))
        assertEquals(0, broken.position())
    }

    @Test
    fun parameterSetsSplitIntoSpsAndPps() {
        val sps = byteArrayOf(0x67, 0x64)
        val pps = byteArrayOf(0x68, 0x01)
        val (spsList, ppsList) = H264Samples.split(listOf(sps, pps))!!
        assertEquals(listOf(sps), spsList)
        assertEquals(listOf(pps), ppsList)
        assertNull(H264Samples.split(listOf(sps)))
        assertNull(H264Samples.split(listOf(byteArrayOf(), pps)))
        assertArrayEquals(byteArrayOf(0, 0, 0, 1, 0x67, 0x64), H264Samples.annexB(listOf(sps)))
    }

    @Test
    fun parameterSetsCompareByContent() {
        assertTrue(H264Samples.sameSets(listOf(byteArrayOf(1, 2), byteArrayOf(3)), listOf(byteArrayOf(1, 2), byteArrayOf(3))))
        assertFalse(H264Samples.sameSets(listOf(byteArrayOf(1, 2)), listOf(byteArrayOf(1, 3))))
        assertFalse(H264Samples.sameSets(listOf(byteArrayOf(1)), listOf(byteArrayOf(1), byteArrayOf(2))))
        assertFalse(H264Samples.sameSets(null, listOf(byteArrayOf(1))))
    }

    @Test
    fun audioSpecificConfigGivesRateAndChannels() {
        assertEquals(48_000 to 2, AudioSpecificConfig.parse(byteArrayOf(0x11, 0x90.toByte())))
        assertEquals(44_100 to 1, AudioSpecificConfig.parse(byteArrayOf(0x12, 0x08)))
        assertNull(AudioSpecificConfig.parse(byteArrayOf(0x11)))
        // Six channels are more than the sound is played or recorded with.
        assertNull(AudioSpecificConfig.parse(byteArrayOf(0x11, 0xB0.toByte())))
    }

    @Test
    fun aMovieWithoutSoundStartsAtItsFirstPicture() {
        assertEquals(Start.WAIT, MovieWriter.decide(false, false, false, false, 0, 0))
        assertEquals(Start.WAIT, MovieWriter.decide(true, false, false, false, 0, 0))
        assertEquals(Start.WITHOUT_SOUND, MovieWriter.decide(true, true, false, false, 0, 100))
    }

    @Test
    fun aMovieWithSoundWaitsForItsFirstFrame() {
        assertEquals(Start.WAIT, MovieWriter.decide(true, true, true, false, 0, 100))
        assertEquals(Start.WAIT, MovieWriter.decide(true, true, true, false, MovieWriter.SOUND_WAIT_US - 1, 100))
        assertEquals(Start.WITH_SOUND, MovieWriter.decide(true, true, true, true, 10, 100))
        // Sound before any picture still waits, or the picture's track could end up empty.
        assertEquals(Start.WAIT, MovieWriter.decide(true, false, true, true, 0, 100))
    }

    @Test
    fun aMovieStartsWithoutSoundThatDoesNotCome() {
        assertEquals(Start.WITHOUT_SOUND, MovieWriter.decide(true, true, true, false, MovieWriter.SOUND_WAIT_US, 100))
        assertEquals(Start.WITHOUT_SOUND, MovieWriter.decide(true, true, true, false, 0, MovieWriter.MAXIMUM_PENDING_BYTES))
    }

    @Test
    fun movieEnds() {
        // Where the user stopped, but never before the last picture has shown a frame.
        assertEquals(5_000_000L, ScreenRecorder.movieEndUs(2_000_000, 5_000_000, false))
        assertEquals(2_000_000L + ScreenRecorder.FRAME_US, ScreenRecorder.movieEndUs(2_000_000, 2_010_000, false))
        // An interrupted recording ends after its last picture.
        assertEquals(2_000_000L + ScreenRecorder.FRAME_US, ScreenRecorder.movieEndUs(2_000_000, 9_000_000, true))
        assertEquals(33_333L, ScreenRecorder.FRAME_US)
    }
}
