package cn.andysheng.phoneuse.mobile.media

import android.content.Context
import android.graphics.SurfaceTexture
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import android.opengl.EGL14
import android.opengl.EGLConfig
import android.opengl.EGLContext
import android.opengl.EGLDisplay
import android.opengl.EGLExt
import android.opengl.EGLSurface
import android.opengl.GLES11Ext
import android.opengl.GLES20
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Process
import android.os.SystemClock
import android.util.Log
import android.view.Surface
import androidx.compose.ui.unit.IntSize
import cn.andysheng.phoneuse.remote.RemoteAudioPacket
import cn.andysheng.phoneuse.remote.RemoteGrid
import cn.andysheng.phoneuse.remote.RemoteVideoPacket
import kotlinx.coroutines.CompletableDeferred
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.FloatBuffer
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * Records devices shown at once into one movie, as `CompositeRecorder` on the iPhone: decodes each
 * device's stream, draws the latest picture of each into its cell of a grid, and encodes the
 * result. Rotation and size changes are redrawn rather than ending the recording. The sound
 * playing when the recording starts, or whose format arrives before the movie does, is copied in
 * alongside.
 *
 * Packets are handed to a thread of the recording's own, which does everything else: each device's
 * decoder renders into a `SurfaceTexture`, OpenGL ES draws the textures into the H.264 encoder's
 * input surface up to 30 times a second when a picture changed, and the encoder's output goes to
 * `MovieWriter`.
 */
