import asyncio
import io
import json
import unittest
from unittest.mock import AsyncMock, MagicMock, patch

from devicehubd import performance
from devicehubd.performance import (
    ANDROID_SAMPLE_SCRIPT,
    IOS_PAGE_SIZE,
    IOSPerformanceMonitor,
    ios_battery,
    ios_cpu,
    ios_memory,
    ios_processes,
    parse_android_sample,
    parse_size,
)
from devicehubd.protocol import RpcError
from devicehubd.supervisor import DeviceRecord, Supervisor
from devicehubd.worker import Worker

# Shaped like real `adb shell` output of ANDROID_SAMPLE_SCRIPT on Android 15, with round numbers.
ANDROID_SAMPLE = """\
@@foreground
com.example.app 4242
@@self
9999
@@begin
Total frames rendered: 100
Janky frames: 10 (10.00%)
1000.00 2000.00
cpu  100 0 100 700 100 0 0 0 0 0
cpu0 50 0 50 350 50 0 0 0 0 0
cpu1 50 0 50 350 50 0 0 0 0 0
4242 (com.example app) S 1 4242 0 0 -1 4194624 100 0 0 0 500 100 0 0 20 0 30 0
@@top
Tasks: 863 total,   1 running, 862 sleeping,   0 stopped,   0 zombie
800%cpu   4%user   0%nice  25%sys 764%idle   0%iow   7%irq   0%sirq   0%host
  PID[%CPU] RES NAME
 4242 99.0 1.2G com.example.app

Tasks: 863 total,   1 running, 862 sleeping,   0 stopped,   0 zombie
800%cpu  14%user   8%nice  18%sys 750%idle   0%iow   6%irq   4%sirq   0%host
  PID[%CPU] RES NAME
 9998 12.0 5.5M top
 1561  7.1 397M system_server
 4242  6.0 1.2G com.example.app
 9999  3.0 3.4M sh
  987  7.1 102M surfaceflinger
   12  0.0    0 [kworker/0:1-events]
   13  0.5    0 [irq/42-busy]

@@end
1001.25 2002.00
cpu  250 0 150 1000 100 0 0 0 0 0
cpu0 150 0 50 400 50 0 0 0 0 0
cpu1 100 0 100 600 50 0 0 0 0 0
4242 (com.example app) S 1 4242 0 0 -1 4194624 100 0 0 0 560 115 0 0 20 0 30 0
Total frames rendered: 160
Janky frames: 13 (8.13%)
@@memory
MemTotal:        8000000 kB
MemAvailable:    3000000 kB
VmRSS:\t  204800 kB
@@battery
Current Battery Service state:
  AC powered: false
  USB powered: true
  Wireless powered: false
  Max charging voltage: 5000000
  status: 2
  level: 45
  scale: 100
  voltage: 3950
  temperature: 312
@@thermal
Thermal Status: 2
Current temperatures from HAL:
\tTemperature{mValue=41.5, mType=0, mName=CPU, mStatus=0}
\tTemperature{mValue=NaN, mType=1, mName=GPU, mStatus=0}
\tTemperature{mValue=33.04, mType=3, mName=SKIN, mStatus=0}
\tTemperature{mValue=40.0, mType=0, mName=CPU, mStatus=0}
Current cooling devices from HAL:
"""


