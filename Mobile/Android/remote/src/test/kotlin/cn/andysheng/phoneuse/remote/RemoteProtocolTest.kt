package cn.andysheng.phoneuse.remote

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class RemoteProtocolTest {
    @Test
    fun addressesParseAsTheIPhoneParsesThem() {
        assertEquals(RemoteAddress("192.168.1.5", 52345), RemoteAddress.parse(" 192.168.1.5:52345 "))
        assertEquals(RemoteAddress("mac.tailnet.ts.net", null), RemoteAddress.parse("mac.tailnet.ts.net"))
        assertEquals(RemoteAddress("fd7a:115c:a1e0::1", 52345), RemoteAddress.parse("[fd7a:115c:a1e0::1]:52345"))
        assertEquals(RemoteAddress("fd7a:115c:a1e0::1", null), RemoteAddress.parse("fd7a:115c:a1e0::1"))
        assertEquals(RemoteAddress("fe80::1%en0", null), RemoteAddress.parse("[fe80::1%en0]"))
        for (bad in listOf("", "192.168.1.5:", "192.168.1.5:0", "192.168.1.5:65536", "host:12a", "[::1", "[::1]x", "[host]:1",
                           ".local:5", "-mac", "a b", "http://mac")) {
            assertNull(bad, RemoteAddress.parse(bad))
        }
        assertEquals("[fd7a::1]:5", RemoteAddress("fd7a::1", null).formatted(defaultPort = 5))
        assertEquals("mac:7", RemoteAddress("mac", 7).formatted(defaultPort = 5))
    }

    @Test
    fun endpointsTryBonjourThenTheEnteredAddressThenTheMacsOwn() {
        val endpoints = RemoteClient.endpoints(52345, listOf("192.168.1.5", "100.64.0.5"),
                                               entered = RemoteAddress("192.168.1.5", null),
                                               service = RemoteEndpoint("10.0.0.2", 52345))
        assertEquals(listOf(RemoteEndpoint("10.0.0.2", 52345), RemoteEndpoint("192.168.1.5", 52345), RemoteEndpoint("100.64.0.5", 52345)),
                     endpoints)
        // A forwarded port stays with the entered address.
        assertEquals(RemoteEndpoint("router", 8000),
                     RemoteClient.endpoints(52345, emptyList(), entered = RemoteAddress("router", 8000)).single())
    }

    @Test
    fun hostsKeepWhatIsSavedWhenTheMacSendsLess() {
        val host = RemoteHost("h", "Mac", null, 5, listOf("10.0.0.1"))
        assertEquals(host, host.updated("", null, emptyList()))
        assertEquals(host.copy(hostName = "New", port = 6, addresses = listOf("10.0.0.2"), hostModel = "Mac mini (2024)"),
                     host.updated("New", 6, listOf("10.0.0.2"), " Mac mini (2024) "))
        assertEquals(host, host.updated("", 0, listOf("bad address!")))
    }

    @Test
    fun macKindsComeFromTheModelOrTheName() {
        assertEquals(RemoteMacKind.MAC_BOOK, RemoteMacKind.ofModel("MacBookAir10,1"))
        assertEquals(RemoteMacKind.MAC_MINI, RemoteMacKind.ofModel("Mac mini (2024)"))
        assertEquals(RemoteMacKind.IMAC, RemoteMacKind.ofModel("iMacPro1,1"))
        assertNull(RemoteMacKind.ofModel("Mac15,3"))
        assertEquals(RemoteMacKind.MAC_PRO, RemoteMacKind.ofComputerName("Mimi Mac Pro"))
        assertEquals(RemoteMacKind.IMAC, RemoteMacKind.ofComputerName("Andy's iMac Pro"))
        assertEquals(RemoteMacKind.MAC_MINI, RemoteMacKind.of("Mac15,3", "Andy的Mac mini"))
        assertNull(RemoteMacKind.of(null, "Studio"))
    }

    @Test
    fun codesAreFourDigits() {
        assertTrue(RemotePairing.isValidCode("0042"))
        listOf("042", "00421", "４２４２", "12a4").forEach { assertEquals(it, false, RemotePairing.isValidCode(it)) }
    }

    @Test
    fun unknownServerMessagesAreSkippedButMalformedOnesAreRefused() {
        assertNull(ServerMessage.decode("""{"type":"somethingNew","x":1}""".toByteArray()))
        assertThrows(RemoteError.ProtocolViolation::class.java) { ServerMessage.decode("""{"type":"opened","deviceID":"a"}""".toByteArray()) }
        assertThrows(RemoteError.ProtocolViolation::class.java) { ServerMessage.decode("""{"type":"notice","message":3}""".toByteArray()) }
        assertThrows(RemoteError.ProtocolViolation::class.java) { ServerMessage.decode("not json".toByteArray()) }
        // A device of a platform this client does not know is left out, not fatal.
        val devices = ServerMessage.decode("""{"type":"devices","devices":[
            {"id":"a","name":"A","platform":"visionos","connection":"usb","state":"ready"},
            {"id":"b","name":"B","platform":"android","connection":"usb","state":"ready","locked":null}]}""".toByteArray())
        assertEquals(listOf("b"), (devices as ServerMessage.Devices).devices.map { it.id })
    }

    @Test
    fun bonjourNamesLoseTheirEscapes() {
        assertEquals("Andy 的 Mac", RemoteTransport.unescapeServiceName("Andy\\032\\231\\154\\132\\032Mac"))
        assertEquals("a.b\\c", RemoteTransport.unescapeServiceName("a\\.b\\\\c"))
        assertEquals("Mac 🍎", RemoteTransport.unescapeServiceName("Mac 🍎"))
        assertEquals("Mac 🍎", RemoteTransport.unescapeServiceName("Mac\\032🍎"))
    }

    @Test
    fun touchesAreClampedToTheFrame() {
        assertEquals(ClientMessage.Touch(RemoteTouchPhase.BEGAN, 0.0, 1.0), ClientMessage.Touch(RemoteTouchPhase.BEGAN, -0.5, 1.5))
    }

    @Test
    fun malformedPacketsAreRefused() {
        val hex = SwiftCompatibilityTest::hex
        assertThrows(RemoteError.ProtocolViolation::class.java) { RemoteVideoPacket.decode(hex("0101")) }
        // Zero width.
        assertThrows(RemoteError.ProtocolViolation::class.java) {
            RemoteVideoPacket.decode(hex("010100000000000009e4000000000000000100"))
        }
        // No NAL units.
        assertThrows(RemoteError.ProtocolViolation::class.java) {
            RemoteVideoPacket.decode(hex("010100000010000000100000000000000001"))
        }
        assertThrows(RemoteError.ProtocolViolation::class.java) { RemoteAudioPacket.decode(hex("0307010000000000000000")) }
        assertThrows(RemoteError.ProtocolViolation::class.java) { RemoteScreenshot.decode(hex("02")) }
    }

    @Test
    fun gridsFitTheMostPictureIntoTheArea() {
        // Two phones side by side in a landscape area, stacked in a portrait one.
        assertEquals(RemoteGrid(2, 1), RemoteGrid.fitting(2, 2.0, 1000.0, 600.0))
        assertEquals(RemoteGrid(1, 2), RemoteGrid.fitting(2, 0.5, 600.0, 1000.0))
        assertEquals(RemoteGrid(2, 2), RemoteGrid.fitting(4, 1.0, 800.0, 800.0))
        // Thirty phones on an upright phone screen would be too small to touch; a page shows fewer.
        val perPage = RemoteGrid.pageCapacity(30, 2.16, 390.0, 700.0, 4.0, minimumWidth = 64.0)
        assertEquals(true, perPage in 1 until 30)
        assertEquals(true, RemoteGrid.fitting(perPage, 2.16, 390.0, 700.0, 4.0).cell(390.0, 700.0, 4.0, 2.16).first >= 64.0)
        assertEquals(4, RemoteGrid.pageCapacity(4, 2.16, 390.0, 700.0, 4.0, minimumWidth = 64.0))
    }
}
