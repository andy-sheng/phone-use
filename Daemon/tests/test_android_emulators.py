import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, MagicMock, patch

from devicehubd import android_emulators
from devicehubd.android import AndroidAttachment, AndroidDiscovery
from devicehubd.android_emulators import AVD, AVDInventory, find_emulator
from devicehubd.supervisor import Supervisor

IMAGE = "system-images/android-37.0/google_apis_playstore/arm64-v8a/"


class SDK(unittest.TestCase):
    """An SDK with the emulator tool and one system image, and an AVD home of its own."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        self.home = self.root / "avd"
        self.home.mkdir()
        tool = self.root / "sdk/emulator/emulator"
        tool.parent.mkdir(parents=True)
        tool.write_text("#!/bin/sh\n")
        tool.chmod(0o755)
        image = self.root / "sdk" / IMAGE
        image.mkdir(parents=True)
        (image / "build.prop").write_text("# begin\nro.build.version.sdk=37\nro.build.version.release=17\n")
        environment = patch.dict(os.environ, {"ANDROID_HOME": str(self.root / "sdk"), "ANDROID_SDK_ROOT": "",
                                              "ANDROID_AVD_HOME": str(self.home)})
        environment.start()
        self.addCleanup(environment.stop)

    def add_avd(self, identifier, config=f"image.sysdir.1={IMAGE}\n", folder=None):
        directory = folder or self.home / f"{identifier}.avd"
        directory.mkdir(parents=True)
        (directory / "config.ini").write_text(config, encoding="utf-8")
        (self.home / f"{identifier}.ini").write_text(f"avd.ini.encoding=UTF-8\npath={directory}\n")
        return directory


class InventoryTests(SDK):
    def test_names_versions_and_folders_come_from_the_avd_files(self):
        self.add_avd("Pixel_9", f"avd.ini.displayname=测试机 (一)\nimage.sysdir.1={IMAGE}\n", self.root / "Disks/Phone.avd")
        self.add_avd("Medium_Phone", "image.sysdir.1=system-images/missing/\n")
        # Broken AVDs cannot start, and are no names to pass on to tools.
        (self.home / "Gone.ini").write_text("path=/missing/Gone.avd\n")
        self.add_avd("-wipe-data")
        inventory = AVDInventory()
        self.assertEqual(inventory.installed("/adb"), [
            AVD("Medium_Phone", "Medium Phone", self.home / "Medium_Phone.avd", None, "Shutdown"),
            AVD("Pixel_9", "测试机 (一)", self.root / "Disks/Phone.avd", "17", "Shutdown"),
        ])

    def test_renamed_and_deleted_avds_are_noticed(self):
        directory = self.add_avd("Pixel_9")
        inventory = AVDInventory()
        self.assertEqual([avd.name for avd in inventory.installed("/adb")], ["Pixel 9"])
        with patch.object(android_emulators, "read_ini") as read:
            inventory.installed("/adb")
            read.assert_not_called()
        (directory / "config.ini").write_text("avd.ini.displayname=Renamed\n")
        self.assertEqual([avd.name for avd in inventory.installed("/adb")], ["Renamed"])
        (self.home / "Pixel_9.ini").unlink()
        self.assertEqual(inventory.installed("/adb"), [])

    def test_nothing_is_listed_without_the_emulator_tool(self):
        self.add_avd("Pixel_9")
        (self.root / "sdk/emulator/emulator").unlink()
        with patch("devicehubd.android_emulators.Path.home", return_value=self.root):
            self.assertIsNone(find_emulator("/nowhere/platform-tools/adb"))
            self.assertEqual(AVDInventory().installed("/nowhere/platform-tools/adb"), [])

    def test_the_lock_tells_a_running_emulator_and_whether_it_is_going_up_or_down(self):
        lock = self.add_avd("Pixel_9") / "hardware-qemu.ini.lock"
        inventory = AVDInventory()
        state = lambda: inventory.installed("/adb")[0].state
        with patch.object(android_emulators, "_process_path", {4242: "/sdk/qemu/qemu-system-aarch64", 1: "/sbin/launchd"}.get):
            lock.write_text("4242\n")
            self.assertEqual(state(), "Booting")
            inventory.booted(inventory.installed("/adb")[0])
            self.assertEqual(state(), "Shutting Down")
            lock.unlink()
            self.assertEqual(state(), "Shutdown")
            # The same process number later belongs to a new emulator, or to something else.
            lock.write_text("4242")
            self.assertEqual(state(), "Booting")
            for stale in ("1", "", "not a number"):
                lock.write_text(stale)
                self.assertEqual(state(), "Shutdown", stale)


class IdentificationTests(unittest.IsolatedAsyncioTestCase):
    async def test_an_emulator_is_asked_until_its_avd_and_boot_are_known(self):
        discovery = AndroidDiscovery()
        answers = {}

        async def command(*arguments, timeout=8):
            if arguments == ("devices", "-l"):
                return f"List of devices attached\nemulator-5554 {answers['state']} model:sdk transport_id:{answers['transport']}\n"
            asked.append(arguments[2])
            if arguments[2] == "emu":
                return "Pixel_9\nOK\n"
            return answers["shell"]

        async def attached(**changes):
            answers.update(changes)
            asked.clear()
            [device] = await discovery.attached()
            return device.avd, device.booted, list(asked)

        asked = []
        discovery.command = command
        with patch("devicehubd.android.find_adb", return_value="/adb"):
            self.assertEqual(await attached(state="offline", transport=1), ("Pixel_9", False, ["emu"]))
            self.assertEqual(await attached(), ("Pixel_9", False, []))
            self.assertEqual(await attached(state="device", shell="\nPixel_9\n\n"), ("Pixel_9", False, ["shell"]))
            self.assertEqual(await attached(shell="1\nPixel_9\n\n"), ("Pixel_9", True, ["shell"]))
            self.assertEqual(await attached(), ("Pixel_9", True, []))
            # Another AVD took over the serial between two polls.
            self.assertEqual(await attached(transport=2, shell="1\n\nTablet\n"), ("Tablet", True, ["shell"]))

    async def test_an_unanswered_question_does_not_fail_discovery(self):
        discovery = AndroidDiscovery()
        discovery.command = AsyncMock(side_effect=["emulator-5554 offline transport_id:1\nusb device usb:1 model:Pixel\n",
                                                   ConnectionError("no console")])
        with patch("devicehubd.android.find_adb", return_value="/adb"):
            emulator, phone = await discovery.attached()
        self.assertEqual((emulator.avd, emulator.booted), (None, False))
        self.assertEqual((phone.avd, phone.booted), (None, True))


class SupervisorTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        with patch("devicehubd.supervisor._load_cache", return_value={}):
            self.supervisor = Supervisor()
        self.supervisor.broadcast = AsyncMock()
        self.supervisor._schedule_probe = MagicMock()
        self.supervisor.simulators.attached = AsyncMock(return_value=[])
        self.supervisor.android.adb_path = "/adb"
        self.supervisor.emulators.installed = MagicMock()
        self.supervisor.emulators.booted = MagicMock()

    async def rows(self, state="Shutdown", adb=()):
        self.supervisor.emulators.installed.return_value = [AVD("Pixel_9", "My Pixel", Path("/avd"), "17", state)]
        self.supervisor.android.attached = AsyncMock(return_value=list(adb))
        with patch("devicehubd.supervisor.DISCOVERIES", []):
            await self.supervisor.poll_devices()
        return [(row["udid"], row["name"], row["state"], row["simulatorState"], row["avd"])
                for row in self.supervisor.device_list()]

    @staticmethod
    def emulator(state="device", avd="Pixel_9", booted=True):
        return AndroidAttachment("emulator-5554", state, "emulator", "sdk gphone64", "sdk_gphone64", "1", avd, booted)

    async def test_an_avd_has_one_row_from_shutdown_to_shutdown(self):
        off = ("avd:Pixel_9", "My Pixel", "disconnected", "Shutdown", "Pixel_9")
        booting = off[:3] + ("Booting",) + off[4:]
        self.assertEqual(await self.rows(), [off])
        row = self.supervisor.device_list()[0]
        self.assertEqual((row["platform"], row["connection"], row["productVersion"]), ("android", "emulator", "17"))
        self.assertEqual(await self.rows("Booting"), [booting])
        self.assertEqual(await self.rows("Booting", [self.emulator("offline", booted=False)]), [booting])
        self.assertEqual(await self.rows("Booting", [self.emulator(booted=False)]), [booting])
        self.supervisor._schedule_probe.assert_not_called()
        self.assertEqual(await self.rows("Booting", [self.emulator()]),
                         [("android:emulator-5554", "My Pixel", "ready", "Booted", "Pixel_9")])
        self.assertEqual(await self.rows("Shutting Down"), [off[:3] + ("Shutting Down",) + off[4:]])
        self.assertEqual(await self.rows(), [off])
        self.supervisor.broadcast.reset_mock()
        await self.rows()
        self.supervisor.broadcast.assert_not_awaited()

    async def test_a_session_ends_when_its_emulator_does(self):
        await self.rows("Booting", [self.emulator()])
        worker = self.supervisor.workers["android:emulator-5554"] = MagicMock()
        await self.rows()
        worker.stop.assert_called_once()

    async def test_an_emulator_that_needs_attention_or_is_no_installed_avd_keeps_its_own_row(self):
        rows = await self.rows("Booting", [self.emulator("unauthorized", booted=False)])
        self.assertEqual([row[:3] for row in rows], [("android:emulator-5554", "My Pixel", "unauthorized")])
        rows = await self.rows(adb=[self.emulator("offline", avd=None, booted=False)])
        self.assertEqual(sorted(row[:3] for row in rows),
                         [("android:emulator-5554", "sdk gphone64", "offline"), ("avd:Pixel_9", "My Pixel", "disconnected")])

    async def test_a_deleted_avd_leaves_the_list(self):
        await self.rows()
        self.supervisor.emulators.installed.return_value = []
        with patch("devicehubd.supervisor.DISCOVERIES", []):
            await self.supervisor.poll_devices()
        self.assertEqual(self.supervisor.device_list(), [])
