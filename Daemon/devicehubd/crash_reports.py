"""Reports a device keeps about crashes, hangs, memory kills and excessive resource use, newest first.

An iPhone or iPad serves its ``.ips`` files over the device tunnel, and a simulator's processes are
reported among this Mac's own. Android keeps reports in DropBox; some vendors turn that off, and
then only the ``crash`` log buffer remains, which a restart clears.
"""

import asyncio
import json
import os
import posixpath
import re
from collections.abc import AsyncGenerator
from contextlib import asynccontextmanager
from datetime import datetime
from pathlib import Path
from typing import Any, Optional

from pycrashreport.crash_report import CrashReportBase, get_crash_report_from_buf
from pymobiledevice3.exceptions import AfcFileNotFoundError
from pymobiledevice3.services.crash_reports import CrashReportsManager

from devicehubd.device_logs import android_entry
from devicehubd.process_filter import ProcessFilter, ios_process, process_query, simulator_process
from devicehubd.protocol import RpcError

KINDS = ("crash", "hang", "memory", "resource", "panic", "other")
# Apple's bug types, as listed by pycrashreport. Anything else is "other": metrics and stackshots.
BUG_KINDS = {
    **dict.fromkeys(("9", "109", "309"), "crash"),
    **dict.fromkeys(("11", "12", "28", "29", "207", "222", "223", "228", "302", "310", "328"), "hang"),
    **dict.fromkeys(("98", "198", "298"), "memory"),
    **dict.fromkeys(("22", "30", "142", "145", "185", "202", "206", "227", "327", "385"), "resource"),
    **dict.fromkeys(("10", "110", "151", "210", "409"), "panic"),
}
LIST_LIMIT = 100
# The newest reports looked at for one listing.
SCAN_LIMIT = 1000
TEXT_LIMIT = 48 * 1024
HEADER_BYTES = 4096
LARGEST_PROCESSES = 15
# A memory report can name a hundred ended processes; the list shows the matching or the first ones.
KILLED_NAMES = 10

Record = dict[str, Any]


def _limited(text: str) -> dict[str, Any]:
    return {"text": text[:TEXT_LIMIT], "truncated": len(text) > TEXT_LIMIT}


def _save(path: Any, data: bytes) -> None:
    """Writes a new file on this Mac; an existing one is never replaced."""
    if not isinstance(path, str) or not os.path.isabs(path) or "\0" in path or path.endswith("/"):
        raise RpcError("invalidParams", "The destination must be an absolute file path")
    try:
        with open(path, "xb") as file:
            file.write(data)
    except FileExistsError:
        raise RpcError("invalidParams", "The destination already exists. Choose a new filename.") from None
    except OSError as error:
        raise RpcError("saveFailed", f"Cannot write the report: {error.strerror}") from None


class CrashReports:
    """Lists, reads and saves reports; subclasses know where a platform keeps them."""

    async def process(self, query: str) -> ProcessFilter:
        raise NotImplementedError

    async def records(self, process: Optional[ProcessFilter], kinds: set[str], count: int) -> list[Record]:
        """The newest matching reports, up to ``count``."""
        raise NotImplementedError

    async def contents(self, identifier: str) -> tuple[Record, bytes]:
        raise NotImplementedError

    def render(self, record: Record, data: bytes) -> str:
        return data.decode("utf-8", errors="replace")

    async def command(self, params: dict[str, Any]) -> dict[str, Any]:
        action = params.get("action")
        if action == "list":
            query, kind, limit = process_query(params.get("process")), params.get("kind"), params.get("limit", 20)
            if kind is not None and kind not in KINDS:
                raise RpcError("invalidParams", f"'kind' must be one of {', '.join(KINDS)}")
            if type(limit) is not int or not 1 <= limit <= LIST_LIMIT:
                raise RpcError("invalidParams", f"'limit' must be from 1 to {LIST_LIMIT}")
            process = await self.process(query) if query else None
            kinds = {kind} if kind else set(KINDS) - {"other"}
            records = await self.records(process, kinds, limit + 1)
            return {"reports": records[:limit], "hasMore": len(records) > limit}
        if action not in {"read", "save"}:
            raise RpcError("invalidParams", "Unknown crash report action")
        identifier = params.get("id")
        if not isinstance(identifier, str) or not identifier:
            raise RpcError("invalidParams", "Pass a report id from the list")
        record, data = await self.contents(identifier)
        if action == "save":
            await asyncio.to_thread(_save, params.get("path"), data)
            return {"report": record, "size": len(data)}
        # Naming frames loads symbols from Xcode's device support files, which can take a while.
        return {"report": record, **_limited(await asyncio.to_thread(self.render, record, data))}


