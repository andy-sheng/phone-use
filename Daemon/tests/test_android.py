import asyncio
import base64
import io
import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, MagicMock, patch

from PIL import Image

from devicehubd.android import AndroidAttachment, AndroidDiscovery, find_adb, parse_devices
from devicehubd.android_display import DisplayGeometry, DisplayPanel
from devicehubd.android_rotation import AndroidRotation
from devicehubd.android_worker import AndroidDevice, check_input_permission
from devicehubd.protocol import RpcError, encode
from devicehubd.supervisor import (
    ANDROID_DISCOVERY_FAILURE_LIMIT, DeviceRecord, Supervisor, WorkerHandle, WORKER_READ_LIMIT,
)


class DiscoveryTests(unittest.TestCase):
    def test_usb_network_emulator_and_authorization_states(self):
        devices = parse_devices("""List of devices attached
usb123 device usb:1-2 product:p model:Pixel_9 device:tokay transport_id:1
usb456 unauthorized usb:1-3 transport_id:2
10.0.0.1:5555 offline transport_id:3
emulator-5554 device product:sdk model:SDK_Phone transport_id:4
blocked no permissions (user in plugdev group; are your udev rules wrong?)
* daemon started successfully
""")
        self.assertEqual([d.udid for d in devices], ["android:usb123", "android:usb456", "android:10.0.0.1:5555", "android:emulator-5554", "android:blocked"])
        self.assertEqual([d.connection for d in devices[:4]], ["usb", "usb", "network", "emulator"])
        self.assertEqual(devices[0].name, "Pixel 9")
        self.assertEqual(devices[-1].state, "noPermissions")
        for state, expected in [("device", "ready"), ("unauthorized", "unauthorized"), ("offline", "offline")]:
            record = DeviceRecord("android:x", "usb", platform="android", adb_state=state)
            self.assertEqual(record.state, expected)
            self.assertEqual(record.to_json()["platform"], "android")
            self.assertFalse(record.image_needs_tunnel)
        record.attached = False
        self.assertEqual(record.state, "disconnected")

    def test_explicit_adb_override_does_not_fall_back(self):
        with patch.dict(os.environ, {"PHONEUSE_ADB": "/missing/custom-adb"}), patch("devicehubd.android.shutil.which", return_value=None):
            self.assertIsNone(find_adb())

    def test_adb_override_and_sdk_location(self):
        with tempfile.TemporaryDirectory() as directory:
            executable = Path(directory) / "adb"
            executable.write_text("#!/bin/sh\n")
            executable.chmod(0o755)
            with patch.dict(os.environ, {"PHONEUSE_ADB": str(executable)}):
                self.assertEqual(find_adb(), str(executable))
            with patch.dict(os.environ, {}, clear=True), patch("devicehubd.android.shutil.which", return_value=None), patch("devicehubd.android.Path.home", return_value=Path(directory)):
                sdk = Path(directory) / "Library/Android/sdk/platform-tools/adb"
                sdk.parent.mkdir(parents=True)
                sdk.write_text("#!/bin/sh\n")
                sdk.chmod(0o755)
                self.assertEqual(find_adb(), str(sdk))

    def test_user_adb_is_preferred_over_bundled_fallback(self):
        with tempfile.TemporaryDirectory() as directory:
            bundled = Path(directory) / "assets/platform-tools/adb"
            user = Path(directory) / "Library/Android/sdk/platform-tools/adb"
            for path in (bundled, user):
                path.parent.mkdir(parents=True)
                path.write_text("#!/bin/sh\n")
                path.chmod(0o755)
            real_is_file = Path.is_file
            only_fixture = lambda path: str(path).startswith(directory) and real_is_file(path)
            with patch.dict(os.environ, {"PHONEUSE_ANDROID_ASSETS": str(Path(directory) / "assets")}, clear=True), \
                    patch("devicehubd.android.shutil.which", return_value=None), \
                    patch("devicehubd.android.Path.home", return_value=Path(directory)), \
                    patch.object(Path, "is_file", only_fixture):
                self.assertEqual(find_adb(), str(user))
                user.unlink()
                self.assertEqual(find_adb(), str(bundled))

    def test_development_cache_supplies_adb_without_sdk_or_path_changes(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            cached = root / ".build/android/platform-tools/adb"
            user = root / "sdk/platform-tools/adb"
            for path in (cached, user):
                path.parent.mkdir(parents=True)
                path.write_text("#!/bin/sh\n")
                path.chmod(0o755)
            real_is_file = Path.is_file
            only_fixture = lambda path: path.is_relative_to(root) and real_is_file(path)
            with patch.dict(os.environ, {}, clear=True), \
                    patch("devicehubd.android.__file__", str(root / "Daemon/devicehubd/android.py")), \
                    patch("devicehubd.android.shutil.which", return_value=None), \
                    patch("devicehubd.android.Path.home", return_value=root), \
                    patch.object(Path, "is_file", only_fixture):
                self.assertEqual(find_adb(), str(cached))
                with patch.dict(os.environ, {"ANDROID_HOME": str(root / "sdk")}):
                    self.assertEqual(find_adb(), str(user))
                with patch.dict(os.environ, {"PHONEUSE_ANDROID_ASSETS": str(root / "missing-bundle")}):
                    self.assertIsNone(find_adb())


class DiscoveryAsyncTests(unittest.IsolatedAsyncioTestCase):
    async def test_adb_invoked_without_shell(self):
        process = SimpleNamespace(returncode=0, communicate=AsyncMock(return_value=(b"List of devices attached\nx device model:Pixel\n", b"")))
        with patch("devicehubd.android.find_adb", return_value="/a path/adb"), patch("devicehubd.android.asyncio.create_subprocess_exec", new=AsyncMock(return_value=process)) as spawn:
            found = await AndroidDiscovery().attached()
        self.assertEqual(found[0].serial, "x")
        self.assertEqual(spawn.call_args.args, ("/a path/adb", "devices", "-l"))

    async def test_timeout_kills_and_reaps_adb(self):
        async def forever():
            await asyncio.Future()
        process = SimpleNamespace(returncode=None, communicate=forever, kill=MagicMock(), wait=AsyncMock())
        discovery = AndroidDiscovery()
        discovery.adb_path = "/adb"
        with patch("devicehubd.android.asyncio.create_subprocess_exec", new=AsyncMock(return_value=process)):
            with self.assertRaises(asyncio.TimeoutError):
                await discovery.command("devices", timeout=0.01)
        process.kill.assert_called_once()
        process.wait.assert_awaited_once()


class FakeDriver:
    """Records what the worker sends. ``up`` omits coordinates: only the lift matters.
    Fingers after the first add their number."""

    NAMES = {0: "down", 1: "up", 2: "move"}

    def __init__(self):
        self.image = Image.new("RGB", (1080, 2400))
        self.image.putpixel((0, 0), (33, 23, 13))
        self.calls = []
        self.fail = None
        self.inputs_started = 0
        self.closed = False
        self.sdk = 35
        self.clipboard_text = ""
        self.display_off = False

    def _maybe_fail(self, name):
        if self.fail == name:
            raise RpcError("androidCommandFailed", f"{name} failed")
        if self.fail == f"{name}-timeout":
            raise RpcError("timeout", f"{name} timed out")

    def capture(self, physical_id=None):
        self.calls.append(("capture",))
        self._maybe_fail("capture")
        return self.image

    def start_input(self):
        self.inputs_started += 1
        self._maybe_fail("input")

    def touch(self, action, x, y, width, height, finger=0):
        name = self.NAMES[action]
        self.calls.append(((name,) if name == "up" else (name, x, y)) + ((finger,) if finger else ()))
        self._maybe_fail(name)

    def key(self, action, keycode, meta_state=None):
        event = ("key_down" if action == 0 else "key_up", keycode)
        self.calls.append(event if meta_state is None else (*event, meta_state))
        self._maybe_fail("key")

    def launch(self, component):
        self.calls.append(("launch", component))
        self._maybe_fail("launch")

    def stage_clipboard(self, text):
        self.calls.append(("clipboard", text))
        self._maybe_fail("clipboard")

    def read_clipboard(self):
        self.calls.append(("read_clipboard",))
        self._maybe_fail("read_clipboard")
        return self.clipboard_text

    def set_display_power(self, on):
        self.calls.append(("display_power", on))
        self._maybe_fail("display_power")
        self.display_off = not on

    def forget_display_power(self):
        self.calls.append(("forget_display_power",))
        self.display_off = False

    def sdk_version(self):
        return self.sdk

    def close(self):
        self.closed = True


class RotationTests(unittest.TestCase):
    def test_failed_followup_turn_preserves_the_original_owners_policy(self):
        rotation = AndroidRotation("/adb", "serial")
        rotation._shell = MagicMock()
        rotation._policy = MagicMock(return_value=("lock", "1", "enabled"))
        rotation.turn("preview", 1, lambda: DisplayGeometry(2400, 1080, 1))
        with self.assertRaisesRegex(RpcError, "viewport unavailable"):
            rotation.turn("preview", 2, MagicMock(side_effect=RpcError("displayCheckFailed", "viewport unavailable")))
        self.assertFalse(rotation.restore("other"))
        self.assertTrue(rotation.restore("preview"))

    def test_restores_original_sensor_preference_after_several_turns(self):
        rotation = AndroidRotation("/adb", "serial")
        rotation._shell = MagicMock()
        rotation._policy = MagicMock(side_effect=[("free", "3", "default"), ("lock", "1", "enabled")])
        rotation.turn("preview", 1, lambda: DisplayGeometry(2400, 1080, 1))
        rotation.turn("preview", 0, lambda: DisplayGeometry(1080, 2400, 0))
        rotation._shell.reset_mock()
        self.assertTrue(rotation.restore("preview"))
        self.assertEqual([entry.args for entry in rotation._shell.call_args_list], [
            ("wm", "user-rotation", "lock", "3"), ("wm", "fixed-to-user-rotation", "default"),
            ("wm", "user-rotation", "free"),
        ])


class DeviceTests(unittest.TestCase):
    def setUp(self):
        self.driver = FakeDriver()
        self.permission_checker = MagicMock()
        self.geometry_reader = MagicMock(return_value=DisplayGeometry(1080, 2400, 0))
        self.panel_reader = MagicMock(return_value=DisplayPanel([[0.45, 0.01, 0.1, 0.03]], 480))
        self.device = AndroidDevice("/adb", "serial", driver_factory=lambda *_: self.driver,
                                    permission_checker=self.permission_checker, geometry_reader=self.geometry_reader,
                                    panel_reader=self.panel_reader, tap_hold=0, swipe_step=0.01)
        self.info = self.device.start()
        self.device._input_starting.join()
        self.driver.calls.clear()
        self.geometry_reader.reset_mock()

    def tearDown(self):
        self.device.close()

    def test_native_resolution_and_png_color(self):
        self.assertEqual(self.info["display"], {"pixelWidth": 1080, "pixelHeight": 2400, "pointScale": 1,
                                                "androidRotation": 0, "geometryID": self.device.geometry_id,
                                                "screenCutouts": [[0.45, 0.01, 0.1, 0.03]],
                                                "androidDensity": 480})
        self.panel_reader.assert_called_once_with("/adb", "serial", None)
        result = self.device.command({"action": "screenshot"})
        image = Image.open(io.BytesIO(base64.b64decode(result["png"])))
        self.assertEqual(image.size, (1080, 2400))
        self.assertEqual(image.getpixel((0, 0)), (33, 23, 13))

    def test_input_channel_starts_with_the_session(self):
        self.assertGreaterEqual(self.driver.inputs_started, 1)

    def test_display_power_turns_the_panel_off_and_lights_it_while_awake(self):
        awake = MagicMock(return_value=True)
        self.device._awake_reader = awake
        self.assertEqual(self.device.command({"action": "setDisplayPower", "on": "false"}), {"displayOff": True})
        self.permission_checker.assert_called_once_with("/adb", "serial")
        self.assertEqual(self.device.command({"action": "setDisplayPower", "on": "true"}), {"displayOff": False})
        self.assertEqual(self.driver.calls, [("display_power", False), ("display_power", True)])
        awake.assert_called_once_with("/adb", "serial")
        # Nothing to light: no read and nothing sent.
        self.assertEqual(self.device.command({"action": "setDisplayPower", "on": "true"}), {"displayOff": False})
        self.assertEqual(len(self.driver.calls), 2)
        with self.assertRaises(RpcError):
            self.device.command({"action": "setDisplayPower", "on": "off"})

    def test_display_power_is_not_restored_on_a_sleeping_device(self):
        self.device._awake_reader = MagicMock(return_value=False)
        self.device.command({"action": "setDisplayPower", "on": "false"})
        self.assertEqual(self.device.command({"action": "setDisplayPower", "on": "true"}), {"displayOff": False})
        self.assertEqual(self.driver.calls, [("display_power", False), ("forget_display_power",)])

    def test_closing_lights_the_panel(self):
        self.device._awake_reader = MagicMock(return_value=None)
        self.device.command({"action": "setDisplayPower", "on": "false"})
        self.device.close()
        self.assertIn(("display_power", True), self.driver.calls)
        self.assertTrue(self.driver.closed)

    def test_normalized_coordinates_preserve_native_pixels_and_edges(self):
        self.device.command({"action": "tap", "x": "0.5", "y": "1"})
        self.assertEqual(self.driver.calls, [("down", 540, 2399), ("up",)])
        self.device.command({"action": "tap", "x": str(137 / 1080), "y": str(263 / 2400)})
        self.assertEqual(self.driver.calls[-2], ("down", 137, 263))

    def test_continuous_gesture_and_release_on_close(self):
        self.device.command({"action": "touch", "phase": "began", "x": "0", "y": "0"})
        self.device.command({"action": "touch", "phase": "moved", "x": "1", "y": "0.5"})
        self.assertEqual(self.driver.calls, [("down", 0, 0), ("move", 1079, 1200)])
        self.device.close()
        self.assertEqual(self.driver.calls[-1], ("up",))
        self.assertTrue(self.driver.closed)

    def test_one_session_cannot_move_or_lift_another_sessions_touch(self):
        self.device.command({"action": "touch", "phase": "began", "x": "0.5", "y": "0.5", "owner": "automation"})
        self.device.command({"action": "touch", "phase": "ended", "owner": "preview"})
        self.device.command({"action": "release", "owner": "preview"})
        with self.assertRaisesRegex(RpcError, "another session"):
            self.device.command({"action": "touch", "phase": "moved", "x": "0.2", "y": "0.2", "owner": "preview"})
        with self.assertRaisesRegex(RpcError, "already held"):
            self.device.command({"action": "tap", "x": "0.2", "y": "0.2", "owner": "preview"})
        self.assertNotIn(("up",), self.driver.calls)
        self.device.command({"action": "touch", "phase": "moved", "x": "0.6", "y": "0.6", "owner": "automation"})
        self.device.command({"action": "touch", "phase": "ended", "owner": "automation"})
        self.assertEqual(self.driver.calls[-2:], [("move", 648, 1440), ("up",)])
        self.assertFalse(self.device.held)

    def test_closing_the_worker_lifts_any_sessions_touch(self):
        self.device.command({"action": "touch", "phase": "began", "x": "0.5", "y": "0.5", "owner": "automation"})
        self.device.close()
        self.assertEqual(self.driver.calls[-1], ("up",))

    def test_swipe_interpolates_moves_between_press_and_lift(self):
        self.device.command({"action": "swipe", "fromX": "0", "fromY": "0.5", "toX": "1", "toY": "0.5", "durationMs": "50"})
        self.assertEqual(self.driver.calls[0], ("down", 0, 1200))
        self.assertEqual(self.driver.calls[-2:], [("move", 1079, 1200), ("up",)])
        moves = [call for call in self.driver.calls if call[0] == "move"]
        self.assertEqual(len(moves), 5)
        self.assertEqual([x for _, x, _ in moves], sorted(x for _, x, _ in moves))

    def test_same_point_swipe_is_long_press(self):
        self.device.command({"action": "swipe", "fromX": "0.5", "fromY": "0.5", "toX": "0.5", "toY": "0.5", "durationMs": "30"})
        self.assertEqual(self.driver.calls, [("down", 540, 1200), ("up",)])

    def test_fingers_go_down_together_follow_their_paths_and_lift_in_reverse(self):
        self.device.command({"action": "touchPaths", "paths": "0.5,0.5 0,0.5;0.5,0.5 1,0.5 1,1", "durationMs": "40"})
        calls = self.driver.calls
        self.assertEqual(calls[:2], [("down", 540, 1200), ("down", 540, 1200, 1)])
        self.assertEqual(calls[-2:], [("up", 1), ("up",)])
        first = [call[1:] for call in calls if call[0] == "move" and len(call) == 3]
        second = [call[1:3] for call in calls if call[0] == "move" and len(call) == 4]
        self.assertEqual(first, [(405, 1200), (270, 1200), (135, 1200), (0, 1200)])
        # Two segments, each in half the time.
        self.assertEqual(second, [(810, 1200), (1079, 1200), (1079, 1800), (1079, 2399)])
        self.assertFalse(self.device.held)

    def test_a_finger_that_stays_put_sends_no_moves(self):
        self.device.command({"action": "touchPaths", "paths": "0.5,0.5;0.1,0.1 0.1,0.2", "durationMs": "20"})
        self.assertFalse([call for call in self.driver.calls if call[0] == "move" and len(call) == 3])

    def test_a_failed_gesture_lifts_every_finger(self):
        self.driver.fail = "move"
        with self.assertRaises(RpcError):
            self.device.command({"action": "touchPaths", "paths": "0.4,0.5 0.2,0.5;0.6,0.5 0.8,0.5", "durationMs": "20"})
        self.assertEqual(self.driver.calls[-2:], [("up", 1), ("up",)])
        self.assertFalse(self.device.held)
        self.driver.fail = None
        self.device.command({"action": "tap", "x": "0.5", "y": "0.5"})
        self.assertEqual(self.driver.calls[-2:], [("down", 540, 1200), ("up",)])

    def test_invalid_paths_send_nothing(self):
        eleven = ";".join(["0.5,0.5 0.6,0.6"] * 11)
        for paths in ("", "0.5", "0.5,0.5;", "0.5,1.1 0.5,0.5", "a,b", eleven):
            with self.subTest(paths=paths), self.assertRaises(RpcError):
                self.device.command({"action": "touchPaths", "paths": paths})
        self.assertEqual(self.driver.calls, [])

    def test_rotation_is_checked_before_input_and_remains_rejected(self):
        self.geometry_reader.return_value = DisplayGeometry(2400, 1080, 1)
        with self.assertRaisesRegex(RpcError, "orientation changed"):
            self.device.command({"action": "tap", "x": "0.5", "y": "0.5"})
        self.assertFalse(any(call[0] == "down" for call in self.driver.calls))
        with self.assertRaisesRegex(RpcError, "orientation changed"):
            self.device.command({"action": "screenshot"})

    def test_manual_rotation_updates_snapshot_and_rejects_input_from_previous_geometry(self):
        old = self.device.geometry_id
        self.device.rotation_control = MagicMock()
        self.device.rotation_control.turn.return_value = DisplayGeometry(2400, 1080, 1)
        display = self.device.command({"action": "rotate", "direction": "left", "owner": "preview",
                                       "geometryID": old})["display"]
        self.assertEqual((display["pixelWidth"], display["pixelHeight"], display["androidRotation"]), (2400, 1080, 1))
        self.assertNotEqual(display["geometryID"], old)
        # Cutouts are given on the upright panel, so turning keeps them.
        self.assertEqual(display["screenCutouts"], [[0.45, 0.01, 0.1, 0.03]])
        self.assertEqual(self.device.rotation_control.turn.call_args.args[:2], ("preview", 1))
        tap = {"action": "tap", "x": "0.75", "y": "0.25"}
        for stale in [tap, {**tap, "geometryID": old}]:
            with self.assertRaisesRegex(RpcError, "rotation changed"):
                self.device.command(stale)
        self.geometry_reader.return_value = DisplayGeometry(2400, 1080, 1)
        self.device.command({**tap, "geometryID": display["geometryID"]})
        self.assertEqual(self.driver.calls[-2:], [("down", 1800, 270), ("up",)])

    def test_session_opened_with_an_earlier_worker_is_expired_rather_than_rotated(self):
        # The device dropped off ADB, the worker exited and a new one started for the same phone.
        # A cached client session still carries the old worker's token; it must reopen, and must be
        # told so rather than that the display turned.
        stale = "geometry-from-an-earlier-worker"
        for command in [{"action": "tap", "x": "0.5", "y": "0.5", "geometryID": stale},
                        {"action": "screenshot", "geometryID": stale},
                        {"action": "touch", "phase": "began", "x": "0.5", "y": "0.5", "geometryID": stale}]:
            with self.assertRaises(RpcError) as raised:
                self.device.command(command)
            self.assertEqual(raised.exception.code, "sessionExpired")
        self.assertFalse(any(call[0] == "down" for call in self.driver.calls))
        self.device.command({"action": "tap", "x": "0.5", "y": "0.5", "geometryID": self.device.geometry_id})
        self.assertEqual(self.driver.calls[-2:], [("down", 540, 1200), ("up",)])

    def test_rotation_during_drag_releases_without_moving(self):
        self.device.command({"action": "touch", "phase": "began", "x": "0", "y": "0"})
        self.geometry_reader.return_value = DisplayGeometry(2400, 1080, 1)
        with self.assertRaises(RpcError):
            self.device.command({"action": "touch", "phase": "moved", "x": "0.2", "y": "0.2"})
        self.assertEqual(self.driver.calls[-1], ("up",))
        self.assertFalse(any(call[0] == "move" for call in self.driver.calls))

    def test_cold_unlock_can_wake_a_sleeping_display_before_any_coordinate_input(self):
        sleeping = DisplayGeometry(1188, 2790, 0, "123", False)
        def read_geometry(adb, serial, *, allow_inactive=False):
            if allow_inactive:
                return sleeping
            raise RpcError("displayCheckFailed", "No active viewport")
        driver = FakeDriver()
        device = AndroidDevice("/adb", "serial", driver_factory=lambda *_: driver, geometry_reader=read_geometry)
        self.addCleanup(device.close)
        display = device.start()["display"]
        self.assertEqual((display["pixelWidth"], display["pixelHeight"]), (1188, 2790))
        self.assertNotIn(("capture",), driver.calls)
        with self.assertRaisesRegex(RpcError, "No active viewport"):
            device.command({"action": "tap", "x": "0.5", "y": "0.5"})
        with patch("devicehubd.android_worker.android_unlock.shell") as shell, \
             patch("devicehubd.android_worker.android_unlock.locked", return_value=False):
            self.assertEqual(device.command({"action": "prepareUnlock"}), {"status": "already_unlocked"})
            shell.assert_called_once_with("/adb", "serial", "input", "keyevent", "KEYCODE_WAKEUP")

    def test_screenshot_must_match_the_input_display_when_opening(self):
        driver = FakeDriver()
        device = AndroidDevice("/adb", "serial", driver_factory=lambda *_: driver, permission_checker=MagicMock(),
                               geometry_reader=MagicMock(return_value=DisplayGeometry(720, 1600, 0)))
        with self.assertRaisesRegex(RpcError, "orientation changed"):
            device.start()
        device.close()

    def test_failed_gesture_is_not_replayed_and_releases(self):
        self.driver.fail = "down"
        with self.assertRaises(RpcError):
            self.device.command({"action": "touch", "phase": "began", "x": "0.2", "y": "0.3"})
        self.assertEqual([c[0] for c in self.driver.calls], ["down", "up"])
        self.assertFalse(self.device.held)

    def test_failed_lift_still_frees_the_touch_for_a_new_channel(self):
        self.device.command({"action": "touch", "phase": "began", "x": "0.2", "y": "0.3"})
        self.driver.fail = "up"
        with self.assertRaises(RpcError):
            self.device.command({"action": "touch", "phase": "ended"})
        self.assertFalse(self.device.held)
        self.driver.fail = None
        self.device.command({"action": "tap", "x": "0", "y": "0"})
        self.assertEqual(self.driver.calls[-2:], [("down", 0, 0), ("up",)])

    def test_invalid_coordinates_and_types_do_not_send_input(self):
        for value in ("nan", "inf", "-0.1", "1.01", "bad", 0.5):
            with self.subTest(value=value), self.assertRaises(RpcError):
                self.device.command({"action": "tap", "x": value, "y": "0.5"})
        self.assertEqual(self.driver.calls, [])

    def test_buttons_launch_and_command_injection_rejected(self):
        for button, key in [("home", 3), ("back", 4), ("app_switch", 187), ("lock", 26), ("wake", 224),
                            ("screenshot", 120)]:
            self.device.command({"action": "press", "button": button})
            self.assertEqual(self.driver.calls[-2:], [("key_down", key), ("key_up", key)])
        self.device.command({"action": "launch", "bundleID": "com.example.app/.MainActivity"})
        self.assertEqual(self.driver.calls[-1], ("launch", "com.example.app/.MainActivity"))
        with self.assertRaises(RpcError):
            self.device.command({"action": "press", "button": "siri"})
        with self.assertRaises(RpcError):
            self.device.command({"action": "launch", "bundleID": "com.app; reboot"})
        with self.assertRaises(RpcError):
            self.device.command({"action": "launch", "bundleID": "com.app/$HOME"})

    def test_keyboard_strokes_deliver_shift_and_backspace_in_order(self):
        self.device.command({"action": "keyboardInput", "keys": '[{"code":4,"shift":true},{"code":42,"shift":false}]'})
        self.assertEqual(self.driver.calls, [
            ("key_down", 29, 65), ("key_up", 29, 65), ("key_down", 67, 0), ("key_up", 67, 0)])
        self.assertFalse(self.device.held_keys)
        self.permission_checker.assert_called_once()
        self.driver.calls.clear()
        with self.assertRaises(RpcError):
            self.device.command({"action": "keyboardInput", "keys": '[{"code":4,"shift":false},{"code":50,"shift":0}]'})
        self.assertFalse(self.driver.calls)

    def test_text_is_pasted_whole_then_trailing_newline_and_tab_are_pressed(self):
        self.device.command({"action": "typeText", "text": "Hello 中文🎾\nnext\n\t"})
        self.assertEqual(self.driver.calls, [("clipboard", "Hello 中文🎾\nnext"), ("key_down", 279, 0), ("key_up", 279, 0),
                                             ("key_down", 66, 0), ("key_up", 66, 0), ("key_down", 61, 0), ("key_up", 61, 0)])
        self.assertFalse(self.device.held_keys)
        self.driver.calls.clear()
        self.device.command({"action": "typeText", "text": "\n"})
        self.assertEqual(self.driver.calls, [("key_down", 66, 0), ("key_up", 66, 0)])

    def test_invalid_text_or_old_android_sends_nothing(self):
        for text in ["", "a\u0000b", "a\rb", "\ud800", "a" * 10_001]:
            with self.assertRaises(RpcError):
                self.device.command({"action": "typeText", "text": text})
        self.driver.sdk = 23
        with self.assertRaisesRegex(RpcError, "Android 7"):
            self.device.command({"action": "typeText", "text": "hi"})
        self.assertEqual(self.driver.calls, [])

    def test_clipboard_failure_sends_no_key_and_key_failure_is_reported_as_partial(self):
        self.driver.fail = "clipboard"
        with self.assertRaisesRegex(RpcError, "clipboard failed"):
            self.device.command({"action": "typeText", "text": "hi\n"})
        self.assertEqual(self.driver.calls, [("clipboard", "hi")])
        self.driver.calls.clear()
        self.driver.fail = "key"
        with self.assertRaises(RpcError) as caught:
            self.device.command({"action": "typeText", "text": "hi\n"})
        self.assertEqual(caught.exception.code, "textInputUncertain")
        self.assertEqual(self.driver.calls[:2], [("clipboard", "hi"), ("key_down", 279, 0)])
        self.assertNotIn(("key_down", 66, 0), self.driver.calls)
        self.assertFalse(self.device.held_keys)

    def test_clipboard_text_is_replaced_from_a_file_without_pasting(self):
        text = "第一行\r\n第二行\n" * 9000
        with tempfile.NamedTemporaryFile() as file:
            file.write(text.encode())
            file.flush()
            self.assertEqual(self.device.command({"action": "writeClipboard", "file": file.name}), {})
        self.assertEqual(self.driver.calls, [("clipboard", text)])
        self.driver.fail = "clipboard"
        with self.assertRaisesRegex(RpcError, "No paste was sent"):
            self.device.command({"action": "typeText", "text": "hi"})

    def test_clipboard_is_read_without_sending_input(self):
        self.driver.clipboard_text = "错误：连接超时\n"
        self.assertEqual(self.device.command({"action": "readClipboard"}), {"text": "错误：连接超时\n"})
        self.assertEqual(self.driver.calls, [("read_clipboard",)])
        self.assertGreaterEqual(self.driver.inputs_started, 1)

    def test_held_key_is_released_after_its_duration(self):
        self.device.command({"action": "press", "button": "volume_up", "durationMs": "20"})
        self.assertEqual(self.driver.calls, [("key_down", 24), ("key_up", 24)])
        self.assertEqual(self.device.held_keys, set())

    def test_combined_keys_are_held_together(self):
        self.device.command({"action": "press", "button": "lock+volume_down", "durationMs": "20"})
        self.assertEqual(self.driver.calls, [("key_down", 26), ("key_down", 25), ("key_up", 25), ("key_up", 26)])
        self.assertEqual(self.device.held_keys, set())
        self.driver.calls.clear()
        for button in ("lock+siri", "lock+lock", "lock+", "+"):
            with self.subTest(button=button), self.assertRaises(RpcError):
                self.device.command({"action": "press", "button": button})
        self.assertEqual(self.driver.calls, [])

    def test_combined_keys_are_released_when_the_hold_is_cut_short(self):
        with patch.object(self.device, "_pause", side_effect=RpcError("disconnected", "closing")):
            with self.assertRaises(RpcError):
                self.device.command({"action": "press", "button": "lock+volume_down"})
        self.assertEqual(sorted(self.driver.calls[-2:]), [("key_up", 25), ("key_up", 26)])
        self.assertEqual(self.device.held_keys, set())

    def test_release_is_allowed_after_timeout(self):
        self.device.command({"action": "touch", "phase": "began", "x": "0", "y": "0"})
        self.driver.fail = "capture-timeout"
        with self.assertRaisesRegex(RpcError, "timed out"):
            self.device.command({"action": "screenshot"})
        self.driver.fail = None
        with self.assertRaisesRegex(RpcError, "timed out"):
            self.device.command({"action": "tap", "x": "0", "y": "0"})
        self.device.command({"action": "release"})
        self.assertEqual(self.driver.calls[-1], ("up",))

    def test_readonly_connection_screenshot_and_launch_do_not_check_input(self):
        self.device.command({"action": "screenshot"})
        self.device.command({"action": "launch", "bundleID": "com.android.settings"})
        self.device.command({"action": "release"})
        self.permission_checker.assert_not_called()
        self.geometry_reader.assert_not_called()

    def test_input_never_waits_for_a_screenshot(self):
        # This phone's screencap takes 1.2 seconds. A failing/slow screencap
        # must not be on the path of clicks or individual drag samples.
        self.driver.capture = MagicMock(side_effect=AssertionError("input requested a screenshot"))
        self.device.command({"action": "tap", "x": "0.5", "y": "0.5"})
        self.device.command({"action": "swipe", "fromX": "0.5", "fromY": "0.8", "toX": "0.5", "toY": "0.2",
                             "durationMs": "20"})
        self.device.command({"action": "touch", "phase": "began", "x": "0.5", "y": "0.8"})
        for index in range(10):
            self.device.command({"action": "touch", "phase": "moved", "x": "0.5", "y": str(0.7 - index * 0.05)})
        self.device.command({"action": "touch", "phase": "ended"})
        self.assertEqual([call[0] for call in self.driver.calls],
                         ["down", "up", "down", "move", "move", "up", "down"] + ["move"] * 10 + ["up"])

    def test_half_turn_during_drag_is_rejected_even_when_dimensions_match(self):
        self.device.command({"action": "touch", "phase": "began", "x": "0.5", "y": "0.5"})
        self.geometry_reader.return_value = DisplayGeometry(1080, 2400, 2)
        with self.assertRaisesRegex(RpcError, "orientation changed"):
            self.device.command({"action": "touch", "phase": "moved", "x": "0.5", "y": "0.2"})
        self.assertEqual(self.driver.calls, [("down", 540, 1200), ("up",)])

    def test_half_turn_after_open_is_rejected_before_the_first_touch(self):
        self.geometry_reader.return_value = DisplayGeometry(1080, 2400, 2)
        with self.assertRaisesRegex(RpcError, "orientation changed"):
            self.device.command({"action": "tap", "x": "0.5", "y": "0.5"})
        self.assertEqual(self.driver.calls, [])

    def test_failed_geometry_probe_releases_the_drag_without_sending_movement(self):
        self.device.command({"action": "touch", "phase": "began", "x": "0.5", "y": "0.5"})
        self.geometry_reader.side_effect = RpcError("displayCheckFailed", "offline")
        with self.assertRaisesRegex(RpcError, "offline"):
            self.device.command({"action": "touch", "phase": "moved", "x": "0.5", "y": "0.2"})
        self.assertEqual(self.driver.calls, [("down", 540, 1200), ("up",)])

    def test_first_input_checks_permission_once_per_worker(self):
        self.device.command({"action": "tap", "x": "0.5", "y": "0.5"})
        self.device.command({"action": "press", "button": "home"})
        self.device.command({"action": "swipe", "fromX": "0", "fromY": "0", "toX": "1", "toY": "1", "durationMs": "10"})
        self.device.command({"action": "touch", "phase": "began", "x": "0.5", "y": "0.5"})
        self.device.command({"action": "touch", "phase": "ended"})
        self.permission_checker.assert_called_once_with("/adb", "serial")

    def test_input_channel_failure_reports_and_retries_on_the_next_input(self):
        self.driver.fail = "input"
        with self.assertRaises(RpcError) as caught:
            self.device.command({"action": "tap", "x": "0", "y": "0"})
        self.assertEqual(caught.exception.code, "androidCommandFailed")
        self.assertFalse(any(call[0] == "down" for call in self.driver.calls))
        self.driver.fail = None
        self.device.command({"action": "tap", "x": "0", "y": "0"})
        self.assertEqual(self.driver.calls[-2:], [("down", 0, 0), ("up",)])

    def test_permission_denied_prevents_every_initial_input_kind_and_allows_retry(self):
        actions = [
            {"action": "tap", "x": "0", "y": "0"},
            {"action": "swipe", "fromX": "0", "fromY": "0", "toX": "1", "toY": "1"},
            {"action": "touch", "phase": "began", "x": "0", "y": "0"},
            {"action": "press", "button": "home"},
        ]
        self.permission_checker.side_effect = RpcError("inputNotAllowed", "USB debugging (Security settings)")
        for action in actions:
            with self.subTest(action=action), self.assertRaises(RpcError) as caught:
                self.device.command(action)
            self.assertEqual(caught.exception.code, "inputNotAllowed")
        self.assertEqual(self.permission_checker.call_count, 4)
        self.assertEqual(self.driver.calls, [])
        self.permission_checker.side_effect = None
        self.device.command({"action": "tap", "x": "0", "y": "0"})
        self.assertEqual(self.permission_checker.call_count, 5)
        self.assertEqual(self.driver.calls[-2:], [("down", 0, 0), ("up",)])

    def test_close_during_permission_probe_prevents_late_input(self):
        self.permission_checker.side_effect = lambda *_: self.device.stopped.set()
        with self.assertRaisesRegex(RpcError, "closing"):
            self.device.command({"action": "tap", "x": "0", "y": "0"})
        self.assertEqual(self.driver.calls, [])


class InputPermissionTests(unittest.TestCase):
    def test_probe_uses_unknown_key_and_bounded_argv_subprocess(self):
        with patch("devicehubd.android_worker.subprocess.run", return_value=SimpleNamespace(returncode=0, stdout="", stderr="")) as run:
            check_input_permission("/a path/adb", "serial:5555")
        self.assertEqual(run.call_args.args[0], ["/a path/adb", "-s", "serial:5555", "shell", "input", "keyevent", "0"])
        self.assertEqual(run.call_args.kwargs["timeout"], 5)
        self.assertNotIn("shell", run.call_args.kwargs)

    def test_security_failure_is_detected_even_with_zero_exit_code(self):
        for detail in ("java.lang.SecurityException: denied", "Injecting input events requires INJECT_EVENTS permission"):
            with self.subTest(detail=detail), patch("devicehubd.android_worker.subprocess.run", return_value=SimpleNamespace(returncode=0, stdout="", stderr=detail)):
                with self.assertRaises(RpcError) as caught:
                    check_input_permission("/adb", "serial")
                self.assertEqual(caught.exception.code, "inputNotAllowed")
                self.assertIn("USB debugging (Security settings)", caught.exception.message)

    def test_other_adb_failures_and_timeout_do_not_pass_permission_check(self):
        with patch("devicehubd.android_worker.subprocess.run", return_value=SimpleNamespace(returncode=1, stdout="", stderr="device offline")):
            with self.assertRaises(RpcError) as caught:
                check_input_permission("/adb", "serial")
            self.assertEqual(caught.exception.code, "inputCheckFailed")
        with patch("devicehubd.android_worker.subprocess.run", side_effect=subprocess.TimeoutExpired("adb", 5)):
            with self.assertRaises(RpcError) as caught:
                check_input_permission("/adb", "serial")
            self.assertEqual(caught.exception.code, "inputCheckFailed")


class SupervisorTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        with patch("devicehubd.supervisor._load_cache", return_value={}):
            self.supervisor = Supervisor()
        self.supervisor.broadcast = AsyncMock()
        self.supervisor._schedule_probe = MagicMock()
        self.supervisor.android.adb_path = "/adb"
        self.supervisor.emulators.installed = MagicMock(return_value=[])
        self.supervisor.simulators.attached = AsyncMock(return_value=[])

    async def test_credential_identity_does_not_open_a_session(self):
        record = DeviceRecord(udid="android:serial", connection="usb", platform="android",
                              adb_serial="serial", adb_state="device")
        self.supervisor.records[record.udid] = record
        self.supervisor._worker = AsyncMock()
        self.supervisor.android.command = AsyncMock(return_value="123456789abcdef\n")
        result = await self.supervisor.dispatch("androidUnlockIdentity", {"udid": record.udid}, None)
        self.assertEqual(result, {"identity": "0123456789abcdef"})
        self.supervisor.android.command.assert_awaited_once_with(
            "-s", "serial", "shell", "settings", "get", "secure", "android_id", timeout=3)
        self.supervisor._worker.assert_not_awaited()

    async def test_read_lock_state_without_opening_worker(self):
        record = DeviceRecord(udid="android:serial", connection="usb", platform="android",
                              adb_serial="serial", adb_state="device")
        self.supervisor.records[record.udid] = record
        self.supervisor._worker = AsyncMock()
        command = AsyncMock(return_value="KeyguardServiceDelegate\n  showing=true\n")
        self.supervisor.android.command = command
        result = await self.supervisor.dispatch("androidLockState", {"udid": record.udid}, None)
        self.assertEqual(result, {"locked": True})
        command.assert_awaited_once_with("-s", "serial", "shell", "dumpsys", "window", "policy", timeout=3)
        # The same dump says whether the display is on, when the release prints it.
        command.return_value = "KeyguardServiceDelegate\n  showing=true\n  screenState=SCREEN_STATE_OFF\n"
        result = await self.supervisor.dispatch("androidLockState", {"udid": record.udid}, None)
        self.assertEqual(result, {"locked": True, "displayOn": False})
        record.adb_state = "unauthorized"
        with self.assertRaises(RpcError):
            await self.supervisor.dispatch("androidLockState", {"udid": record.udid}, None)
        self.assertEqual(command.await_count, 2)
        self.supervisor._worker.assert_not_awaited()

    async def test_mixed_discovery_authorization_change_and_disconnect(self):
        ios = SimpleNamespace(connection="usb", attached=AsyncMock(return_value=[SimpleNamespace(udid="same", connection="usb")]))
        android = AndroidAttachment("same", "unauthorized", "usb", "Pixel", "Pixel")
        self.supervisor.android.attached = AsyncMock(return_value=[android])
        with patch("devicehubd.supervisor.DISCOVERIES", [ios]):
            await self.supervisor.poll_devices()
            self.assertEqual(set(self.supervisor.records), {"same", "android:same"})
            self.assertEqual(self.supervisor.records["same"].platform, "ios")
            self.assertEqual(self.supervisor.records["android:same"].state, "unauthorized")
            self.assertIn("authorization", self.supervisor.records["android:same"].error)
            self.supervisor.android.attached.return_value = [AndroidAttachment("same", "device", "usb", "Pixel")]
            await self.supervisor.poll_devices()
            self.assertEqual(self.supervisor.records["android:same"].state, "ready")
            worker = MagicMock()
            self.supervisor.workers["android:same"] = worker
            self.supervisor.android.attached.return_value = []
            await self.supervisor.poll_devices()
            self.assertEqual(self.supervisor.records["android:same"].state, "disconnected")
            worker.stop.assert_called_once()

    async def test_transient_adb_failure_keeps_android_sessions(self):
        self.supervisor.android.attached = AsyncMock(return_value=[AndroidAttachment("serial", "device", "usb", "Pixel")])
        with patch("devicehubd.supervisor.DISCOVERIES", []):
            await self.supervisor.poll_devices()
            worker = MagicMock()
            self.supervisor.workers["android:serial"] = worker
            self.supervisor.android.attached.side_effect = ConnectionError("adb server restarting")
            for _ in range(ANDROID_DISCOVERY_FAILURE_LIMIT - 1):
                await self.supervisor.poll_devices()
            self.assertEqual(self.supervisor.records["android:serial"].state, "ready")
            worker.stop.assert_not_called()
            await self.supervisor.poll_devices()
            self.assertEqual(self.supervisor.records["android:serial"].state, "disconnected")
            worker.stop.assert_called_once()

    def android_record(self):
        record = DeviceRecord("android:x", "usb", platform="android", adb_serial="x", adb_state="device")
        self.supervisor.records[record.udid] = record
        return record

    async def test_open_android_includes_display_and_does_not_probe_ios(self):
        record = self.android_record()
        ready = asyncio.get_running_loop().create_future()
        ready.set_result({"display": {"pixelWidth": 1080, "pixelHeight": 2400, "pointScale": 1}})
        worker = SimpleNamespace(process=SimpleNamespace(returncode=None), ready=ready, stopping=False)
        self.supervisor.workers[record.udid] = worker
        result = await self.supervisor.open_device(record.udid)
        self.assertEqual(result["platform"], "android")
        self.assertEqual(result["display"]["pixelHeight"], 2400)
        self.assertEqual(result["services"], [])

    async def test_android_actions_route_once_and_ios_service_rejects_android(self):
        record = self.android_record()
        worker = SimpleNamespace(command_lock=asyncio.Lock(), call=AsyncMock(return_value={"width": 1080}))
        self.supervisor._worker = AsyncMock(return_value=worker)
        params = {"udid": record.udid, "action": "screenshot"}
        result = await self.supervisor.dispatch("androidCommand", params, None)
        self.assertEqual(result["width"], 1080)
        worker.call.assert_awaited_once_with("androidCommand", params, timeout=65)
        for method in ("pair", "revealDeveloperMode", "mountDeveloperImage", "openService", "startMirror"):
            with self.subTest(method=method), self.assertRaises(RpcError):
                await self.supervisor.dispatch(method, {"udid": record.udid}, None)

    async def test_describe_ui_reads_the_selected_device_outside_the_input_queue(self):
        record = self.android_record()
        worker = SimpleNamespace(command_lock=asyncio.Lock(), hierarchy_lock=asyncio.Lock())
        self.supervisor._worker = AsyncMock(return_value=worker)
        command = AsyncMock(return_value='<hierarchy><node class="View" /></hierarchy>')
        self.supervisor.android.command = command
        async with worker.command_lock:
            tree = await asyncio.wait_for(self.supervisor.dispatch(
                "androidCommand", {"action": "describeUI", "udid": record.udid}, None), 1)
        self.assertEqual(tree["elements"], [{"type": "View", "depth": 0}])
        command.assert_awaited_once_with("-s", "x", "shell", "-tt", "uiautomator", "dump", "/dev/tty", timeout=10)
        command.side_effect = TimeoutError()
        with self.assertRaisesRegex(RpcError, "timed out"):
            await self.supervisor.android_command({"action": "describeUI", "udid": record.udid})
        self.assertFalse(worker.hierarchy_lock.locked())

    async def test_timeout_stops_worker_without_retry(self):
        record = self.android_record()
        worker = SimpleNamespace(command_lock=asyncio.Lock(), call=AsyncMock(side_effect=asyncio.TimeoutError), stop=MagicMock())
        self.supervisor._worker = AsyncMock(return_value=worker)
        with self.assertRaisesRegex(RpcError, "without replaying"):
            await self.supervisor.android_command({"udid": record.udid, "action": "tap", "x": "0", "y": "0"})
        worker.call.assert_awaited_once()
        worker.stop.assert_called_once()

    async def test_concurrent_android_requests_are_serialized(self):
        record = self.android_record()
        calls, active = [], 0

        async def call(method, params, timeout):
            nonlocal active
            active += 1
            self.assertEqual(active, 1)
            calls.append(params["action"])
            await asyncio.sleep(0.01)
            active -= 1
            return {}

        worker = SimpleNamespace(command_lock=asyncio.Lock(), call=call)
        self.supervisor._worker = AsyncMock(return_value=worker)
        await asyncio.gather(*(self.supervisor.android_command({"udid": record.udid, "action": action})
                               for action in ("tap", "screenshot", "release")))
        self.assertEqual(calls, ["tap", "screenshot", "release"])

    async def test_spawn_chooses_platform_module_and_large_reader(self):
        record = self.android_record()
        process = SimpleNamespace(returncode=None)
        with patch("devicehubd.supervisor.asyncio.create_subprocess_exec", new=AsyncMock(return_value=process)) as spawn, patch.object(self.supervisor, "_read_worker", new=AsyncMock()):
            worker = await self.supervisor._spawn_worker(record)
            await asyncio.sleep(0)
        self.assertEqual(spawn.call_args.args[2:], ("devicehubd.android_worker", "--adb", "/adb", "--serial", "x"))
        self.assertEqual(spawn.call_args.kwargs["limit"], WORKER_READ_LIMIT)
        self.assertIs(self.supervisor.workers[record.udid], worker)

    async def test_android_command_rejects_ios_and_nonstring_params(self):
        self.supervisor.records["ios"] = DeviceRecord("ios", "usb", paired=True, developer_mode=True, developer_image=True)
        with self.assertRaises(RpcError):
            await self.supervisor.android_command({"udid": "ios", "action": "tap"})
        with self.assertRaises(RpcError):
            await self.supervisor.android_command({"udid": "android:x", "x": 1})

    async def test_worker_reader_accepts_screenshot_larger_than_64k(self):
        record = self.android_record()
        stream = asyncio.StreamReader(limit=WORKER_READ_LIMIT)
        png = "a" * (512 * 1024)
        stream.feed_data(encode({"id": 1, "result": {"png": png}}))
        stream.feed_eof()
        process = SimpleNamespace(stdout=stream, wait=AsyncMock(return_value=0))
        ready = asyncio.get_running_loop().create_future()
        ready.set_result({})
        worker = WorkerHandle(process, ready)
        reply = asyncio.get_running_loop().create_future()
        worker.pending[1] = reply
        await self.supervisor._read_worker(record, worker)
        self.assertEqual((await reply)["png"], png)


class ControlledProcess:
    def __init__(self, *, exit_on_terminate=False, exit_on_kill=True):
        self.returncode = None
        self.closed_stdin = asyncio.Event()
        self.exited = asyncio.Event()
        self.stdin = SimpleNamespace(close=self.closed_stdin.set)
        self.exit_on_terminate, self.exit_on_kill = exit_on_terminate, exit_on_kill
        self.signals = []

    async def wait(self):
        await self.exited.wait()
        return self.returncode

    def finish(self, code=0):
        self.returncode = code
        self.exited.set()

    def terminate(self):
        self.signals.append("terminate")
        if self.exit_on_terminate:
            self.finish(-15)

    def kill(self):
        self.signals.append("kill")
        if self.exit_on_kill:
            self.finish(-9)


class WorkerLifecycleTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        with patch("devicehubd.supervisor._load_cache", return_value={}):
            self.supervisor = Supervisor()
        self.supervisor.broadcast = AsyncMock()
        self.record = DeviceRecord("android:x", "usb", platform="android", adb_serial="x", adb_state="device", session="open")
        self.supervisor.records[self.record.udid] = self.record
        self.process = ControlledProcess()
        self.old = self.handle(self.process)
        self.supervisor.workers[self.record.udid] = self.old

    def handle(self, process):
        ready = asyncio.get_running_loop().create_future()
        ready.set_result({"display": {"pixelWidth": 1080, "pixelHeight": 2400, "pointScale": 1}})
        return WorkerHandle(process, ready)

    async def asyncTearDown(self):
        self.process.finish()
        if self.old.stop_task:
            await asyncio.gather(self.old.stop_task, return_exceptions=True)

    async def replacement(self, record):
        self.assertIsNotNone(self.process.returncode, "old controller must exit before replacement starts")
        worker = self.handle(ControlledProcess())
        self.supervisor.workers[record.udid] = worker
        return worker

    async def test_close_waits_for_exit_and_blocks_concurrent_open(self):
        self.supervisor._spawn_worker = AsyncMock(side_effect=self.replacement)
        closing = asyncio.create_task(self.supervisor.close_device(self.record.udid))
        await self.process.closed_stdin.wait()
        opening = asyncio.create_task(self.supervisor.open_device(self.record.udid))
        await asyncio.sleep(0)
        self.assertFalse(closing.done())
        self.supervisor._spawn_worker.assert_not_awaited()
        self.assertIs(self.supervisor.workers[self.record.udid], self.old)
        self.process.finish()
        await closing
        self.assertEqual((await opening)["platform"], "android")
        self.supervisor._spawn_worker.assert_awaited_once()

    async def test_discovery_stop_also_blocks_open_until_old_worker_exits(self):
        self.supervisor._spawn_worker = AsyncMock(side_effect=self.replacement)
        self.old.stop()
        opening = asyncio.create_task(self.supervisor.open_device(self.record.udid))
        await asyncio.sleep(0)
        self.supervisor._spawn_worker.assert_not_awaited()
        self.process.finish()
        await opening
        self.supervisor._spawn_worker.assert_awaited_once()

    async def test_cancelled_close_keeps_shutdown_barrier(self):
        self.supervisor._spawn_worker = AsyncMock(side_effect=self.replacement)
        closing = asyncio.create_task(self.supervisor.close_device(self.record.udid))
        await self.process.closed_stdin.wait()
        closing.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await closing
        self.assertFalse(self.old.stop_task.cancelled())
        opening = asyncio.create_task(self.supervisor.open_device(self.record.udid))
        await asyncio.sleep(0)
        self.supervisor._spawn_worker.assert_not_awaited()
        self.process.finish()
        await opening

    async def test_open_cannot_return_late_ready_from_a_closed_session(self):
        self.old.ready = asyncio.get_running_loop().create_future()
        opening = asyncio.create_task(self.supervisor.open_device(self.record.udid))
        await asyncio.sleep(0)
        closing = asyncio.create_task(self.supervisor.close_device(self.record.udid))
        await self.process.closed_stdin.wait()
        self.process.finish()
        await closing
        self.old.ready.set_result({"display": {"pixelWidth": 1080, "pixelHeight": 2400, "pointScale": 1}})
        with self.assertRaisesRegex(RpcError, "closed while it was opening"):
            await opening

    async def test_unresponsive_worker_is_terminated_then_killed_and_reaped(self):
        with patch("devicehubd.supervisor.WORKER_STOP_GRACE", 0.01), patch("devicehubd.supervisor.WORKER_TERMINATE_GRACE", 0.01):
            await self.supervisor.close_device(self.record.udid)
        self.assertEqual(self.process.signals, ["terminate", "kill"])
        self.assertEqual(self.process.returncode, -9)
        self.assertNotIn(self.record.udid, self.supervisor.workers)

    async def test_failed_kill_keeps_worker_registered_and_prevents_replacement(self):
        self.process.exit_on_kill = False
        self.supervisor._spawn_worker = AsyncMock()
        with patch("devicehubd.supervisor.WORKER_STOP_GRACE", 0.01), patch("devicehubd.supervisor.WORKER_TERMINATE_GRACE", 0.01), patch("devicehubd.supervisor.WORKER_KILL_GRACE", 0.01), self.assertLogs("devicehubd", level="WARNING"):
            with self.assertRaisesRegex(RpcError, "not exited"):
                await self.supervisor.close_device(self.record.udid)
        self.assertIs(self.supervisor.workers[self.record.udid], self.old)
        with self.assertRaisesRegex(RpcError, "not exited"):
            await self.supervisor.open_device(self.record.udid)
        self.supervisor._spawn_worker.assert_not_awaited()

    async def test_closing_worker_rejects_new_commands(self):
        self.old.stop()
        with self.assertRaisesRegex(RpcError, "exited"):
            await self.old.call("androidCommand", {"action": "tap"})
        self.process.finish()
        await self.old.wait_closed()


if __name__ == "__main__":
    unittest.main()
