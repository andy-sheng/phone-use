import asyncio
import ctypes
import os
import socket
import unittest
from unittest.mock import patch

from devicehubd import system_bonjour


def sockaddr_in6(address, scope=0):
    raw = bytearray(28)
    raw[0], raw[1] = 28, socket.AF_INET6
    raw[8:24] = socket.inet_pton(socket.AF_INET6, address)
    raw[24:28] = scope.to_bytes(4, "little")
    return raw


class ParsingTests(unittest.TestCase):
    def test_txt_record_keeps_case_values_and_first_duplicate(self):
        data = b"\x0eidentifier=ABC\x0cauthTag=x=y/\x07flags=0\x08flags=99\x00\x04bare"
        self.assertEqual(system_bonjour.parse_txt(data),
                         {"identifier": "ABC", "authTag": "x=y/", "flags": "0", "bare": ""})

    def test_ipv4_and_kame_scoped_link_local_sockaddrs(self):
        v4 = bytearray(16)
        v4[0], v4[1] = 16, socket.AF_INET
        v4[4:8] = socket.inet_aton("192.168.1.101")
        buffer = (ctypes.c_char * 16).from_buffer(v4)
        self.assertEqual(system_bonjour.parse_sockaddr(ctypes.addressof(buffer)), "192.168.1.101")
        v6 = sockaddr_in6("fe80::c03:6fa:296e:cadb", 17)
        v6[10:12] = b"\x00\x11"  # scope embedded by the kernel
        buffer6 = (ctypes.c_char * 28).from_buffer(v6)
        self.assertEqual(system_bonjour.parse_sockaddr(ctypes.addressof(buffer6)), "fe80::c03:6fa:296e:cadb")


class FallbackTests(unittest.IsolatedAsyncioTestCase):
    async def test_raw_multicast_browse_is_used_without_dns_sd(self):
        async def raw(service_type, timeout):
            yield ("raw", service_type, timeout)

        with patch.object(system_bonjour, "available", return_value=False), \
                patch.object(system_bonjour, "iter_browse_service", raw):
            answers = [item async for item in system_bonjour.iter_browse("_x._tcp.local.", 1.5)]
        self.assertEqual(answers, [("raw", "_x._tcp.local.", 1.5)])


class FakeDNSSD:
    """Stands in for libSystem's ``dns_sd``: every request answers once through its real C callback."""

    def __init__(self, browse, resolve, addresses):
        self._answers = {"browse": browse, "resolve": resolve, "addresses": addresses}
        self._pending = {}
        self.requests = []

    def _start(self, ref, kind, callback, *request):
        reader, writer = socket.socketpair()
        writer.send(b"x")
        handle = len(self.requests) + 1
        self._pending[handle] = (reader, writer, callback, self._answers[kind])
        self.requests.append((kind, *request))
        ref._obj.value = handle
        return 0

    def DNSServiceBrowse(self, ref, _flags, interface, regtype, domain, callback, _context):
        return self._start(ref, "browse", callback, interface, regtype, domain)

    def DNSServiceResolve(self, ref, _flags, interface, name, regtype, domain, callback, _context):
        return self._start(ref, "resolve", callback, interface, name, regtype, domain)

    def DNSServiceGetAddrInfo(self, ref, _flags, interface, _protocol, host, callback, _context):
        return self._start(ref, "addresses", callback, interface, host)

    def DNSServiceRefSockFD(self, ref):
        return self._pending[ref.value][0].fileno()

    def DNSServiceProcessResult(self, ref):
        reader, _, callback, answers = self._pending[ref.value]
        reader.recv(1)
        for flags, interface, error, *values in answers:
            callback(None, flags, interface, error, *values, None)
        return 0

    def DNSServiceRefDeallocate(self, ref):
        reader, writer, *_ = self._pending.pop(ref.value)
        reader.close()
        writer.close()

    @property
    def open_requests(self):
        return len(self._pending)