class CompositeRecorder(
    context: Context,
    deviceIDs: List<String>,
    sizes: Map<String, IntSize>,
    private val audioConfiguration: ByteArray?,
) : MovieRecorder {
    @Volatile override var onNeedsKeyFrame: (() -> Unit)? = null
    @Volatile override var onInterrupted: ((String) -> Unit)? = null

    private val deviceIDs = deviceIDs.distinct()
    private val shown = this.deviceIDs.toSet()
    private val sizes = sizes.toMap()
    private val file = File(context.cacheDir, "PhoneUse-${UUID.randomUUID()}.mp4")
    /** Packets posted to the recording thread and not yet taken. */
    private val backlog = AtomicInteger()
    private val interrupted = AtomicBoolean()
    /** The recording thread's, from a successful `start` until `finish`. */
    @Volatile private var handler: Handler? = null
    /** Main thread only. */
    private var started = false

    // Recording thread only.
    private lateinit var thread: HandlerThread
    private lateinit var looperHandler: Handler
    private var layout: CompositeLayout? = null
    private var compositor: Compositor? = null
    private var encoder: MediaCodec? = null
    private var encoderSurface: Surface? = null
    private var writer: MovieWriter? = null
    private val panes = LinkedHashMap<String, Pane>()
    private var tickBase = 0L
    private var ticks = 0L
    /** `System.nanoTime` of the movie's first frame. */
    private var startedAt: Long? = null
    private var lastFrameUs: Long? = null
    private var lastAppendAt: Long? = null
    private var changed = false
    /** The first sound's place in the movie and its timestamp. */
    private var audioAnchor: Pair<Long, Long>? = null
    private var lastAudioTimestamp: Long? = null
    private var finished = false
    private var failure: String? = null
    private var encoderEnded = false
    private var ending: Ending? = null

    override fun start(): Boolean {
        if (started) return false
        started = true
        val thread = HandlerThread("phoneuse-recording", Process.THREAD_PRIORITY_DEFAULT).apply { start() }
        val handler = Handler(thread.looper)
        val ready = CountDownLatch(1)
        val succeeded = AtomicBoolean()
        handler.post {
            this.thread = thread
            looperHandler = handler
            if (setUp()) {
                succeeded.set(true)
            } else {
                close()
                file.delete()
            }
            ready.countDown()
        }
        if (!ready.await(START_TIMEOUT_SECONDS, TimeUnit.SECONDS) || !succeeded.get()) {
            // Also cleans up after a set-up that outlives the wait.
            handler.post {
                close()
                file.delete()
            }
            return false
        }
        this.handler = handler
        onNeedsKeyFrame?.invoke()
        return true
    }

    override fun append(packet: RemoteVideoPacket, deviceID: String) {
        if (deviceID !in shown) return
        val handler = handler ?: return
        if (backlog.incrementAndGet() > MAXIMUM_BACKLOG) {
            // Decoding fell behind: drop this packet, and with it every frame predicted from it.
            backlog.decrementAndGet()
            handler.post { panes[deviceID]?.requireKeyFrame() }
            onNeedsKeyFrame?.invoke()
            return
        }
        val posted = handler.post {
            backlog.decrementAndGet()
            receive(packet, deviceID)
        }
        if (!posted) backlog.decrementAndGet()
    }

    override fun appendAudio(packet: RemoteAudioPacket) {
        handler?.post { receive(packet) }
    }

    override suspend fun finish(): RecordingResult {
        val handler = handler ?: return RecordingResult.Empty.also { file.delete() }
        this.handler = null
        val result = CompletableDeferred<RecordingResult>()
        if (!handler.post { end(result) }) {
            file.delete()
            return RecordingResult.Empty
        }
        return result.await()
    }

    // MARK: Recording thread

    private fun setUp(): Boolean = try {
        val created = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
        encoder = created
        val capabilities = created.codecInfo.getCapabilitiesForType(MediaFormat.MIMETYPE_VIDEO_AVC)
        val video = capabilities.videoCapabilities ?: error("The H.264 encoder lists no video capabilities")
        val layout = fittingLayout(video)
        this.layout = layout
        val encoder = configureEncoder(created, capabilities, video, layout)
        val input = encoder.createInputSurface()
        encoderSurface = input
        val compositor = Compositor(input)
        this.compositor = compositor
        for (id in deviceIDs) panes[id] = Pane(compositor.newTexture())
        writer = MovieWriter(file).also { writer -> audioConfiguration?.let(writer::setAudio) }
        encoder.start()
        tickBase = SystemClock.uptimeMillis()
        ticks = 0
        looperHandler.post(tick)
        true
    } catch (e: Exception) {
        Log.w(TAG, "Cannot start the combined recording", e)
        false
    }

    /** The largest layout the encoder takes at the frame rate, within the iPhone's 1920 pixels. */
    private fun fittingLayout(video: MediaCodecInfo.VideoCapabilities): CompositeLayout {
        var layout = CompositeLayout.of(deviceIDs, sizes, LONG_SIDES.first(), video.widthAlignment, video.heightAlignment)
        for (longSide in LONG_SIDES) {
            layout = CompositeLayout.of(deviceIDs, sizes, longSide, video.widthAlignment, video.heightAlignment)
            if (video.areSizeAndRateSupported(layout.width, layout.height, FRAMES_PER_SECOND.toDouble())) break
        }
        return layout
    }

    /** Configures the encoder for High profile when it lists it, as on the iPhone; returns the encoder to use. */
    private fun configureEncoder(
        encoder: MediaCodec,
        capabilities: MediaCodecInfo.CodecCapabilities,
        video: MediaCodecInfo.VideoCapabilities,
        layout: CompositeLayout,
    ): MediaCodec {
        val high = capabilities.profileLevels
            .filter { it.profile == MediaCodecInfo.CodecProfileLevel.AVCProfileHigh }
            .maxByOrNull { it.level }
        fun format(profile: MediaCodecInfo.CodecProfileLevel?) =
            MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, layout.width, layout.height).apply {
                setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
                setInteger(MediaFormat.KEY_BIT_RATE, video.bitrateRange.clamp(BIT_RATE))
                setInteger(MediaFormat.KEY_FRAME_RATE, FRAMES_PER_SECOND)
                setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, KEY_FRAME_INTERVAL_SECONDS)
                // Frames come out in the order drawn, so their times always increase.
                setInteger(MediaFormat.KEY_MAX_B_FRAMES, 0)
                if (profile != null) {
                    setInteger(MediaFormat.KEY_PROFILE, profile.profile)
                    setInteger(MediaFormat.KEY_LEVEL, profile.level)
                }
            }
        encoder.setCallback(EncoderCallback(encoder), looperHandler)
        if (high == null) {
            encoder.configure(format(null), null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            return encoder
        }
        try {
            encoder.configure(format(high), null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            return encoder
        } catch (e: Exception) {
            // Some encoders list profiles they then refuse: start over with the encoder's own choice.
            Log.i(TAG, "The encoder refused High profile", e)
        }
        val name = encoder.name
        runCatching { encoder.release() }
        this.encoder = null
        val fresh = MediaCodec.createByCodecName(name)
        this.encoder = fresh
        fresh.setCallback(EncoderCallback(fresh), looperHandler)
        fresh.configure(format(null), null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
        return fresh
    }

    private val tick = object : Runnable {
        override fun run() {
            if (finished || failure != null) return
            // Steady ticks from the start; ones missed while busy are skipped, not caught up.
            val now = SystemClock.uptimeMillis()
            ticks = max(ticks + 1, (now - tickBase) * FRAMES_PER_SECOND / 1000 + 1)
            looperHandler.postAtTime(this, tickBase + ticks * 1000 / FRAMES_PER_SECOND)
            drawFrame()
        }
    }

    private fun drawFrame() {
        val compositor = compositor ?: return
        val layout = layout ?: return
        if (panes.values.none { it.hasPicture }) return
        val now = System.nanoTime()
        val startedAt = startedAt ?: now.also { startedAt = it }
        // A still screen needs no new frames, but one a second keeps players seeking smoothly.
        val lastAppend = lastAppendAt
        if (!changed && lastAppend != null && now - lastAppend <= 1_000_000_000L) return
        val timeUs = (now - startedAt) / 1_000
        val lastFrame = lastFrameUs
        if (lastFrame != null && timeUs <= lastFrame) return
        try {
            compositor.clear(layout.width, layout.height)
            for (id in deviceIDs) {
                val pane = panes[id] ?: continue
                if (!pane.hasPicture) continue
                val cell = layout.cells[id] ?: continue
                val area = CompositeLayout.fit(cell, pane.width, pane.height) ?: continue
                compositor.draw(pane.texture, pane.matrix, area)
            }
            check(compositor.swap(timeUs * 1_000)) { "eglSwapBuffers failed" }
        } catch (e: Exception) {
            Log.w(TAG, "Cannot draw the combined recording", e)
            return fail(ScreenRecorder.WRITE_FAILED)
        }
        lastFrameUs = timeUs
        lastAppendAt = now
        changed = false
    }

    private fun receive(packet: RemoteVideoPacket, deviceID: String) {
        if (finished || failure != null) return
        val pane = panes[deviceID] ?: return
        if (pane.decode(packet)) onNeedsKeyFrame?.invoke()
    }

    private fun receive(packet: RemoteAudioPacket) {
        if (finished || failure != null) return
        val writer = writer ?: return
        try {
            if (packet.config) return writer.setAudio(packet.payload)
            val startedAt = startedAt ?: return
            val last = lastAudioTimestamp
            if (last != null && packet.timestamp <= last) return
            // Sound and picture share the Mac's clock; place the first sound at the moment it arrives.
            val anchor = audioAnchor ?: ((System.nanoTime() - startedAt) / 1_000 to packet.timestamp).also { audioAnchor = it }
            if (packet.timestamp < anchor.second) return
            if (writer.writeAudio(packet.payload, anchor.first + (packet.timestamp - anchor.second))) {
                lastAudioTimestamp = packet.timestamp
            }
        } catch (e: Exception) {
            Log.w(TAG, "Cannot write the combined recording's sound", e)
            fail(ScreenRecorder.WRITE_FAILED)
        }
    }

    /** The recording cannot go on: tells the connection, which then finishes it. */
    private fun fail(message: String) {
        if (failure != null) return
        failure = message
        looperHandler.removeCallbacks(tick)
        if (interrupted.compareAndSet(false, true)) onInterrupted?.invoke(message)
        if (ending != null) looperHandler.post { completeEnding() }
    }

    private fun end(result: CompletableDeferred<RecordingResult>) {
        finished = true
        looperHandler.removeCallbacks(tick)
        for (pane in panes.values) pane.releaseCodec()
        val startedAt = startedAt
        val lastFrameUs = lastFrameUs
        val encoder = encoder
        if (startedAt == null || lastFrameUs == null || encoder == null) {
            close()
            file.delete()
            result.complete(RecordingResult.Empty)
            return
        }
        // Hold the last picture until the user stopped.
        val elapsedUs = (System.nanoTime() - startedAt) / 1_000
        ending = Ending(result, max(elapsedUs, lastFrameUs + ScreenRecorder.FRAME_US))
        if (failure != null || encoderEnded) return completeEnding()
        try {
            // The encoder hands out what it still holds, then its end.
            encoder.signalEndOfInputStream()
            looperHandler.postDelayed(endTimeout, ENCODER_DRAIN_MILLIS)
        } catch (e: Exception) {
            Log.w(TAG, "Cannot end the combined recording's encoding", e)
            completeEnding()
        }
    }

    private val endTimeout = Runnable { completeEnding() }

    private fun completeEnding() {
        val ending = ending ?: return
        this.ending = null
        looperHandler.removeCallbacks(endTimeout)
        val writer = writer
        this.writer = null
        val failure = failure
        val outcome = when {
            writer == null -> RecordingResult.Failed(failure ?: ScreenRecorder.WRITE_FAILED)
            failure != null || !writer.hasVideo -> {
                writer.abandon()
                RecordingResult.Failed(failure ?: ScreenRecorder.WRITE_FAILED)
            }
            else -> try {
                writer.finish(ending.endUs)
                RecordingResult.Saved(file)
            } catch (e: Exception) {
                Log.w(TAG, "Cannot complete the combined recording", e)
                RecordingResult.Failed(ScreenRecorder.WRITE_FAILED)
            }
        }
        if (outcome !is RecordingResult.Saved) file.delete()
        close()
        ending.result.complete(outcome)
    }

    /** Releases every decoder, texture, EGL object, the encoder and the writer, and ends the thread. */
    private fun close() {
        finished = true
        looperHandler.removeCallbacks(tick)
        looperHandler.removeCallbacks(endTimeout)
        // Textures go while their context is still current.
        for (pane in panes.values) pane.release()
        panes.clear()
        compositor?.release()
        compositor = null
        // After the EGL surface drawing into its input.
        encoder?.let {
            runCatching { it.stop() }
            runCatching { it.release() }
        }
        encoder = null
        encoderSurface?.release()
        encoderSurface = null
        writer?.abandon()
        writer = null
        thread.quitSafely()
    }

    private inner class EncoderCallback(private val owner: MediaCodec) : MediaCodec.Callback() {
        override fun onInputBufferAvailable(codec: MediaCodec, index: Int) = Unit

        override fun onOutputFormatChanged(codec: MediaCodec, format: MediaFormat) {
            if (owner !== encoder) return
            try {
                writer?.addVideo(format)
            } catch (e: Exception) {
                Log.w(TAG, "The movie refused the encoder's format", e)
                fail(ScreenRecorder.WRITE_FAILED)
            }
        }

        override fun onOutputBufferAvailable(codec: MediaCodec, index: Int, info: MediaCodec.BufferInfo) {
            if (owner !== encoder) return
            try {
                val writer = writer
                // Codec-specific data is already in the track's format.
                if (writer != null && failure == null && info.size > 0 && info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG == 0) {
                    val buffer = codec.getOutputBuffer(index)
                    if (buffer != null) {
                        buffer.limit(info.offset + info.size)
                        buffer.position(info.offset)
                        writer.writeVideo(buffer, info.presentationTimeUs, info.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME != 0)
                    }
                }
            } catch (e: Exception) {
                Log.w(TAG, "Cannot write the combined recording", e)
                fail(ScreenRecorder.WRITE_FAILED)
            }
            runCatching { codec.releaseOutputBuffer(index, false) }
            if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) {
                encoderEnded = true
                looperHandler.post { completeEnding() }
            }
        }

        override fun onError(codec: MediaCodec, e: MediaCodec.CodecException) {
            if (owner !== encoder) return
            Log.w(TAG, "H.264 encoder error", e)
            fail(ScreenRecorder.WRITE_FAILED)
        }
    }

    /**
     * One device's decoder and the texture it renders into, starting over at each new format, as
     * `PaneDecoder` on the iPhone. Confined to the recording thread, where its callbacks come.
     */
    private inner class Pane(val texture: Int) : SurfaceTexture.OnFrameAvailableListener {
        private val surfaceTexture = SurfaceTexture(texture).also { it.setOnFrameAvailableListener(this, looperHandler) }
        private val surface = Surface(surfaceTexture)
        /** Maps the texture's coordinates onto its picture. */
        val matrix = FloatArray(16)
        /** The size of the picture on the texture; 0 until one arrives. */
        var width = 0
            private set
        var height = 0
            private set
        val hasPicture: Boolean get() = width > 0 && height > 0

        private var codec: MediaCodec? = null
        private var codecSets: List<ByteArray>? = null
        /** The size of the decoder's pictures. */
        private var outputWidth = 0
        private var outputHeight = 0
        private val pending = ArrayDeque<RemoteVideoPacket>()
        private val freeInputs = ArrayDeque<Int>()
        private var waitingForKeyFrame = true
        /** After no decoder could be had, when to try again. */
        private var retryAt = 0L
        private var released = false

        /** Takes the device's next packet. Returns whether a key frame is needed. */
        fun decode(packet: RemoteVideoPacket): Boolean {
            if (packet.parameterSets.isNotEmpty() && !H264Samples.sameSets(packet.parameterSets, codecSets)) {
                // A new format, such as after a rotation: start over with a decoder for it.
                releaseCodec()
                if (SystemClock.uptimeMillis() < retryAt) return false
                // Unusable parameter sets want another key frame; a missing decoder waits for `retryAt`.
                if (!configure(packet)) return SystemClock.uptimeMillis() >= retryAt
            }
            if (codec == null) return SystemClock.uptimeMillis() >= retryAt
            if (waitingForKeyFrame) {
                if (!packet.key) return false
                waitingForKeyFrame = false
            }
            pending.addLast(packet)
            if (pending.size > MAXIMUM_PENDING) {
                // The decoder fell behind: skip ahead to the next key frame.
                pending.clear()
                if (!packet.key) {
                    waitingForKeyFrame = true
                    return true
                }
                pending.addLast(packet)
            }
            return feed()
        }

        fun requireKeyFrame() {
            waitingForKeyFrame = true
            pending.clear()
        }

        override fun onFrameAvailable(frames: SurfaceTexture) {
            if (released || finished) return
            try {
                frames.updateTexImage()
            } catch (e: Exception) {
                return
            }
            frames.getTransformMatrix(matrix)
            width = outputWidth
            height = outputHeight
            changed = true
        }

        private fun configure(packet: RemoteVideoPacket): Boolean {
            val (sps, pps) = H264Samples.split(packet.parameterSets) ?: return false
            val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, packet.width, packet.height).apply {
                setByteBuffer("csd-0", ByteBuffer.wrap(H264Samples.annexB(sps)))
                setByteBuffer("csd-1", ByteBuffer.wrap(H264Samples.annexB(pps)))
                setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, maxOf(packet.width * packet.height, 1 shl 20))
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
            }
            // The screens on show already hold hardware decoders; a software one serves when none is left.
            for (name in listOf<String?>(null) + softwareDecoders) {
                val created = try {
                    if (name == null) MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_AVC) else MediaCodec.createByCodecName(name)
                } catch (e: Exception) {
                    continue
                }
                try {
                    created.setCallback(DecoderCallback(created), looperHandler)
                    created.configure(format, surface, null, 0)
                    created.start()
                } catch (e: Exception) {
                    Log.w(TAG, "Cannot start an H.264 decoder for the recording", e)
                    runCatching { created.release() }
                    continue
                }
                codec = created
                codecSets = packet.parameterSets
                outputWidth = packet.width
                outputHeight = packet.height
                waitingForKeyFrame = true
                return true
            }
            retryAt = SystemClock.uptimeMillis() + DECODER_RETRY_MILLIS
            return false
        }

        /** Returns whether a key frame is needed. */
        private fun feed(): Boolean {
            val current = codec ?: return false
            try {
                while (freeInputs.isNotEmpty() && pending.isNotEmpty()) {
                    val packet = pending.removeFirst()
                    val index = freeInputs.removeFirst()
                    val buffer = current.getInputBuffer(index) ?: continue
                    buffer.clear()
                    if (!H264Samples.writeAnnexB(packet.data, packet.nalOffset, buffer)) {
                        // Too large for the buffer, or malformed: drop it and start again at a key frame.
                        freeInputs.addFirst(index)
                        requireKeyFrame()
                        return true
                    }
                    val flags = if (packet.key) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
                    current.queueInputBuffer(index, 0, buffer.position(), packet.timestamp, flags)
                }
            } catch (e: Exception) {
                Log.w(TAG, "The recording's H.264 decoder failed", e)
                releaseCodec()
                return true
            }
            return false
        }

        fun releaseCodec() {
            val current = codec ?: return
            codec = null
            codecSets = null
            freeInputs.clear()
            pending.clear()
            waitingForKeyFrame = true
            runCatching { current.stop() }
            runCatching { current.release() }
        }

        /** Must be called with the compositor's context current. */
        fun release() {
            if (released) return
            released = true
            releaseCodec()
            surface.release()
            surfaceTexture.release()
            GLES20.glDeleteTextures(1, intArrayOf(texture), 0)
        }

        private inner class DecoderCallback(private val owner: MediaCodec) : MediaCodec.Callback() {
            override fun onInputBufferAvailable(codec: MediaCodec, index: Int) {
                if (owner !== this@Pane.codec) return
                freeInputs.addLast(index)
                if (feed()) onNeedsKeyFrame?.invoke()
            }

            override fun onOutputBufferAvailable(codec: MediaCodec, index: Int, info: MediaCodec.BufferInfo) {
                if (owner !== this@Pane.codec) return
                try {
                    codec.releaseOutputBuffer(index, info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM == 0)
                } catch (e: IllegalStateException) {
                    // Released meanwhile.
                }
            }

            override fun onOutputFormatChanged(codec: MediaCodec, format: MediaFormat) {
                if (owner !== this@Pane.codec) return
                // Frames before this one's are already in the texture's queue, so the new size
                // applies from the next frame on.
                pictureSize(format)?.let { (pictureWidth, pictureHeight) ->
                    outputWidth = pictureWidth
                    outputHeight = pictureHeight
                }
            }

            override fun onError(codec: MediaCodec, e: MediaCodec.CodecException) {
                if (owner !== this@Pane.codec) return
                Log.w(TAG, "The recording's H.264 decoder failed", e)
                releaseCodec()
                onNeedsKeyFrame?.invoke()
            }
        }
    }

    private class Ending(val result: CompletableDeferred<RecordingResult>, val endUs: Long)

    private companion object {
        const val TAG = "PhoneUseRecording"
        const val FRAMES_PER_SECOND = 30
        const val KEY_FRAME_INTERVAL_SECONDS = 2
        const val BIT_RATE = 10_000_000
        /** The movie's longer side, as on the iPhone, then smaller ones for encoders that cannot take it. */
        val LONG_SIDES = intArrayOf(1920, 1600, 1280, 1088, 960, 720)
        /** Decoding that falls this many packets behind skips to the next key frame. */
        const val MAXIMUM_BACKLOG = 24
        const val MAXIMUM_PENDING = 6
        const val DECODER_RETRY_MILLIS = 2_000L
        const val ENCODER_DRAIN_MILLIS = 3_000L
        const val START_TIMEOUT_SECONDS = 3L

        val softwareDecoders: List<String> by lazy {
            MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos
                .filter { !it.isEncoder && it.isSoftwareOnly && it.supportedTypes.any { type -> type.equals(MediaFormat.MIMETYPE_VIDEO_AVC, true) } }
                .map { it.name }
        }

        /** The visible picture size a decoder reports, its crop when it has one. */
        fun pictureSize(format: MediaFormat): Pair<Int, Int>? {
            var width = format.getInteger(MediaFormat.KEY_WIDTH, 0)
            var height = format.getInteger(MediaFormat.KEY_HEIGHT, 0)
            if (format.containsKey("crop-left") && format.containsKey("crop-right")) {
                width = format.getInteger("crop-right") - format.getInteger("crop-left") + 1
            }
            if (format.containsKey("crop-top") && format.containsKey("crop-bottom")) {
                height = format.getInteger("crop-bottom") - format.getInteger("crop-top") + 1
            }
            return if (width > 0 && height > 0) width to height else null
        }
    }
}