# MARK: Apple reports

_ANSI = re.compile(r"\x1b\[[0-9;]*m")
_IPS_NAME = re.compile(r"(?:Retired/)?[^/.\x00][^/\x00]*\.ips(?:\.\w+)*")
_IPS_DATE = re.compile(r"-(\d{4}-\d{2}-\d{2}-\d{6}(?:\.\d+)?)\.ips")


def _header(line: bytes) -> dict[str, Any]:
    try:
        header = json.loads(line)
    except ValueError:
        return {}
    return header if isinstance(header, dict) else {}


def _timestamp(value: Any) -> Optional[float]:
    try:
        return datetime.strptime(value, "%Y-%m-%d %H:%M:%S.%f %z").timestamp()
    except (TypeError, ValueError):
        return None


def ips_record(name: str, header: dict[str, Any]) -> Record:
    # A simulated crash is a fault the process survived.
    kind = "other" if header.get("is_simulated") else BUG_KINDS.get(str(header.get("bug_type")), "other")
    record = {"id": name, "kind": kind}
    version, build = header.get("app_version"), header.get("build_version")
    optional = {
        "timestamp": _timestamp(header.get("timestamp")),
        "process": header.get("app_name") or header.get("name"),
        "bundleID": header.get("bundleID"),
        "version": f"{version} ({build})" if version and build else version,
    }
    record.update({key: value for key, value in optional.items() if value})
    return record


def _body(data: bytes) -> dict[str, Any]:
    return _header(data.partition(b"\n")[2])


def killed_processes(body: dict[str, Any]) -> list[dict[str, Any]]:
    """The processes a memory report says were ended, as opposed to merely running."""
    return [process for process in body.get("processes") or [] if isinstance(process, dict) and process.get("reason")]


def render_memory_report(body: dict[str, Any]) -> str:
    page = (body.get("memoryStatus") or {}).get("pageSize") or 16384

    def row(process: dict[str, Any]) -> str:
        fields = [f"{process.get('name', '?')} (pid {process.get('pid', '?')})",
                  f"{(process.get('rpages') or 0) * page / (1 << 20):.1f} MB",
                  "/".join(process.get("states") or [])]
        if process.get("reason"):
            fields.append(f"killed: {process['reason']}")
        return "  " + ", ".join(field for field in fields if field)

    processes = [process for process in body.get("processes") or [] if isinstance(process, dict)]
    largest = sorted(processes, key=lambda process: process.get("rpages") or 0, reverse=True)[:LARGEST_PROCESSES]
    lines = ["The system ran low on memory and ended processes.",
             f"Device: {body.get('product', '?')}, {body.get('build', '?')}",
             f"Largest process: {body.get('largestProcess', '?')}", "", "Killed:",
             *(row(process) for process in killed_processes(body)), "",
             f"Largest of {len(processes)} processes:", *(row(process) for process in largest)]
    return "\n".join(lines)


def render_ips(name: str, record: Record, data: bytes) -> str:
    text = data.decode("utf-8", errors="replace")
    if record["kind"] == "memory" and (body := _body(data)).get("processes"):
        return render_memory_report(body)
    try:
        report = get_crash_report_from_buf(text, filename=name)
        # Reports of a type pycrashreport does not know render as their filename only.
        if type(report) is not CrashReportBase:
            rendered = _ANSI.sub("", str(report))
            # The first lines repeat the incident identifier, time and filename.
            return rendered.partition("\n\n")[2].strip() or text
    except Exception:
        # Report formats change with every iOS version; the raw text still helps.
        pass
    return text