class AndroidSampleTests(unittest.TestCase):
    def test_parses_every_section_over_the_sampled_interval(self):
        sample = parse_android_sample(ANDROID_SAMPLE, timestamp=5.0)
        self.assertEqual(sample["timestamp"], 5.0)
        self.assertEqual(sample["cpu"], {"usage": 40.0, "cores": [66.7, 28.6]})
        self.assertEqual(sample["memory"], {"total": 8_192_000_000, "used": 5_120_000_000})
        # 75 ticks over 1.25 s at USER_HZ 100; 60 frames, 3 of them janky.
        self.assertEqual(sample["foreground"], {"name": "com.example.app", "pid": 4242, "cpu": 60.0,
                                                "memory": 204800 * 1024})
        self.assertEqual(sample["frameRate"], {"value": 48.0, "scope": "app", "jank": 5.0})
        self.assertEqual(sample["battery"], {"level": 45, "charging": True, "full": False, "externalPower": True,
                                             "temperature": 31.2, "voltage": 3.95})
        self.assertEqual(sample["thermal"], {"state": "moderate", "temperatures": [
            {"name": "CPU", "value": 41.5}, {"name": "SKIN", "value": 33.0}]})

    def test_processes_come_from_the_last_round_without_the_sampler(self):
        processes = parse_android_sample(ANDROID_SAMPLE)["processes"]
        self.assertEqual([(p["name"], p["cpu"]) for p in processes], [
            ("system_server", 7.1), ("surfaceflinger", 7.1), ("com.example.app", 6.0), ("[irq/42-busy]", 0.5)])
        self.assertEqual(processes[0]["memory"], 397 << 20)
        self.assertEqual(processes[2]["memory"], int(1.2 * (1 << 30)))
        self.assertEqual(processes[3]["memory"], 0)

    def test_old_devices_without_optional_sections_still_report_what_they_have(self):
        text = "@@foreground\n \n@@self\n77\n@@begin\n10.00 20.00\ncpu  1 0 1 8 0 0 0 0\n@@top\n@@end\n" \
               "11.00 21.00\ncpu  2 0 2 16 0 0 0 0\n@@memory\nMemTotal: 1000 kB\n@@battery\n@@thermal\n"
        sample = parse_android_sample(text)
        self.assertEqual(sample["cpu"], {"usage": 20.0, "cores": []})
        self.assertEqual(sample["processes"], [])
        for absent in ("memory", "foreground", "frameRate", "battery", "thermal"):
            self.assertNotIn(absent, sample)

    def test_reset_frame_counters_and_counter_wraps_are_not_reported(self):
        text = ANDROID_SAMPLE.replace("Total frames rendered: 160", "Total frames rendered: 4") \
            .replace("cpu  250 0 150 1000", "cpu  50 0 150 1000")
        sample = parse_android_sample(text)
        self.assertNotIn("frameRate", sample)
        self.assertNotIn("cpu", sample)

    def test_sizes_and_battery_units(self):
        self.assertEqual(parse_size("812"), 812)
        self.assertEqual(parse_size("5.5M"), int(5.5 * (1 << 20)))
        self.assertIsNone(parse_size("?"))
        sample = parse_android_sample("@@battery\n  level: 3\n  scale: 4\n  status: 5\n  voltage: 4\n")
        self.assertEqual(sample["battery"], {"level": 75, "charging": False, "full": True, "voltage": 4.0})

    def test_script_ends_successfully_when_optional_commands_fail(self):
        # adb's shell protocol returns the script's last status, which a failed `[ -n ]` would set.
        self.assertTrue(ANDROID_SAMPLE_SCRIPT.rstrip().endswith("true"))


def sysmon_row(total, processes=None, attributes=None):
    row = {"SystemCPUUsage": {"CPU_TotalLoad": total}, "CPUCount": 6, "EnabledCPUs": 6,
           "PerCPUUsage": [{"CPU_TotalLoad": total / 2}, {"CPU_TotalLoad": 150.0}],
           "System": [491583, 19371, 142337, 8031, 102523, 116380]}
    if attributes:
        row["SystemAttributes"] = attributes
    if processes is not None:
        row["Processes"] = processes
    return row


