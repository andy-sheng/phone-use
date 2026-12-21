package cn.andysheng.phoneuse.mobile.media

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Handler
import android.os.HandlerThread
import android.os.Process
import android.util.Log
import cn.andysheng.phoneuse.remote.RemoteAudioPacket
import java.nio.ByteBuffer

/**
 * Plays a device's sound from the Mac: AAC-LC packets decoded as they arrive and played with a
 * short buffer. Sound that piles up behind a slow link is dropped rather than played late.
 */
class DeviceAudioPlayer {
    private val thread = HandlerThread("phoneuse-audio", Process.THREAD_PRIORITY_URGENT_AUDIO).apply { start() }
    private val handler = Handler(thread.looper)

    // Confined to the audio thread.
    private var stream: Int? = null
    private var configuration: ByteArray? = null
    private var codec: MediaCodec? = null
    private var track: AudioTrack? = null
    private val pending = ArrayDeque<RemoteAudioPacket>()
    private val freeInputs = ArrayDeque<Int>()

    /** Plays packets of `stream` until `stop`. */
    fun start(stream: Int) = handler.post {
        reset()
        this.stream = stream
    }.let {}

    fun stop() = handler.post {
        stream = null
        reset()
    }.let {}

    /** Called from the network reader with every audio packet, in order. */
    fun enqueue(packet: RemoteAudioPacket) = handler.post {
        if (packet.stream != stream) return@post
        if (packet.config) {
            if (!packet.payload.contentEquals(configuration)) configure(packet.payload)
        } else if (codec != null) {
            pending.addLast(packet)
            // About 170 ms of AAC frames at 48 kHz; anything older is late.
            while (pending.size > MAXIMUM_QUEUED) pending.removeFirst()
            feed()
        }
    }.let {}

    private fun configure(config: ByteArray) {
        reset()
        val (sampleRate, channels) = parse(config) ?: return
        try {
            val format = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, sampleRate, channels).apply {
                setByteBuffer("csd-0", ByteBuffer.wrap(config))
                setInteger(MediaFormat.KEY_IS_ADTS, 0)
            }
            val channelMask = if (channels == 1) AudioFormat.CHANNEL_OUT_MONO else AudioFormat.CHANNEL_OUT_STEREO
            val minimum = AudioTrack.getMinBufferSize(sampleRate, channelMask, AudioFormat.ENCODING_PCM_16BIT)
            val created = AudioTrack.Builder()
                .setAudioAttributes(AudioAttributes.Builder()
                                        .setUsage(AudioAttributes.USAGE_MEDIA)
                                        .setContentType(AudioAttributes.CONTENT_TYPE_UNKNOWN)
                                        .build())
                .setAudioFormat(AudioFormat.Builder()
                                    .setSampleRate(sampleRate)
                                    .setChannelMask(channelMask)
                                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                                    .build())
                .setBufferSizeInBytes(maxOf(minimum * 2, sampleRate * channels * 2 / 8))
                .setTransferMode(AudioTrack.MODE_STREAM)
                .setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
                .build()
            val decoder = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
            decoder.setCallback(Callback(decoder), handler)
            decoder.configure(format, null, null, 0)
            decoder.start()
            created.play()
            track = created
            codec = decoder
            configuration = config
        } catch (e: Exception) {
            Log.w(TAG, "Cannot play the device's sound", e)
            reset()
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
                if (packet.payload.size > buffer.remaining()) {
                    freeInputs.addFirst(index)
                    continue
                }
                buffer.put(packet.payload)
                current.queueInputBuffer(index, 0, packet.payload.size, packet.timestamp, 0)
            }
        } catch (e: Exception) {
            Log.w(TAG, "AAC decoder failed", e)
            reset()
        }
    }

    private inner class Callback(private val owner: MediaCodec) : MediaCodec.Callback() {
        override fun onInputBufferAvailable(codec: MediaCodec, index: Int) {
            if (owner !== this@DeviceAudioPlayer.codec) return
            freeInputs.addLast(index)
            feed()
        }

        override fun onOutputBufferAvailable(codec: MediaCodec, index: Int, info: MediaCodec.BufferInfo) {
            if (owner !== this@DeviceAudioPlayer.codec) return
            try {
                val output = codec.getOutputBuffer(index)
                if (output != null && info.size > 0) {
                    output.position(info.offset)
                    output.limit(info.offset + info.size)
                    // Never blocks: sound the track has no room for is dropped, not played late.
                    track?.write(output, info.size, AudioTrack.WRITE_NON_BLOCKING)
                }
                codec.releaseOutputBuffer(index, false)
            } catch (e: IllegalStateException) {
                // Released meanwhile.
            }
        }

        override fun onError(codec: MediaCodec, e: MediaCodec.CodecException) {
            if (owner !== this@DeviceAudioPlayer.codec) return
            Log.w(TAG, "AAC decoder error", e)
            val config = configuration
            reset()
            config?.let(::configure)
        }

        override fun onOutputFormatChanged(codec: MediaCodec, format: MediaFormat) = Unit
    }

    private fun reset() {
        codec?.let { runCatching { it.stop() }; runCatching { it.release() } }
        codec = null
        track?.let { runCatching { it.pause(); it.flush() }; runCatching { it.release() } }
        track = null
        configuration = null
        pending.clear()
        freeInputs.clear()
    }

    private companion object {
        const val TAG = "PhoneUseAudio"
        const val MAXIMUM_QUEUED = 8
        val sampleRates = intArrayOf(96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350)

        /** Sample rate and channel count from an AudioSpecificConfig. */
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
}
