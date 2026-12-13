"""Chrome and WebView DevTools targets on one Android device through ADB.

Each inspectable Chromium process listens on an abstract Unix socket named
``*_devtools_remote*``. ADB forwards it to a loopback port, where the DevTools
HTTP handler lists targets and upgrades each one to a Chrome DevTools Protocol
WebSocket. Chromium accepts several clients per target, so the panel and every
MCP session use their own connection and never renumber each other's messages.
"""

import asyncio
import base64
import contextlib
import hashlib
import json
import logging
import os
import re
import struct
import tempfile
import uuid
from dataclasses import dataclass
from pathlib import Path

from devicehubd.protocol import RpcError
from devicehubd.web_buffers import InspectorBuffers, display_text, evaluation_output

logger = logging.getLogger(__name__)

SOCKET = re.compile(r"@([\w.\-]*devtools_remote[\w.\-]*)\s*$")
GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
FRONTEND_HOST = "chrome-devtools-frontend.appspot.com"
REFERENCE = "https://chromedevtools.github.io/devtools-protocol/"
ENABLE_HINT = ("Open Chrome on the device, or an app whose WebView enables "
               "WebView.setWebContentsDebuggingEnabled(true), then list pages again.")
KINDS = {"page": "page", "webview": "page", "iframe": "page", "background_page": "page", "app": "page",
         "service_worker": "service-worker", "worker": "worker", "shared_worker": "worker"}
CONSOLE_LEVELS = {"warning": "warning", "error": "error", "assert": "error", "debug": "debug", "info": "info"}
MESSAGE_LIMIT = 256 << 20
SESSION_ACTIONS = ("send", "evaluate", "events", "logs", "data", "detach")


def socket_names(proc_net_unix):
    return sorted({match[1] for line in proc_net_unix.splitlines() if (match := SOCKET.search(line))})