/**
 * Where each device goes in a combined recording, as on the iPhone: the grid that draws the devices
 * largest within the movie's long side, every cell shaped like the tallest picture, and a short last
 * row centered. Positions are pixels from the bottom left, as OpenGL counts them.
 */
internal data class CompositeLayout(val width: Int, val height: Int, val cells: Map<String, Cell>) {
    data class Cell(val x: Int, val y: Int, val width: Int, val height: Int)

    companion object {
        /** A cell's height over its width before any picture's size is known. */
        const val DEFAULT_ASPECT = 2.16
        /** The black edge around each picture in its cell. */
        const val INSET = 4

        fun of(
            deviceIDs: List<String>,
            sizes: Map<String, IntSize>,
            longSide: Int,
            widthAlignment: Int = 2,
            heightAlignment: Int = 2,
        ): CompositeLayout {
            val aspect = deviceIDs.mapNotNull { sizes[it] }
                .filter { it.width > 0 && it.height > 0 }
                .maxOfOrNull { it.height.toDouble() / it.width } ?: DEFAULT_ASPECT
            // Any shape will do for the movie, so the grid only has to fit its long side both ways.
            val grid = RemoteGrid.fitting(deviceIDs.size, aspect, 1.0, 1.0)
            val columns = grid.columns
            val rows = grid.rows
            val scale = longSide / max(columns.toDouble(), rows * aspect)
            val cellWidth = even(scale)
            val cellHeight = even(aspect * scale)
            // Encoders may take sizes only in steps; the grid sits centered in the few pixels over.
            val width = aligned(cellWidth * columns, widthAlignment)
            val height = aligned(cellHeight * rows, heightAlignment)
            val left = (width - cellWidth * columns) / 2
            val bottom = (height - cellHeight * rows) / 2
            val cells = LinkedHashMap<String, Cell>()
            for ((index, id) in deviceIDs.withIndex()) {
                val column = index % columns
                val row = index / columns
                // A short last row is centered, as on the iPhone's screen.
                val inRow = min(columns, deviceIDs.size - row * columns)
                val indent = (columns - inRow) * cellWidth / 2
                cells[id] = Cell(left + indent + column * cellWidth, bottom + (rows - 1 - row) * cellHeight, cellWidth, cellHeight)
            }
            return CompositeLayout(width, height, cells)
        }

        /** A `width` × `height` picture fitted whole and centered in `cell`, inside its edge. */
        fun fit(cell: Cell, width: Int, height: Int): Cell? {
            val areaWidth = cell.width - 2 * INSET
            val areaHeight = cell.height - 2 * INSET
            if (width <= 0 || height <= 0 || areaWidth <= 0 || areaHeight <= 0) return null
            val scale = min(areaWidth.toDouble() / width, areaHeight.toDouble() / height)
            val fittedWidth = (width * scale).roundToInt().coerceIn(1, areaWidth)
            val fittedHeight = (height * scale).roundToInt().coerceIn(1, areaHeight)
            return Cell(
                cell.x + INSET + (areaWidth - fittedWidth) / 2,
                cell.y + INSET + (areaHeight - fittedHeight) / 2,
                fittedWidth,
                fittedHeight,
            )
        }

        private fun even(value: Double): Int = max(2, (value / 2).toInt() * 2)

        private fun aligned(value: Int, alignment: Int): Int {
            val step = max(alignment, 1)
            return (value + step - 1) / step * step
        }
    }
}