class IOSConversionTests(unittest.TestCase):
    def test_cpu_is_a_share_of_enabled_cores(self):
        self.assertEqual(ios_cpu(sysmon_row(216.0)), {"usage": 36.0, "cores": [100.0, 100.0]})
        self.assertIsNone(ios_cpu({"SystemCPUUsage": {}}))

    def test_memory_counts_app_wired_and_compressed_pages(self):
        values = dict(zip(performance.IOS_SYSTEM_ATTRIBUTES, [491583, 19371, 142337, 8031, 102523, 116380]))
        self.assertEqual(ios_memory(values), {"total": 491583 * IOS_PAGE_SIZE,
                                              "used": (142337 - 8031 + 102523 + 116380) * IOS_PAGE_SIZE})
        self.assertEqual(ios_memory({"physMemSize": 100, "vmFreeCount": 40}),
                         {"total": 100 * IOS_PAGE_SIZE, "used": 60 * IOS_PAGE_SIZE})
        self.assertIsNone(ios_memory({"vmFreeCount": 40}))

    def test_processes_skip_the_first_sample_and_keep_the_busiest(self):
        attributes = performance.IOS_PROCESS_ATTRIBUTES
        self.assertIsNone(ios_processes({1: [1, "launchd", None, 10]}, attributes))
        rows = {pid: [pid, f"p{pid}", float(pid % 5), pid * 100] for pid in range(1, 20)}
        rows[99] = [99, "odd", 2.0, -1]
        busiest = ios_processes(rows, attributes)
        self.assertEqual(len(busiest), performance.PROCESS_LIMIT)
        self.assertEqual([row["cpu"] for row in busiest[:3]], [4.0, 4.0, 4.0])
        self.assertEqual(busiest[0], {"pid": 19, "name": "p19", "cpu": 4.0, "memory": 1900})

    def test_battery_reads_signed_current(self):
        battery = ios_battery({"CurrentCapacity": 80, "MaxCapacity": 100, "IsCharging": False, "FullyCharged": False,
                               "ExternalConnected": False, "Temperature": 3012, "Voltage": 3900,
                               "InstantAmperage": (1 << 64) - 500})
        self.assertEqual(battery, {"level": 80, "charging": False, "full": False, "externalPower": False,
                                   "temperature": 30.12, "voltage": 3.9, "current": -0.5})
        self.assertEqual(ios_battery({"CurrentCapacity": 1500, "MaxCapacity": 3000})["level"], 50)
        self.assertIsNone(ios_battery(None))


class IOSMonitorTests(unittest.IsolatedAsyncioTestCase):
    async def test_ready_after_a_real_interval_and_both_cpu_and_processes(self):
        monitor = IOSPerformanceMonitor(object())
        attributes = performance.IOS_PROCESS_ATTRIBUTES
        monitor.apply(sysmon_row(600.0, {1: [1, "launchd", None, 10]}, attributes=list(performance.IOS_SYSTEM_ATTRIBUTES)))
        self.assertFalse(monitor._ready.is_set())
        monitor.apply(sysmon_row(60.0))
        self.assertFalse(monitor._ready.is_set())
        monitor.apply({"Processes": {1: [1, "launchd", 1.5, 10]}})
        self.assertTrue(monitor._ready.is_set())
        monitor._graphics = {"fps": 60, "gpu": 12.0}
        monitor._battery = {"level": 50}
        sample = monitor.snapshot()
        self.assertEqual(sample["cpu"]["usage"], 10.0)
        self.assertEqual(sample["memory"]["total"], 491583 * IOS_PAGE_SIZE)
        self.assertEqual(sample["processes"], [{"pid": 1, "name": "launchd", "cpu": 1.5, "memory": 10}])
        self.assertEqual(sample["frameRate"], {"value": 60, "scope": "display"})
        self.assertEqual(sample["gpuUsage"], 12.0)
        self.assertEqual(sample["battery"], {"level": 50})

    async def test_a_failed_stream_is_reported_and_retried(self):
        monitor = IOSPerformanceMonitor(object())
        monitor._run = AsyncMock(side_effect=RuntimeError("no instruments"))
        with self.assertRaises(RpcError) as caught:
            await monitor.sample()
        self.assertEqual(caught.exception.code, "performanceUnavailable")
        self.assertIn("no instruments", caught.exception.message)

        async def stream():
            monitor.apply(sysmon_row(0.0))
            monitor.apply(sysmon_row(60.0, {1: [1, "launchd", 3.0, 10]}))
            await asyncio.Event().wait()

        monitor._run = stream
        self.assertEqual((await monitor.sample())["cpu"]["usage"], 10.0)
        # Later requests answer from the running stream.
        self.assertEqual((await monitor.sample())["processes"][0]["cpu"], 3.0)
        await monitor.close()
        self.assertIsNone(monitor._task)

    async def test_a_stream_that_stopped_for_idleness_restarts_with_fresh_values(self):
        monitor = IOSPerformanceMonitor(object())
        starts = 0

        async def stream():
            nonlocal starts
            starts += 1
            monitor.apply(sysmon_row(0.0))
            monitor.apply(sysmon_row(6.0 * starts, {1: [1, "launchd", 1.0, 10]}))

        monitor._run = stream
        self.assertEqual((await monitor.sample())["cpu"]["usage"], 1.0)
        await asyncio.sleep(0)
        self.assertEqual((await monitor.sample())["cpu"]["usage"], 2.0)
        self.assertEqual(starts, 2)

    async def test_a_silent_device_times_out(self):
        monitor = IOSPerformanceMonitor(object())
        monitor._run = lambda: asyncio.Event().wait()
        with patch.object(performance, "IOS_FIRST_SAMPLE_TIMEOUT", 0.01), self.assertRaises(RpcError) as caught:
            await monitor.sample()
        self.assertEqual(caught.exception.code, "performanceTimeout")
        await monitor.close()


class RoutingTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        with patch("devicehubd.supervisor._load_cache", return_value={}):
            self.supervisor = Supervisor()
        self.supervisor.android.adb_path = "/adb"
        self.supervisor._worker = AsyncMock()

    async def test_android_runs_one_shell_script_without_a_device_worker(self):
        record = DeviceRecord("android:x", "usb", platform="android", adb_serial="x", adb_state="device")
        self.supervisor.records[record.udid] = record
        self.supervisor.android.command = AsyncMock(return_value=ANDROID_SAMPLE)
        sample = await self.supervisor.dispatch("devicePerformance", {"udid": record.udid}, None)
        self.assertEqual(sample["cpu"]["usage"], 40.0)
        self.supervisor.android.command.assert_awaited_once_with("-s", "x", "shell", ANDROID_SAMPLE_SCRIPT, timeout=10)
        self.supervisor._worker.assert_not_awaited()

    async def test_android_errors_become_rpc_errors(self):
        record = DeviceRecord("android:x", "usb", platform="android", adb_serial="x", adb_state="device")
        self.supervisor.records[record.udid] = record
        self.supervisor.android.command = AsyncMock(side_effect=ConnectionError("device offline"))
        with self.assertRaises(RpcError) as caught:
            await self.supervisor.dispatch("devicePerformance", {"udid": record.udid}, None)
        self.assertEqual(caught.exception.code, "performanceUnavailable")
        record.adb_state = "unauthorized"
        with self.assertRaises(RpcError) as caught:
            await self.supervisor.dispatch("devicePerformance", {"udid": record.udid}, None)
        self.assertEqual(caught.exception.code, "deviceNotReady")

    async def test_physical_ios_asks_its_worker_and_simulators_are_left_to_the_client(self):
        self.supervisor.records["ios"] = DeviceRecord("ios", "usb", paired=True, developer_mode=True, developer_image=True)
        worker = MagicMock()
        worker.call = AsyncMock(return_value={"processes": []})
        self.supervisor._worker.return_value = worker
        self.assertEqual(await self.supervisor.dispatch("devicePerformance", {"udid": "ios"}, None), {"processes": []})
        worker.call.assert_awaited_once_with("performance", {}, timeout=20)

        self.supervisor.records["simulator:S"] = DeviceRecord("simulator:S", "simulator")
        with self.assertRaises(RpcError) as caught:
            await self.supervisor.dispatch("devicePerformance", {"udid": "simulator:S"}, None)
        self.assertEqual(caught.exception.code, "unsupported")

    async def test_worker_keeps_one_monitor_and_closes_it(self):
        out = io.BytesIO()
        worker = Worker("test", "usb", out)
        worker._rsd = object()
        monitor = MagicMock()
        monitor.sample = AsyncMock(return_value={"processes": []})
        monitor.close = AsyncMock()
        with patch("devicehubd.worker.IOSPerformanceMonitor", return_value=monitor) as factory:
            await worker.handle({"id": 1, "method": "performance", "params": {}})
            await worker.handle({"id": 2, "method": "performance", "params": {}})
        factory.assert_called_once_with(worker._rsd)
        replies = [json.loads(line) for line in out.getvalue().splitlines()]
        self.assertEqual([reply["result"] for reply in replies], [{"processes": []}, {"processes": []}])
        worker._tunnel = MagicMock(close=AsyncMock())
        await worker.close()
        monitor.close.assert_awaited_once()


if __name__ == "__main__":
    unittest.main()
