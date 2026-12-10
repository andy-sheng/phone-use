import asyncio
import unittest
from types import SimpleNamespace
from unittest.mock import AsyncMock, MagicMock, patch

from devicehubd.protocol import RpcError
from devicehubd.supervisor import Supervisor
from devicehubd.worker import Worker, active_display_id


class ActiveDisplaySelectionTests(unittest.TestCase):
    def test_picks_active_inner_display_over_inactive_primary_cover(self):
        displays = [
            {"external": False, "primary": True, "displayId": 1, "active": False, "backlightState": "off"},
            {"external": False, "primary": False, "displayId": 2, "active": True, "backlightState": "activeOn"},
            {"external": True, "primary": False, "displayId": 4, "active": True, "backlightState": "activeOn"},
        ]
        self.assertEqual(active_display_id(displays), 2)

    def test_picks_cover_when_cover_active_or_all_off(self):
        cover_active = [
            {"external": False, "primary": True, "displayId": 1, "active": True, "backlightState": "activeOn"},
            {"external": False, "primary": False, "displayId": 2, "active": False, "backlightState": "off"},
        ]
        self.assertEqual(active_display_id(cover_active), 1)
        all_off = [
            {"external": False, "primary": False, "displayId": 2, "active": False, "backlightState": "off"},
            {"external": False, "primary": True, "displayId": 1, "active": False, "backlightState": "off"},
        ]
        self.assertEqual(active_display_id(all_off), 1)

    def test_defaults_to_one_when_missing_or_empty(self):
        self.assertEqual(active_display_id([]), 1)
        self.assertEqual(active_display_id(None), 1)


class MirrorDisplaySwitchTests(unittest.IsolatedAsyncioTestCase):
    def _worker(self) -> Worker:
        with patch("devicehubd.worker.make_tunnel", return_value=MagicMock()):
            worker = Worker("00008160-001C09863C50000A", "usb", MagicMock())
        worker._rsd = SimpleNamespace(product_version="27.2.1")
        return worker

    async def test_start_mirror_uses_active_display_and_restarts_on_switch(self):
        worker = self._worker()
        worker._active_display_id = AsyncMock(return_value=2)
        started_displays: list[int] = []
        cancelled: list[int] = []
        ports = iter([41001, 41002])

        class FakeServer:
            def __init__(self, rsd, *, bind, http_port, display_id=1, audio_default_on=False):
                self.display_id = display_id
                started_displays.append(display_id)

            async def serve(self):
                try:
                    await asyncio.Future()
                except asyncio.CancelledError:
                    cancelled.append(self.display_id)
                    raise

        fake_writer = MagicMock()
        with (
            patch("devicehubd.worker._free_port", side_effect=lambda: next(ports)),
            patch("pymobiledevice3.remote.core_device.screen_stream.ScreenStreamServer", FakeServer),
            patch("asyncio.open_connection", new=AsyncMock(return_value=(MagicMock(), fake_writer))),
        ):
            port_inner = await worker.start_mirror()
            self.assertEqual(port_inner, 41001)
            self.assertEqual(started_displays, [2])
            await asyncio.sleep(0)

            # Same display reuses the existing mirror server.
            self.assertEqual(await worker.start_mirror(2), 41001)
            self.assertEqual(await worker.start_mirror(None), 41001)
            self.assertEqual(started_displays, [2])

            # Switching to the cover display cancels the inner server and starts display 1.
            port_cover = await worker.start_mirror(1)
            self.assertEqual(port_cover, 41002)
            self.assertEqual(cancelled, [2])
            self.assertEqual(started_displays, [2, 1])
            await asyncio.sleep(0)

            await worker.stop_mirror()
            self.assertEqual(cancelled, [2, 1])

    async def test_start_mirror_rejects_invalid_display_id(self):
        worker = self._worker()
        for bad in (0, -1, True, "2"):
            with self.assertRaises(RpcError) as raised:
                await worker.start_mirror(bad)
            self.assertEqual(raised.exception.code, "invalidParams")

    async def test_supervisor_forwards_display_id_for_start_mirror(self):
        supervisor = Supervisor()
        worker = MagicMock()
        worker.call = AsyncMock(return_value={"port": 41002, "path": "/stream.bin"})
        supervisor._ios_record = MagicMock()
        supervisor._worker = AsyncMock(return_value=worker)

        result = await supervisor.dispatch("startMirror", {"udid": "duo-udid", "displayID": 2}, MagicMock())
        self.assertEqual(result, {"port": 41002, "path": "/stream.bin"})
        worker.call.assert_awaited_once_with("startMirror", {"displayID": 2}, timeout=60)