/**
 * Draws device textures into a surface with OpenGL ES 2, on the thread that made it, for the
 * encoder: its EGL configuration is recordable and each frame carries its presentation time.
 */
private class Compositor(surface: Surface) {
    private var display: EGLDisplay = EGL14.EGL_NO_DISPLAY
    private var context: EGLContext = EGL14.EGL_NO_CONTEXT
    private var window: EGLSurface = EGL14.EGL_NO_SURFACE
    private var program = 0
    private var positionLocation = 0
    private var coordinateLocation = 0
    private var matrixLocation = 0
    private val positions = floats(-1f, -1f, 1f, -1f, -1f, 1f, 1f, 1f)
    private val coordinates = floats(0f, 0f, 1f, 0f, 0f, 1f, 1f, 1f)

    init {
        try {
            setUp(surface)
        } catch (e: Exception) {
            release()
            throw e
        }
    }

    private fun setUp(surface: Surface) {
        display = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY)
        check(display != EGL14.EGL_NO_DISPLAY) { "No EGL display" }
        val version = IntArray(2)
        check(EGL14.eglInitialize(display, version, 0, version, 1)) { "Cannot initialize EGL" }
        val config = chooseConfig() ?: error("No recordable EGL configuration")
        context = EGL14.eglCreateContext(display, config, EGL14.EGL_NO_CONTEXT, intArrayOf(EGL14.EGL_CONTEXT_CLIENT_VERSION, 2, EGL14.EGL_NONE), 0)
        check(context != EGL14.EGL_NO_CONTEXT) { "Cannot create an EGL context" }
        window = EGL14.eglCreateWindowSurface(display, config, surface, intArrayOf(EGL14.EGL_NONE), 0)
        check(window != EGL14.EGL_NO_SURFACE) { "Cannot draw into the encoder's surface" }
        check(EGL14.eglMakeCurrent(display, window, window, context)) { "Cannot make the EGL context current" }
        program = link(VERTEX_SHADER, FRAGMENT_SHADER)
        positionLocation = GLES20.glGetAttribLocation(program, "aPosition")
        coordinateLocation = GLES20.glGetAttribLocation(program, "aTextureCoordinate")
        matrixLocation = GLES20.glGetUniformLocation(program, "uTextureMatrix")
    }

    private fun chooseConfig(): EGLConfig? {
        for (alpha in intArrayOf(8, 0)) {
            val attributes = intArrayOf(
                EGL14.EGL_RED_SIZE, 8,
                EGL14.EGL_GREEN_SIZE, 8,
                EGL14.EGL_BLUE_SIZE, 8,
                EGL14.EGL_ALPHA_SIZE, alpha,
                EGL14.EGL_RENDERABLE_TYPE, EGL14.EGL_OPENGL_ES2_BIT,
                EGLExt.EGL_RECORDABLE_ANDROID, 1,
                EGL14.EGL_NONE,
            )
            val configs = arrayOfNulls<EGLConfig>(1)
            val count = IntArray(1)
            if (EGL14.eglChooseConfig(display, attributes, 0, configs, 0, 1, count, 0) && count[0] > 0) return configs[0]
        }
        return null
    }

    /** A texture for a `SurfaceTexture` to fill. */
    fun newTexture(): Int {
        val ids = IntArray(1)
        GLES20.glGenTextures(1, ids, 0)
        GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, ids[0])
        GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_LINEAR)
        GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_LINEAR)
        GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_WRAP_S, GLES20.GL_CLAMP_TO_EDGE)
        GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_WRAP_T, GLES20.GL_CLAMP_TO_EDGE)
        return ids[0]
    }

    fun clear(width: Int, height: Int) {
        GLES20.glViewport(0, 0, width, height)
        GLES20.glClearColor(0f, 0f, 0f, 1f)
        GLES20.glClear(GLES20.GL_COLOR_BUFFER_BIT)
    }

    /** Draws the texture over `area`, its picture upright by the texture's own transform. */
    fun draw(texture: Int, matrix: FloatArray, area: CompositeLayout.Cell) {
        GLES20.glViewport(area.x, area.y, area.width, area.height)
        GLES20.glUseProgram(program)
        GLES20.glActiveTexture(GLES20.GL_TEXTURE0)
        GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, texture)
        GLES20.glUniformMatrix4fv(matrixLocation, 1, false, matrix, 0)
        GLES20.glEnableVertexAttribArray(positionLocation)
        GLES20.glVertexAttribPointer(positionLocation, 2, GLES20.GL_FLOAT, false, 0, positions)
        GLES20.glEnableVertexAttribArray(coordinateLocation)
        GLES20.glVertexAttribPointer(coordinateLocation, 2, GLES20.GL_FLOAT, false, 0, coordinates)
        GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4)
        GLES20.glDisableVertexAttribArray(positionLocation)
        GLES20.glDisableVertexAttribArray(coordinateLocation)
    }

    /** Hands the frame to the encoder, at `timeNanos` in the movie. */
    fun swap(timeNanos: Long): Boolean {
        EGLExt.eglPresentationTimeANDROID(display, window, timeNanos)
        return EGL14.eglSwapBuffers(display, window)
    }

    fun release() {
        if (display != EGL14.EGL_NO_DISPLAY) {
            if (program != 0) GLES20.glDeleteProgram(program)
            EGL14.eglMakeCurrent(display, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_CONTEXT)
            if (window != EGL14.EGL_NO_SURFACE) EGL14.eglDestroySurface(display, window)
            if (context != EGL14.EGL_NO_CONTEXT) EGL14.eglDestroyContext(display, context)
            EGL14.eglReleaseThread()
            // Android counts initializations, so this leaves the app's own drawing alone.
            EGL14.eglTerminate(display)
        }
        program = 0
        display = EGL14.EGL_NO_DISPLAY
        context = EGL14.EGL_NO_CONTEXT
        window = EGL14.EGL_NO_SURFACE
    }

    private fun link(vertexSource: String, fragmentSource: String): Int {
        val vertex = compile(GLES20.GL_VERTEX_SHADER, vertexSource)
        val fragment = compile(GLES20.GL_FRAGMENT_SHADER, fragmentSource)
        val program = GLES20.glCreateProgram()
        GLES20.glAttachShader(program, vertex)
        GLES20.glAttachShader(program, fragment)
        GLES20.glLinkProgram(program)
        GLES20.glDeleteShader(vertex)
        GLES20.glDeleteShader(fragment)
        val status = IntArray(1)
        GLES20.glGetProgramiv(program, GLES20.GL_LINK_STATUS, status, 0)
        if (status[0] == 0) {
            val log = GLES20.glGetProgramInfoLog(program)
            GLES20.glDeleteProgram(program)
            error("Cannot link the recording's shaders: $log")
        }
        return program
    }

    private fun compile(type: Int, source: String): Int {
        val shader = GLES20.glCreateShader(type)
        GLES20.glShaderSource(shader, source)
        GLES20.glCompileShader(shader)
        val status = IntArray(1)
        GLES20.glGetShaderiv(shader, GLES20.GL_COMPILE_STATUS, status, 0)
        if (status[0] == 0) {
            val log = GLES20.glGetShaderInfoLog(shader)
            GLES20.glDeleteShader(shader)
            error("Cannot compile the recording's shader: $log")
        }
        return shader
    }

    private companion object {
        val VERTEX_SHADER = """
            uniform mat4 uTextureMatrix;
            attribute vec4 aPosition;
            attribute vec4 aTextureCoordinate;
            varying vec2 vTextureCoordinate;
            void main() {
                gl_Position = aPosition;
                vTextureCoordinate = (uTextureMatrix * aTextureCoordinate).xy;
            }
        """.trimIndent()
        val FRAGMENT_SHADER = """
            #extension GL_OES_EGL_image_external : require
            precision mediump float;
            varying vec2 vTextureCoordinate;
            uniform samplerExternalOES sTexture;
            void main() {
                gl_FragColor = texture2D(sTexture, vTextureCoordinate);
            }
        """.trimIndent()

        fun floats(vararg values: Float): FloatBuffer =
            ByteBuffer.allocateDirect(values.size * 4).order(ByteOrder.nativeOrder()).asFloatBuffer().apply {
                put(values)
                position(0)
            }
    }
}
