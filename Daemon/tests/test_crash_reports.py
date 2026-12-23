import json
import tempfile
import unittest
from contextlib import asynccontextmanager
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, MagicMock, patch

from devicehubd import crash_reports
from devicehubd.crash_reports import (
    AndroidCrashReports,
    IOSCrashReports,
    SimulatorCrashReports,
    buffer_reports,
    dropbox_records,
)
from devicehubd.process_filter import ProcessFilter
from devicehubd.protocol import RpcError
from devicehubd.supervisor import DeviceRecord, Supervisor


def ips(bug_type, body=None, **header):
    header = {"bug_type": bug_type, "timestamp": "2026-12-22 10:00:00.00 +0800", "incident_id": "I", **header}
    return json.dumps(header).encode() + b"\n" + (body if isinstance(body, bytes) else json.dumps(body or {}).encode())


CRASH = {
    "pid": 42, "procName": "Shop", "procPath": "/private/var/A/Shop.app/Shop", "parentProc": "launchd", "parentPid": 1,
    "modelCode": "iPhone17,3", "osVersion": {"train": "iPhone OS 26.5", "build": "23F77"},
    "exception": {"type": "EXC_BREAKPOINT", "signal": "SIGTRAP", "codes": "0x1, 0x2"},
    "termination": {"namespace": "SIGNAL", "indicator": "Trace/BPT trap: 5", "byProc": "exc handler", "byPid": 42},
    "faultingThread": 0,
    "threads": [{"id": 7, "triggered": True, "threadState": {"x": [{"value": 1}], "pc": {"value": 4112}}, "frames": [{"imageIndex": 0, "imageOffset": 16, "symbol": "main",
                                                          "symbolLocation": 4}]}],
    "usedImages": [{"base": 4096, "name": "Shop", "path": "/private/var/A/Shop.app/Shop", "uuid": "u", "arch": "arm64",
                    "size": 4096, "source": "P"}],
}
MEMORY = {"largestProcess": "Maps", "memoryStatus": {"pageSize": 16384}, "product": "iPhone17,3", "processes": [
    {"name": "Maps", "pid": 5, "rpages": 6400, "states": ["frontmost"]},
    {"name": "Shop", "pid": 6, "rpages": 640, "states": ["suspended"], "reason": "vm-pageshortage"},
]}
FILES = {
    "Shop-2026-12-20-100000.ips": ips("309", CRASH, app_name="Shop", bundleID="com.shop", app_version="2.0", build_version="7"),
    "Share-2026-12-21-100000.ips": ips("309", CRASH, app_name="Share", bundleID="com.shop.share"),
    "JetsamEvent-2026-12-22-100000.ips": ips("298", MEMORY),
    "Other-2026-12-19-100000.ips": ips("109", CRASH, app_name="Other", bundleID="com.shopping"),
    "WiFiLQMMetrics-2026-12-22-110000.ips": ips("221", b"\xff\xfe binary"),
    "Shop.diskwrites_resource-2026-12-18-100000.ips": ips("145", app_name="Shop", bundleID="com.shop"),
    "Broken-2026-12-17-100000.ips": ips("309", b"\xff cut off", app_name="Broken"),
    "DiagnosticLogs": b"",
}


class Files:
    def __init__(self, files):
        self.files, self.reads = files, []

    async def names(self):
        return list(self.files)

    async def data(self, name):
        self.reads.append(name)
        if name not in self.files:
            raise FileNotFoundError(name)
        return self.files[name]

    head = data


class IPSReportTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.files = Files(dict(FILES))
        self.reports = IOSCrashReports(None)

        @asynccontextmanager
        async def files():
            yield self.files

        self.reports.files = files
        self.reports.process = AsyncMock(return_value=ProcessFilter("com.shop", "Shop.app", "Shop"))

    async def ids(self, **params):
        reply = await self.reports.command({"action": "list", **params})
        return [report["id"].split("-")[0] for report in reply["reports"]], reply["hasMore"]

    async def test_lists_newest_first_without_metrics(self):
        self.assertEqual(await self.ids(), (["JetsamEvent", "Share", "Shop", "Other", "Shop.diskwrites_resource", "Broken"], False))
        self.assertEqual(await self.ids(limit=2), (["JetsamEvent", "Share"], True))
        self.assertEqual(await self.ids(kind="other"), (["WiFiLQMMetrics"], False))
        self.assertEqual(await self.ids(kind="crash"), (["Share", "Shop", "Other", "Broken"], False))

    async def test_an_app_covers_its_extensions_and_memory_kills_but_not_similar_names(self):
        self.assertEqual((await self.ids(process="com.shop"))[0], ["JetsamEvent", "Share", "Shop", "Shop.diskwrites_resource"])
        reply = await self.reports.command({"action": "list", "process": "com.shop", "kind": "memory"})
        self.assertEqual(reply["reports"][0]["killed"], ["Shop"], "Maps was the largest, but it was not ended")

    async def test_describes_a_crash_and_reads_each_report_once(self):
        reply = await self.reports.command({"action": "list", "process": "com.shop", "kind": "crash"})
        self.assertEqual(reply["reports"][1], {
            "id": "Shop-2026-12-20-100000.ips", "kind": "crash", "timestamp": 1797904800.0, "process": "Shop",
            "bundleID": "com.shop", "version": "2.0 (7)"})
        self.files.reads.clear()
        await self.ids()
        self.assertEqual(self.files.reads, [])

    async def read(self, name):
        return await self.reports.command({"action": "read", "id": name})

    async def test_renders_crashes_and_memory_kills_as_text(self):
        reply = await self.read("Shop-2026-12-20-100000.ips")
        self.assertTrue(reply["text"].startswith("Process: Shop (pid 42)"), reply["text"][:200])
        self.assertIn("EXC_BREAKPOINT", reply["text"])
        self.assertNotIn("\x1b", reply["text"])
        reply = await self.read("JetsamEvent-2026-12-22-100000.ips")
        self.assertIn("Shop (pid 6), 10.0 MB, suspended, killed: vm-pageshortage", reply["text"])

    async def test_an_unreadable_report_is_returned_as_it_is(self):
        reply = await self.read("Broken-2026-12-17-100000.ips")
        self.assertIn("cut off", reply["text"])
        self.assertFalse(reply["truncated"])

    async def test_ids_cannot_leave_the_report_directory(self):
        for name in ("../../etc/passwd", "../x.ips", "Retired/../x.ips", "/x.ips", "Assistant/x.ips", ".hidden.ips", "", None):
            with self.assertRaises(RpcError, msg=name) as raised:
                await self.read(name)
            self.assertEqual(raised.exception.code, "invalidParams")
        with self.assertRaises(RpcError) as raised:
            await self.read("Gone-2026-12-20-100000.ips")
        self.assertEqual(raised.exception.code, "reportNotFound")

    async def test_saves_the_original_bytes_to_a_new_file_only(self):
        name = "WiFiLQMMetrics-2026-12-22-110000.ips"
        with tempfile.TemporaryDirectory() as directory:
            path = str(Path(directory) / "report.ips")
            await self.reports.command({"action": "save", "id": name, "path": path})
            self.assertEqual(Path(path).read_bytes(), FILES[name])
            for target in (path, "report.ips", directory + "/", None):
                with self.assertRaises(RpcError, msg=target):
                    await self.reports.command({"action": "save", "id": name, "path": target})
            self.assertEqual(Path(path).read_bytes(), FILES[name])

    async def test_a_simulator_sees_only_its_own_reports(self):
        mine = ips("309", {**CRASH, "coalitionName": "com.apple.CoreSimulator.SimDevice.AAAA-1"}, app_name="Shop")
        with tempfile.TemporaryDirectory() as directory:
            (Path(directory) / "Shop-2026-12-20-100000.ips").write_bytes(mine)
            (Path(directory) / "Retired").mkdir()
            (Path(directory) / "Retired/Shop-2026-12-19-100000.000.ips").write_bytes(mine)
            (Path(directory) / "clangd-2026-12-21-100000.ips").write_bytes(ips("309", CRASH, app_name="clangd"))
            with patch.object(SimulatorCrashReports, "directory", Path(directory)):
                reports = SimulatorCrashReports("aaaa-1")
                reply = await reports.command({"action": "list"})
                self.assertEqual([report["id"] for report in reply["reports"]],
                                 ["Shop-2026-12-20-100000.ips", "Retired/Shop-2026-12-19-100000.000.ips"])
                with self.assertRaises(RpcError):
                    await reports.command({"action": "read", "id": "clangd-2026-12-21-100000.ips"})


# Shaped like `adb shell` output of ANDROID_LIST on Android 17.
DROPBOX = """\
+0800
2026-12-22 21:32:13 SYSTEM_BOOT (text, 506 bytes)
2026-12-22 21:32:14 data_app_crash (text, 1269 bytes)
Process: com.example:remote
Package: com.example v37 (1.7)
2026-12-22 21:32:19 system_app_anr (compressed text, 12013 bytes)
Process: com.android.phone
Package: com.android.providers.telephony v37 (17)
Package: com.android.phone v37 (17)
"""
DUMP = """\
+0800
Drop box contents: 7 entries
Searching for: 2026-12-22 21:32:14 data_app_crash

========================================
2026-12-22 21:32:14 data_app_crash (text, 1269 bytes)
Process: com.example:remote
Package: com.example v37 (1.7)

java.lang.IllegalStateException: boom
"""
BUFFER = """\
--------- beginning of crash
         1797946334.626 10200  1099  1099 E AndroidRuntime: FATAL EXCEPTION: main
         1797946334.626 10200  1099  1099 E AndroidRuntime: Process: com.example, PID: 1099
         1797946334.626 10200  1099  1099 E AndroidRuntime: java.lang.IllegalStateException: boom
         1797946340.000 10200  2000  2000 F DEBUG   : *** *** *** *** *** *** *** ***
         1797946340.000 10200  2000  2000 F DEBUG   : pid: 1500, tid: 1500, name: example  >>> com.example <<<
         1797946340.000 10200  2000  2000 F DEBUG   : signal 11 (SIGSEGV)
"""


