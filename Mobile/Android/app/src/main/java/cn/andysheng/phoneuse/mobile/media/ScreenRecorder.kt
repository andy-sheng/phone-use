package cn.andysheng.phoneuse.mobile.media

import android.content.Context
import android.media.MediaCodec
import android.media.MediaFormat
import android.media.MediaMuxer
import cn.andysheng.phoneuse.mobile.R
import cn.andysheng.phoneuse.mobile.string
import cn.andysheng.phoneuse.remote.RemoteAudioPacket
import cn.andysheng.phoneuse.remote.RemoteVideoPacket
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.File
import java.nio.ByteBuffer
import java.util.UUID

/**
 * Writes one device's H.264 stream into an MP4 as it arrives, without decoding or re-encoding it,
 * as `ScreenRecorder` on the iPhone. The Mac sends a frame only when the screen changes, so the
 * movie has a variable frame rate and a still screen costs nothing. The sound playing when the
 * recording starts, or whose format arrives before its first picture, is copied in alongside.
 *
 * Packets are written on the network reader's thread under a lock, as on the iPhone; `finish`
 * completes the file on an I/O thread.
 */
class ScreenRecorder internal constructor(
    private val directory: File,
    /** The recorded device; packets of other devices are ignored. */
    val deviceID: String,
    private val audioConfiguration: ByteArray?,
    private val openSink: (File) -> MovieSink,
    /** Monotonic nanoseconds. */
    private val clock: () -> Long,
) : MovieRecorder {
    constructor(context: Context, deviceID: String, audioConfiguration: ByteArray?) :
        this(context.cacheDir, deviceID, audioConfiguration, ::MovieWriter, System::nanoTime)

    @Volatile override var onNeedsKeyFrame: (() -> Unit)? = null
    @Volatile override var onInterrupted: ((String) -> Unit)? = null

    private val lock = Any()

    // Guarded by `lock`.
    private var active = false
    private var file: File? = null
    private var sink: MovieSink? = null
    private var parameterSets: List<ByteArray> = emptyList()
    private var firstTimestamp = 0L
    private var lastTimestamp: Long? = null
    private var firstArrival: Long? = null
    private var waitingForKeyFrame = true
    /** Why the recording ended early; what it recorded is kept. */
    private var interruption: String? = null
    /** Why the movie cannot be completed. */
    private var failure: String? = null
    /** The sound's format: the one playing at the start, or a newer one from a config packet. */
    private var audio: ByteArray? = null
    private var lastAudioTimestamp: Long? = null

    /** Starts with the next key frame. Returns false when already recording. */
    override fun start(): Boolean {
        val started = synchronized(lock) {
            if (active) return@synchronized false
            active = true
            file = File(directory, "PhoneUse-${UUID.randomUUID()}.mp4")
            sink = null
            parameterSets = emptyList()
            lastTimestamp = null
            firstArrival = null
            waitingForKeyFrame = true
            interruption = null
            failure = null
            audio = audioConfiguration
            lastAudioTimestamp = null
            true
        }
        if (started) onNeedsKeyFrame?.invoke()
        return started
    }

    override fun append(packet: RemoteVideoPacket, deviceID: String) {
        if (deviceID != this.deviceID) return
        notify(synchronized(lock) { receive(packet) })
    }

    override fun appendAudio(packet: RemoteAudioPacket) {
        notify(synchronized(lock) { receive(packet) })
    }

    /** Ends the movie where the user stopped, so a still last screen keeps its length. */
    override suspend fun finish(): RecordingResult {
        val now = clock()
        val taken = synchronized(lock) {
            val first = firstArrival
            val last = lastTimestamp
            val endUs = if (first != null && last != null) {
                movieEndUs(last - firstTimestamp, (now - first) / 1_000, interruption != null)
            } else {
                null
            }
            Taken(sink, file, endUs, failure).also {
                active = false
                sink = null
                file = null
            }
        }
        return withContext(Dispatchers.IO) {
            val sink = taken.sink
            val file = taken.file
            val endUs = taken.endUs
            if (sink == null || file == null || endUs == null) {
                sink?.abandon()
                file?.delete()
                return@withContext RecordingResult.Empty
            }
            if (taken.failure != null) {
                sink.abandon()
                file.delete()
                return@withContext RecordingResult.Failed(taken.failure)
            }
            try {
                sink.finish(endUs)
                RecordingResult.Saved(file)
            } catch (e: Exception) {
                file.delete()
                RecordingResult.Failed(WRITE_FAILED)
            }
        }
    }

    /** Must be called with the lock held. */
    private fun receive(packet: RemoteVideoPacket): Notice? {
        if (!active || interruption != null || failure != null) return null
        var sink = this.sink
        if (sink == null) {
            if (!packet.key || packet.parameterSets.isEmpty()) return null
            sink = try {
                begin(packet)
            } catch (e: RecordingException) {
                return interrupt(string(R.string.recording_could_not_start_reason, e.message.orEmpty()))
            }
        } else if (packet.parameterSets.isNotEmpty() && !H264Samples.sameSets(packet.parameterSets, parameterSets)) {
            // A pass-through track keeps the format it started with; rotation or a new size ends it.
            return interrupt(RESIZED)
        }
        val last = lastTimestamp
        if (packet.timestamp < firstTimestamp || (last != null && packet.timestamp <= last)) return null
        if (waitingForKeyFrame) {
            if (!packet.key) return null
            waitingForKeyFrame = false
        }
        val sample = H264Samples.annexB(packet.data, packet.nalOffset)
        if (sample == null) {
            // A skipped frame breaks every frame predicted from it; carry on from a new key frame.
            waitingForKeyFrame = true
            return Notice.NeedsKeyFrame
        }
        try {
            sink.writeVideo(sample, packet.timestamp - firstTimestamp, packet.key)
        } catch (e: Exception) {
            return fail()
        }
        lastTimestamp = packet.timestamp
        return null
    }

    /** Must be called with the lock held. */
    private fun receive(packet: RemoteAudioPacket): Notice? {
        if (!active || interruption != null || failure != null) return null
        if (packet.config) {
            audio = packet.payload
            sink?.setAudio(packet.payload)
            return null
        }
        val sink = sink ?: return null
        val last = lastAudioTimestamp
        if (packet.timestamp < firstTimestamp || (last != null && packet.timestamp <= last)) return null
        try {
            if (sink.writeAudio(packet.payload, packet.timestamp - firstTimestamp)) lastAudioTimestamp = packet.timestamp
        } catch (e: Exception) {
            return fail()
        }
        return null
    }

    /** Opens the movie at the first key frame. Must be called with the lock held. */
    private fun begin(packet: RemoteVideoPacket): MovieSink {
        val file = file ?: throw RecordingException(WRITE_FAILED)
        val (sps, pps) = H264Samples.split(packet.parameterSets) ?: throw RecordingException(FORMAT_UNSUPPORTED)
        val sink = try {
            openSink(file)
        } catch (e: Exception) {
            throw RecordingException(WRITE_FAILED)
        }
        try {
            sink.addVideo(sps, pps, packet.width, packet.height)
        } catch (e: Exception) {
            sink.abandon()
            throw RecordingException(FORMAT_UNSUPPORTED)
        }
        audio?.let(sink::setAudio)
        this.sink = sink
        parameterSets = packet.parameterSets
        firstTimestamp = packet.timestamp
        firstArrival = clock()
        return sink
    }

    private fun interrupt(message: String): Notice {
        interruption = message
        return Notice.Interrupted(message)
    }

    private fun fail(): Notice {
        failure = WRITE_FAILED
        return Notice.Interrupted(WRITE_FAILED)
    }

    private fun notify(notice: Notice?) {
        when (notice) {
            null -> Unit
            Notice.NeedsKeyFrame -> onNeedsKeyFrame?.invoke()
            is Notice.Interrupted -> onInterrupted?.invoke(notice.message)
        }
    }

    /** What a packet asks of the connection, told once the lock is let go. */
    private sealed interface Notice {
        data object NeedsKeyFrame : Notice
        class Interrupted(val message: String) : Notice
    }

    private class Taken(val sink: MovieSink?, val file: File?, val endUs: Long?, val failure: String?)

    private class RecordingException(message: String) : Exception(message)

    internal companion object {
        val FORMAT_UNSUPPORTED get() = string(R.string.recording_format_unsupported)
        val WRITE_FAILED get() = string(R.string.recording_write_failed)
        val RESIZED get() = string(R.string.recording_ended_resized)
        /** The least a movie's last picture shows: one frame at 30 per second. */
        const val FRAME_US = 1_000_000L / 30

        /**
         * Where a movie ends, from its last picture's time and the time since its first, both from
         * the first picture: where the user stopped, unless the recording was interrupted.
         */
        fun movieEndUs(lastFrameUs: Long, elapsedUs: Long, interrupted: Boolean): Long {
            // An end at the last frame's own time would drop that frame; show it at least this long.
            val afterLast = lastFrameUs + FRAME_US
            // An interruption ends the movie after its last frame rather than at the button press.
            return if (interrupted) afterLast else maxOf(afterLast, elapsedUs)
        }
    }
}

