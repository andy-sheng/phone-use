"""Whole-device performance samples: CPU, memory, frame rate, battery, thermal state and the busiest processes.

Android runs one shell script over ADB per sample; it spans about a second so CPU and frame counts
are measured as differences. A physical iPhone or iPad streams Instruments' sysmontap and graphics
counters while someone keeps asking, then closes them. Simulators are sampled on the Mac by the app.

Process CPU is a percentage of one core, as Activity Monitor and Xcode show it, and can exceed 100.
Whole-device CPU is a percentage of all cores.
"""

import asyncio
import contextlib
import logging
import math
import re
import time
from typing import Any, Optional

from devicehubd.protocol import RpcError

logger = logging.getLogger(__name__)

PROCESS_LIMIT = 8
THERMAL_STATES = ("none", "light", "moderate", "severe", "critical", "emergency", "shutdown")

# MARK: Android

# `top` takes two half-second rounds; the second covers exactly the time between them. /proc/stat
# and the foreground app's counters are read on both sides of it. The final `true` keeps a missing
# optional section from turning into a failed `adb shell`.
ANDROID_SAMPLE_SCRIPT = r"""
fg=$(dumpsys activity activities 2>/dev/null | grep -m1 -E 'topResumedActivity|mResumedActivity')
pkg=$(echo "$fg" | sed -n 's/.* u[0-9]* \([^/ ]*\)\/.*/\1/p')
pid=""
[ -n "$pkg" ] && pid=$(pidof "$pkg" 2>/dev/null | cut -d' ' -f1)
echo "@@foreground"; echo "$pkg $pid"
echo "@@self"; echo $$
echo "@@begin"
[ -n "$pkg" ] && dumpsys gfxinfo "$pkg" 2>/dev/null | grep -m2 -E 'Total frames rendered:|Janky frames:'
cat /proc/uptime; grep '^cpu' /proc/stat
[ -n "$pid" ] && cat /proc/$pid/stat 2>/dev/null
echo "@@top"
top -b -n 2 -d 0.5 -m 30 -o PID,%CPU,RES,NAME -s 2 2>/dev/null
echo "@@end"
cat /proc/uptime; grep '^cpu' /proc/stat
[ -n "$pid" ] && cat /proc/$pid/stat 2>/dev/null
[ -n "$pkg" ] && dumpsys gfxinfo "$pkg" 2>/dev/null | grep -m2 -E 'Total frames rendered:|Janky frames:'
echo "@@memory"
grep -E '^(MemTotal|MemAvailable):' /proc/meminfo
[ -n "$pid" ] && grep -m1 '^VmRSS:' /proc/$pid/status 2>/dev/null
echo "@@battery"
dumpsys battery 2>/dev/null
echo "@@thermal"
dumpsys thermalservice 2>/dev/null | sed -n '/^Thermal Status/p;/^Current temperatures from HAL/,/^Current cooling/p'
true
"""

_SECTION = re.compile(r"^@@(\w+)\s*$")
_TEMPERATURE = re.compile(r"mValue=([-\d.eE]+|NaN).*?mName=([^,}]+)")
_SIZE_UNITS = {"": 1, "K": 1 << 10, "M": 1 << 20, "G": 1 << 30, "T": 1 << 40}


def _sections(text: str) -> dict[str, list[str]]:
    sections: dict[str, list[str]] = {}
    current: Optional[list[str]] = None
    for line in text.splitlines():
        if match := _SECTION.match(line.strip()):
            current = sections.setdefault(match.group(1), [])
        elif current is not None:
            current.append(line.rstrip())
    return sections


def _clamp(value: float, upper: float = 100.0) -> float:
    return round(min(max(value, 0.0), upper), 1)


def _cpu_lines(lines: list[str]) -> dict[str, list[int]]:
    """`cpu` and `cpuN` rows of /proc/stat: user nice system idle iowait irq softirq steal."""
    rows: dict[str, list[int]] = {}
    for line in lines:
        fields = line.split()
        if fields and fields[0].startswith("cpu") and len(fields) >= 5:
            with contextlib.suppress(ValueError):
                rows[fields[0]] = [int(value) for value in fields[1:9]]
    return rows


def _cpu_usage(before: list[int], after: list[int]) -> Optional[float]:
    deltas = [b - a for a, b in zip(before, after)]
    total = sum(deltas)
    if total <= 0 or any(delta < 0 for delta in deltas):
        return None
    idle = deltas[3] + (deltas[4] if len(deltas) > 4 else 0)
    return _clamp(100.0 * (total - idle) / total)


