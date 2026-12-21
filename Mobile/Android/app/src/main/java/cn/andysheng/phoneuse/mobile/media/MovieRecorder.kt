package cn.andysheng.phoneuse.mobile.media

import cn.andysheng.phoneuse.remote.RemoteAudioPacket
import cn.andysheng.phoneuse.remote.RemoteVideoPacket
import java.io.File

/** How a recording ended. */
sealed class RecordingResult {
    /** The movie, in a file the caller saves and then deletes. */
    data class Saved(val file: File) : RecordingResult()

    /** Nothing was recorded, such as when no key frame arrived before it stopped. */
    data object Empty : RecordingResult()

    data class Failed(val message: String) : RecordingResult()
}

/**
 * Records the shown devices' video, and the sound playing, into a movie, as `MovieRecorder` on the
 * iPhone: `ScreenRecorder` for one device, `CompositeRecorder` for several drawn together.
 */
interface MovieRecorder {
    /** The recorder needs a key frame to start from. Called on any thread. */
    var onNeedsKeyFrame: (() -> Unit)?

    /** The recording cannot go on, with the reason to show. Called on any thread, at most once. */
    var onInterrupted: ((String) -> Unit)?

    /** Prepares the movie file; false when recording cannot start. Called on the main thread. */
    fun start(): Boolean

    /** A video packet of `deviceID`, on the network reader's thread, in order. */
    fun append(packet: RemoteVideoPacket, deviceID: String)

    /** A packet of the sound playing, on the network reader's thread, in order. */
    fun appendAudio(packet: RemoteAudioPacket)

    /** Ends the recording and finishes the movie. Called once, from the main thread. */
    suspend fun finish(): RecordingResult
}
