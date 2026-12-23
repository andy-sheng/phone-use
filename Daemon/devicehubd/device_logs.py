"""Live device logs, buffered between reads.

A session starts reading when it is opened, so an agent can act on the device and then read what
was logged meanwhile. iOS sends its unified log over the device tunnel, Android runs ``logcat`` and
a simulator ``log stream``. Nothing logged before the start is included.
"""

import asyncio
import contextlib
import json
import logging
import re
import uuid
from collections import deque
from collections.abc import AsyncGenerator, Callable
from datetime import datetime
from itertools import islice
from typing import Any, Optional

from pymobiledevice3.services.os_trace import (
    OS_TRACE_RELAY_STREAM_FLAGS_DEFAULT,
    OsActivityStreamFlag,
    OsTraceService,
)

from devicehubd import android_sandbox
from devicehubd.process_filter import ProcessFilter, ios_process, process_query, simulator_process
from devicehubd.protocol import RpcError
from devicehubd.simulator import find_xcrun

logger = logging.getLogger(__name__)

# Least to most severe. Android alone has warnings, and it has no notices.
LEVELS = ("debug", "info", "notice", "warning", "error", "fault")
MAX_SESSIONS = 4
MAX_ENTRIES = 20_000
MAX_CHARACTERS = 8 * 1024 * 1024
MESSAGE_LIMIT = 4096
REPLY_CHARACTERS = 64 * 1024
READ_LIMIT = 500
# An agent that stopped reading must not keep a device streaming.
IDLE_TIMEOUT = 600.0
START_TIMEOUT = 20.0
LINE_LIMIT = 4 * 1024 * 1024

Entry = dict[str, Any]
# Yields None once the stream is established, then entries.
Stream = AsyncGenerator[Optional[Entry], None]


def _level(value: Any, default: Optional[str]) -> Optional[str]:
    if value is None:
        return default
    if value not in LEVELS:
        raise RpcError("invalidParams", f"'level' must be one of {', '.join(LEVELS)}")
    return value


class LogSession:
    def __init__(self, stream: Stream, on_idle: Callable[["LogSession"], None]) -> None:
        self.id = str(uuid.uuid4())
        self.sequence = 0
        self.error: Optional[str] = None
        self._stream = stream
        self._entries: deque[Entry] = deque()
        self._characters = 0
        self._on_idle = on_idle
        self._idle: Optional[asyncio.TimerHandle] = None
        self._ready: asyncio.Future[None] = asyncio.get_running_loop().create_future()
        self._task = asyncio.create_task(self._pump())

    @property
    def running(self) -> bool:
        return not self._task.done()

    async def start(self) -> None:
        async with asyncio.timeout(START_TIMEOUT):
            await self._ready
        self._touch()

    def _touch(self) -> None:
        if self._idle is not None:
            self._idle.cancel()
        self._idle = asyncio.get_running_loop().call_later(IDLE_TIMEOUT, self._on_idle, self)

    async def _pump(self) -> None:
        try:
            async with contextlib.aclosing(self._stream) as stream:
                async for entry in stream:
                    if not self._ready.done():
                        self._ready.set_result(None)
                    if entry is not None:
                        self.append(entry)
            self.error = "The device ended the log stream"
        except Exception as error:
            self.error = str(error) or type(error).__name__
            if not self._ready.done():
                self._ready.set_exception(error)
                return
            logger.info("log stream ended: %r", error)
        if not self._ready.done():
            self._ready.set_exception(RpcError("logsUnavailable", self.error))

    def append(self, entry: Entry) -> None:
        message = entry["message"]
        if len(message) > MESSAGE_LIMIT:
            entry["message"] = message[:MESSAGE_LIMIT] + "…"
        self.sequence += 1
        entry["cursor"] = self.sequence
        self._entries.append(entry)
        self._characters += len(entry["message"])
        while len(self._entries) > MAX_ENTRIES or self._characters > MAX_CHARACTERS:
            self._characters -= len(self._entries.popleft()["message"])

    def read(self, params: dict[str, Any]) -> dict[str, Any]:
        after, limit = params.get("after", 0), params.get("limit", 100)
        if type(after) is not int or not 0 <= after <= self.sequence:
            raise RpcError("invalidParams", "Use zero or a cursor returned by this log session")
        if type(limit) is not int or not 1 <= limit <= READ_LIMIT:
            raise RpcError("invalidParams", f"'limit' must be from 1 to {READ_LIMIT}")
        minimum = LEVELS.index(_level(params.get("level"), LEVELS[0]))
        contains = params.get("contains")
        if contains is not None and not isinstance(contains, str):
            raise RpcError("invalidParams", "'contains' must be text")
        needle = (contains or "").lower()
        self._touch()
        evicted = self.sequence - len(self._entries)
        rows: list[Entry] = []
        size, cursor, more = 0, max(after, evicted), False
        for entry in islice(self._entries, cursor - evicted, None):
            if LEVELS.index(entry["level"]) >= minimum and (not needle or any(
                    needle in entry[key].lower() for key in ("message", "process", "subsystem", "category")
                    if entry.get(key))):
                if len(rows) == limit or (rows and size + len(entry["message"]) > REPLY_CHARACTERS):
                    more = True
                    break
                rows.append(entry)
                size += len(entry["message"])
            cursor = entry["cursor"]
        reply = {"entries": rows, "nextCursor": cursor, "hasMore": more, "dropped": max(0, evicted - after),
                 "running": self.running}
        if self.error:
            reply["error"] = self.error
        return reply

    async def close(self) -> None:
        if self._idle is not None:
            self._idle.cancel()
        self._task.cancel()
        await asyncio.gather(self._task, return_exceptions=True)