def _uptime(lines: list[str]) -> Optional[float]:
    for line in lines:
        fields = line.split()
        # /proc/uptime is the only line of two decimals.
        if len(fields) == 2 and all(re.fullmatch(r"\d+\.\d+", field) for field in fields):
            return float(fields[0])
    return None


def _process_ticks(lines: list[str], pid: Optional[int]) -> Optional[int]:
    """utime + stime from /proc/PID/stat; the command name in parentheses may contain spaces."""
    if pid is None:
        return None
    for line in lines:
        if line.startswith(f"{pid} (") and ")" in line:
            fields = line.rsplit(")", 1)[1].split()
            with contextlib.suppress(ValueError, IndexError):
                return int(fields[11]) + int(fields[12])
    return None


def _frames(lines: list[str]) -> tuple[Optional[int], Optional[int]]:
    total = janky = None
    for line in lines:
        key, _, value = line.strip().partition(":")
        number = value.strip().split(" ")[0]
        if key == "Total frames rendered" and number.isdigit():
            total = int(number)
        elif key == "Janky frames" and number.isdigit():
            janky = int(number)
    return total, janky


def parse_size(text: str) -> Optional[int]:
    """toybox `top` sizes: `0`, `812`, `5.5M`, `1.2G`."""
    match = re.fullmatch(r"([\d.]+)([KMGT]?)", text.strip().upper())
    if not match:
        return None
    try:
        return int(float(match.group(1)) * _SIZE_UNITS[match.group(2)])
    except ValueError:
        return None


def parse_top(lines: list[str], exclude: Optional[int] = None) -> list[dict[str, Any]]:
    """The last round of `top -o PID,%CPU,RES,NAME`, without `top`, the sampling shell or idle kernel threads."""
    header = max((index for index, line in enumerate(lines)
                  if "PID" in line and "NAME" in line), default=None)
    if header is None:
        return []
    processes = []
    for line in lines[header + 1:]:
        fields = line.split(None, 3)
        if len(fields) < 4:
            if processes:
                break
            continue
        try:
            pid, cpu = int(fields[0]), float(fields[1])
        except ValueError:
            continue
        name = fields[3].strip()
        if name == "top" or pid == exclude or (name.startswith("[") and cpu == 0):
            # Idle kernel threads have no memory and only pad the list.
            continue
        processes.append({"pid": pid, "name": name, "cpu": _clamp(cpu, 100.0 * 1024), "memory": parse_size(fields[2])})
    processes.sort(key=lambda process: (-process["cpu"], -(process["memory"] or 0)))
    return processes[:PROCESS_LIMIT]


def _key_values(lines: list[str]) -> dict[str, str]:
    values: dict[str, str] = {}
    for line in lines:
        key, separator, value = line.strip().partition(":")
        if separator and key not in values:
            values[key.strip()] = value.strip()
    return values


def parse_android_battery(lines: list[str]) -> Optional[dict[str, Any]]:
    values = _key_values(lines)
    try:
        level = int(values["level"])
    except (KeyError, ValueError):
        return None
    with contextlib.suppress(KeyError, ValueError, ZeroDivisionError):
        level = round(100 * level / int(values["scale"]))
    battery: dict[str, Any] = {"level": max(0, min(level, 100))}
    status = values.get("status")
    # BatteryManager: 2 charging, 3 discharging, 4 not charging, 5 full.
    if status in {"2", "3", "4", "5"}:
        battery["charging"] = status == "2"
        battery["full"] = status == "5"
    powered = [values.get(f"{source} powered") for source in ("AC", "USB", "Wireless", "Dock")]
    if any(value is not None for value in powered):
        battery["externalPower"] = "true" in powered
    with contextlib.suppress(KeyError, ValueError):
        battery["temperature"] = int(values["temperature"]) / 10
    with contextlib.suppress(KeyError, ValueError):
        voltage = int(values["voltage"])
        # Most devices report millivolts; a few report volts.
        battery["voltage"] = voltage / 1000 if voltage > 100 else float(voltage)
    return battery


def parse_android_thermal(lines: list[str]) -> Optional[dict[str, Any]]:
    state = None
    temperatures: list[dict[str, Any]] = []
    seen: set[str] = set()
    for line in lines:
        if line.startswith("Thermal Status:"):
            with contextlib.suppress(ValueError, IndexError):
                state = THERMAL_STATES[int(line.split(":", 1)[1])]
        elif match := _TEMPERATURE.search(line):
            name = match.group(2).strip()
            value = float(match.group(1))
            if name not in seen and math.isfinite(value):
                seen.add(name)
                temperatures.append({"name": name, "value": round(value, 1)})
    if state is None and not temperatures:
        return None
    return {"state": state, "temperatures": temperatures}