/** Where a recording's samples go; `MovieWriter` writes them into an MP4. Not thread-safe. */
internal interface MovieSink {
    /** Adds the H.264 track from its SPS and PPS; throws when the muxer refuses them. */
    fun addVideo(sps: List<ByteArray>, pps: List<ByteArray>, width: Int, height: Int)

    /**
     * The sound's AudioSpecificConfig. Before the movie starts it sets or replaces the sound's
     * format; once started, a different one ends the sound, whose track cannot change.
     */
    fun setAudio(configuration: ByteArray)

    /** One Annex B access unit, `timeUs` after the movie's start, in order. */
    fun writeVideo(sample: ByteArray, timeUs: Long, key: Boolean)

    /** One raw AAC frame, in order; false when the movie has no sound to put it in. */
    fun writeAudio(frame: ByteArray, timeUs: Long): Boolean

    /** Shows the last picture until `endUs` and completes the file. Releases the sink, even when it throws. */
    fun finish(endUs: Long)

    /** Releases the sink without completing the file. */
    fun abandon()
}

/**
 * An MP4 of one H.264 track and, when the sound arrives in time, one AAC track, written with
 * MediaMuxer. MediaMuxer fixes its tracks when it starts and, before Android 12, cannot complete a
 * movie with a track that never got a sample, so the first samples wait in memory until a frame of
 * the expected sound is in, or until a second of picture shows that none is coming.
 */