class DeviceLogs:
    """The log sessions of one device. ``source`` resolves a process name and opens a stream."""

    def __init__(self, source: Any) -> None:
        self.source = source
        self.sessions: dict[str, LogSession] = {}
        self._closing: set[asyncio.Task[None]] = set()

    async def command(self, params: dict[str, Any]) -> dict[str, Any]:
        action = params.get("action")
        if action == "start":
            return await self._start(params)
        if action not in {"read", "stop"}:
            raise RpcError("invalidParams", "Unknown log action")
        session = self.sessions.get(params.get("sessionID"))
        if session is None:
            raise RpcError("unknownLogSession", "This log session has ended. Sessions end when the device disconnects "
                           f"or after {IDLE_TIMEOUT / 60:.0f} minutes without a read. Start a new one.")
        if action == "read":
            return session.read(params)
        del self.sessions[session.id]
        await session.close()
        return {}

    async def _start(self, params: dict[str, Any]) -> dict[str, Any]:
        query = process_query(params.get("process"))
        level = _level(params.get("level"), self.source.default_level)
        if len(self.sessions) >= MAX_SESSIONS:
            ended = next((key for key, session in self.sessions.items() if not session.running), None)
            if ended is None:
                raise RpcError("tooManyLogSessions", f"{MAX_SESSIONS} log sessions are already open on this device. "
                               "Stop one first.")
            await self.sessions.pop(ended).close()
        process = await self.source.process(query) if query else None
        session = LogSession(self.source.stream(process, level), self._expire)
        self.sessions[session.id] = session
        try:
            await session.start()
        except BaseException as error:
            self.sessions.pop(session.id, None)
            await session.close()
            if isinstance(error, TimeoutError):
                raise RpcError("timeout", "The device did not start its log stream in time") from None
            raise
        reply = {"sessionID": session.id, "level": level}
        if process:
            # Without an app of that name, only a process called exactly this is logged.
            reply.update(process=process.name, isApp=process.app is not None)
        return reply

    def _expire(self, session: LogSession) -> None:
        if self.sessions.pop(session.id, None) is not None:
            logger.info("log session stopped after %.0fs without reads", IDLE_TIMEOUT)
            task = asyncio.create_task(session.close())
            self._closing.add(task)
            task.add_done_callback(self._closing.discard)

    async def close(self) -> None:
        sessions, self.sessions = list(self.sessions.values()), {}
        await asyncio.gather(*(session.close() for session in sessions), *self._closing)


