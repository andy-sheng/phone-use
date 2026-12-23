package cn.andysheng.phoneuse.mobile.media

import cn.andysheng.phoneuse.mobile.R
import cn.andysheng.phoneuse.mobile.string
import cn.andysheng.phoneuse.remote.RemoteAudioPacket
import cn.andysheng.phoneuse.remote.RemoteVideoPacket
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

class ScreenRecorderTest {
    @get:Rule val folder = TemporaryFolder()

    private val sink = FakeSink()
    private var now = 0L
    private var keyFrameRequests = 0
    private val interruptions = mutableListOf<String>()

    private fun recorder(audio: ByteArray? = null, open: (File) -> MovieSink = { sink.open(it) }) =
        ScreenRecorder(folder.root, DEVICE, audio, open) { now }.also {
            it.onNeedsKeyFrame = { keyFrameRequests++ }
            it.onInterrupted = { message -> interruptions += message }
        }

    @Test
    fun startsAtTheFirstKeyFrameWithParameterSets() {
        val recorder = recorder()
        assertTrue(recorder.start())
        assertFalse(recorder.start())
        assertEquals(1, keyFrameRequests)

        recorder.append(video(100), DEVICE)
        recorder.append(video(200, key = true, sets = emptyList()), DEVICE)
        assertNull(sink.file)

        recorder.append(video(1_000, key = true), DEVICE)
        assertEquals(listOf(SPS), sink.sps)
        assertEquals(listOf(PPS), sink.pps)
        assertEquals(1080 to 2400, sink.size)
        assertEquals(listOf(0L to true), sink.frames.map { it.timeUs to it.key })
    }

    @Test
    fun timesFramesFromTheFirstAndKeepsThemIncreasing() {
        val recorder = recorder()
        recorder.start()
        recorder.append(video(5_000_000, key = true), DEVICE)
        recorder.append(video(5_040_000), DEVICE)
        recorder.append(video(5_040_000), DEVICE)
        recorder.append(video(5_020_000), DEVICE)
        recorder.append(video(5_080_000), "another device")
        recorder.append(video(5_100_000), DEVICE)
        assertEquals(listOf(0L, 40_000L, 100_000L), sink.frames.map { it.timeUs })
        assertEquals(listOf(true, false, false), sink.frames.map { it.key })
    }

    @Test
    fun writesAnnexBSamples() {
        val recorder = recorder()
        recorder.start()
        recorder.append(video(0, key = true, nal = byteArrayOf(0x65, 7, 8)), DEVICE)
        assertArrayEquals(byteArrayOf(0, 0, 0, 1, 0x65, 7, 8), sink.frames.single().sample)
    }

    @Test
    fun aMalformedFrameWaitsForTheNextKeyFrame() {
        val recorder = recorder()
        recorder.start()
        recorder.append(video(0, key = true), DEVICE)
        val broken = RemoteVideoPacket(null, false, 1080, 2400, 10, emptyList(), byteArrayOf(0, 0, 0, 9, 1), 0)
        recorder.append(broken, DEVICE)
        assertEquals(2, keyFrameRequests)
        recorder.append(video(20), DEVICE)
        recorder.append(video(30, key = true), DEVICE)
        recorder.append(video(40), DEVICE)
        assertEquals(listOf(0L, 30L, 40L), sink.frames.map { it.timeUs })
        assertTrue(interruptions.isEmpty())
    }

    @Test
    fun holdsTheLastPictureUntilStopped() = runBlocking {
        val recorder = recorder()
        recorder.start()
        now = 1_000_000_000
        recorder.append(video(7_000_000, key = true), DEVICE)
        recorder.append(video(7_500_000), DEVICE)
        now += 3_000_000_000
        val result = recorder.finish()
        assertEquals(RecordingResult.Saved(sink.file!!), result)
        assertEquals(3_000_000L, sink.endUs)
    }

    @Test
    fun aLastPictureShowsAtLeastAFrame() = runBlocking {
        val recorder = recorder()
        recorder.start()
        recorder.append(video(0, key = true), DEVICE)
        recorder.append(video(500_000), DEVICE)
        now = 400_000_000
        recorder.finish()
        assertEquals(500_000L + ScreenRecorder.FRAME_US, sink.endUs)
    }