internal class MovieWriter(file: File) : MovieSink {
    private val muxer = MediaMuxer(file.path, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
    private val info = MediaCodec.BufferInfo()
    private var videoTrack = -1
    private var audioTrack = -1
    private var audioFormat: MediaFormat? = null
    private var audioConfiguration: ByteArray? = null
    /** Sound still goes into the movie. */
    private var soundOpen = true
    private var started = false
    private var stopped = false
    private val pending = ArrayDeque<Sample>()
    private var pendingBytes = 0L
    private var pendingVideoStartUs = -1L
    private var lastVideoUs = -1L

    /** Whether any picture went in. */
    val hasVideo: Boolean get() = lastVideoUs >= 0

    override fun addVideo(sps: List<ByteArray>, pps: List<ByteArray>, width: Int, height: Int) =
        addVideo(MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, width, height).apply {
            setByteBuffer("csd-0", ByteBuffer.wrap(H264Samples.annexB(sps)))
            setByteBuffer("csd-1", ByteBuffer.wrap(H264Samples.annexB(pps)))
        })

    /** Adds the H.264 track, such as an encoder's output format. Throws when the muxer refuses it. */
    fun addVideo(format: MediaFormat) {
        check(videoTrack < 0 && !started) { "The movie already has its picture" }
        videoTrack = muxer.addTrack(format)
    }

    override fun setAudio(configuration: ByteArray) {
        if (configuration contentEquals audioConfiguration) return
        if (started) {
            // Frames in another format would not play in the track.
            if (audioTrack >= 0) soundOpen = false
            return
        }
        val format = AudioSpecificConfig.format(configuration) ?: return
        audioConfiguration = configuration
        audioFormat = format
        // Frames of an earlier format do not belong in this one's track.
        if (pending.removeAll { it.audio }) pendingBytes = pending.sumOf { it.data.size.toLong() }
    }

    override fun writeVideo(sample: ByteArray, timeUs: Long, key: Boolean) =
        writeVideo(ByteBuffer.wrap(sample), timeUs, key)

