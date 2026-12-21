package cn.andysheng.phoneuse.remote

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Checks the Kotlin protocol against values produced by PhoneUseRemote itself. The fixture comes
 * from `Mobile/Android/interop` (`swift run interop vectors`), which builds the Swift sources as they are.
 */
class SwiftCompatibilityTest {
    private val vectors: JsonObject = Json.parseToJsonElement(
        javaClass.getResource("/swift-vectors.json")!!.readText()).let { it as JsonObject }

    private fun string(name: String) = vectors[name]!!.jsonPrimitive.content
    private fun bytes(name: String) = hex(string(name))
    private fun list(name: String) = vectors[name]!!.jsonArray.map { it.jsonPrimitive.content }
    private fun server(index: Int) = ServerMessage.decode(list("server")[index].toByteArray())

    @Test
    fun pairingKeysMatchTheMac() {
        assertArrayEquals(bytes("pairingKeyBonjour"), RemotePairing.key("1234", "host-1"))
        assertArrayEquals(bytes("pairingKeyDirect"), RemotePairing.key("1234", null))
    }

    @Test
    fun theKeyExchangeDerivesTheMacsClientKey() {
        val exchange = RemotePairing.Exchange(ByteArray(32) { (it + 1).toByte() })
        assertArrayEquals(bytes("clientPublicKey"), exchange.publicKey)
        val key = exchange.clientKey(bytes("serverPublicKey"), bytes("nonce"), "client-1")
        assertArrayEquals(bytes("clientKey"), key)
        assertArrayEquals(bytes("proof"), RemoteProof.make(key, bytes("nonce"), "client-1"))
        assertTrue(RemoteProof.verify(bytes("proof"), key, bytes("nonce"), "client-1"))
        assertFalse(RemoteProof.verify(bytes("proof"), key, bytes("nonce"), "client-2"))
    }

    @Test
    fun clientMessagesEncodeAsTheMacDecodesThem() {
        val exchange = RemotePairing.Exchange(ByteArray(32) { (it + 1).toByte() })
        val key = bytes("clientKey")
        val nonce = bytes("nonce")
        val messages = listOf(
            ClientMessage.Hello("client-1", RemoteProof.make(key, nonce, "client-1"), "Pixel 9"),
            ClientMessage.Pair("client-1", "Pixel 9", exchange.publicKey, RemoteProof.make(RemotePairing.key("1234", null), nonce, "client-1")),
            ClientMessage.SubscribeDevices, ClientMessage.Start("SIM-1"), ClientMessage.Open("a"), ClientMessage.Show(listOf("a", "b")),
            ClientMessage.Focus("b"), ClientMessage.Thumbnails(emptyList()), ClientMessage.Audio("a"), ClientMessage.Audio(null),
            ClientMessage.Close, ClientMessage.Touch(RemoteTouchPhase.MOVED, 0.25, 0.75), ClientMessage.Press("volume_up"),
            ClientMessage.Wake, ClientMessage.Text("中文 ok"), ClientMessage.Paste("粘贴"), ClientMessage.ReadClipboard,
            ClientMessage.Key(RemoteEditingKey.BACKSPACE), ClientMessage.Rotate(RemoteRotation.LEFT), ClientMessage.Screenshot,
            ClientMessage.Keyframe, ClientMessage.Ping(9_007_199_254_740_993),
        )
        val expected = list("client")
        assertEquals(expected.size, messages.size)
        // Key order and escaping differ; the parsed objects must not.
        messages.zip(expected).forEach { (message, swift) ->
            assertEquals(Json.parseToJsonElement(swift), Json.parseToJsonElement(message.encode().toString(Charsets.UTF_8)))
        }
    }

    @Test
    fun handshakeMessagesDecode() {
        val challenge = server(0) as ServerMessage.Challenge
        assertArrayEquals(bytes("nonce"), challenge.nonce)
        assertEquals("host-1", challenge.hostID)
        assertEquals("Andy 的 Mac", challenge.hostName)
        assertEquals(1, challenge.protocolVersion)

        assertEquals(ServerMessage.Welcome("Andy 的 Mac", 52345, listOf("192.168.1.5", "fd7a:115c:a1e0::1"),
                                           listOf("multiview", "audio", "thumbnails"), "MacBook Pro (14-inch, 2023)"), server(1))
        assertEquals(ServerMessage.Welcome("Old Mac"), server(2))

        val paired = server(3) as ServerMessage.Paired
        assertEquals("host-1", paired.hostID)
        assertArrayEquals(bytes("serverPublicKey"), paired.publicKey)
        assertEquals(52345, paired.port)
        assertEquals(listOf("192.168.1.5"), paired.addresses)
        assertNull(paired.hostModel)
    }

