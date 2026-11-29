import asyncio
import json
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, MagicMock, patch

from devicehubd import transports
from devicehubd.protocol import RpcError
from devicehubd.remote_addresses import DEFAULT_PORT, RemoteAddress, RemoteAddressStore, parse
from devicehubd.supervisor import DeviceRecord, Supervisor
from devicehubd.transports import (
    ENDPOINTS_ENV,
    NETWORK_TTL,
    REACHABILITY_AFTER,
    REMOTE_REACHABILITY_TIMEOUT,
    Attachment,
    NetworkDiscovery,
    _remote_pairing_service,
)


class TemporaryStore:
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.path = Path(self.directory.name) / "remote-addresses.json"
        self.store = RemoteAddressStore(self.path)

    def tearDown(self):
        self.directory.cleanup()


class ParseTests(unittest.TestCase):
    def test_host_names_and_ip_literals_with_optional_ports(self):
        self.assertEqual(parse(" iphone.tail1234.ts.net "), RemoteAddress("iphone.tail1234.ts.net"))
        self.assertEqual(parse("100.64.0.5"), RemoteAddress("100.64.0.5"))
        self.assertEqual(parse("100.64.0.5:49153"), RemoteAddress("100.64.0.5", 49153))
        self.assertEqual(parse("fd7a:115c:a1e0::1"), RemoteAddress("fd7a:115c:a1e0::1"))
        self.assertEqual(parse("[fd7a:115c:a1e0::1]:49152"), RemoteAddress("fd7a:115c:a1e0::1", 49152))
        self.assertEqual(parse("[fd7a:115c:a1e0::1]"), RemoteAddress("fd7a:115c:a1e0::1"))

    def test_rejects_what_cannot_be_connected_to(self):
        for value in ["", "  ", "http://iphone", "iphone/1", "iphone:0", "iphone:70000", "iphone:port",
                      "[fd7a::1", "[fd7a::1]x", "fd7a::zz", "-iphone", "two words"]:
            with self.subTest(value=value), self.assertRaises(ValueError):
                parse(value)


class StoreTests(TemporaryStore, unittest.TestCase):
    def test_typed_port_wins_otherwise_learned_then_default(self):
        self.store.set("typed", "iphone:50000")
        self.store.learn_port("typed", 49160)
        self.assertEqual(self.store.endpoints("typed"), [("iphone", 50000)])
        self.store.set("bare", "100.64.0.5")
        self.assertEqual(self.store.endpoints("bare"), [("100.64.0.5", DEFAULT_PORT)])
        self.store.learn_port("bare", 49160)
        self.assertEqual(self.store.endpoints("bare"), [("100.64.0.5", 49160), ("100.64.0.5", DEFAULT_PORT)])
        self.store.learn_port("bare", DEFAULT_PORT)
        self.assertEqual(self.store.endpoints("bare"), [("100.64.0.5", DEFAULT_PORT)])
        self.assertEqual(self.store.endpoints("unknown"), [])

    def test_persists_and_reloads_and_keeps_the_learned_port_across_edits(self):
        self.store.set("udid", "100.64.0.5")
        self.store.learn_port("udid", 49160)
        self.store.set("udid", "iphone.ts.net")
        reloaded = RemoteAddressStore(self.path)
        self.assertEqual(reloaded.address("udid"), "iphone.ts.net")
        self.assertEqual(reloaded.endpoints("udid"), [("iphone.ts.net", 49160), ("iphone.ts.net", DEFAULT_PORT)])
        self.assertIsNone(reloaded.set("udid", ""))
        self.assertEqual(RemoteAddressStore(self.path).udids(), [])

    def test_invalid_input_changes_nothing(self):
        self.store.set("udid", "100.64.0.5")
        with self.assertRaises(ValueError):
            self.store.set("udid", "not an address")
        self.assertEqual(RemoteAddressStore(self.path).address("udid"), "100.64.0.5")

    def test_ports_are_learned_only_for_devices_with_an_address(self):
        self.store.learn_port("local-only", 49160)
        self.assertFalse(self.path.exists())

    def test_unreadable_or_invalid_entries_are_ignored(self):
        self.path.write_text(json.dumps({"good": {"address": "iphone", "port": 49160}, "bad": {"address": "a b"},
                                         "odd": "iphone", "noport": {"address": "iphone", "port": "x"}}))
        store = RemoteAddressStore(self.path)
        self.assertEqual(store.udids(), ["good", "noport"])
        self.assertEqual(store.endpoints("noport"), [("iphone", DEFAULT_PORT)])
        self.path.write_text("not json")
        self.assertEqual(RemoteAddressStore(self.path).udids(), [])


