import asyncio
import json
import unittest
from datetime import datetime
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch

from pymobiledevice3.services.os_trace import OsActivityStreamFlag, SyslogLabel, SyslogLogLevel

from devicehubd import device_logs
from devicehubd.device_logs import (
    AndroidLogSource,
    DeviceLogs,
    IOSLogSource,
    SimulatorLogSource,
    android_entry,
    simulator_entry,
)
from devicehubd.process_filter import ProcessFilter, process_query
from devicehubd.protocol import RpcError


def entry(message, level="notice", **fields):
    return {"timestamp": 1.0, "level": level, "pid": 1, "process": "App", "message": message, **fields}


class FakeSource:
    default_level = "notice"

    def __init__(self):
        self.queue = asyncio.Queue()
        self.closed = 0

    async def process(self, query):
        return ProcessFilter(query, f"{query}.app", query)

    async def stream(self, process, level):
        try:
            yield None
            while True:
                item = await self.queue.get()
                if isinstance(item, Exception):
                    raise item
                yield item
        finally:
            self.closed += 1

    async def log(self, *entries):
        for item in entries:
            self.queue.put_nowait(item)
        while not self.queue.empty():
            await asyncio.sleep(0)
        await asyncio.sleep(0)


class LogSessionTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.source = FakeSource()
        self.logs = DeviceLogs(self.source)
        self.addAsyncCleanup(self.logs.close)

    async def start(self, **params):
        return (await self.logs.command({"action": "start", **params}))["sessionID"]

    async def read(self, session, **params):
        return await self.logs.command({"action": "read", "sessionID": session, **params})

    async def test_reads_continue_from_the_cursor(self):
        session = await self.start()
        await self.source.log(entry("one"), entry("two"), entry("three"))
        page = await self.read(session, limit=2)
        self.assertEqual([row["message"] for row in page["entries"]], ["one", "two"])
        self.assertTrue(page["hasMore"])
        page = await self.read(session, after=page["nextCursor"])
        self.assertEqual([row["message"] for row in page["entries"]], ["three"])
        self.assertFalse(page["hasMore"])
        self.assertEqual((await self.read(session, after=page["nextCursor"]))["entries"], [])

    async def test_filters_pass_over_entries_without_reading_them_again(self):
        session = await self.start()
        await self.source.log(entry("Login failed", "error"), entry("ok"), entry("x", category="LOGIN"), entry("ok"))
        page = await self.read(session, contains="login")
        self.assertEqual([row["message"] for row in page["entries"]], ["Login failed", "x"])
        self.assertEqual(page["nextCursor"], 4)
        page = await self.read(session, level="warning")
        self.assertEqual([row["message"] for row in page["entries"]], ["Login failed"])

    async def test_an_evicted_entry_is_reported_as_dropped(self):
        session = await self.start()
        with patch.object(device_logs, "MAX_ENTRIES", 2):
            await self.source.log(*(entry(str(index)) for index in range(5)))
        page = await self.read(session, after=1)
        self.assertEqual([row["message"] for row in page["entries"]], ["3", "4"])
        self.assertEqual(page["dropped"], 2)

    async def test_long_messages_and_large_replies_are_bounded(self):
        session = await self.start()
        await self.source.log(*(entry("x" * 10_000) for _ in range(30)))
        page = await self.read(session)
        self.assertLess(sum(len(row["message"]) for row in page["entries"]), device_logs.REPLY_CHARACTERS + 1)
        self.assertTrue(page["hasMore"])

    async def test_a_broken_stream_keeps_what_was_read(self):
        session = await self.start()
        await self.source.log(entry("last words"), ConnectionError("device unplugged"))
        page = await self.read(session)
        self.assertEqual([row["message"] for row in page["entries"]], ["last words"])
        self.assertFalse(page["running"])
        self.assertEqual(page["error"], "device unplugged")

    async def test_a_stream_that_cannot_start_leaves_no_session(self):
        async def refused(process, level):
            raise ConnectionError("refused")
            yield

        with patch.object(self.source, "stream", refused), self.assertRaisesRegex(ConnectionError, "refused"):
            await self.start()
        self.assertEqual(self.logs.sessions, {})

    async def test_a_silent_start_times_out(self):
        async def silent(process, level):
            await asyncio.sleep(60)
            yield None

        with patch.object(self.source, "stream", silent), patch.object(device_logs, "START_TIMEOUT", 0.01), \
                self.assertRaises(RpcError) as raised:
            await self.start()
        self.assertEqual(raised.exception.code, "timeout")
        self.assertEqual(self.logs.sessions, {})

    async def test_an_unread_session_stops_streaming(self):
        with patch.object(device_logs, "IDLE_TIMEOUT", 0.01):
            session = await self.start()
            await asyncio.sleep(0.05)
        self.assertEqual(self.source.closed, 1)
        with self.assertRaises(RpcError) as raised:
            await self.read(session)
        self.assertEqual(raised.exception.code, "unknownLogSession")

    async def test_ended_sessions_make_room_for_new_ones(self):
        with patch.object(device_logs, "MAX_SESSIONS", 2):
            first = await self.start()
            await self.source.log(ConnectionError("gone"))
            await self.start()
            await self.start()
            self.assertNotIn(first, self.logs.sessions)
            with self.assertRaises(RpcError) as raised:
                await self.start()
        self.assertEqual(raised.exception.code, "tooManyLogSessions")

    async def test_invalid_parameters_are_refused(self):
        session = await self.start()
        for params in ({"after": 1}, {"after": -1}, {"after": True}, {"limit": 0}, {"limit": 501},
                       {"level": "loud"}, {"contains": 3}):
            with self.assertRaises(RpcError, msg=params) as raised:
                await self.read(session, **params)
            self.assertEqual(raised.exception.code, "invalidParams")
        for process in ("", " ", 'a" OR 1 == 1', "a\\", "a\nb", 5, "x" * 300):
            with self.assertRaises(RpcError, msg=process):
                process_query(process)