# MARK: iOS

class IOSLogSource:
    # Asking for debug or info makes every process on the device emit both, about three times as much.
    default_level = "notice"

    def __init__(self, rsd: Any) -> None:
        self.rsd = rsd

    async def process(self, query: str) -> ProcessFilter:
        return await ios_process(self.rsd, query)

    async def stream(self, process: Optional[ProcessFilter], level: str) -> Stream:
        flags = OS_TRACE_RELAY_STREAM_FLAGS_DEFAULT
        minimum = LEVELS.index(level)
        if minimum >= LEVELS.index("notice"):
            flags &= ~OsActivityStreamFlag.DEBUG
        async with OsTraceService(self.rsd) as service:
            entries = service.syslog(stream_flags=flags)
            async with contextlib.aclosing(entries):
                # The device takes a pid, not a name. Filtering here keeps a relaunched app's first lines.
                async for item in entries:
                    yield None  # Any line shows that the stream is live.
                    if process is None or process.matches_path(item.filename):
                        entry = ios_entry(item)
                        if LEVELS.index(entry["level"]) >= minimum:
                            yield entry


def ios_entry(item: Any) -> Entry:
    level = item.level.name.lower()
    entry = {"timestamp": item.timestamp.timestamp(), "level": level if level in LEVELS else "notice",
             "process": item.filename.rsplit("/", 1)[-1], "pid": item.pid, "message": item.message}
    if item.label:
        entry.update(subsystem=item.label.subsystem, category=item.label.category)
    return entry


# MARK: Subprocess streams

async def _lines(*arguments: str) -> AsyncGenerator[str, None]:
    """Lines a command prints until it exits, which is an error for a live stream."""
    process = await asyncio.create_subprocess_exec(
        *arguments, stdin=asyncio.subprocess.DEVNULL, stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.PIPE, limit=LINE_LIMIT)
    assert process.stdout is not None and process.stderr is not None
    # Drained so a chatty command cannot block on a full pipe; the end explains a failure.
    errors: deque[bytes] = deque(maxlen=20)

    async def drain() -> None:
        while chunk := await process.stderr.read(4096):
            errors.append(chunk)

    draining = asyncio.create_task(drain())
    try:
        while True:
            try:
                line = await process.stdout.readline()
            except ValueError:
                continue  # Longer than LINE_LIMIT; readline already discarded it.
            if not line:
                break
            yield line.decode("utf-8", errors="replace").rstrip("\r\n")
        await draining
        detail = b"".join(errors).decode("utf-8", errors="replace").strip().splitlines()
        raise RpcError("logsUnavailable", detail[-1] if detail else "The log command exited")
    finally:
        draining.cancel()
        if process.returncode is None:
            with contextlib.suppress(ProcessLookupError):
                process.terminate()
            try:
                await asyncio.wait_for(process.wait(), 2)
            except TimeoutError:
                process.kill()
                await process.wait()


# MARK: Android

ANDROID_LEVELS = {"V": "debug", "D": "debug", "I": "info", "W": "warning", "E": "error", "F": "fault"}
ANDROID_PRIORITIES = {"debug": "V", "info": "I", "notice": "W", "warning": "W", "error": "E", "fault": "F"}
# `logcat -v epoch,uid`: time, uid, pid, tid, priority, tag, message.
_LOGCAT = re.compile(r"\s*(\d+\.\d+)\s+(\S+)\s+(\d+)\s+(\d+)\s+([VDIWEF])\s(.*?)\s*:(?: (.*))?$")


def android_entry(line: str, uid: Optional[str] = None, process: Optional[str] = None) -> Optional[Entry]:
    match = _LOGCAT.match(line)
    if match is None or (uid is not None and match.group(2) != uid):
        return None
    entry = {"timestamp": float(match.group(1)), "level": ANDROID_LEVELS[match.group(5)], "pid": int(match.group(3)),
             "category": match.group(6), "message": match.group(7) or ""}
    if process:
        entry["process"] = process
    return entry