class RemoteDiscoveryTests(TemporaryStore, unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        TemporaryStore.setUp(self)
        self.discovery = NetworkDiscovery(self.store)

    async def test_device_away_from_the_local_network_is_found_through_its_address(self):
        self.store.set("away", "iphone.ts.net")
        self.store.set("unpaired", "other.ts.net")
        reachable = AsyncMock(return_value=True)
        with patch("devicehubd.transports._reachable", reachable):
            await self.discovery._check_remote_peers({"away"})
        reachable.assert_awaited_once_with([("iphone.ts.net", DEFAULT_PORT)], REMOTE_REACHABILITY_TIMEOUT)
        self.assertTrue(self.discovery.remote_reachable("away"))
        with patch.object(self.discovery, "_browse", new=AsyncMock()), \
                patch("devicehubd.transports.list_devices", new=AsyncMock(return_value=[])):
            self.assertEqual(await self.discovery.attached(), [Attachment("away", "network")])
            await asyncio.gather(self.discovery._task, return_exceptions=True)

    async def test_checks_are_spaced_out_and_a_failure_withdraws_the_remote_path(self):
        self.store.set("udid", "100.64.0.5")
        reachable = AsyncMock(return_value=True)
        with patch("devicehubd.transports._reachable", reachable):
            await self.discovery._check_remote_peers({"udid"})
            await self.discovery._check_remote_peers({"udid"})
            self.assertEqual(reachable.await_count, 1)
            reachable.return_value = False
            self.discovery._remote_checked["udid"] -= REACHABILITY_AFTER
            await self.discovery._check_remote_peers({"udid"})
            self.assertFalse(self.discovery.remote_reachable("udid"))
        self.assertEqual(reachable.await_count, 2)

    async def test_a_changed_address_is_checked_at_once(self):
        self.store.set("udid", "100.64.0.5")
        reachable = AsyncMock(return_value=True)
        with patch("devicehubd.transports._reachable", reachable):
            await self.discovery._check_remote_peers({"udid"})
            self.store.set("udid", "100.64.0.6")
            self.discovery.remote_address_changed("udid")
            self.assertFalse(self.discovery.remote_reachable("udid"))
            await self.discovery._check_remote_peers({"udid"})
        self.assertEqual(reachable.await_args.args[0], [("100.64.0.6", DEFAULT_PORT)])

    def test_reachable_remote_address_goes_first_so_the_session_can_follow_the_device(self):
        self.discovery._endpoints["udid"] = [("192.168.1.5", 49152)]
        self.store.set("udid", "100.64.0.5")
        self.assertEqual(self.discovery.endpoints("udid"), [("192.168.1.5", 49152), ("100.64.0.5", DEFAULT_PORT)])
        self.discovery._remote_seen["udid"] = time.monotonic()
        self.assertEqual(self.discovery.endpoints("udid"), [("100.64.0.5", DEFAULT_PORT), ("192.168.1.5", 49152)])
        with patch("devicehubd.transports.time.monotonic", return_value=time.monotonic() + NETWORK_TTL + 1):
            self.assertEqual(self.discovery.endpoints("udid")[0], ("192.168.1.5", 49152))

    async def test_browse_learns_the_advertised_port_and_checks_remote_addresses(self):
        self.store.set("udid", "100.64.0.5")

        async def iter_browse(service_type, timeout, addresses=True):
            answer = MagicMock(port=49160, addresses=[MagicMock(full_ip="192.168.1.5")])
            yield answer

        checked = []

        async def check(udids):
            checked.append(udids)
            self.discovery._task.cancel()

        with patch("devicehubd.transports.system_bonjour.iter_browse", iter_browse), \
                patch("devicehubd.transports.wireless_identities", return_value={"udid": b"irk"}), \
                patch("devicehubd.transports._match_remote_pair_record", return_value="udid"), \
                patch.object(self.discovery, "_check_quiet_peers", new=AsyncMock()), \
                patch.object(self.discovery, "_check_remote_peers", side_effect=check), \
                patch("devicehubd.transports.list_devices", new=AsyncMock(return_value=[])):
            await self.discovery.attached()
            await asyncio.gather(self.discovery._task, return_exceptions=True)
        self.assertEqual(checked, [{"udid"}])
        self.assertEqual(self.store.endpoints("udid"), [("100.64.0.5", 49160), ("100.64.0.5", DEFAULT_PORT)])


class SlowConnectTests(unittest.IsolatedAsyncioTestCase):
    async def test_a_known_address_that_connects_slowly_is_tried_once_more(self):
        service = object()
        connect = AsyncMock(side_effect=[asyncio.TimeoutError(), service])
        reachable = AsyncMock(return_value=True)
        with patch.dict("os.environ", {ENDPOINTS_ENV: '[["100.64.0.5", 49152]]'}), \
                patch("devicehubd.transports.wireless_identities", return_value={"udid": b"irk"}), \
                patch("devicehubd.transports._open_remote_pairing", connect), \
                patch("devicehubd.transports._reachable", reachable):
            self.assertIs(await _remote_pairing_service("udid"), service)
        self.assertEqual(connect.await_count, 2)
        reachable.assert_awaited_once_with([("100.64.0.5", 49152)], REMOTE_REACHABILITY_TIMEOUT)

    async def test_an_address_that_stays_silent_falls_through_to_a_browse(self):
        connect = AsyncMock(side_effect=asyncio.TimeoutError())

        async def iter_browse(service_type, timeout, addresses=True):
            return
            yield

        with patch.dict("os.environ", {ENDPOINTS_ENV: '[["100.64.0.5", 49152]]'}), \
                patch("devicehubd.transports.wireless_identities", return_value={"udid": b"irk"}), \
                patch("devicehubd.transports._open_remote_pairing", connect), \
                patch("devicehubd.transports._reachable", AsyncMock(return_value=False)), \
                patch("devicehubd.transports.system_bonjour.iter_browse", iter_browse):
            with self.assertRaises(ConnectionError):
                await _remote_pairing_service("udid")
        connect.assert_awaited_once()


class SetRemoteAddressTests(TemporaryStore, unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        TemporaryStore.setUp(self)
        self.discovery = NetworkDiscovery(self.store)
        with patch("devicehubd.supervisor._load_cache", return_value={}):
            self.supervisor = Supervisor()
        self.supervisor.broadcast = AsyncMock()
        self.patch = patch("devicehubd.supervisor._network_discovery", return_value=self.discovery)
        self.patch.start()

    def tearDown(self):
        self.patch.stop()
        TemporaryStore.tearDown(self)

    async def test_sets_and_clears_the_address_of_a_known_device(self):
        record = DeviceRecord("udid", "usb")
        self.supervisor.records["udid"] = record
        result = await self.supervisor.dispatch("setRemoteAddress", {"udid": "udid", "address": " iphone.ts.net "}, None)
        self.assertEqual(result, {"remoteAddress": "iphone.ts.net"})
        self.assertEqual(record.to_json()["remoteAddress"], "iphone.ts.net")
        self.assertEqual(self.store.address("udid"), "iphone.ts.net")
        self.supervisor.broadcast.assert_awaited()
        result = await self.supervisor.dispatch("setRemoteAddress", {"udid": "udid", "address": None}, None)
        self.assertEqual(result, {"remoteAddress": None})
        self.assertIsNone(record.remote_address)
        self.assertEqual(self.store.udids(), [])

    async def test_a_paired_device_that_is_away_can_be_given_an_address(self):
        with patch("devicehubd.supervisor.wireless_identities", return_value={"away": b"irk"}):
            await self.supervisor.dispatch("setRemoteAddress", {"udid": "away", "address": "100.64.0.5"}, None)
            with self.assertRaises(RpcError) as caught:
                await self.supervisor.dispatch("setRemoteAddress", {"udid": "stranger", "address": "100.64.0.6"}, None)
        self.assertEqual(caught.exception.code, "deviceNotFound")
        self.assertEqual(self.store.udids(), ["away"])

    async def test_rejects_other_platforms_and_bad_addresses(self):
        self.supervisor.records["android:serial"] = DeviceRecord("android:serial", "usb", platform="android")
        self.supervisor.records["simulator:x"] = DeviceRecord("simulator:x", "simulator")
        self.supervisor.records["udid"] = DeviceRecord("udid", "usb")
        for params, code in [({"udid": "android:serial", "address": "a"}, "unsupported"),
                             ({"udid": "simulator:x", "address": "a"}, "unsupported"),
                             ({"udid": "udid", "address": "not an address"}, "invalidParams"),
                             ({"udid": "udid", "address": 5}, "invalidParams"),
                             ({"address": "a"}, "invalidParams")]:
            with self.subTest(params=params), self.assertRaises(RpcError) as caught:
                await self.supervisor.dispatch("setRemoteAddress", params, None)
            self.assertEqual(caught.exception.code, code)
        self.assertEqual(self.store.udids(), [])

    async def test_new_records_show_the_stored_address(self):
        self.store.set("udid", "100.64.0.5")
        self.supervisor.android.attached = AsyncMock(return_value=[])
        self.supervisor.simulators.attached = AsyncMock(return_value=[])
        self.supervisor._schedule_probe = MagicMock()
        listed = MagicMock(connection="network", attached=AsyncMock(return_value=[Attachment("udid", "network")]))
        with patch("devicehubd.supervisor.DISCOVERIES", [listed]):
            await self.supervisor.poll_devices()
        self.assertEqual(self.supervisor.records["udid"].to_json()["remoteAddress"], "100.64.0.5")

    async def test_worker_is_handed_the_remote_address(self):
        self.store.set("udid", "100.64.0.5")
        self.discovery._remote_seen["udid"] = time.monotonic()
        record = DeviceRecord("udid", "network")
        process = MagicMock(stdout=None)
        with patch("devicehubd.supervisor.discovery_for", return_value=self.discovery), \
                patch("devicehubd.supervisor.asyncio.create_subprocess_exec", new=AsyncMock(return_value=process)) as spawn, \
                patch.object(self.supervisor, "_read_worker", new=AsyncMock()):
            await self.supervisor._spawn_worker(record)
        self.assertEqual(json.loads(spawn.await_args.kwargs["env"][ENDPOINTS_ENV]), [["100.64.0.5", DEFAULT_PORT]])


if __name__ == "__main__":
    unittest.main()