class IOSLogTests(unittest.IsolatedAsyncioTestCase):
    async def collect(self, level, process=None):
        items = [SimpleNamespace(level=SyslogLogLevel(value), filename=path, pid=7, message=message, label=label,
                                 timestamp=datetime.fromtimestamp(5))
                 for value, path, message, label in (
                     (0x00, "/usr/libexec/backboardd", "noise", None),
                     (0x02, "/private/var/A/Shop.app/Shop", "detail", SyslogLabel(category="net", subsystem="com.shop")),
                     (0x10, "/private/var/B/Shop.app/PlugIns/Share.appex/Share", "broken", None))]
        flags = []

        class Service:
            def __init__(self, rsd):
                pass

            async def __aenter__(self):
                return self

            async def __aexit__(self, *_):
                pass

            async def syslog(self, stream_flags):
                flags.append(stream_flags)
                for item in items:
                    yield item

        with patch.object(device_logs, "OsTraceService", Service):
            entries = [item async for item in IOSLogSource(None).stream(process, level)]
        self.assertIsNone(entries[0], "the first line shows the stream is live even when nothing matches")
        return [item for item in entries if item], flags[0]

    async def test_debug_is_only_requested_from_the_device_when_asked_for(self):
        entries, flags = await self.collect("notice")
        self.assertFalse(flags & OsActivityStreamFlag.DEBUG)
        self.assertEqual([item["message"] for item in entries], ["noise", "broken"])
        entries, flags = await self.collect("debug")
        self.assertTrue(flags & OsActivityStreamFlag.DEBUG)
        self.assertEqual(entries[1], {"timestamp": 5.0, "level": "debug", "process": "Shop", "pid": 7,
                                      "message": "detail", "subsystem": "com.shop", "category": "net"})

    async def test_an_app_includes_its_extensions_in_any_container(self):
        entries, _ = await self.collect("debug", ProcessFilter("com.shop", "Shop.app", "Shop"))
        self.assertEqual([item["process"] for item in entries], ["Shop", "Share"])
        entries, _ = await self.collect("debug", ProcessFilter("BackBoardd"))
        self.assertEqual([item["process"] for item in entries], ["backboardd"])


