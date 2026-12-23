package cn.andysheng.phoneuse.remote

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import java.util.Base64

/** Bumped when either side can no longer understand the other; matches `remoteProtocolVersion`. */
const val REMOTE_PROTOCOL_VERSION = 1

/** Longest text a client may paste, and the most of a device clipboard the Mac sends back. */
const val REMOTE_CLIPBOARD_LIMIT = 10_000

/** Longest text one `text` message may carry. */
const val REMOTE_TEXT_LIMIT = 1_000

/** Most devices one `show` may name: their packets carry a one-byte stream. */
const val REMOTE_MAXIMUM_SHOWN_DEVICES = 255

/** What a Mac offers beyond protocol version 1, listed in `welcome`. Older Macs list nothing. */
object RemoteFeature {
    /** `show`, `focus` and video packets tagged with their stream. */
    const val MULTIVIEW = "multiview"
    /** `audio` and audio packets. */
    const val AUDIO = "audio"
    /** `thumbnails`: devices the client shows small get small, cheap video. */
    const val THUMBNAILS = "thumbnails"
}

enum class RemotePlatform(val raw: String) {
    IOS("ios"), ANDROID("android");

    companion object {
        fun of(raw: String?): RemotePlatform? = entries.firstOrNull { it.raw == raw }
    }
}

/** Seconds between 1970 and 2001, the reference date Swift's JSONEncoder writes dates against. */
private const val APPLE_EPOCH_OFFSET = 978_307_200.0

/** A device as the Mac lists it. */
data class RemoteDevice(
    val id: String,
    val name: String,
    val platform: RemotePlatform,
    /** `usb`, `network`, `emulator`, `simulator` or `snapshot`. */
    val connection: String,
    /** Matches the daemon's device states; `ready` can be opened. */
    val state: String,
    val productType: String? = null,
    val osVersion: String? = null,
    val error: String? = null,
    /** A shut down or hibernated simulator the client may start with `start`. */
    val canStart: Boolean = false,
    /** The AI agent operating the device through the Mac, if any. */
    val occupant: RemoteOccupant? = null,
    /** Whether the device's lock screen is up; null when the Mac cannot tell. */
    val locked: Boolean? = null,
    /** Whether the device's display is off; null when the Mac cannot tell. */
    val screenOff: Boolean? = null,
) {
    val isReady: Boolean get() = state == "ready"

    /** A simulator, emulator or hibernated simulator rather than hardware. */
    val isVirtual: Boolean get() = connection in VIRTUAL_CONNECTIONS

    val isTablet: Boolean
        get() = productType?.startsWith("iPad") ?: name.contains("iPad", ignoreCase = true)

    internal companion object {
        val VIRTUAL_CONNECTIONS = setOf("simulator", "emulator", "snapshot")

        /** Null for a device of a platform this client does not know. */
        fun decode(json: JsonObject): RemoteDevice? {
            val f = Fields(json, "devices")
            val platform = RemotePlatform.of(f.string("platform")) ?: return null
            return RemoteDevice(
                id = f.string("id"), name = f.string("name"), platform = platform,
                connection = f.string("connection"), state = f.string("state"),
                productType = f.optString("productType"), osVersion = f.optString("osVersion"),
                error = f.optString("error"), canStart = f.optBoolean("canStart") ?: false,
                occupant = f.optObject("occupant")?.let(RemoteOccupant::decode),
                locked = f.optBoolean("locked"), screenOff = f.optBoolean("screenOff"),
            )
        }
    }
}

/** An AI agent, such as Claude Code, operating a device on the Mac. Times are epoch milliseconds. */
data class RemoteOccupant(
    val name: String,
    val detail: String?,
    val since: Long,
    val lastActive: Long,
    /** When the Mac stops showing the agent unless it acts again; null while an operation runs. */
    val expires: Long?,
    val brand: Brand?,
) {
    /** The agent's colors as 0xRRGGBB. */
    data class Brand(
        val mark: String?,
        val background: Int,
        val foreground: Int,
        val darkBackground: Int,
        val darkForeground: Int,
    )

    /** Whether the agent is in the middle of an operation, rather than having used the device recently. */
    val isOperating: Boolean get() = expires == null

    internal companion object {
        fun decode(json: JsonObject): RemoteOccupant {
            val f = Fields(json, "occupant")
            return RemoteOccupant(
                name = f.string("name"), detail = f.optString("detail"),
                since = f.date("since"), lastActive = f.date("lastActive"), expires = f.optDate("expires"),
                brand = f.optObject("brand")?.let {
                    val b = Fields(it, "brand")
                    Brand(b.optString("mark"), b.int("background"), b.int("foreground"),
                          b.int("darkBackground"), b.int("darkForeground"))
                },
            )
        }
    }
}