class AndroidReportTests(unittest.IsolatedAsyncioTestCase):
    def reports(self, *outputs):
        self.android = SimpleNamespace(command=AsyncMock(side_effect=outputs))
        return AndroidCrashReports(self.android, "S1")

    def test_parses_the_dropbox_listing(self):
        self.assertEqual(dropbox_records(DROPBOX), [
            {"id": "system_app_anr@2026-12-22 21:32:19", "kind": "hang", "timestamp": 1797946339.0,
             "process": "com.android.phone", "bundleID": "com.android.providers.telephony", "version": "37 (17)"},
            {"id": "data_app_crash@2026-12-22 21:32:14", "kind": "crash", "timestamp": 1797946334.0,
             "process": "com.example:remote", "bundleID": "com.example", "version": "37 (1.7)"}])

    async def test_reads_one_report(self):
        reports = self.reports(DROPBOX, DUMP)
        listed = await reports.command({"action": "list", "process": "com.example"})
        self.assertEqual(len(listed["reports"]), 1)
        reply = await reports.command({"action": "read", "id": listed["reports"][0]["id"]})
        self.assertTrue(reply["text"].endswith("java.lang.IllegalStateException: boom"))
        self.assertEqual(reply["report"], listed["reports"][0])

    async def test_uses_the_crash_buffer_when_dropbox_is_empty(self):
        reports = self.reports("+0800\n", BUFFER, BUFFER)
        listed = (await reports.command({"action": "list"}))["reports"]
        self.assertEqual([(report["id"], report["process"]) for report in listed], [
            ("logcat@1797946340.000-2000", "com.example"), ("logcat@1797946334.626-1099", "com.example")])
        reply = await reports.command({"action": "read", "id": listed[1]["id"]})
        self.assertEqual(reply["text"].splitlines()[0], "FATAL EXCEPTION: main")
        self.assertEqual(len(buffer_reports("")), 0)

    async def test_an_id_never_reaches_the_shell_unchecked(self):
        reports = self.reports()
        for name in ("data_app_crash@2026-12-22 21:32:14; reboot", "$(reboot)@2026-12-22 21:32:14", "x"):
            with self.assertRaises(RpcError, msg=name):
                await reports.command({"action": "read", "id": name})
        self.android.command.assert_not_awaited()


class RoutingTests(unittest.IsolatedAsyncioTestCase):
    async def test_a_physical_iphone_is_served_by_its_worker(self):
        supervisor = Supervisor()
        supervisor.records["I1"] = DeviceRecord("I1", "usb", paired=True, developer_mode=True, developer_image=True)
        worker = MagicMock(call=AsyncMock(return_value={"reports": []}))
        with patch.object(supervisor, "_worker", AsyncMock(return_value=worker)):
            await supervisor.dispatch("crashReports", {"udid": "I1", "action": "list"}, MagicMock())
        worker.call.assert_awaited_once_with("crashReports", {"action": "list"}, timeout=60)

    async def test_android_needs_no_worker_and_its_logs_end_with_the_device(self):
        supervisor = Supervisor()
        record = supervisor.records["android:S1"] = DeviceRecord(
            "android:S1", "usb", platform="android", adb_serial="S1", adb_state="device")
        with patch.object(supervisor, "_worker", AsyncMock(side_effect=AssertionError("no worker"))), \
                self.assertRaises(RpcError) as raised:
            await supervisor.dispatch("deviceLogs", {"udid": "android:S1", "action": "read"}, MagicMock())
        self.assertEqual(raised.exception.code, "unknownLogSession")
        self.assertIn("android:S1", supervisor.device_logs)
        record.adb_state = "offline"
        with patch("devicehubd.supervisor.DISCOVERIES", ()), \
                patch.object(supervisor, "_discover_android", AsyncMock(return_value={})), \
                patch.object(supervisor, "_discover_simulators", AsyncMock(return_value={})):
            await supervisor.poll_devices()
        self.assertEqual(supervisor.device_logs, {})
        with self.assertRaises(RpcError) as raised:
            await supervisor.dispatch("crashReports", {"udid": "android:S1", "action": "list"}, MagicMock())
        self.assertEqual(raised.exception.code, "deviceNotFound")


if __name__ == "__main__":
    unittest.main()