def parse_android_sample(text: str, timestamp: Optional[float] = None) -> dict[str, Any]:
    sections = _sections(text)
    begin, end = sections.get("begin", []), sections.get("end", [])
    own = (sections.get("self") or [""])[0].strip()
    sample: dict[str, Any] = {"timestamp": timestamp or time.time(),
                              "processes": parse_top(sections.get("top", []), int(own) if own.isdigit() else None)}

    started, finished = _uptime(begin), _uptime(end)
    elapsed = finished - started if started is not None and finished is not None and finished > started else None

    before, after = _cpu_lines(begin), _cpu_lines(end)
    if "cpu" in before and "cpu" in after and (usage := _cpu_usage(before["cpu"], after["cpu"])) is not None:
        cores = []
        for name in sorted((key for key in after if key != "cpu" and key in before), key=lambda key: int(key[3:] or 0)):
            core = _cpu_usage(before[name], after[name])
            cores.append(core if core is not None else 0.0)
        sample["cpu"] = {"usage": usage, "cores": cores}

    memory = _key_values(sections.get("memory", []))
    with contextlib.suppress(KeyError, ValueError, IndexError):
        total = int(memory["MemTotal"].split()[0]) * 1024
        available = int(memory["MemAvailable"].split()[0]) * 1024
        sample["memory"] = {"total": total, "used": max(total - available, 0)}

    foreground_fields = (sections.get("foreground") or [""])[0].split()
    if foreground_fields:
        package = foreground_fields[0]
        pid = int(foreground_fields[1]) if len(foreground_fields) > 1 and foreground_fields[1].isdigit() else None
        foreground: dict[str, Any] = {"name": package}
        if pid is not None:
            foreground["pid"] = pid
            ticks = (_process_ticks(begin, pid), _process_ticks(end, pid))
            if elapsed and ticks[0] is not None and ticks[1] is not None and ticks[1] >= ticks[0]:
                # Android's USER_HZ is 100, so ticks per second are percent of one core.
                foreground["cpu"] = _clamp((ticks[1] - ticks[0]) / elapsed, 100.0 * 1024)
            rss = memory.get("VmRSS")
            if rss and rss.split()[0].isdigit():
                foreground["memory"] = int(rss.split()[0]) * 1024
        sample["foreground"] = foreground

        (frames_before, janky_before), (frames_after, janky_after) = _frames(begin), _frames(end)
        if elapsed and frames_before is not None and frames_after is not None and frames_after >= frames_before:
            rendered = frames_after - frames_before
            frame_rate: dict[str, Any] = {"value": round(rendered / elapsed, 1), "scope": "app"}
            if rendered and janky_before is not None and janky_after is not None and janky_after >= janky_before:
                frame_rate["jank"] = round(100 * (janky_after - janky_before) / rendered, 1)
            sample["frameRate"] = frame_rate

    if battery := parse_android_battery(sections.get("battery", [])):
        sample["battery"] = battery
    if thermal := parse_android_thermal(sections.get("thermal", [])):
        sample["thermal"] = thermal
    return sample


# MARK: iOS

IOS_PROCESS_ATTRIBUTES = ["pid", "name", "cpuUsage", "physFootprint"]
IOS_SYSTEM_ATTRIBUTES = ["physMemSize", "vmFreeCount", "vmIntPageCount", "vmPurgeableCount",
                         "vmWireCount", "vmCompressorPageCount"]
# Every 64-bit iPhone and iPad since A9 uses 16 KB pages; sysmontap counts memory in pages.
IOS_PAGE_SIZE = 16384
IOS_SAMPLE_INTERVAL_MS = 1000
# Keep the Instruments channels while a panel or agent polls; close them shortly after.
IOS_IDLE_TIMEOUT = 20.0
IOS_FIRST_SAMPLE_TIMEOUT = 10.0
IOS_BATTERY_INTERVAL = 5.0


def _signed(value: Any) -> Optional[int]:
    if not isinstance(value, int) or isinstance(value, bool):
        return None
    return value - (1 << 64) if value >= 1 << 63 else value


