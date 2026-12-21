package cn.andysheng.phoneuse.mobile.media

import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.os.Process
import android.os.SystemClock
import android.util.Log
import android.view.Surface
import cn.andysheng.phoneuse.remote.RemoteVideoPacket
import java.nio.ByteBuffer
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/**
 * Decodes one device's H.264 stream onto a `Surface` with the hardware decoder, in MediaCodec's
 * asynchronous mode on a thread of its own, so video never waits on Compose or touch handling.
 * The Mac's AVCC access units become Annex B in place; each key frame carries its parameter sets,
 * and a change of them (a rotation) configures a new decoder. Frames that pile up behind a slow
 * decoder are dropped and the next key frame requested, debounced like the iPhone's.
 */
class VideoDecoder(
    /** Called on the main thread. */
    private val onNeedsKeyFrame: () -> Unit,
    /** The upright picture size, on the main thread; 0×0 after a reset. */
    private val onVideoSize: (width: Int, height: Int) -> Unit,
    /** The first picture after a reset is on screen, on the main thread. */
    private val onFirstFrame: () -> Unit = {},
) : VideoSink {
    private val thread = HandlerThread("phoneuse-video", Process.THREAD_PRIORITY_DISPLAY).apply { start() }
    private val handler = Handler(thread.looper)
    private val main = Handler(Looper.getMainLooper())
    /** Packets posted to the decoder thread and not yet taken. */
    private val queued = AtomicInteger()

    // Confined to the decoder thread.
    private var surface: Surface? = null
    private var codec: MediaCodec? = null
    private var codecSets: List<ByteArray>? = null
    private var latestSets: List<ByteArray>? = null
    private val pending = ArrayDeque<RemoteVideoPacket>()
    private val freeInputs = ArrayDeque<Int>()
    private var waitingForKeyFrame = true
    private var lastKeyFrameRequest = 0L
    private var width = 0
    private var height = 0
    private var showedFrame = false
    private var released = false

    override fun enqueue(packet: RemoteVideoPacket) {
        queued.incrementAndGet()
        handler.post {
            queued.decrementAndGet()
            receive(packet)
        }
    }

    override fun reset() {
        handler.post {
            releaseCodec()
            pending.clear()
            latestSets = null
            waitingForKeyFrame = true
            lastKeyFrameRequest = 0
            showedFrame = false
            noteSize(0, 0)
        }
    }

    /**
     * The surface to draw on, or null when it goes away. Returns once the decoder has let go of the
     * old one, as a destroyed surface requires.
     */
    fun setSurface(surface: Surface?) {
        val done = CountDownLatch(1)
        handler.post {
            try {
                if (surface === this.surface) return@post
                this.surface = surface
                val current = codec
                if (surface != null && current != null) {
                    try {
                        current.setOutputSurface(surface)
                        lastKeyFrameRequest = 0
                        requestKeyFrame()
                        return@post
                    } catch (e: Exception) {
                        releaseCodec()
                    }
                } else {
                    releaseCodec()
                }
                // A new decoder starts at the next key frame; ask now rather than wait for one.
                if (surface != null) {
                    lastKeyFrameRequest = 0
                    requestKeyFrame()
                }
            } finally {
                done.countDown()
            }
        }
        if (Looper.myLooper() != thread.looper) done.await(500, TimeUnit.MILLISECONDS)
    }

    fun release() {
        handler.post {
            released = true
            releaseCodec()
            surface = null
            pending.clear()
            thread.quitSafely()
        }
    }

    private fun receive(packet: RemoteVideoPacket) {
        if (released) return
        noteSize(packet.width, packet.height)
        if (packet.parameterSets.isNotEmpty()) latestSets = packet.parameterSets
        val target = surface
        if (target == null) {
            waitingForKeyFrame = true
            return
        }
        if (waitingForKeyFrame) {
            if (!packet.key) return
            waitingForKeyFrame = false
        } else if (!packet.key && queued.get() > MAXIMUM_BACKLOG) {
            // Behind by more than a moment: skip ahead to the next key frame.
            pending.clear()
            requestKeyFrame()
            return
        }
        val sets = latestSets
        if (sets == null) {
            requestKeyFrame()
            return
        }
        if (codec == null || !sameSets(codecSets, sets)) {
            if (!packet.key || !configure(target, sets, packet.width, packet.height)) {
                requestKeyFrame()
                return
            }
        }
        pending.addLast(packet)
        if (pending.size > MAXIMUM_PENDING) {
            pending.clear()
            if (packet.key) pending.addLast(packet) else return requestKeyFrame()
        }
        feed()
    }

    private fun configure(target: Surface, sets: List<ByteArray>, width: Int, height: Int): Boolean {
        releaseCodec()
        val sps = sets.filter { it.isNotEmpty() && it[0].toInt() and 0x1F == 7 }
        val pps = sets.filter { it.isNotEmpty() && it[0].toInt() and 0x1F == 8 }
        if (sps.isEmpty() || pps.isEmpty()) return false
        val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, width, height).apply {
            setByteBuffer("csd-0", annexB(sps))
            setByteBuffer("csd-1", annexB(pps))
            setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, maxOf(width * height, 1 shl 20))
            setInteger(MediaFormat.KEY_PRIORITY, 0)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
        }
        return try {
            val created = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
            created.setCallback(Callback(created), handler)
            created.configure(format, target, null, 0)
            created.setVideoScalingMode(MediaCodec.VIDEO_SCALING_MODE_SCALE_TO_FIT)
            created.start()
            codec = created
            codecSets = sets
            waitingForKeyFrame = false
            true
        } catch (e: Exception) {
            Log.w(TAG, "Cannot start the H.264 decoder", e)
            releaseCodec()
            false
        }
    }

    private fun feed() {
        val current = codec ?: return
        try {
            while (freeInputs.isNotEmpty() && pending.isNotEmpty()) {
                val packet = pending.removeFirst()
                val index = freeInputs.removeFirst()
                val buffer = current.getInputBuffer(index) ?: continue
                buffer.clear()
                if (!writeAnnexB(packet, buffer)) {
                    // Too large for the buffer, or malformed: drop it and start again at a key frame.
                    freeInputs.addFirst(index)
                    pending.clear()
                    requestKeyFrame()
                    return
                }
                val flags = if (packet.key) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
                current.queueInputBuffer(index, 0, buffer.position(), packet.timestamp, flags)
            }
        } catch (e: Exception) {
            Log.w(TAG, "H.264 decoder failed", e)
            releaseCodec()
            requestKeyFrame()
        }
    }

    /** Copies the packet's AVCC NAL units into `buffer` with start codes instead of lengths. */
    private fun writeAnnexB(packet: RemoteVideoPacket, buffer: ByteBuffer): Boolean {
        val data = packet.data
        var offset = packet.nalOffset
        if (packet.nalLength > buffer.remaining()) return false
        while (offset + 4 <= data.size) {
            val length = ((data[offset].toInt() and 0xFF) shl 24) or ((data[offset + 1].toInt() and 0xFF) shl 16) or
                ((data[offset + 2].toInt() and 0xFF) shl 8) or (data[offset + 3].toInt() and 0xFF)
            if (length <= 0 || offset + 4 + length > data.size) return false
            buffer.put(START_CODE)
            buffer.put(data, offset + 4, length)
            offset += 4 + length
        }
        return buffer.position() > 0
    }

    private inner class Callback(private val owner: MediaCodec) : MediaCodec.Callback() {
        override fun onInputBufferAvailable(codec: MediaCodec, index: Int) {
            if (owner !== this@VideoDecoder.codec) return
            freeInputs.addLast(index)
            feed()
        }

        override fun onOutputBufferAvailable(codec: MediaCodec, index: Int, info: MediaCodec.BufferInfo) {
            if (owner !== this@VideoDecoder.codec) return
            try {
                val render = info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM == 0
                codec.releaseOutputBuffer(index, render)
                if (render && !showedFrame) {
                    showedFrame = true
                    main.post { if (!released) onFirstFrame() }
                }
            } catch (e: IllegalStateException) {
                // Released or its surface went away meanwhile.
            }
        }

        override fun onError(codec: MediaCodec, e: MediaCodec.CodecException) {
            if (owner !== this@VideoDecoder.codec) return
            Log.w(TAG, "H.264 decoder error", e)
            releaseCodec()
            requestKeyFrame()
        }

        override fun onOutputFormatChanged(codec: MediaCodec, format: MediaFormat) = Unit
    }

    private fun releaseCodec() {
        val current = codec ?: return
        codec = null
        codecSets = null
        freeInputs.clear()
        waitingForKeyFrame = true
        runCatching { current.stop() }
        runCatching { current.release() }
    }

    private fun requestKeyFrame() {
        waitingForKeyFrame = true
        val now = SystemClock.elapsedRealtime()
        if (lastKeyFrameRequest != 0L && now - lastKeyFrameRequest < KEY_FRAME_DEBOUNCE_MILLIS) return
        lastKeyFrameRequest = now
        main.post(onNeedsKeyFrame)
    }

    private fun noteSize(width: Int, height: Int) {
        if (width == this.width && height == this.height) return
        this.width = width
        this.height = height
        main.post { onVideoSize(width, height) }
    }

    private companion object {
        const val TAG = "PhoneUseVideo"
        val START_CODE = byteArrayOf(0, 0, 0, 1)
        const val MAXIMUM_PENDING = 6
        const val MAXIMUM_BACKLOG = 12
        const val KEY_FRAME_DEBOUNCE_MILLIS = 350L

        fun annexB(sets: List<ByteArray>): ByteBuffer {
            val buffer = ByteBuffer.allocate(sets.sumOf { it.size + 4 })
            for (set in sets) buffer.put(START_CODE).put(set)
            buffer.flip()
            return buffer
        }

        fun sameSets(a: List<ByteArray>?, b: List<ByteArray>?): Boolean =
            a != null && b != null && a.size == b.size && a.indices.all { a[it].contentEquals(b[it]) }
    }
}