class BrowseTests(unittest.IsolatedAsyncioTestCase):
    ADD, MORE = 0x2, 0x1

    async def browse(self, library, **options):
        with patch.object(system_bonjour, "_library", library):
            return [item async for item in system_bonjour.iter_browse("_x._tcp.local.", 1.0, **options)]

    def library(self, browse):
        txt = ctypes.create_string_buffer(b"\x03k=v", 4)
        v4 = bytearray(16)
        v4[0], v4[1] = 16, socket.AF_INET
        v4[4:8] = socket.inet_aton("192.168.1.101")
        ipv4 = (ctypes.c_char * 16).from_buffer(v4)
        ipv6 = (ctypes.c_char * 28).from_buffer(sockaddr_in6("fe80::1"))
        library = FakeDNSSD(
            browse,
            [(0, 1, 0, b"Phone._x._tcp.local.", b"phone.local.", socket.htons(4242), 4, ctypes.addressof(txt))],
            [(self.ADD | self.MORE, 1, 0, b"phone.local.", ctypes.addressof(ipv6), 120),
             (self.ADD, 1, 0, b"phone.local.", ctypes.addressof(ipv4), 120)])
        library.buffers = (txt, ipv4, ipv6)  # the answers only hold their addresses
        return library

    async def test_an_advertised_service_is_resolved_once_with_its_addresses(self):
        added = (self.ADD, 1, 0, b"Phone", b"_x._tcp.", b"local.")
        removed = (0, 1, 0, b"Gone", b"_x._tcp.", b"local.")
        library = self.library([added, added, removed])
        found, = await self.browse(library)
        self.assertEqual((found.instance, found.host, found.port, found.properties),
                         ("Phone._x._tcp.local.", "phone.local", 4242, {"k": "v"}))
        self.assertEqual([address.ip for address in found.addresses], ["192.168.1.101", "fe80::1"])
        self.assertEqual(library.requests, [
            ("browse", 0, b"_x._tcp", b"local."),
            ("resolve", 1, b"Phone", b"_x._tcp.", b"local."),
            ("addresses", 1, b"phone.local.")])
        self.assertEqual(library.open_requests, 0)

    async def test_addresses_are_not_looked_up_unless_asked_for(self):
        library = self.library([(self.ADD, 1, 0, b"Phone", b"_x._tcp.", b"local.")])
        found, = await self.browse(library, addresses=False)
        self.assertEqual((found.port, found.addresses), (4242, []))
        self.assertEqual([request[0] for request in library.requests], ["browse", "resolve"])

    async def test_a_refused_browse_is_an_error_and_not_an_empty_network(self):
        library = self.library([(0, 0, -65570, None, None, None)])  # kDNSServiceErr_PolicyDenied
        with self.assertRaisesRegex(OSError, "-65570"):
            await self.browse(library)
        self.assertEqual(library.open_requests, 0)


# GitHub's macOS machines give jobs no local network access (actions/runner-images#10924), so a
# browse there finds nothing however long it waits. BrowseTests covers the same code on CI.
@unittest.skipIf(os.environ.get("CI") == "true", "CI machines have no local network access")
@unittest.skipUnless(system_bonjour.available(), "needs the macOS mDNSResponder")
class SystemBrowseTests(unittest.IsolatedAsyncioTestCase):
    async def test_browse_finds_a_locally_registered_service(self):
        # Registers through the same daemon (dns-sd -R) and expects the browse to resolve it.
        name = "phone-use-test-%d" % id(self)
        process = await asyncio.create_subprocess_exec(
            "dns-sd", "-R", name, "_phoneusetest._tcp", "local.", "4242", "k=v",
            stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.DEVNULL)
        try:
            found = None
            for _ in range(5):
                async for answer in system_bonjour.iter_browse("_phoneusetest._tcp.local.", 2.0):
                    if answer.instance.startswith(name):
                        found = answer
                        break
                if found:
                    break
            self.assertIsNotNone(found)
            self.assertEqual((found.port, found.properties), (4242, {"k": "v"}))
            self.assertTrue(found.addresses)
        finally:
            process.terminate()
            await process.wait()


if __name__ == "__main__":
    unittest.main()
