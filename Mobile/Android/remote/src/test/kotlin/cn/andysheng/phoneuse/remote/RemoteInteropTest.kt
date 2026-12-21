package cn.andysheng.phoneuse.remote

import kotlinx.coroutines.channels.ReceiveChannel
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.File
import java.util.Collections
import java.util.UUID

/**
 * Pairs and talks with a real `RemoteServer`: the Mac's Network.framework TLS-PSK listener and
 * handshake, with a small fake gateway behind it. Opt-in, since it needs the Swift harness:
 *
 *     cd Mobile/Android/interop && swift run interop serve /tmp/phoneuse-interop &
 *     cd Android && PHONEUSE_REMOTE_INTEROP=/tmp/phoneuse-interop ./gradlew :remote:test
 */
class RemoteInteropTest {
    private val file = System.getenv("PHONEUSE_REMOTE_INTEROP").orEmpty()
    private val identity = RemoteClientIdentity("android-${UUID.randomUUID().toString().take(8)}", "Interop Android")

    private fun window(): Pair<Int, String> {
        val (port, code) = File(file).readText().trim().split(" ")
        return port.toInt() to code
    }

    @Test
    fun pairsConnectsAndExchangesEveryKindOfMessage() = runBlocking {
        assumeTrue("set PHONEUSE_REMOTE_INTEROP to run against the Swift harness", file.isNotEmpty())
        val (port, code) = window()
        val endpoint = RemoteEndpoint("127.0.0.1", port)

        // A wrong code fails in the TLS handshake, as on the iPhone.
        val wrong = ((code.toInt() + 1) % 10_000).toString().padStart(4, '0')
        try {
            RemoteClient.pair(wrong, null, identity, listOf(endpoint))
            fail("a wrong code must not pair")
        } catch (e: RemoteError) {
            assertEquals(RemoteError.Rejected(RemoteClient.WRONG_CODE_MESSAGE), e)
        }

        // Pairing at an entered address learns which Mac answered.
        val paired = RemoteClient.pair(code, null, identity, listOf(endpoint))
        assertEquals("interop-host", paired.host.hostID)
        assertEquals("Interop Mac", paired.host.hostName)
        assertEquals("Mac mini (2024)", paired.host.hostModel)
        assertEquals(port, paired.host.port)
        assertEquals(listOf("127.0.0.1"), paired.host.addresses)
        assertEquals(32, paired.key.size)

        // A key the Mac does not hold is refused like a forgotten pairing.
        try {
            RemoteClient.connect(paired.host, RemoteTransport.randomKey(), identity, listOf(endpoint))
            fail("a wrong key must not connect")
        } catch (e: RemoteError) {
            assertEquals(RemoteError.Rejected(RemoteClient.FORGOTTEN_MESSAGE), e)
        }

        // Unreachable addresses lose to the one that answers.
        val session = RemoteClient.connect(paired.host, paired.key, identity,
                                           listOf(RemoteEndpoint("127.0.0.1", 9), endpoint, RemoteEndpoint("192.0.2.1", port)))
        val video = Collections.synchronizedList(ArrayList<RemoteVideoPacket>())
        val audio = Collections.synchronizedList(ArrayList<RemoteAudioPacket>())
        session.videoHandler = { video.add(it) }
        session.audioHandler = { audio.add(it) }
        try {
            assertEquals(setOf(RemoteFeature.MULTIVIEW, RemoteFeature.AUDIO, RemoteFeature.THUMBNAILS), session.features)
            val events = session.events

            session.post(ClientMessage.SubscribeDevices)
            val devices = events.next<ServerMessage.Devices>().devices
            assertEquals(listOf("00008110-0001", "emulator-5554", "SIM-1", "R5CT"), devices.map { it.id })
            assertEquals("Claude Code", devices[0].occupant?.name)

            session.post(ClientMessage.Show(listOf("00008110-0001", "emulator-5554")))
            session.post(ClientMessage.Focus("emulator-5554"))
            val first = events.next<ServerMessage.Opened>()
            val second = events.next<ServerMessage.Opened>()
            assertEquals(listOf(0, 1), listOf(first.stream, second.stream))
            assertTrue(first.capabilities.clipboard)

            session.post(ClientMessage.Ping(RemoteSession.monotonicMicros()))
            assertEquals(4.5, events.next<ServerMessage.Pong>().encodeMs)
            assertEquals(listOf(0, 1), video.map { it.stream })
            assertTrue(video.all { it.key && it.parameterSets.size == 2 && it.width == 1170 })

            session.post(ClientMessage.ReadClipboard)
            assertEquals(ServerMessage.Clipboard("emulator-5554", "来自设备的文字"), events.next<ServerMessage.Clipboard>())

            session.post(ClientMessage.Screenshot)
            assertArrayEquals(byteArrayOf(0x89.toByte(), 0x50, 0x4E, 0x47, 0x0D, 0x0A), events.next<RemoteScreenshot>().png)

            session.post(ClientMessage.Audio("emulator-5554"))
            assertEquals(ServerMessage.Audio("emulator-5554", true, null), events.next<ServerMessage.Audio>())
            session.send(ClientMessage.Text("中文 ok"))
            assertEquals(ServerMessage.Notice("text:中文 ok"), events.next<ServerMessage.Notice>())
            assertEquals(listOf(true, false), audio.map { it.config })
            assertTrue(audio.all { it.stream == 1 })

            // Touches keep their order; a burst of moves may coalesce.
            session.post(ClientMessage.Touch(RemoteTouchPhase.BEGAN, 0.1, 0.1))
            repeat(50) { session.post(ClientMessage.Touch(RemoteTouchPhase.MOVED, 0.1 + it / 100.0, 0.2)) }
            session.post(ClientMessage.Touch(RemoteTouchPhase.ENDED, 0.6, 0.2))
            session.post(ClientMessage.Start("SIM-1"))
            assertEquals(ServerMessage.Started("SIM-1", "SIM-1-ready"), events.next<ServerMessage.Started>())
        } finally {
            session.close()
        }

        // The Mac opens a new window; pairing with a Mac found over Bonjour binds the code to its ID.
        var next = window()
        val deadline = System.currentTimeMillis() + 3000
        while (next.second == code && System.currentTimeMillis() < deadline) {
            Thread.sleep(50)
            next = window()
        }
        val again = RemoteClient.pair(next.second, "interop-host", identity.copy(clientName = "Again"), listOf(endpoint))
        assertEquals("interop-host", again.host.hostID)
        RemoteClient.connect(again.host, again.key, identity, listOf(endpoint)).close()
    }

    /** The next event of type `T`, skipping others. */
    private suspend inline fun <reified T> ReceiveChannel<RemoteSession.Event>.next(): T = withTimeout(5000) {
        while (true) {
            when (val event = receive()) {
                is RemoteSession.Event.Message -> if (event.message is T) return@withTimeout event.message as T
                is RemoteSession.Event.Screenshot -> if (event.screenshot is T) return@withTimeout event.screenshot as T
                else -> Unit
            }
        }
        @Suppress("UNREACHABLE_CODE") error("unreachable")
    }
}