class IPSReports(CrashReports):
    def __init__(self) -> None:
        # Reports never change once written, so each is read once. None: another device's.
        self._records: dict[str, Optional[Record]] = {}
        self._killed: dict[str, list[str]] = {}
        self._lock = asyncio.Lock()

    @asynccontextmanager
    async def files(self) -> AsyncGenerator[Any, None]:
        """An object with async ``names()``, ``head(name)`` and ``data(name)``."""
        raise NotImplementedError
        yield

    def belongs(self, data: bytes) -> bool:
        return True

    async def _record(self, files: Any, name: str) -> Optional[Record]:
        if name not in self._records:
            record = ips_record(name, _header((await files.head(name)).partition(b"\n")[0]))
            if record["kind"] == "memory":
                killed = killed_processes(_body(await files.data(name)))
                self._killed[name] = list(dict.fromkeys(str(process.get("name")) for process in killed))
            self._records[name] = record
        return self._records[name]

    async def records(self, process, kinds, count):
        matches: list[Record] = []
        async with self._lock, self.files() as files:
            names = [name for name in await files.names() if _IPS_NAME.fullmatch(name)]
            names.sort(key=lambda name: found.group(1) if (found := _IPS_DATE.search(name)) else "", reverse=True)
            for name in names[:SCAN_LIMIT]:
                try:
                    record = await self._record(files, name)
                except (AfcFileNotFoundError, FileNotFoundError):
                    continue
                if record is None or record["kind"] not in kinds:
                    continue
                killed = self._killed.get(name, [])
                if process:
                    killed = [ended for ended in killed if process.matches_name(ended)]
                    if not (killed or process.matches_bundle(record.get("bundleID"))
                            or process.matches_name(record.get("process"))):
                        continue
                matches.append({**record, "killed": killed[:KILLED_NAMES]} if killed else record)
                if len(matches) == count:
                    break
        return matches

    async def contents(self, identifier):
        if not _IPS_NAME.fullmatch(identifier) or ".." in identifier.split("/"):
            raise RpcError("invalidParams", "Pass a report id from the list")
        async with self._lock, self.files() as files:
            try:
                data = await files.data(identifier)
            except (AfcFileNotFoundError, FileNotFoundError):
                raise RpcError("reportNotFound", "This report is no longer on the device. List the reports again.") from None
        if not self.belongs(data):
            raise RpcError("reportNotFound", "This report belongs to another device")
        return ips_record(identifier, _header(data.partition(b"\n")[0])), data

    def render(self, record, data):
        return render_ips(record["id"], record, data)


class IOSCrashReports(IPSReports):
    def __init__(self, rsd: Any) -> None:
        super().__init__()
        self.rsd = rsd

    async def process(self, query):
        return await ios_process(self.rsd, query)

    @asynccontextmanager
    async def files(self):
        async with CrashReportsManager(self.rsd) as manager:
            yield _DeviceFiles(manager)


class _DeviceFiles:
    def __init__(self, manager: CrashReportsManager) -> None:
        self.manager = manager

    async def names(self) -> list[str]:
        names = [name.lstrip("/") for name in await self.manager.ls("/", 1)]
        if "Retired" in names:
            names += [f"Retired/{posixpath.basename(name)}" for name in await self.manager.ls("/Retired", 1)]
        return names

    async def head(self, name: str) -> bytes:
        afc = self.manager.afc
        handle = await afc.fopen("/" + name, "r")
        try:
            return await afc.fread(handle, HEADER_BYTES)
        finally:
            await afc.fclose(handle)

    async def data(self, name: str) -> bytes:
        return await self.manager.afc.get_file_contents("/" + name)


class SimulatorCrashReports(IPSReports):
    """A simulator's crashes are written by this Mac's reporter; the coalition names the simulator."""

    directory = Path.home() / "Library/Logs/DiagnosticReports"

    def __init__(self, identifier: str) -> None:
        super().__init__()
        self.identifier = identifier

    async def process(self, query):
        return await simulator_process(self.identifier, query)

    def belongs(self, data):
        return self.identifier.upper().encode() in data.upper()

    @asynccontextmanager
    async def files(self):
        yield _MacFiles(self.directory)

    async def _record(self, files, name):
        if name not in self._records and not self.belongs(await files.data(name)):
            self._records[name] = None
        return await super()._record(files, name)


class _MacFiles:
    def __init__(self, directory: Path) -> None:
        self.directory = directory

    async def names(self) -> list[str]:
        def listed() -> list[str]:
            found = []
            for folder in ("", "Retired"):
                try:
                    entries = os.listdir(self.directory / folder)
                except OSError:
                    continue
                found += [posixpath.join(folder, entry) for entry in entries]
            return found
        return await asyncio.to_thread(listed)

    async def data(self, name: str) -> bytes:
        return await asyncio.to_thread((self.directory / name).read_bytes)

    head = data


# MARK: Android

# Keeps the transfer small: a full dump holds every thread of every ANR.
ANDROID_LIST = (r"date +%z; dumpsys dropbox --print 2>/dev/null | "
                r"grep -aE '^([0-9]{4}(-[0-9]{2}){2} [0-9:]{8} [A-Za-z_]+ \(|(Process|Package): )'; true")
