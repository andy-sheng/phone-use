package cn.andysheng.phoneuse.remote

/**
 * One H.264 access unit. Parameter sets accompany every key frame, so a client can start at any
 * key frame. NAL units are length-prefixed (4 bytes, AVCC) in `data` from `nalOffset` to its end;
 * the packet keeps the received buffer rather than copying the frame.
 * `[1][flags][width][height][timestamp]([count]([length][set])*)[nal units]`, or kind 4 with the
 * stream after the kind byte for a device opened with `show`.
 */
class RemoteVideoPacket(
    /** The `opened` stream of a device shown with `show`; null for `open`. */
    val stream: Int?,
    val key: Boolean,
    val width: Int,
    val height: Int,
    /** Microseconds on the Mac's monotonic clock. */
    val timestamp: Long,
    val parameterSets: List<ByteArray>,
    val data: ByteArray,
    val nalOffset: Int,
) {
    val nalLength: Int get() = data.size - nalOffset

    /** The NAL units, copied. */
    fun nalUnits(): ByteArray = data.copyOfRange(nalOffset, data.size)

    companion object {
        const val KIND: Int = 1
        const val TAGGED_KIND: Int = 4

        fun decode(data: ByteArray): RemoteVideoPacket {
            val reader = ByteReader(data)
            val stream = when (reader.byte()) {
                KIND -> null
                TAGGED_KIND -> reader.byte()
                else -> throw RemoteError.ProtocolViolation(localized("not a video frame", "不是视频帧"))
            }
            val flags = reader.byte()
            val width = reader.uint32()
            val height = reader.uint32()
            val timestamp = (reader.uint32() shl 32) or reader.uint32()
            val sets = ArrayList<ByteArray>(2)
            if (flags and 2 != 0) {
                val count = reader.byte()
                if (count == 0) throw RemoteError.ProtocolViolation(localized("the parameter set is empty", "参数集为空"))
                repeat(count) {
                    val length = (reader.byte() shl 8) or reader.byte()
                    sets.add(reader.bytes(length))
                }
            }
            if (width !in 1L..16384L || height !in 1L..16384L) throw RemoteError.ProtocolViolation(localized("invalid picture size", "画面尺寸无效"))
            if (reader.remaining == 0) throw RemoteError.ProtocolViolation(localized("the video frame is empty", "视频帧为空"))
            return RemoteVideoPacket(stream, flags and 1 != 0, width.toInt(), height.toInt(), timestamp, sets, data, reader.offset)
        }
    }
}

/**
 * One AAC-LC frame of a device's sound (raw, without ADTS), or with `config` the
 * AudioSpecificConfig that comes before them. `[3][stream][flags][timestamp][payload]`.
 */
class RemoteAudioPacket(
    val stream: Int,
    val config: Boolean,
    /** Microseconds on the Mac's monotonic clock. */
    val timestamp: Long,
    val payload: ByteArray,
) {
    companion object {
        const val KIND: Int = 3

        fun decode(data: ByteArray): RemoteAudioPacket {
            val reader = ByteReader(data)
            if (reader.byte() != KIND) throw RemoteError.ProtocolViolation(localized("not an audio frame", "不是音频帧"))
            val stream = reader.byte()
            val flags = reader.byte()
            val timestamp = (reader.uint32() shl 32) or reader.uint32()
            if (reader.remaining == 0) throw RemoteError.ProtocolViolation(localized("the audio frame is empty", "音频帧为空"))
            return RemoteAudioPacket(stream, flags and 1 != 0, timestamp, reader.bytes(reader.remaining))
        }
    }
}

/** A PNG screenshot of the upright screen: `[2][png]`. */
class RemoteScreenshot(val png: ByteArray) {
    companion object {
        const val KIND: Int = 2

        fun decode(data: ByteArray): RemoteScreenshot {
            if (data.size < 2 || data[0].toInt() != KIND) throw RemoteError.ProtocolViolation(localized("not a screenshot", "不是截图"))
            return RemoteScreenshot(data.copyOfRange(1, data.size))
        }
    }
}

internal class ByteReader(private val data: ByteArray) {
    var offset = 0
        private set

    val remaining: Int get() = data.size - offset

    fun byte(): Int {
        if (offset >= data.size) throw RemoteError.ProtocolViolation(localized("incomplete data", "数据不完整"))
        return data[offset++].toInt() and 0xFF
    }

    fun uint32(): Long {
        var value = 0L
        repeat(4) { value = (value shl 8) or byte().toLong() }
        return value
    }

    fun bytes(count: Int): ByteArray {
        if (count < 0 || remaining < count) throw RemoteError.ProtocolViolation(localized("incomplete data", "数据不完整"))
        val result = data.copyOfRange(offset, offset + count)
        offset += count
        return result
    }
}