    @Test
    fun aRotationEndsTheRecordingAndKeepsIt() = runBlocking {
        val recorder = recorder()
        recorder.start()
        recorder.append(video(1_000_000, key = true), DEVICE)
        recorder.append(video(1_100_000), DEVICE)
        val rotated = listOf(byteArrayOf(0x67, 0x42, 0, 0x1E), PPS)
        recorder.append(video(1_200_000, key = true, sets = rotated), DEVICE)
        recorder.append(video(1_300_000, key = true, sets = rotated), DEVICE)
        recorder.appendAudio(RemoteAudioPacket(0, false, 1_300_000, byteArrayOf(1)))
        assertEquals(listOf(ScreenRecorder.RESIZED), interruptions)
        assertEquals(string(R.string.recording_ended_resized), interruptions.single())
        assertEquals(2, sink.frames.size)

        now = 10_000_000_000
        assertTrue(recorder.finish() is RecordingResult.Saved)
        // Ends after its last frame rather than when the connection stopped it.
        assertEquals(100_000L + ScreenRecorder.FRAME_US, sink.endUs)
    }

    @Test
    fun keyFramesRepeatingTheirParameterSetsCarryOn() {
        val recorder = recorder()
        recorder.start()
        recorder.append(video(0, key = true), DEVICE)
        recorder.append(video(10, key = true, sets = listOf(SPS.copyOf(), PPS.copyOf())), DEVICE)
        assertEquals(2, sink.frames.size)
        assertTrue(interruptions.isEmpty())
    }

    @Test
    fun nothingRecordedIsEmpty() = runBlocking {
        val recorder = recorder()
        recorder.start()
        recorder.append(video(0), DEVICE)
        assertEquals(RecordingResult.Empty, recorder.finish())
        assertTrue(folder.root.listFiles().isNullOrEmpty())
    }

    @Test
    fun finishingWithoutStartingIsEmpty() = runBlocking {
        assertEquals(RecordingResult.Empty, recorder().finish())
    }

    @Test
    fun unusableParameterSetsCannotStart() = runBlocking {
        val recorder = recorder()
        recorder.start()
        recorder.append(video(0, key = true, sets = listOf(SPS)), DEVICE)
        assertEquals(listOf(string(R.string.recording_could_not_start_reason, string(R.string.recording_format_unsupported))), interruptions)
        recorder.append(video(10, key = true), DEVICE)
        assertNull(sink.file)
        assertEquals(RecordingResult.Empty, recorder.finish())
    }

    @Test
    fun aFileThatCannotOpenCannotStart() = runBlocking {
        val recorder = recorder(open = { throw java.io.IOException("read-only") })
        recorder.start()
        recorder.append(video(0, key = true), DEVICE)
        assertEquals(listOf(string(R.string.recording_could_not_start_reason, string(R.string.recording_write_failed))), interruptions)
        assertEquals(RecordingResult.Empty, recorder.finish())
    }

    @Test
    fun aFormatTheMuxerRefusesCannotStart() = runBlocking {
        sink.refuseVideo = true
        val recorder = recorder()
        recorder.start()
        recorder.append(video(0, key = true), DEVICE)
        assertEquals(listOf(string(R.string.recording_could_not_start_reason, string(R.string.recording_format_unsupported))), interruptions)
        assertTrue(sink.abandoned)
        assertEquals(RecordingResult.Empty, recorder.finish())
        assertFalse(sink.file!!.exists())
    }

    @Test
    fun aWriteFailureFailsTheMovie() = runBlocking {
        val recorder = recorder()
        recorder.start()
        recorder.append(video(0, key = true), DEVICE)
        sink.failWrites = true
        recorder.append(video(10), DEVICE)
        recorder.append(video(20), DEVICE)
        assertEquals(listOf(string(R.string.recording_write_failed)), interruptions)
        assertEquals(RecordingResult.Failed(string(R.string.recording_write_failed)), recorder.finish())
        assertTrue(sink.abandoned)
        assertFalse(sink.file!!.exists())
    }

    @Test
    fun aFinishFailureFailsTheMovie() = runBlocking {
        sink.failFinish = true
        val recorder = recorder()
        recorder.start()
        recorder.append(video(0, key = true), DEVICE)
        assertEquals(RecordingResult.Failed(string(R.string.recording_write_failed)), recorder.finish())
        assertFalse(sink.file!!.exists())
    }