/** What the client may do with an opened device. */
data class RemoteDeviceCapabilities(
    /** Hardware button names the device accepts: `home`, `back`, `app_switch`, `volume_up`, ... */
    val buttons: List<String>,
    val canRotate: Boolean,
    /** Whether the device accepts typed text and editing keys. */
    val keyboard: Boolean,
    /** Shown instead of enabling the keyboard, for example a minimum OS version. */
    val keyboardUnavailableReason: String? = null,
    /** Whether the Mac takes `readClipboard` and `paste` for this device. */
    val clipboard: Boolean = false,
    /** Whether the Mac can forward this device's sound with `audio`. */
    val audio: Boolean = false,
    /** Whether the Mac takes `wake` to turn this device's display on. */
    val wake: Boolean = false,
) {
    internal companion object {
        fun decode(json: JsonObject): RemoteDeviceCapabilities {
            val f = Fields(json, "capabilities")
            return RemoteDeviceCapabilities(
                buttons = f.stringList("buttons"), canRotate = f.boolean("canRotate"), keyboard = f.boolean("keyboard"),
                keyboardUnavailableReason = f.optString("keyboardUnavailableReason"),
                clipboard = f.optBoolean("clipboard") ?: false, audio = f.optBoolean("audio") ?: false,
                wake = f.optBoolean("wake") ?: false,
            )
        }
    }
}

enum class RemoteTouchPhase(val raw: String) { BEGAN("began"), MOVED("moved"), ENDED("ended") }

enum class RemoteRotation(val raw: String) { LEFT("left"), RIGHT("right") }

/** Editing keys the client keyboard can send besides text. */
enum class RemoteEditingKey(val raw: String) {
    ENTER("enter"), BACKSPACE("backspace"), TAB("tab"), ESCAPE("escape"),
    LEFT("left"), RIGHT("right"), UP("up"), DOWN("down"),
}

/** Messages from this client to the Mac. */
sealed class ClientMessage {
    /** Proves the paired key: HMAC-SHA256(key, nonce ‖ clientID). */
    class Hello(val clientID: String, val proof: ByteArray, val clientName: String) : ClientMessage()

    /** First contact over the pairing code's TLS key, with an ephemeral X25519 key. */
    class Pair(val clientID: String, val clientName: String, val publicKey: ByteArray, val proof: ByteArray) : ClientMessage()
    data object SubscribeDevices : ClientMessage()
    data class Start(val deviceID: String) : ClientMessage()
    /** Shows one device, replacing any shown before; its video packets carry no stream. */
    data class Open(val deviceID: String) : ClientMessage()
    /** Shows exactly these devices at once (`multiview`). */
    data class Show(val deviceIDs: List<String>) : ClientMessage()
    data class Focus(val deviceID: String) : ClientMessage()
    /** Shown devices the client draws small (`thumbnails`); empty for none. */
    data class Thumbnails(val deviceIDs: List<String>) : ClientMessage()
    /** Forwards this shown device's sound (`audio`); null stops it. */
    data class Audio(val deviceID: String?) : ClientMessage()
    data object Close : ClientMessage()
    /** Normalized to the upright video frame, top-left origin. */
    data class Touch(val phase: RemoteTouchPhase, val x: Double, val y: Double) : ClientMessage()
    data class Press(val button: String) : ClientMessage()
    data object Wake : ClientMessage()
    data class Text(val text: String) : ClientMessage()
    data class Paste(val text: String) : ClientMessage()
    data object ReadClipboard : ClientMessage()
    data class Key(val key: RemoteEditingKey) : ClientMessage()
    data class Rotate(val rotation: RemoteRotation) : ClientMessage()
    data object Screenshot : ClientMessage()
    data object Keyframe : ClientMessage()
    /** Latency probe carrying this client's monotonic timestamp in microseconds. */
    data class Ping(val sentAt: Long) : ClientMessage()