def _mask(data, key):
    if not data:
        return data
    repeated = (key * (len(data) // 4 + 1))[:len(data)]
    return (int.from_bytes(data, "big") ^ int.from_bytes(repeated, "big")).to_bytes(len(data), "big")


def _headers(head):
    status, *lines = head.decode("latin-1").split("\r\n")
    fields = {name.strip().lower(): value.strip() for name, _, value in (line.partition(":") for line in lines if line)}
    parts = status.split()
    return (int(parts[1]) if len(parts) > 1 and parts[1].isdigit() else 0), fields


class WebSocket:
    """A minimal RFC 6455 client for one loopback CDP connection."""

    def __init__(self, reader, writer):
        self.reader, self.writer = reader, writer
        self.send_lock = asyncio.Lock()

    @classmethod
    async def connect(cls, port, path):
        reader, writer = await asyncio.open_connection("127.0.0.1", port, limit=1 << 20)
        try:
            key = base64.b64encode(os.urandom(16)).decode()
            # Chromium rejects DNS names in Host and any Origin it was not told to allow.
            writer.write((f"GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nUpgrade: websocket\r\n"
                          f"Connection: Upgrade\r\nSec-WebSocket-Key: {key}\r\n"
                          "Sec-WebSocket-Version: 13\r\n\r\n").encode())
            await writer.drain()
            status, fields = _headers(await reader.readuntil(b"\r\n\r\n"))
            accept = base64.b64encode(hashlib.sha1((key + GUID).encode()).digest()).decode()
            if status != 101 or fields.get("sec-websocket-accept") != accept:
                raise ConnectionError(f"DevTools refused the WebSocket upgrade (HTTP {status}).")
        except BaseException:
            writer.close()
            raise
        return cls(reader, writer)

    async def _frame(self, opcode, payload):
        length = len(payload)
        if length < 126:
            header = struct.pack("!BB", 0x80 | opcode, 0x80 | length)
        elif length < 1 << 16:
            header = struct.pack("!BBH", 0x80 | opcode, 0x80 | 126, length)
        else:
            header = struct.pack("!BBQ", 0x80 | opcode, 0x80 | 127, length)
        key = os.urandom(4)
        async with self.send_lock:
            self.writer.write(header + key + _mask(payload, key))
            await self.writer.drain()

    async def send(self, text):
        await self._frame(0x1, text.encode())

    async def receive(self):
        """The next text message, or None once the target closes the connection."""
        parts, size = [], 0
        try:
            while True:
                first, second = await self.reader.readexactly(2)
                opcode, length = first & 0x0F, second & 0x7F
                if length == 126:
                    length = struct.unpack("!H", await self.reader.readexactly(2))[0]
                elif length == 127:
                    length = struct.unpack("!Q", await self.reader.readexactly(8))[0]
                key = await self.reader.readexactly(4) if second & 0x80 else None
                size += length
                if size > MESSAGE_LIMIT:
                    raise ConnectionError("DevTools message exceeds 256 MiB.")
                payload = await self.reader.readexactly(length)
                if key:
                    payload = _mask(payload, key)
                if opcode == 0x8:
                    return None
                if opcode == 0x9:
                    await self._frame(0xA, payload)
                    continue
                if opcode == 0xA:
                    continue
                parts.append(payload)
                if first & 0x80:
                    return b"".join(parts).decode("utf-8", "replace")
        except (asyncio.IncompleteReadError, ConnectionError, OSError):
            return None

    def close(self):
        self.writer.close()


async def http_json(port, path):
    async with asyncio.timeout(4):
        reader, writer = await asyncio.open_connection("127.0.0.1", port, limit=1 << 20)
        try:
            writer.write(f"GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n".encode())
            await writer.drain()
            status, fields = _headers(await reader.readuntil(b"\r\n\r\n"))
            length = fields.get("content-length")
            body = await (reader.readexactly(int(length)) if length and length.isdigit() else reader.read())
        finally:
            writer.close()
    if status != 200:
        raise ConnectionError(f"DevTools HTTP {status} for {path}")
    return json.loads(body)


@dataclass(frozen=True)
class Target:
    page_id: str
    socket: str
    kind: str
    title: str
    url: str
    bundle_id: str
    path: str

    def row(self, attached_here):
        return {"page_id": self.page_id, "bundle_id": self.bundle_id, "kind": self.kind,
                "title": display_text(self.title, 512), "url": display_text(self.url, 2048),
                # Chromium serves several DevTools clients per target.
                "attached": False, "attached_here": attached_here}

    def frontend_url(self):
        # The panel hosts DevTools in WKWebView. Recent Chromium frontends load there but
        # render an empty Elements tree, so use the revision the iOS panel already runs.
        # CDP stays compatible across these versions; the device revision is not used.
        from pymobiledevice3.services.web_protocol.cdp_server import DEVTOOLS_FRONTEND_REV
        entry = "worker_app.html" if self.kind in ("worker", "service-worker") else "inspector.html"
        return f"https://{FRONTEND_HOST}/serve_rev/@{DEVTOOLS_FRONTEND_REV}/{entry}"


def _remote_text(remote):
    if "value" in remote:
        value = remote["value"]
        return value if isinstance(value, str) else json.dumps(value, ensure_ascii=False)
    return remote.get("unserializableValue") or remote.get("description") or remote.get("type", "")


def _position(value):
    # CDP positions are zero-based; WebKit's console and the DevTools UI show one-based ones.
    return value + 1 if type(value) is int else None


class CdpSession(InspectorBuffers):
    """One agent's CDP connection with replies routed to callers by id."""

    def __init__(self, target, socket):
        super().__init__()
        self.target, self.socket = target, socket
        self.serial = 0
        self.pending = {}
        self.enabled = set()
        self.reader = asyncio.create_task(self._read())

    @property
    def live(self):
        return not self.reader.done()

    async def _read(self):
        try:
            while (text := await self.socket.receive()) is not None:
                try:
                    message = json.loads(text)
                except ValueError:
                    continue
                if "id" in message:
                    future = self.pending.get(message["id"])
                    if future and not future.done():
                        if "error" in message:
                            error = message["error"]
                            future.set_exception(RpcError("webProtocol", f"{error.get('code', '')} {error.get('message', '')}"))
                        else:
                            future.set_result(message.get("result", {}))
                elif isinstance(message.get("method"), str):
                    params = message.get("params", {})
                    self._record_event(message["method"], params, message.get("sessionId"))
                    self._console(message["method"], params)
        finally:
            for future in self.pending.values():
                if not future.done():
                    future.set_exception(RpcError("invalidSession", "The DevTools target closed."))
            self.socket.close()

    def _console(self, method, params):
        if method == "Runtime.consoleAPICalled":
            frames = (params.get("stackTrace") or {}).get("callFrames") or [{}]
            text = " ".join(display_text(_remote_text(arg), 2048) for arg in params.get("args", [])[:16])
            self._record_console(method, level=CONSOLE_LEVELS.get(params.get("type"), "log"), text=text,
                                 source="console-api", url=frames[0].get("url"), line=_position(frames[0].get("lineNumber")),
                                 column=_position(frames[0].get("columnNumber")), timestamp=params.get("timestamp"))
        elif method == "Runtime.exceptionThrown":
            details = params.get("exceptionDetails", {})
            text = (details.get("exception") or {}).get("description") or details.get("text", "")
            self._record_console(method, level="error", text=text, source="javascript", url=details.get("url"),
                                 line=_position(details.get("lineNumber")), column=_position(details.get("columnNumber")),
                                 timestamp=params.get("timestamp"))
        elif method == "Log.entryAdded":
            entry = params.get("entry", {})
            level = entry.get("level")
            self._record_console(method, level="debug" if level == "verbose" else level, text=entry.get("text", ""),
                                 source=entry.get("source"), url=entry.get("url"), line=_position(entry.get("lineNumber")),
                                 timestamp=entry.get("timestamp"))
        elif method == "Runtime.executionContextsCleared":
            self._record_console(method)

    async def command(self, method, params, session_id=None):
        if not self.live:
            raise RpcError("invalidSession", "The DevTools target closed. List pages and attach again.")
        self.serial += 1
        key = self.serial
        message = {"id": key, "method": method, "params": params}
        if session_id:
            message["sessionId"] = session_id
        future = asyncio.get_running_loop().create_future()
        self.pending[key] = future
        try:
            await self.socket.send(json.dumps(message, separators=(",", ":")))
            return await future
        except (ConnectionError, OSError) as error:
            raise RpcError("invalidSession", "The DevTools target closed. List pages and attach again.") from error
        finally:
            self.pending.pop(key, None)

    async def start(self):
        await self.command("Runtime.enable", {})
        if self.target.kind == "page":
            with contextlib.suppress(RpcError):
                await self.command("Log.enable", {})

    async def send(self, method, arguments, target):
        if not isinstance(method, str) or not re.fullmatch(r"[A-Za-z][A-Za-z0-9]*\.[A-Za-z][A-Za-z0-9]*", method):
            raise RpcError("invalidParams", "Use a Chrome DevTools Domain.command method.")
        if not isinstance(arguments, dict):
            raise RpcError("invalidParams", "Command params must be an object.")
        session_id = None if target in (None, "", "root") else target
        if not isinstance(session_id, (str, type(None))):
            raise RpcError("invalidParams", "Target must be a CDP sessionId.")
        if method.startswith("CSS.") and method != "CSS.enable" and session_id is None and "CSS" not in self.enabled:
            # Chromium's CSS agent rejects queries until DOM and CSS are enabled.
            await self.command("DOM.enable", {})
            await self.command("CSS.enable", {})
            self.enabled.add("CSS")
        return self._pack(await self.command(method, arguments, session_id))

    async def evaluate(self, expression):
        if not isinstance(expression, str) or not expression.strip() or len(expression.encode()) > 8192:
            raise RpcError("invalidParams", "Supply a JavaScript expression of up to 8192 UTF-8 bytes.")
        result = await self.command("Runtime.evaluate", {"expression": expression, "returnByValue": True})
        if details := result.get("exceptionDetails"):
            message = (details.get("exception") or {}).get("description") or details.get("text") or "JavaScript exception"
            raise RpcError("javascriptException", display_text(message, 2048))
        return evaluation_output(result["result"])

    async def close(self):
        self.reader.cancel()
        with contextlib.suppress(asyncio.CancelledError):
            await self.reader


class CdpBridge:
    """Relay one frontend's line-delimited CDP over a private Unix socket."""

    def __init__(self, port, target, release):
        self.port, self.target, self.release = port, target, release
        self.directory = tempfile.TemporaryDirectory(prefix="phoneuse-inspector-", dir="/tmp")
        self.path = str(Path(self.directory.name) / "frontend.sock")
        self.server = self.writer = self.watchdog = None
        self.tasks = []

    async def start(self):
        self.server = await asyncio.start_unix_server(self.serve, self.path, limit=64 << 20)

        async def unclaimed():
            await asyncio.sleep(15)
            if self.writer is None:
                await self.release(self)

        self.watchdog = asyncio.create_task(unclaimed())

    def close(self):
        if self.watchdog and self.watchdog is not asyncio.current_task():
            self.watchdog.cancel()
        for task in self.tasks:
            if task is not asyncio.current_task():
                task.cancel()
        if self.server:
            self.server.close()
        if self.writer:
            self.writer.close()
        self.directory.cleanup()

    async def serve(self, reader, writer):
        if self.writer:
            writer.close()
            return
        self.writer = writer
        self.server.close()
        socket = None
        try:
            async with asyncio.timeout(10):
                socket = await WebSocket.connect(self.port, self.target.path)

            async def from_frontend():
                while line := await reader.readline():
                    await socket.send(line.decode("utf-8", "replace").rstrip("\n"))

            async def to_frontend():
                while (text := await socket.receive()) is not None:
                    # A stalled UI must never hold the device connection open without bound.
                    if writer.transport.get_write_buffer_size() > 64 << 20:
                        writer.transport.abort()
                        return
                    writer.write(text.encode() + b"\n")
                    await writer.drain()

            self.tasks = [asyncio.create_task(from_frontend()), asyncio.create_task(to_frontend())]
            await asyncio.wait(self.tasks, return_when=asyncio.FIRST_COMPLETED)
        except (OSError, ConnectionError, TimeoutError, ValueError) as error:
            logger.warning("android web inspector: panel connection to %s failed: %r", self.target.page_id, error)
        finally:
            for task in self.tasks:
                task.cancel()
            await asyncio.gather(*self.tasks, return_exceptions=True)
            if socket:
                socket.close()
            writer.close()
            await self.release(self)


class AndroidWebInspector:
    def __init__(self, adb, serial):
        self.adb, self.serial = adb, serial
        self.lock = asyncio.Lock()
        self.forwards = {}
        self.targets = {}
        self.sessions = {}
        self.clients = {}
        self.frontends = set()
        self.idle = None
        self.protocols = {}

    async def close(self):
        if self.idle and self.idle is not asyncio.current_task():
            self.idle.cancel()
        self.idle = None
        for frontend in self.frontends:
            frontend.close()
        self.frontends.clear()
        sessions = list(self.sessions.values())
        self.sessions.clear()
        self.clients.clear()
        await asyncio.gather(*(session.close() for session in sessions), return_exceptions=True)
        for name in list(self.forwards):
            await self._unforward(name)

    # MARK: ADB forwarding

    async def _forward(self, name):
        output = await self.adb.command("-s", self.serial, "forward", "tcp:0", f"localabstract:{name}", timeout=5)
        port = int(output.strip())
        self.forwards[name] = port
        return port

    async def _unforward(self, name):
        port = self.forwards.pop(name, None)
        if port is not None:
            with contextlib.suppress(Exception):
                await self.adb.command("-s", self.serial, "forward", "--remove", f"tcp:{port}", timeout=5)

    async def _http(self, name, path):
        if name in self.forwards:
            try:
                return await http_json(self.forwards[name], path)
            except (OSError, ConnectionError, TimeoutError, asyncio.IncompleteReadError):
                # ADB drops forwards when its server restarts; forward the socket again once.
                await self._unforward(name)
        return await http_json(await self._forward(name), path)

    async def _package(self, name, version):
        if package := version.get("Android-Package"):
            return package
        if match := re.fullmatch(r"webview_devtools_remote_(\d+)", name):
            with contextlib.suppress(Exception):
                output = await self.adb.command("-s", self.serial, "shell", "cat", f"/proc/{match[1]}/cmdline", timeout=3)
                if package := output.split("\0")[0].strip():
                    return package
        return "com.android.chrome" if name == "chrome_devtools_remote" else name

    async def _socket_targets(self, name):
        version = await self._http(name, "/json/version")
        listing = await self._http(name, "/json/list")
        package = await self._package(name, version)
        targets = []
        for entry in listing if isinstance(listing, list) else []:
            if not isinstance(entry, dict) or not isinstance(entry.get("id"), str):
                continue
            target_id = entry["id"]
            path = f"/devtools/page/{target_id}"
            if match := re.match(r"wss?://[^/]+(/\S+)$", str(entry.get("webSocketDebuggerUrl", ""))):
                path = match[1]
            targets.append(Target(page_id=f"{name}/{target_id}", socket=name, kind=KINDS.get(entry.get("type"), "other"),
                                  title=str(entry.get("title", "")), url=str(entry.get("url", "")), bundle_id=package,
                                  path=path))
        return targets

    async def _list(self):
        output = await self.adb.command("-s", self.serial, "shell", "cat", "/proc/net/unix", timeout=5)
        names = socket_names(output)
        if not names:
            logger.info("android web inspector: no DevTools sockets on %s", self.serial)
        for name in set(self.forwards) - set(names):
            await self._unforward(name)
        results = await asyncio.gather(*(self._socket_targets(name) for name in names), return_exceptions=True)
        targets = {}
        for name, result in zip(names, results):
            if isinstance(result, asyncio.CancelledError):
                raise result
            if isinstance(result, BaseException):
                logger.warning("android web inspector: cannot list %s on %s: %r", name, self.serial, result)
            else:
                targets.update((target.page_id, target) for target in result)
        self.targets = targets
        return names, targets

    # MARK: Actions

    async def command(self, params):
        action = params.get("action")
        if self.idle:
            self.idle.cancel()
            self.idle = None
        try:
            if action in SESSION_ACTIONS:
                return await self._session_command(action, params)
            try:
                async with asyncio.timeout(15):
                    await self.lock.acquire()
            except TimeoutError as error:
                raise RpcError("inspectorBusy", "Another Web Inspector operation is in progress.") from error
            try:
                async with asyncio.timeout(20):
                    return await self._command(action, params)
            except TimeoutError as error:
                raise RpcError("inspectorTimeout", f"Chrome DevTools did not answer in time. {ENABLE_HINT}") from error
            except (OSError, asyncio.IncompleteReadError, ValueError) as error:
                raise RpcError("inspectorUnavailable", f"Chrome DevTools is unreachable ({error}). {ENABLE_HINT}") from error
            finally:
                self.lock.release()
        finally:
            self._schedule_idle()

    def _schedule_idle(self):
        if self.idle is None and not self.frontends and not any(s.live for s in self.sessions.values()):
            async def expire():
                await asyncio.sleep(60)
                async with self.lock:
                    if not self.frontends and not any(s.live for s in self.sessions.values()):
                        self.idle = None
                        await self.close()
            self.idle = asyncio.create_task(expire())

    async def _command(self, action, params):
        if action == "list":
            _, targets = await self._list()
            attached = {session.target.page_id for session in self.sessions.values() if session.live}
            return {"pages": [target.row(target.page_id in attached) for target in targets.values()]}
        if action == "catalog":
            return await self._catalog(params.get("domain"))
        if action in ("attach", "frontend"):
            key = params.get("page_id")
            if not isinstance(key, str):
                raise RpcError("invalidParams", "A page ID is required.")
            _, targets = await self._list()
            target = targets.get(key)
            if target is None:
                raise RpcError("pageUnavailable", "Page closed or unknown. List the inspectable pages again.")
            if action == "attach":
                return await self._attach(target, params.get("client", "mcp"))
            return await self._frontend(target, params.get("engine", "chrome"))
        raise RpcError("invalidParams", "Unknown Web Inspector action.")

    async def _attach(self, target, client):
        token = self.clients.get((target.page_id, client))
        session = self.sessions.get(token)
        if session is None or not session.live:
            if session is not None:
                del self.sessions[token]
            port = self.forwards.get(target.socket) or await self._forward(target.socket)
            session = CdpSession(target, await WebSocket.connect(port, target.path))
            try:
                await session.start()
            except BaseException:
                await session.close()
                raise
            token = str(uuid.uuid4())
            self.sessions[token] = session
            self.clients[target.page_id, client] = token
        return {"session_id": token, "page_id": target.page_id, "target": "root"}

    async def _frontend(self, target, engine):
        if engine not in ("chrome", "cdp"):
            raise RpcError("unsupported", "Android pages use Chrome DevTools; the WebKit inspector cannot attach.")
        if engine == "chrome" and any(frontend.panel for frontend in self.frontends):
            raise RpcError("inspectorBusy", "The Web Inspector panel is already open.")
        port = self.forwards.get(target.socket) or await self._forward(target.socket)

        async def release(frontend):
            if frontend in self.frontends:
                self.frontends.discard(frontend)
                frontend.close()
                self._schedule_idle()

        frontend = CdpBridge(port, target, release)
        frontend.panel = engine == "chrome"
        self.frontends.add(frontend)
        try:
            await frontend.start()
        except BaseException:
            self.frontends.discard(frontend)
            frontend.close()
            raise
        if engine == "cdp":
            return {"socket": frontend.path}
        return {"socket": frontend.path, "url": target.frontend_url()}

    async def _catalog(self, domain):
        session = next((s for s in self.sessions.values() if s.live), None)
        names = [session.target.socket] if session else (await self._list())[0]
        if not names:
            raise RpcError("pageUnavailable", f"No Chrome or WebView DevTools socket is open. {ENABLE_HINT}")
        name = names[0]
        version = await self._http(name, "/json/version")
        browser = str(version.get("Browser", ""))
        if browser not in self.protocols:
            try:
                protocol = await self._http(name, "/json/protocol")
            except (ConnectionError, ValueError) as error:
                raise RpcError("protocolUnavailable", f"{browser or 'This browser'} does not publish its protocol. "
                               f"See {REFERENCE}; send_web_command still accepts raw commands.") from error
            domains = {}
            for entry in protocol.get("domains", []):
                prefix = entry.get("domain")
                if not isinstance(prefix, str):
                    continue
                domains[prefix] = {
                    "commands": [{"method": f"{prefix}.{c.get('name')}", "params": c.get("parameters", []),
                                  "returns": c.get("returns", [])} for c in entry.get("commands", [])],
                    "events": [{"method": f"{prefix}.{e.get('name')}", "params": e.get("parameters", [])}
                               for e in entry.get("events", [])],
                }
            self.protocols[browser] = domains
        domains = self.protocols[browser]
        result = {"source": f"{name}/json/protocol", "reference": REFERENCE, "device_version": browser}
        if domain:
            if domain not in domains:
                raise RpcError("unknownDomain", "Domain not in this browser's protocol. Raw commands remain available.")
            result.update(domains[domain])
        else:
            result["domains"] = sorted(domains)
        return result

    def _session(self, params):
        session = self.sessions.get(params.get("session_id"))
        if session is None or not session.live:
            raise RpcError("invalidSession", "This session has ended or belongs to another device. List pages and attach again.")
        return session

    async def _session_command(self, action, params):
        if action == "detach":
            token = params.get("session_id")
            session = self.sessions.pop(token, None)
            if session is None:
                raise RpcError("invalidSession", "Unknown or expired Web Inspector session.")
            self.clients = {key: value for key, value in self.clients.items() if value != token}
            await session.close()
            return {"detached": True}
        session = self._session(params)
        if action == "logs":
            return session._logs(params.get("after", 0))
        if action == "events":
            return session._read_events(params)
        if action == "data":
            return session._read_data(params)
        try:
            async with asyncio.timeout(30):
                if action == "evaluate":
                    return await session.evaluate(params.get("expression"))
                return await session.send(params.get("method"), params.get("params", {}), params.get("target"))
        except TimeoutError as error:
            raise RpcError("inspectorTimeout", "No DevTools reply within 30 seconds. The command may have run.") from error