_DROPBOX_ENTRY = re.compile(r"(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}) (\w+) \(")
_DROPBOX_TAG = re.compile(r"(?:data_app|system_app|system_server)_(crash|native_crash|anr|watchdog)")
_DROPBOX_ID = re.compile(r"(\w+)@(\d{4}-\d{2}-\d{2}) (\d{2}:\d{2}:\d{2})")
_BUFFER_ID = re.compile(r"logcat@(\d+\.\d+)-(\d+)")
_BUFFER_PROCESS = re.compile(r"Process: ([^\s,]+)|>>> (\S+) <<<")


def dropbox_records(output: str) -> list[Record]:
    zone, _, listing = output.partition("\n")
    records: list[Record] = []
    current: Optional[Record] = None
    for line in listing.splitlines():
        if entry := _DROPBOX_ENTRY.match(line):
            current = None
            if tag := _DROPBOX_TAG.fullmatch(entry.group(2)):
                current = {"id": f"{entry.group(2)}@{entry.group(1)}",
                           "kind": "crash" if tag.group(1).endswith("crash") else "hang"}
                try:
                    current["timestamp"] = datetime.strptime(f"{entry.group(1)} {zone.strip()}",
                                                             "%Y-%m-%d %H:%M:%S %z").timestamp()
                except ValueError:
                    pass
                records.append(current)
        elif current is not None:
            key, _, value = line.partition(": ")
            if key == "Process":
                current.setdefault("process", value.strip())
            elif key == "Package":
                # ``com.example v42 (1.2.0)``
                package, _, version = value.strip().partition(" ")
                current.setdefault("bundleID", package)
                if version:
                    current.setdefault("version", version.removeprefix("v"))
    records.reverse()
    return records


def buffer_reports(output: str) -> list[tuple[Record, str]]:
    """Crashes in ``logcat -b crash``: one block of lines per process, from its first line on."""
    reports: list[tuple[Record, list[str]]] = []
    current = None
    for line in output.splitlines():
        entry = android_entry(line)
        if entry is None:
            continue
        source, message = (entry["pid"], entry["category"]), entry["message"]
        if source != current or message.startswith(("FATAL EXCEPTION", "*** *** ***")):
            current = source
            reports.append(({"id": f"logcat@{entry['timestamp']:.3f}-{entry['pid']}", "kind": "crash",
                             "timestamp": entry["timestamp"]}, []))
        record, lines = reports[-1]
        lines.append(message)
        if "process" not in record and (process := _BUFFER_PROCESS.search(message)):
            record["process"] = process.group(1) or process.group(2)
    return [(record, "\n".join(lines)) for record, lines in reversed(reports)]


class AndroidCrashReports(CrashReports):
    def __init__(self, android: Any, serial: str) -> None:
        self.android = android
        self.serial = serial

    async def _shell(self, command: str) -> str:
        return await self.android.command("-s", self.serial, "shell", command, timeout=20)

    async def process(self, query):
        return ProcessFilter(query)

    async def _buffer(self) -> list[tuple[Record, str]]:
        return buffer_reports(await self._shell("logcat -b crash -d -v epoch,uid"))

    async def records(self, process, kinds, count):
        records = dropbox_records(await self._shell(ANDROID_LIST))
        if not records:
            records = [record for record, _ in await self._buffer()]
        # ``com.example:remote`` is a second process of the same app.
        return [record for record in records if record["kind"] in kinds and (process is None or process.query in (
            record.get("bundleID"), record.get("process"), record.get("process", "").partition(":")[0]))][:count]

    async def contents(self, identifier):
        if entry := _DROPBOX_ID.fullmatch(identifier):
            tag, date, time = entry.groups()
            output = await self._shell(f"date +%z; dumpsys dropbox --print {date} {time} {tag}")
            zone, _, dump = output.partition("\n")
            _, separator, text = dump.partition("=" * 40 + "\n")
            if separator and (records := dropbox_records(f"{zone}\n{text}")):
                return records[0], text.partition("\n")[2].strip().encode()
        elif _BUFFER_ID.fullmatch(identifier):
            for record, text in await self._buffer():
                if record["id"] == identifier:
                    return record, text.encode()
        else:
            raise RpcError("invalidParams", "Pass a report id from the list")
        raise RpcError("reportNotFound", "This report is no longer on the device. List the reports again.")