    @Test
    fun soundIsTimedFromTheFirstPicture() {
        val recorder = recorder(audio = AAC_CONFIG)
        recorder.start()
        recorder.appendAudio(RemoteAudioPacket(0, false, 900_000, byteArrayOf(1)))
        recorder.append(video(1_000_000, key = true), DEVICE)
        assertEquals(listOf(AAC_CONFIG.toList()), sink.audioConfigurations.map { it.toList() })

        recorder.appendAudio(RemoteAudioPacket(0, false, 990_000, byteArrayOf(2)))
        recorder.appendAudio(RemoteAudioPacket(0, false, 1_010_000, byteArrayOf(3)))
        recorder.appendAudio(RemoteAudioPacket(0, false, 1_010_000, byteArrayOf(4)))
        recorder.appendAudio(RemoteAudioPacket(0, false, 1_031_000, byteArrayOf(5)))
        assertEquals(listOf(10_000L, 31_000L), sink.sounds.map { it.second })
        assertEquals(listOf(3, 5), sink.sounds.map { it.first.single().toInt() })
    }

    @Test
    fun soundWhoseFormatArrivesBeforeThePictureIsRecorded() {
        val recorder = recorder()
        recorder.start()
        recorder.appendAudio(RemoteAudioPacket(0, true, 0, AAC_CONFIG))
        recorder.append(video(1_000, key = true), DEVICE)
        assertEquals(listOf(AAC_CONFIG.toList()), sink.audioConfigurations.map { it.toList() })

        // Later configurations go to the movie, which decides whether its sound can take them.
        val other = byteArrayOf(0x12, 0x10)
        recorder.appendAudio(RemoteAudioPacket(0, true, 2_000, other))
        assertEquals(2, sink.audioConfigurations.size)
    }

    @Test
    fun soundTheMovieCannotTakeIsNotCounted() {
        sink.acceptsSound = false
        val recorder = recorder(audio = AAC_CONFIG)
        recorder.start()
        recorder.append(video(0, key = true), DEVICE)
        recorder.appendAudio(RemoteAudioPacket(0, false, 10, byteArrayOf(1)))
        sink.acceptsSound = true
        recorder.appendAudio(RemoteAudioPacket(0, false, 10, byteArrayOf(2)))
        assertEquals(listOf(10L), sink.sounds.map { it.second })
    }

    private class Frame(val sample: ByteArray, val timeUs: Long, val key: Boolean)

    private class FakeSink : MovieSink {
        var file: File? = null
        var sps: List<ByteArray>? = null
        var pps: List<ByteArray>? = null
        var size: Pair<Int, Int>? = null
        val audioConfigurations = mutableListOf<ByteArray>()
        val frames = mutableListOf<Frame>()
        val sounds = mutableListOf<Pair<ByteArray, Long>>()
        var endUs: Long? = null
        var abandoned = false
        var refuseVideo = false
        var failWrites = false
        var failFinish = false
        var acceptsSound = true

        fun open(file: File): MovieSink {
            this.file = file
            file.createNewFile()
            return this
        }

        override fun addVideo(sps: List<ByteArray>, pps: List<ByteArray>, width: Int, height: Int) {
            if (refuseVideo) throw IllegalArgumentException("refused")
            this.sps = sps
            this.pps = pps
            size = width to height
        }

        override fun setAudio(configuration: ByteArray) {
            audioConfigurations += configuration
        }

        override fun writeVideo(sample: ByteArray, timeUs: Long, key: Boolean) {
            if (failWrites) throw IllegalStateException("broken")
            frames += Frame(sample, timeUs, key)
        }

        override fun writeAudio(frame: ByteArray, timeUs: Long): Boolean {
            if (failWrites) throw IllegalStateException("broken")
            if (!acceptsSound) return false
            sounds += frame to timeUs
            return true
        }

        override fun finish(endUs: Long) {
            if (failFinish) throw IllegalStateException("broken")
            this.endUs = endUs
        }

        override fun abandon() {
            abandoned = true
        }
    }

    private companion object {
        const val DEVICE = "device"
        val SPS = byteArrayOf(0x67, 0x64, 0, 0x1F)
        val PPS = byteArrayOf(0x68, 0xEE.toByte(), 0x3C, 0x80.toByte())
        val SETS = listOf(SPS, PPS)
        /** AAC-LC, 48 kHz, stereo. */
        val AAC_CONFIG = byteArrayOf(0x11, 0x90.toByte())

        /** A packet whose one NAL unit follows a stand-in header, as received. */
        fun video(
            timestamp: Long,
            key: Boolean = false,
            sets: List<ByteArray> = if (key) SETS else emptyList(),
            nal: ByteArray = byteArrayOf(0x41, 1, 2, 3),
        ): RemoteVideoPacket {
            val header = byteArrayOf(9, 9, 9)
            val data = header + byteArrayOf(0, 0, 0, nal.size.toByte()) + nal
            return RemoteVideoPacket(null, key, 1080, 2400, timestamp, sets, data, header.size)
        }
    }
}