    fun toJson(): JsonObject = buildJsonObject {
        when (val m = this@ClientMessage) {
            is Hello -> { put("type", "hello"); put("clientID", m.clientID); put("proof", m.proof.base64()); put("clientName", m.clientName) }
            is Pair -> {
                put("type", "pair"); put("clientID", m.clientID); put("clientName", m.clientName)
                put("publicKey", m.publicKey.base64()); put("proof", m.proof.base64())
            }
            is SubscribeDevices -> put("type", "subscribeDevices")
            is Start -> { put("type", "start"); put("deviceID", m.deviceID) }
            is Open -> { put("type", "open"); put("deviceID", m.deviceID) }
            is Show -> { put("type", "show"); putJsonArray("deviceIDs") { m.deviceIDs.forEach { add(JsonPrimitive(it)) } } }
            is Focus -> { put("type", "focus"); put("deviceID", m.deviceID) }
            is Thumbnails -> { put("type", "thumbnails"); putJsonArray("deviceIDs") { m.deviceIDs.forEach { add(JsonPrimitive(it)) } } }
            is Audio -> { put("type", "audio"); m.deviceID?.let { put("deviceID", it) } }
            is Close -> put("type", "close")
            is Touch -> {
                put("type", "touch"); put("phase", m.phase.raw)
                put("x", m.x.coerceIn(0.0, 1.0)); put("y", m.y.coerceIn(0.0, 1.0))
            }
            is Press -> { put("type", "press"); put("button", m.button) }
            is Wake -> put("type", "wake")
            is Text -> { put("type", "text"); put("text", m.text) }
            is Paste -> { put("type", "paste"); put("text", m.text) }
            is ReadClipboard -> put("type", "readClipboard")
            is Key -> { put("type", "key"); put("key", m.key.raw) }
            is Rotate -> { put("type", "rotate"); put("rotation", m.rotation.raw) }
            is Screenshot -> put("type", "screenshot")
            is Keyframe -> put("type", "keyframe")
            is Ping -> { put("type", "ping"); put("sentAt", m.sentAt) }
        }
    }

    fun encode(): ByteArray = toJson().toString().toByteArray(Charsets.UTF_8)

    // ByteArray fields compare by content, as the Swift enum does.
    final override fun equals(other: Any?): Boolean = other is ClientMessage && other.toJson() == toJson()
    final override fun hashCode(): Int = toJson().hashCode()
    override fun toString(): String = toJson().toString()
}

/** Messages from the Mac. */
sealed class ServerMessage {
    class Challenge(val nonce: ByteArray, val hostID: String, val hostName: String, val protocolVersion: Int) : ServerMessage()

    /** `port` and `addresses` are where the Mac listens now; `features` lists `RemoteFeature` values. */
    data class Welcome(
        val hostName: String,
        val port: Int? = null,
        val addresses: List<String> = emptyList(),
        val features: List<String> = emptyList(),
        val hostModel: String? = null,
    ) : ServerMessage()

    /** The Mac's ephemeral X25519 key; both sides derive the long-term client key from it. */
    class Paired(
        val hostID: String,
        val hostName: String,
        val publicKey: ByteArray,
        val port: Int,
        val addresses: List<String>,
        val hostModel: String?,
    ) : ServerMessage()

    data class Devices(val devices: List<RemoteDevice>) : ServerMessage()

    /** `stream` is set for devices opened with `show` and tags their video and audio packets. */
    data class Opened(
        val deviceID: String,
        val width: Int,
        val height: Int,
        val capabilities: RemoteDeviceCapabilities,
        val stream: Int? = null,
    ) : ServerMessage()

    data class Closed(val deviceID: String, val reason: String?) : ServerMessage()

    /** The device asked for with `start` is ready as `readyID`; a resumed simulator gets a new one. */
    data class Started(val deviceID: String, val readyID: String) : ServerMessage()
    data class StartFailed(val deviceID: String, val reason: String) : ServerMessage()
    data class Clipboard(val deviceID: String, val text: String) : ServerMessage()
    data class Audio(val deviceID: String, val playing: Boolean, val reason: String?) : ServerMessage()
    data class Notice(val message: String) : ServerMessage()

    /** The request was refused; the connection closes when `fatal`. */
    data class Error(val message: String, val fatal: Boolean) : ServerMessage()

    /** Echoes `ping` along with the Mac's latest video encode time in milliseconds. */
    data class Pong(val sentAt: Long, val encodeMs: Double?) : ServerMessage()