    @Test
    fun devicesDecodeWithOccupantsAndOptionalFields() {
        val devices = (server(4) as ServerMessage.Devices).devices
        assertEquals(4, devices.size)
        val phone = devices[0]
        assertEquals("Andy 的 iPhone", phone.name)
        assertEquals(RemotePlatform.IOS, phone.platform)
        assertTrue(phone.isReady)
        assertFalse(phone.isVirtual)
        assertEquals(false, phone.locked)
        assertEquals(false, phone.screenOff)
        val occupant = phone.occupant!!
        assertEquals("Claude Code", occupant.name)
        assertEquals("phone-use", occupant.detail)
        // 788 918 400.25 s after 2001-01-01 is 2025-12-31T00:00:00.25Z.
        assertEquals(1_767_225_600_250, occupant.since)
        assertEquals(1_767_225_660_500, occupant.lastActive)
        assertTrue(occupant.isOperating)
        assertEquals(RemoteOccupant.Brand("claude", 0xD97757, 0xFFFFFF, 0xC96442, 0x101010), occupant.brand)

        assertEquals(RemotePlatform.ANDROID, devices[1].platform)
        assertTrue(devices[1].isVirtual)
        assertNull(devices[1].locked)
        assertTrue(devices[2].canStart)
        assertTrue(devices[2].isTablet)
        assertEquals("需要授权", devices[3].error)
        assertFalse(devices[3].isReady)
    }

    @Test
    fun sessionMessagesDecode() {
        assertEquals(ServerMessage.Opened("00008110-0001", 1170, 2532, RemoteDeviceCapabilities(
            listOf("home", "lock", "volume_up", "volume_down"), canRotate = true, keyboard = true, clipboard = true, audio = true, wake = true),
            stream = 3), server(5))
        assertEquals(ServerMessage.Opened("emulator-5554", 1080, 2400, RemoteDeviceCapabilities(
            listOf("back", "home", "app_switch"), canRotate = false, keyboard = false, keyboardUnavailableReason = "需要 iOS 17")), server(6))
        assertEquals(ServerMessage.Closed("emulator-5554", null), server(7))
        assertEquals(ServerMessage.Closed("emulator-5554", "Pixel 9 已断开"), server(8))
        assertEquals(ServerMessage.Started("SIM-1", "SIM-2"), server(9))
        assertEquals(ServerMessage.StartFailed("SIM-1", "磁盘空间不足"), server(10))
        assertEquals(ServerMessage.Clipboard("00008110-0001", "你好\nworld"), server(11))
        assertEquals(ServerMessage.Audio("00008110-0001", false, "设备声音已停止"), server(12))
        assertEquals(ServerMessage.Notice("不支持的按键：siri"), server(13))
        assertEquals(ServerMessage.Error("本机尚未配对或已被移除，请重新配对", true), server(14))
        assertEquals(ServerMessage.Pong(123_456_789_012, 4.25), server(15))
        assertEquals(ServerMessage.Pong(1, null), server(16))
    }

    @Test
    fun videoAudioAndScreenshotPacketsDecode() {
        val video = RemoteVideoPacket.decode(bytes("video"))
        assertNull(video.stream)
        assertTrue(video.key)
        assertEquals(1170, video.width)
        assertEquals(2532, video.height)
        assertEquals(0x1_0000_0002, video.timestamp)
        assertEquals(2, video.parameterSets.size)
        assertArrayEquals(hex("6742c01fda014016e8"), video.parameterSets[0])
        assertArrayEquals(hex("68ce3c80"), video.parameterSets[1])
        assertArrayEquals(hex("00000005658884003300000002419a"), video.nalUnits())

        val tagged = RemoteVideoPacket.decode(bytes("taggedVideo"))
        assertEquals(7, tagged.stream)
        assertFalse(tagged.key)
        assertTrue(tagged.parameterSets.isEmpty())
        assertEquals(77, tagged.timestamp)
        assertEquals(15, tagged.nalLength)

        val audio = RemoteAudioPacket.decode(bytes("audio"))
        assertEquals(7, audio.stream)
        assertTrue(audio.config)
        assertEquals(0x1_0000_0003, audio.timestamp)
        assertArrayEquals(hex("1190"), audio.payload)

        assertArrayEquals(hex("89504e47"), RemoteScreenshot.decode(bytes("screenshot")).png)
    }

    companion object {
        fun hex(text: String): ByteArray = ByteArray(text.length / 2) { text.substring(it * 2, it * 2 + 2).toInt(16).toByte() }
    }
}