class AndroidLogTests(unittest.IsolatedAsyncioTestCase):
    def test_parses_logcat_lines(self):
        line = "         1797946334.626 10461  1099  1100 E AndroidRuntime: Process: com.example, PID: 1099"
        self.assertEqual(android_entry(line, "10461", "com.example"), {
            "timestamp": 1797946334.626, "level": "error", "pid": 1099, "category": "AndroidRuntime",
            "message": "Process: com.example, PID: 1099", "process": "com.example"})
        self.assertIsNone(android_entry(line, "10462"))
        self.assertIsNone(android_entry("--------- beginning of main"))
        padded = android_entry("1.5  root  1  1 W tag     : ")
        self.assertEqual((padded["category"], padded["message"], padded["level"]), ("tag", "", "warning"))

    async def stream(self, uid, lines):
        android = SimpleNamespace(adb_path="/adb", command=AsyncMock(side_effect=[
            "0\n", f"package:com.example.beta uid:10001\npackage:com.example uid:{uid}\n", "1797946334.626123456\n"]))
        commands = []

        async def output(*arguments):
            commands.append(arguments)
            for line in lines:
                yield line

        with patch.object(device_logs, "_lines", output):
            entries = [item async for item in AndroidLogSource(android, "S1").stream(ProcessFilter("com.example"), "info")]
        self.assertIsNone(entries[0])
        return entries[1:], commands[0]

    async def test_streams_one_package_from_the_devices_own_time(self):
        entries, command = await self.stream(10461, ["1.0 10461 5 5 I a: mine", "1.0 10001 6 6 I a: other"])
        self.assertEqual([(item["message"], item["process"]) for item in entries], [("mine", "com.example")])
        self.assertEqual(command[:3], ("/adb", "-s", "S1"))
        self.assertEqual(command[-3:], ("-T", "1797946334.626", "*:I"))

    async def test_a_shared_system_uid_is_not_labelled_as_the_package(self):
        entries, _ = await self.stream(1000, ["1.0  1000  5  5 I HalDevMgr: idle"])
        self.assertNotIn("process", entries[0])

    async def test_an_unknown_package_is_refused(self):
        android = SimpleNamespace(command=AsyncMock(side_effect=["0", "package:com.example.beta uid:10001\n"]))
        with self.assertRaises(RpcError) as raised:
            await AndroidLogSource(android, "S1").process("com.example")
        self.assertEqual(raised.exception.code, "invalidParams")


class SimulatorLogTests(unittest.IsolatedAsyncioTestCase):
    ROW = {"timestamp": "2026-12-22 21:30:03.250000+0800", "messageType": "Default", "processID": 9,
           "processImagePath": "/x/Shop.app/Shop", "eventMessage": "hello", "subsystem": "com.shop", "category": "ui"}

    def test_parses_rows_and_skips_anything_else(self):
        self.assertEqual(simulator_entry(json.dumps(self.ROW)), {
            "timestamp": 1797946203.25, "level": "notice", "pid": 9, "process": "Shop", "message": "hello",
            "subsystem": "com.shop", "category": "ui"})
        self.assertIsNone(simulator_entry('{"count":1,"finished":1}'))
        self.assertIsNone(simulator_entry("getpwuid_r did not find a match for uid 501"))

    async def test_is_ready_once_the_stream_is_attached(self):
        commands = []

        async def output(*arguments):
            commands.append(arguments)
            yield "Filtering the log data using …"
            yield json.dumps(self.ROW)

        with patch.object(device_logs, "_lines", output):
            entries = [item async for item in SimulatorLogSource("SIM").stream(
                ProcessFilter("com.shop", "Shop.app", "Shop"), "notice")]
        self.assertEqual([item and item["message"] for item in entries], [None, "hello"])
        self.assertEqual(commands[0][-2:], ("--predicate", 'processImagePath CONTAINS "/Shop.app/"'))
        self.assertNotIn("--level", commands[0])


class SubprocessTests(unittest.IsolatedAsyncioTestCase):
    async def test_closing_the_stream_ends_the_command(self):
        lines = device_logs._lines("/bin/sh", "-c", "echo $$; exec sleep 60")
        pid = int(await anext(lines))
        await lines.aclose()
        with self.assertRaises(ProcessLookupError):
            __import__("os").kill(pid, 0)

    async def test_a_command_that_exits_reports_its_last_error(self):
        lines = device_logs._lines("/bin/sh", "-c", "echo first; echo 'device offline' >&2")
        self.assertEqual(await anext(lines), "first")
        with self.assertRaisesRegex(RpcError, "device offline"):
            await anext(lines)


if __name__ == "__main__":
    unittest.main()