def ios_cpu(row: dict[str, Any]) -> Optional[dict[str, Any]]:
    """sysmontap's total load is the sum over cores; report a share of all of them."""
    usage = row.get("SystemCPUUsage") or {}
    total = usage.get("CPU_TotalLoad")
    per_core = row.get("PerCPUUsage") or []
    count = row.get("EnabledCPUs") or row.get("CPUCount") or len(per_core)
    if not isinstance(total, (int, float)) or not count:
        return None
    cores = [_clamp(core.get("CPU_TotalLoad", 0.0)) for core in per_core if isinstance(core, dict)]
    return {"usage": _clamp(total / count), "cores": cores}


def ios_memory(values: dict[str, Any]) -> Optional[dict[str, Any]]:
    """Used memory as Activity Monitor counts it: app (internal minus purgeable), wired and compressed."""
    pages = values.get("physMemSize")
    if not isinstance(pages, int) or pages <= 0:
        return None
    # Pages on current systems; treat an implausible page count as bytes.
    total = pages if pages > 1 << 30 else pages * IOS_PAGE_SIZE
    parts = [values.get(key) for key in ("vmIntPageCount", "vmPurgeableCount", "vmWireCount", "vmCompressorPageCount")]
    if all(isinstance(part, int) for part in parts):
        internal, purgeable, wired, compressed = parts
        used = (internal - purgeable + wired + compressed) * IOS_PAGE_SIZE
    elif isinstance(values.get("vmFreeCount"), int):
        used = total - values["vmFreeCount"] * IOS_PAGE_SIZE
    else:
        return None
    return {"total": total, "used": max(0, min(used, total))}


def ios_processes(processes: dict[Any, Any], attributes: list[str]) -> Optional[list[dict[str, Any]]]:
    """The busiest processes, or None for the first sample, which has no CPU usage yet."""
    rows = []
    for values in processes.values():
        if not isinstance(values, (list, tuple)):
            continue
        entry = dict(zip(attributes, values))
        cpu = entry.get("cpuUsage")
        if not isinstance(cpu, (int, float)):
            continue
        footprint = entry.get("physFootprint")
        rows.append({"pid": entry.get("pid"), "name": str(entry.get("name") or "?"),
                     "cpu": _clamp(cpu, 100.0 * 1024),
                     "memory": footprint if isinstance(footprint, int) and footprint >= 0 else None})
    if not rows:
        return None
    rows.sort(key=lambda row: (-row["cpu"], -(row["memory"] or 0)))
    return rows[:PROCESS_LIMIT]


def ios_battery(data: Optional[dict[str, Any]]) -> Optional[dict[str, Any]]:
    """IOPMPowerSource from the diagnostics relay."""
    if not data or not isinstance(data.get("CurrentCapacity"), int):
        return None
    level = data["CurrentCapacity"]
    maximum = data.get("MaxCapacity")
    if isinstance(maximum, int) and maximum > 100:
        level = round(100 * level / maximum)
    battery: dict[str, Any] = {"level": max(0, min(level, 100))}
    if isinstance(data.get("IsCharging"), bool):
        battery["charging"] = data["IsCharging"]
    if isinstance(data.get("FullyCharged"), bool):
        battery["full"] = data["FullyCharged"]
    if isinstance(data.get("ExternalConnected"), bool):
        battery["externalPower"] = data["ExternalConnected"]
    if isinstance(data.get("Temperature"), int):
        battery["temperature"] = data["Temperature"] / 100
    if isinstance(data.get("Voltage"), int):
        battery["voltage"] = data["Voltage"] / 1000
    if (current := _signed(data.get("InstantAmperage", data.get("Amperage")))) is not None:
        battery["current"] = current / 1000
    return battery