    /** One Annex B access unit: the buffer's remaining bytes. */
    fun writeVideo(buffer: ByteBuffer, timeUs: Long, key: Boolean) {
        check(videoTrack >= 0) { "The movie has no picture track" }
        val flags = if (key) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
        lastVideoUs = maxOf(lastVideoUs, timeUs)
        if (started) return write(videoTrack, buffer, timeUs, flags)
        if (pendingVideoStartUs < 0) pendingVideoStartUs = timeUs
        val data = ByteArray(buffer.remaining())
        buffer.duplicate().get(data)
        queue(Sample(false, data, timeUs, flags))
        startIfReady()
    }

    override fun writeAudio(frame: ByteArray, timeUs: Long): Boolean {
        if (!soundOpen || frame.isEmpty()) return false
        if (started) {
            if (audioTrack < 0) return false
            write(audioTrack, ByteBuffer.wrap(frame), timeUs, 0)
            return true
        }
        if (audioFormat == null || pendingBytes >= MAXIMUM_PENDING_BYTES) return false
        queue(Sample(true, frame, timeUs, 0))
        startIfReady()
        return true
    }

    override fun finish(endUs: Long) {
        try {
            check(videoTrack >= 0 && hasVideo) { "The movie has no picture" }
            if (!started) start(withSound = pending.any { it.audio })
            if (endUs > lastVideoUs) {
                // An empty end-of-stream sample sets how long the last picture shows; Android 10
                // skips it, and repeats the frame before's duration instead.
                info.set(0, 0, endUs, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                muxer.writeSampleData(videoTrack, ByteBuffer.allocateDirect(1), info)
            }
            muxer.stop()
            stopped = true
        } finally {
            close()
        }
    }

    override fun abandon() = close()

    private fun queue(sample: Sample) {
        pending.addLast(sample)
        pendingBytes += sample.data.size
    }

    private fun startIfReady() {
        val decision = decide(
            hasVideoTrack = videoTrack >= 0,
            hasVideo = pendingVideoStartUs >= 0,
            expectsSound = audioFormat != null && soundOpen,
            hasSound = pending.any { it.audio },
            videoSpanUs = lastVideoUs - pendingVideoStartUs,
            pendingBytes = pendingBytes,
        )
        when (decision) {
            Start.WAIT -> Unit
            Start.WITH_SOUND -> start(withSound = true)
            Start.WITHOUT_SOUND -> start(withSound = false)
        }
    }

    private fun start(withSound: Boolean) {
        val format = audioFormat
        if (withSound && format != null) audioTrack = runCatching { muxer.addTrack(format) }.getOrDefault(-1)
        if (audioTrack < 0) soundOpen = false
        muxer.start()
        started = true
        while (pending.isNotEmpty()) {
            val sample = pending.removeFirst()
            val track = if (sample.audio) audioTrack else videoTrack
            if (track >= 0) write(track, ByteBuffer.wrap(sample.data), sample.timeUs, sample.flags)
        }
        pendingBytes = 0
    }

    private fun write(track: Int, buffer: ByteBuffer, timeUs: Long, flags: Int) {
        info.set(buffer.position(), buffer.remaining(), timeUs, flags)
        muxer.writeSampleData(track, buffer, info)
    }

    private fun close() {
        // A failed stop leaves the muxer stopped, so release then frees it.
        if (started && !stopped) runCatching { muxer.stop() }
        stopped = true
        runCatching { muxer.release() }
    }

    private class Sample(val audio: Boolean, val data: ByteArray, val timeUs: Long, val flags: Int)

    enum class Start { WAIT, WITH_SOUND, WITHOUT_SOUND }

    companion object {
        /** How much picture waits for the expected sound before the movie starts without it. */
        const val SOUND_WAIT_US = 1_000_000L
        /** Waiting samples are held in memory; past this much the movie starts without the sound. */
        const val MAXIMUM_PENDING_BYTES = 16L shl 20

        /** Whether the muxer can start, and with the sound's track or without it. */
        fun decide(
            hasVideoTrack: Boolean,
            hasVideo: Boolean,
            expectsSound: Boolean,
            hasSound: Boolean,
            videoSpanUs: Long,
            pendingBytes: Long,
        ): Start = when {
            // An empty picture track would spoil the movie as an empty sound track would.
            !hasVideoTrack || !hasVideo -> Start.WAIT
            !expectsSound -> Start.WITHOUT_SOUND
            hasSound -> Start.WITH_SOUND
            videoSpanUs >= SOUND_WAIT_US || pendingBytes >= MAXIMUM_PENDING_BYTES -> Start.WITHOUT_SOUND
            else -> Start.WAIT
        }
    }
}

/** The Mac's length-prefixed H.264 access units and parameter sets, in the form Android takes. */
internal object H264Samples {
    private val START_CODE = byteArrayOf(0, 0, 0, 1)