class AndroidLogSource:
    default_level = "debug"

    def __init__(self, android: Any, serial: str) -> None:
        self.android = android
        self.serial = serial

    async def process(self, query: str) -> ProcessFilter:
        await self._uid(query)
        return ProcessFilter(query, app=query)

    async def _uid(self, package: str) -> str:
        """The app's uid covers all of its processes and stays the same when it restarts. Parts of the
        system, such as Settings, share theirs with other system processes."""
        if android_sandbox.PACKAGE.fullmatch(package):
            user = await android_sandbox.current_user(self.android, self.serial)
            output = await self.android.command("-s", self.serial, "shell", "pm", "list", "packages", "-U",
                                                "--user", user, package)
            for row in output.splitlines():
                name, _, uid = row.strip().removeprefix("package:").partition(" uid:")
                if name == package and uid.isdigit():
                    return uid
        raise RpcError("invalidParams", f"No installed package is named {package}. Use one from the app list, "
                       "or read the whole device's log")

    async def stream(self, process: Optional[ProcessFilter], level: str) -> Stream:
        uid = await self._uid(process.query) if process else None
        # Starting from the device's own clock loses nothing while logcat itself starts.
        now = re.match(r"(\d+)(?:\.(\d{3}))?", await self.android.command("-s", self.serial, "shell", "date", "+%s.%N"))
        if now is None:
            raise RpcError("logsUnavailable", "Cannot read the Android device's clock")
        yield None
        lines = _lines(self.android.adb_path, "-s", self.serial, "logcat", "-b", "main,system,crash",
                       "-v", "epoch,uid", "-T", f"{now.group(1)}.{now.group(2) or '000'}",
                       f"*:{ANDROID_PRIORITIES[level]}")
        # Below 10000 are the system's shared uids, where the package cannot be told from the line.
        name = process.query if process and uid and int(uid) % 100_000 >= 10_000 else None
        async with contextlib.aclosing(lines):
            async for line in lines:
                if entry := android_entry(line, uid, name):
                    yield entry


# MARK: Simulator

class SimulatorLogSource:
    default_level = "notice"

    def __init__(self, identifier: str) -> None:
        self.identifier = identifier

    async def process(self, query: str) -> ProcessFilter:
        return await simulator_process(self.identifier, query)

    async def stream(self, process: Optional[ProcessFilter], level: str) -> Stream:
        minimum = LEVELS.index(level)
        arguments = [find_xcrun() or "xcrun", "simctl", "spawn", self.identifier, "log", "stream",
                     "--style", "ndjson", "--type", "log"]
        if level in {"debug", "info"}:
            arguments += ["--level", level]
        if process:
            arguments += ["--predicate", f'processImagePath CONTAINS "/{process.app}/"' if process.app
                          else f'process ==[c] "{process.query}"']
        lines = _lines(*arguments)
        async with contextlib.aclosing(lines):
            async for line in lines:
                if line.startswith("Filtering the log data"):
                    yield None  # Printed once the stream is attached.
                elif (entry := simulator_entry(line)) and LEVELS.index(entry["level"]) >= minimum:
                    yield entry


def simulator_entry(line: str) -> Optional[Entry]:
    try:
        row = json.loads(line)
        level = {"Default": "notice"}.get(row["messageType"], row["messageType"].lower())
        entry = {"timestamp": datetime.strptime(row["timestamp"], "%Y-%m-%d %H:%M:%S.%f%z").timestamp(),
                 "level": level if level in LEVELS else "notice", "pid": row["processID"],
                 "process": row["processImagePath"].rsplit("/", 1)[-1], "message": row["eventMessage"] or ""}
    except (ValueError, KeyError, TypeError, AttributeError):
        return None
    if row.get("subsystem"):
        entry.update(subsystem=row["subsystem"], category=row.get("category") or "")
    return entry