class IOSPerformanceMonitor:
    """Streams sysmontap and graphics counters over the worker's tunnel while it is being asked."""

    def __init__(self, rsd: Any) -> None:
        self.rsd = rsd
        self._task: Optional[asyncio.Task[None]] = None
        self._ready = asyncio.Event()
        self._last_request = 0.0
        self._reset()

    def _reset(self) -> None:
        self._cpu: Optional[dict[str, Any]] = None
        self._cpu_rows = 0
        self._memory: Optional[dict[str, Any]] = None
        self._processes: Optional[list[dict[str, Any]]] = None
        self._graphics: Optional[dict[str, Any]] = None
        self._battery: Optional[dict[str, Any]] = None
        self._system_attributes = list(IOS_SYSTEM_ATTRIBUTES)
        self._ready = asyncio.Event()

    async def sample(self) -> dict[str, Any]:
        self._last_request = time.monotonic()
        if self._task is None or self._task.done():
            self._reset()
            self._task = asyncio.create_task(self._run())
        task = self._task
        ready = asyncio.ensure_future(self._ready.wait())
        try:
            await asyncio.wait({ready, task}, timeout=IOS_FIRST_SAMPLE_TIMEOUT, return_when=asyncio.FIRST_COMPLETED)
        finally:
            ready.cancel()
        if not self._ready.is_set():
            if task.done() and not task.cancelled() and (error := task.exception()) is not None:
                if isinstance(error, RpcError):
                    raise error
                raise RpcError("performanceUnavailable", f"Cannot read device performance data: {error}")
            raise RpcError("performanceTimeout", "The device did not return performance data in time. Try again later")
        return self.snapshot()

    def snapshot(self) -> dict[str, Any]:
        sample: dict[str, Any] = {"timestamp": time.time(), "processes": self._processes or []}
        if self._cpu:
            sample["cpu"] = self._cpu
        if self._memory:
            sample["memory"] = self._memory
        if self._graphics:
            if (gpu := self._graphics.get("gpu")) is not None:
                sample["gpuUsage"] = gpu
            if (fps := self._graphics.get("fps")) is not None:
                sample["frameRate"] = {"value": fps, "scope": "display"}
        if self._battery:
            sample["battery"] = self._battery
        return sample

    def apply(self, row: dict[str, Any]) -> None:
        if isinstance(row.get("SystemAttributes"), list):
            self._system_attributes = row["SystemAttributes"]
        if isinstance(row.get("System"), list):
            self._memory = ios_memory(dict(zip(self._system_attributes, row["System"]))) or self._memory
        if "SystemCPUUsage" in row:
            # The first system sample covers no interval and reads 0 or 100%.
            self._cpu_rows += 1
            if self._cpu_rows > 1:
                self._cpu = ios_cpu(row) or self._cpu
        if isinstance(row.get("Processes"), dict):
            attributes = row.get("ProcessesAttributes") or IOS_PROCESS_ATTRIBUTES
            self._processes = ios_processes(row["Processes"], attributes) or self._processes
        if self._cpu is not None and self._processes is not None:
            self._ready.set()

    async def _run(self) -> None:
        from pymobiledevice3.services.dvt.instruments.dvt_provider import DvtProvider
        from pymobiledevice3.services.dvt.instruments.sysmontap import Sysmontap

        async with DvtProvider(self.rsd) as dvt:
            tap = Sysmontap(dvt, IOS_PROCESS_ATTRIBUTES, IOS_SYSTEM_ATTRIBUTES, interval_ms=IOS_SAMPLE_INTERVAL_MS)
            extras = [asyncio.create_task(self._follow_graphics(dvt)), asyncio.create_task(self._follow_battery())]
            try:
                async with tap:
                    async for row in tap:
                        if isinstance(row, dict):
                            self.apply(row)
                        if time.monotonic() - self._last_request > IOS_IDLE_TIMEOUT:
                            break
            finally:
                for task in extras:
                    task.cancel()
                await asyncio.gather(*extras, return_exceptions=True)
        logger.info("performance monitor stopped after %.0fs without requests", IOS_IDLE_TIMEOUT)

    async def _follow_graphics(self, dvt: Any) -> None:
        """Core Animation frames per second for the whole display, and GPU utilization."""
        from pymobiledevice3.services.dvt.instruments.graphics import Graphics

        try:
            async with Graphics(dvt) as graphics:
                first = True
                async for event in graphics:
                    if not isinstance(event, dict):
                        continue
                    if first:
                        # Sampling starts mid-second; the first counters cover a partial interval.
                        first = False
                        continue
                    fps, gpu = event.get("CoreAnimationFramesPerSecond"), event.get("Device Utilization %")
                    self._graphics = {"fps": fps if isinstance(fps, (int, float)) else None,
                                      "gpu": _clamp(gpu) if isinstance(gpu, (int, float)) else None}
        except asyncio.CancelledError:
            raise
        except Exception as error:
            logger.info("graphics counters unavailable: %s", error)

    async def _follow_battery(self) -> None:
        from pymobiledevice3.services.diagnostics import DiagnosticsService

        try:
            async with DiagnosticsService(self.rsd) as diagnostics:
                while True:
                    self._battery = ios_battery(await diagnostics.get_battery()) or self._battery
                    await asyncio.sleep(IOS_BATTERY_INTERVAL)
        except asyncio.CancelledError:
            raise
        except Exception as error:
            logger.info("battery details unavailable: %s", error)

    async def close(self) -> None:
        task, self._task = self._task, None
        if task is not None:
            task.cancel()
            with contextlib.suppress(BaseException):
                await task