    /** The SPS and PPS among a key frame's parameter sets, or null without both. */
    fun split(sets: List<ByteArray>): Pair<List<ByteArray>, List<ByteArray>>? {
        val sps = sets.filter { it.isNotEmpty() && it[0].toInt() and 0x1F == 7 }
        val pps = sets.filter { it.isNotEmpty() && it[0].toInt() and 0x1F == 8 }
        return if (sps.isEmpty() || pps.isEmpty()) null else sps to pps
    }

    /** Parameter sets each after a 4-byte start code, as MediaFormat's codec-specific data. */
    fun annexB(sets: List<ByteArray>): ByteArray {
        val buffer = ByteBuffer.allocate(sets.sumOf { it.size + START_CODE.size })
        for (set in sets) buffer.put(START_CODE).put(set)
        return buffer.array()
    }

    /**
     * The AVCC access unit in `data` from `offset` with a start code in place of each 4-byte
     * length, as MediaMuxer and MediaCodec take H.264; null when malformed.
     */
    fun annexB(data: ByteArray, offset: Int): ByteArray? {
        val length = data.size - offset
        if (offset < 0 || length <= 0) return null
        val result = ByteBuffer.allocate(length)
        if (!writeAnnexB(data, offset, result)) return null
        return result.array().copyOf(result.position())
    }

    /** Writes the access unit at the buffer's position; false, writing nothing, when malformed or too large. */
    fun writeAnnexB(data: ByteArray, offset: Int, buffer: ByteBuffer): Boolean {
        if (offset < 0 || data.size - offset > buffer.remaining()) return false
        val start = buffer.position()
        var position = offset
        while (position + 4 <= data.size) {
            val length = ((data[position].toInt() and 0xFF) shl 24) or ((data[position + 1].toInt() and 0xFF) shl 16) or
                ((data[position + 2].toInt() and 0xFF) shl 8) or (data[position + 3].toInt() and 0xFF)
            if (length <= 0 || length > data.size - position - 4) {
                buffer.position(start)
                return false
            }
            buffer.put(START_CODE).put(data, position + 4, length)
            position += 4 + length
        }
        return buffer.position() > start
    }

    fun sameSets(a: List<ByteArray>?, b: List<ByteArray>?): Boolean =
        a != null && b != null && a.size == b.size && a.indices.all { a[it].contentEquals(b[it]) }
}

/** A device's AAC-LC sound format, as the AudioSpecificConfig that comes before its frames. */
internal object AudioSpecificConfig {
    private val sampleRates = intArrayOf(96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350)

    /** The track format for a movie, or null when the configuration cannot be read. */
    fun format(config: ByteArray): MediaFormat? {
        val (sampleRate, channels) = parse(config) ?: return null
        return MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, sampleRate, channels).apply {
            setByteBuffer("csd-0", ByteBuffer.wrap(config))
        }
    }

    /** Sample rate and channel count, read as `DeviceAudioPlayer` reads them. */
    fun parse(config: ByteArray): Pair<Int, Int>? {
        if (config.size < 2) return null
        var bits = 0L
        var available = 0
        var position = 0
        fun read(count: Int): Int? {
            while (available < count) {
                if (position >= config.size) return null
                bits = (bits shl 8) or (config[position++].toLong() and 0xFF)
                available += 8
            }
            available -= count
            return ((bits ushr available) and ((1L shl count) - 1)).toInt()
        }
        var objectType = read(5) ?: return null
        if (objectType == 31) objectType = 32 + (read(6) ?: return null)
        val index = read(4) ?: return null
        val sampleRate = if (index == 15) read(24) ?: return null else sampleRates.getOrNull(index) ?: return null
        val channels = read(4) ?: return null
        return if (sampleRate > 0 && channels in 1..2) sampleRate to channels else null
    }
}
