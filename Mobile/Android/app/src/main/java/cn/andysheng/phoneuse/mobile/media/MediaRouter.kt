package cn.andysheng.phoneuse.mobile.media

import cn.andysheng.phoneuse.remote.RemoteAudioPacket
import cn.andysheng.phoneuse.remote.RemoteVideoPacket
import java.lang.ref.WeakReference

/** Receives one shown device's video straight from the network reader. */
interface VideoSink {
    /** Called on the network reader's thread, in order. */
    fun enqueue(packet: RemoteVideoPacket)

    /** Drops the picture and waits for a key frame, such as when the device opens again. */
    fun reset()
}

/**
 * Thread-safe bridge between the session's network reader and what consumes its media: each shown
 * device's `VideoSink`, the recorder and the sound player.
 */
class MediaRouter {
    private val lock = Any()
    private val sinks = HashMap<String, WeakReference<VideoSink>>()
    /** The device each video stream belongs to, once the Mac opened it. */
    private val streams = HashMap<Int, String>()
    private var recorder: MovieRecorder? = null
    private var audioStream: Int? = null
    private var audioConfiguration: ByteArray? = null
    /** Frames and bytes received per device since the statistics last looked. */
    private val received = HashMap<String, LongArray>()
    val player = DeviceAudioPlayer()

    /** Returns whether the device's video already flows, so the new sink needs a key frame. */
    fun setSink(sink: VideoSink, deviceID: String): Boolean = synchronized(lock) {
        sinks[deviceID] = WeakReference(sink)
        deviceID in streams.values
    }

    fun removeSink(sink: VideoSink, deviceID: String) = synchronized(lock) {
        if (sinks[deviceID]?.get() === sink) sinks.remove(deviceID)
    }

    fun sink(deviceID: String): VideoSink? = synchronized(lock) { sinks[deviceID]?.get() }

    /** The Mac opened the device; its packets carry `stream`. */
    fun accept(deviceID: String, stream: Int?) = synchronized(lock) {
        streams.values.removeAll { it == deviceID }
        streams[stream ?: UNTAGGED] = deviceID
    }

    fun stop(deviceID: String) = synchronized(lock) {
        streams.values.removeAll { it == deviceID }
    }

    fun stopAll() = synchronized(lock) { streams.clear() }

    fun deliver(packet: RemoteVideoPacket) {
        var deviceID = ""
        var sink: VideoSink? = null
        var recorder: MovieRecorder? = null
        synchronized(lock) {
            deviceID = streams[packet.stream ?: UNTAGGED] ?: return
            sink = sinks[deviceID]?.get()
            recorder = this.recorder
            received.getOrPut(deviceID) { LongArray(2) }.let {
                it[0]++
                it[1] += packet.nalLength.toLong()
            }
        }
        // Before the picture, which may be paused, as in Picture in Picture.
        recorder?.append(packet, deviceID)
        sink?.enqueue(packet)
    }

    fun setRecorder(recorder: MovieRecorder?) = synchronized(lock) { this.recorder = recorder }

    /** The frames and bytes of `deviceID` received since the last call. */
    fun takeReceived(deviceID: String): Pair<Long, Long> = synchronized(lock) {
        val counts = received.remove(deviceID) ?: return 0L to 0L
        counts[0] to counts[1]
    }

    /** Plays the sound tagged `stream`; null stops it. */
    fun playAudio(stream: Int?) {
        synchronized(lock) {
            audioStream = stream
            audioConfiguration = null
        }
        if (stream != null) player.start(stream) else player.stop()
    }

    /** The playing sound's format, for a recording to copy the sound in. */
    val playingAudioConfiguration: ByteArray? get() = synchronized(lock) { audioConfiguration }

    fun deliver(audio: RemoteAudioPacket) {
        val recorder = synchronized(lock) {
            if (audio.stream != audioStream) return
            if (audio.config) audioConfiguration = audio.payload
            this.recorder
        }
        player.enqueue(audio)
        recorder?.appendAudio(audio)
    }

    private companion object {
        /** The key of video packets that carry no stream, from a device opened with `open`. */
        const val UNTAGGED = -1
    }
}