    companion object {
        private val json = Json { isLenient = false }

        /**
         * The message in `data`, or null for a message type this client does not know, which a
         * newer Mac may send. Malformed known messages throw `ProtocolViolation`.
         */
        fun decode(data: ByteArray): ServerMessage? {
            val element = try {
                json.parseToJsonElement(data.toString(Charsets.UTF_8))
            } catch (e: Exception) {
                throw RemoteError.ProtocolViolation(e.message ?: localized("invalid JSON", "JSON 无效"))
            }
            val obj = element as? JsonObject ?: throw RemoteError.ProtocolViolation(localized("the message is not an object", "消息不是对象"))
            val type = Fields(obj, "message").string("type")
            val f = Fields(obj, type)
            return when (type) {
                "challenge" -> Challenge(f.data("nonce"), f.string("hostID"), f.string("hostName"), f.int("protocolVersion"))
                "welcome" -> Welcome(f.string("hostName"), f.optInt("port"), f.optStringList("addresses") ?: emptyList(),
                                     f.optStringList("features") ?: emptyList(), f.optString("hostModel"))
                "paired" -> Paired(f.string("hostID"), f.string("hostName"), f.data("publicKey"), f.int("port"),
                                   f.optStringList("addresses") ?: emptyList(), f.optString("hostModel"))
                "devices" -> Devices(f.objectList("devices").mapNotNull(RemoteDevice::decode))
                "opened" -> Opened(f.string("deviceID"), f.int("width"), f.int("height"),
                                   RemoteDeviceCapabilities.decode(f.obj("capabilities")), f.optInt("stream"))
                "closed" -> Closed(f.string("deviceID"), f.optString("reason"))
                "started" -> Started(f.string("deviceID"), f.string("readyID"))
                "startFailed" -> StartFailed(f.string("deviceID"), f.string("reason"))
                "clipboard" -> Clipboard(f.string("deviceID"), f.string("text"))
                "audio" -> Audio(f.string("deviceID"), f.boolean("playing"), f.optString("reason"))
                "notice" -> Notice(f.string("message"))
                "error" -> Error(f.string("message"), f.optBoolean("fatal") ?: false)
                "pong" -> Pong(f.long("sentAt"), f.optDouble("encodeMs"))
                else -> null
            }
        }
    }
}

// MARK: JSON helpers

internal fun ByteArray.base64(): String = Base64.getEncoder().encodeToString(this)

/** Reads one message's fields, naming the message in what it throws, as the Swift decoder does. */
internal class Fields(private val obj: JsonObject, private val type: String) {
    private fun missing(name: String) = RemoteError.ProtocolViolation(localized("$type is missing $name", "$type 缺少 $name"))
    private fun invalid(name: String) = RemoteError.ProtocolViolation(localized("$name of $type is invalid", "$type 的 $name 无效"))

    private fun primitive(name: String): JsonPrimitive? = when (val value = obj[name]) {
        null, JsonNull -> null
        is JsonPrimitive -> value
        else -> throw invalid(name)
    }

    fun optString(name: String): String? = primitive(name)?.let { if (it.isString) it.content else throw invalid(name) }
    fun string(name: String): String = optString(name) ?: throw missing(name)

    fun optBoolean(name: String): Boolean? = primitive(name)?.let { if (it.isString) throw invalid(name) else it.booleanOrNull ?: throw invalid(name) }
    fun boolean(name: String): Boolean = optBoolean(name) ?: throw missing(name)

    fun optLong(name: String): Long? = primitive(name)?.let { if (it.isString) throw invalid(name) else it.longOrNull ?: throw invalid(name) }
    fun long(name: String): Long = optLong(name) ?: throw missing(name)

    fun optInt(name: String): Int? = optLong(name)?.let { if (it in Int.MIN_VALUE..Int.MAX_VALUE) it.toInt() else throw invalid(name) }
    fun int(name: String): Int = optInt(name) ?: throw missing(name)

    fun optDouble(name: String): Double? = primitive(name)?.let { if (it.isString) throw invalid(name) else it.doubleOrNull ?: throw invalid(name) }

    /** A Swift `Date`: seconds since 2001, as epoch milliseconds. */
    fun optDate(name: String): Long? = optDouble(name)?.let { ((it + APPLE_EPOCH_OFFSET) * 1000).toLong() }
    fun date(name: String): Long = optDate(name) ?: throw missing(name)

    /** A Swift `Data`: base64. */
    fun data(name: String): ByteArray = try {
        Base64.getDecoder().decode(string(name))
    } catch (e: IllegalArgumentException) {
        throw invalid(name)
    }

    fun optObject(name: String): JsonObject? = when (val value = obj[name]) {
        null, JsonNull -> null
        is JsonObject -> value
        else -> throw invalid(name)
    }
    fun obj(name: String): JsonObject = optObject(name) ?: throw missing(name)

    private fun optArray(name: String): JsonArray? = when (val value = obj[name]) {
        null, JsonNull -> null
        is JsonArray -> value
        else -> throw invalid(name)
    }

    fun optStringList(name: String): List<String>? = optArray(name)?.map { element: JsonElement ->
        (element as? JsonPrimitive)?.takeIf { it.isString }?.content ?: throw invalid(name)
    }
    fun stringList(name: String): List<String> = optStringList(name) ?: throw missing(name)

    fun objectList(name: String): List<JsonObject> = (optArray(name) ?: throw missing(name)).map {
        it as? JsonObject ?: throw invalid(name)
    }
}
