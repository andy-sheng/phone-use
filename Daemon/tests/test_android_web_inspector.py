import asyncio
import base64
import hashlib
import json
import struct
import unittest
from types import SimpleNamespace
from unittest.mock import AsyncMock, MagicMock

from pymobiledevice3.services.web_protocol.cdp_server import DEVTOOLS_FRONTEND_REV

from devicehubd.android_web_inspector import GUID, AndroidWebInspector, socket_names
from devicehubd.protocol import RpcError
from devicehubd.supervisor import Supervisor

REVISION = "0123456789abcdef0123456789abcdef01234567"
PROC_NET_UNIX = """Num       RefCount Protocol Flags    Type St Inode Path
0000000000000000: 00000002 00000000 00010000 0001 01 1001 @chrome_devtools_remote
0000000000000000: 00000003 00000000 00000000 0001 03 1002 @chrome_devtools_remote
0000000000000000: 00000002 00000000 00010000 0001 01 1003 @webview_devtools_remote_4321
0000000000000000: 00000002 00000000 00010000 0001 01 1004 /dev/socket/zygote
"""


class FakeChromium:
    """One DevTools HTTP handler and its CDP WebSocket targets, as served behind adb forward."""

    def __init__(self, version, targets):
        self.version, self.targets = version, targets
        self.received = []
        self.css_enabled = False
        self.connections = []

    async def start(self):
        self.server = await asyncio.start_server(self.serve, "127.0.0.1", 0)
        self.port = self.server.sockets[0].getsockname()[1]

    async def close(self):
        for writer in self.connections:
            writer.close()
        self.server.close()
        await self.server.wait_closed()

    async def serve(self, reader, writer):
        head = (await reader.readuntil(b"\r\n\r\n")).decode()
        path = head.split()[1]
        headers = {k.strip().lower(): v.strip() for k, _, v in (line.partition(":") for line in head.split("\r\n")[1:] if line)}
        assert headers["host"].startswith("127.0.0.1:"), headers
        if path.startswith("/devtools/page/"):
            accept = base64.b64encode(hashlib.sha1((headers["sec-websocket-key"] + GUID).encode()).digest()).decode()
            writer.write(f"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                         f"Sec-WebSocket-Accept: {accept}\r\n\r\n".encode())
            self.connections.append(writer)
            await self.cdp(reader, writer)
            return
        body = {"/json/version": self.version, "/json/list": self.targets,
                "/json/protocol": {"domains": [{"domain": "Runtime", "commands": [{"name": "evaluate", "parameters": [{"name": "expression"}]}],
                                                "events": [{"name": "consoleAPICalled", "parameters": []}]}]}}.get(path)
        payload = json.dumps(body).encode()
        writer.write((f"HTTP/1.1 {200 if body is not None else 404} OK\r\nContent-Type: application/json\r\n"
                      f"Content-Length: {len(payload)}\r\n\r\n").encode() + payload)
        await writer.drain()
        writer.close()

    @staticmethod
    def frame(text):
        data = text.encode()
        if len(data) < 126:
            return struct.pack("!BB", 0x81, len(data)) + data
        if len(data) < 1 << 16:
            return struct.pack("!BBH", 0x81, 126, len(data)) + data
        return struct.pack("!BBQ", 0x81, 127, len(data)) + data

    async def cdp(self, reader, writer):
        try:
            while True:
                first, second = await reader.readexactly(2)
                length = second & 0x7F
                if length == 126:
                    length = struct.unpack("!H", await reader.readexactly(2))[0]
                elif length == 127:
                    length = struct.unpack("!Q", await reader.readexactly(8))[0]
                assert second & 0x80, "client frames must be masked"
                key = await reader.readexactly(4)
                data = bytes(b ^ key[i % 4] for i, b in enumerate(await reader.readexactly(length)))
                if first & 0x0F == 0x8:
                    return
                message = json.loads(data)
                self.received.append(message)
                for reply in self.respond(message):
                    writer.write(self.frame(json.dumps(reply)))
                await writer.drain()
        except (asyncio.IncompleteReadError, ConnectionError):
            pass

    def respond(self, message):
        method, key = message["method"], message["id"]
        if method == "Runtime.enable":
            # Chromium replays stored console messages when Runtime is enabled.
            yield {"method": "Runtime.consoleAPICalled", "params": {
                "type": "warning", "args": [{"type": "string", "value": "stored"}, {"type": "number", "value": 3}],
                "timestamp": 1.5, "stackTrace": {"callFrames": [{"url": "https://example.test/app.js", "lineNumber": 9, "columnNumber": 4}]}}}
            yield {"id": key, "result": {}}
        elif method == "Runtime.evaluate":
            expression = message["params"]["expression"]
            if expression == "boom()":
                yield {"id": key, "result": {"result": {"type": "object", "subtype": "error"},
                                             "exceptionDetails": {"text": "Uncaught", "exception": {"description": "ReferenceError: boom is not defined"}}}}
            elif expression == "big":
                yield {"id": key, "result": {"result": {"type": "string", "value": "x" * 40000}}}
            else:
                yield {"id": key, "result": {"result": {"type": "number", "value": 42, "description": "42"}}}
        elif method == "CSS.enable":
            self.css_enabled = True
            yield {"id": key, "result": {}}
        elif method == "CSS.getComputedStyleForNode":
            if not self.css_enabled:
                yield {"id": key, "error": {"code": -32000, "message": "CSS agent was not enabled"}}
            else:
                yield {"id": key, "result": {"computedStyle": [{"name": "color", "value": "red"}]}}
        elif method == "Network.enable":
            yield {"id": key, "result": {}}
            yield {"method": "Network.requestWillBeSent", "params": {"requestId": "7", "request": {"url": "https://example.test"}}}
        elif method == "Echo.big":
            yield {"id": key, "result": {"blob": "y" * 70000}}
        else:
            yield {"id": key, "result": {}}


class FakeADB:
    def __init__(self, ports):
        self.ports = ports
        self.forwards = {}
        self.calls = []

    async def command(self, *arguments, timeout=8):
        self.calls.append(arguments)
        assert arguments[:2] == ("-s", "serial-1"), arguments
        rest = arguments[2:]
        if rest == ("shell", "cat", "/proc/net/unix"):
            return PROC_NET_UNIX
        if rest == ("shell", "cat", "/proc/4321/cmdline"):
            return "com.example.hybrid\0"
        if rest[:2] == ("forward", "tcp:0"):
            name = rest[2].removeprefix("localabstract:")
            port = self.ports[name]
            self.forwards[port] = name
            return f"{port}\n"
        if rest[:2] == ("forward", "--remove"):
            self.forwards.pop(int(rest[2].removeprefix("tcp:")))
            return ""
        raise AssertionError(arguments)


class AndroidWebInspectorTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.chrome = FakeChromium(
            {"Browser": "Chrome/131.0.6778.39", "Android-Package": "com.android.chrome",
             "WebKit-Version": f"537.36 (@{REVISION})"},
            [{"id": "TAB1", "type": "page", "title": "Example", "url": "https://example.test/",
              "webSocketDebuggerUrl": "ws://localhost/devtools/page/TAB1"},
             {"id": "SW1", "type": "service_worker", "title": "sw", "url": "https://example.test/sw.js"}])
        self.webview = FakeChromium({"Browser": "Chrome/120.0.0.0"},
                                    [{"id": "WV1", "type": "page", "title": "", "url": "file:///android_asset/index.html"}])
        await self.chrome.start()
        await self.webview.start()
        self.adb = FakeADB({"chrome_devtools_remote": self.chrome.port, "webview_devtools_remote_4321": self.webview.port})
        self.inspector = AndroidWebInspector(self.adb, "serial-1")

    async def asyncTearDown(self):
        await self.inspector.close()
        await self.chrome.close()
        await self.webview.close()

    async def command(self, action, **params):
        return await self.inspector.command({"action": action, **params})

    def test_socket_names_deduplicate_listening_and_connected_entries(self):
        self.assertEqual(socket_names(PROC_NET_UNIX), ["chrome_devtools_remote", "webview_devtools_remote_4321"])

    async def test_lists_chrome_tabs_workers_and_webviews_with_packages(self):
        pages = {row["page_id"]: row for row in (await self.command("list"))["pages"]}
        self.assertEqual(set(pages), {"chrome_devtools_remote/TAB1", "chrome_devtools_remote/SW1",
                                      "webview_devtools_remote_4321/WV1"})
        self.assertEqual(pages["chrome_devtools_remote/TAB1"]["bundle_id"], "com.android.chrome")
        self.assertEqual(pages["chrome_devtools_remote/SW1"]["kind"], "service-worker")
        self.assertEqual(pages["webview_devtools_remote_4321/WV1"]["bundle_id"], "com.example.hybrid")
        self.assertFalse(any(row["attached"] or row["attached_here"] for row in pages.values()))
        self.assertEqual(set(self.adb.forwards.values()), {"chrome_devtools_remote", "webview_devtools_remote_4321"})

    async def test_session_console_evaluate_commands_and_detach(self):
        attached = await self.command("attach", page_id="chrome_devtools_remote/TAB1")
        session = attached["session_id"]
        self.assertEqual(attached["target"], "root")
        again = await self.command("attach", page_id="chrome_devtools_remote/TAB1")
        self.assertEqual(again["session_id"], session, "The same client reuses its live session")
        rows = (await self.command("list"))["pages"]
        self.assertTrue(next(r for r in rows if r["page_id"] == "chrome_devtools_remote/TAB1")["attached_here"])

        logs = await self.command("logs", session_id=session, after=0)
        self.assertEqual(logs["messages"][0] | {"cursor": 0}, {
            "cursor": 0, "event": "Runtime.consoleAPICalled", "level": "warning", "text": "stored 3",
            "source": "console-api", "url": "https://example.test/app.js", "line": 10, "column": 5, "timestamp": 1.5})

        self.assertEqual(await self.command("evaluate", session_id=session, expression="6 * 7"),
                         {"type": "number", "value": 42, "description": "42"})
        with self.assertRaisesRegex(RpcError, "ReferenceError"):
            await self.command("evaluate", session_id=session, expression="boom()")
        with self.assertRaises(RpcError) as raised:
            await self.command("evaluate", session_id=session, expression="big")
        self.assertEqual(raised.exception.code, "resultTooLarge")

        styles = await self.command("send", session_id=session, method="CSS.getComputedStyleForNode", params={"nodeId": 4})
        self.assertEqual(styles["result"]["computedStyle"][0]["value"], "red")
        sent = [m["method"] for m in self.chrome.received]
        self.assertLess(sent.index("DOM.enable"), sent.index("CSS.enable"))

        await self.command("send", session_id=session, method="Network.enable", params={})
        for _ in range(20):
            events = await self.command("events", session_id=session, after=0, domain="Network")
            if events["events"]:
                break
            await asyncio.sleep(0.01)
        self.assertEqual(events["events"][0]["result"]["requestId"], "7")

        big = await self.command("send", session_id=session, method="Echo.big", params={})
        chunks, offset = [], 0
        while offset < big["length"]:
            chunk = await self.command("data", session_id=session, data_id=big["data_id"], offset=offset)
            chunks.append(chunk["text"])
            offset = chunk["next_offset"]
        self.assertEqual(json.loads("".join(chunks))["blob"], "y" * 70000)

        child = await self.command("send", session_id=session, method="Page.reload", params={}, target="CHILD")
        self.assertEqual(child, {"result": {}})
        self.assertEqual(self.chrome.received[-1]["sessionId"], "CHILD")
        with self.assertRaises(RpcError):
            await self.command("send", session_id=session, method="not a method", params={})

        self.assertEqual(await self.command("detach", session_id=session), {"detached": True})
        with self.assertRaises(RpcError) as raised:
            await self.command("logs", session_id=session, after=0)
        self.assertEqual(raised.exception.code, "invalidSession")
        await self.inspector.close()
        self.assertEqual(self.adb.forwards, {}, "Closing removes every adb forward")

    async def test_closed_target_ends_session(self):
        session = (await self.command("attach", page_id="chrome_devtools_remote/TAB1"))["session_id"]
        for writer in self.chrome.connections:
            writer.close()
        for _ in range(50):
            try:
                await self.command("logs", session_id=session, after=0)
            except RpcError as error:
                self.assertEqual(error.code, "invalidSession")
                break
            await asyncio.sleep(0.01)
        else:
            self.fail("A closed target must end the session")

    async def test_chrome_frontend_relays_lines_and_rejects_webkit(self):
        with self.assertRaises(RpcError) as raised:
            await self.command("frontend", page_id="chrome_devtools_remote/TAB1", engine="webkit")
        self.assertEqual(raised.exception.code, "unsupported")
        endpoint = await self.command("frontend", page_id="chrome_devtools_remote/TAB1", engine="chrome")
        # WKWebView renders an empty Elements tree with recent frontends; keep the iOS panel's revision.
        self.assertEqual(endpoint["url"], f"https://chrome-devtools-frontend.appspot.com/serve_rev/@{DEVTOOLS_FRONTEND_REV}/inspector.html")
        self.assertNotIn(REVISION, endpoint["url"])
        with self.assertRaises(RpcError):
            await self.command("frontend", page_id="chrome_devtools_remote/TAB1", engine="chrome")
        worker = await self.command("frontend", page_id="chrome_devtools_remote/SW1", engine="cdp")
        self.assertNotIn("url", worker)

        reader, writer = await asyncio.open_unix_connection(endpoint["socket"])
        writer.write(b'{"id":1,"method":"Runtime.evaluate","params":{"expression":"1"}}\n')
        await writer.drain()
        reply = json.loads(await asyncio.wait_for(reader.readline(), 5))
        self.assertEqual(reply, {"id": 1, "result": {"result": {"type": "number", "value": 42, "description": "42"}}})
        writer.close()
        for _ in range(50):
            if not any(f.panel for f in self.inspector.frontends):
                break
            await asyncio.sleep(0.01)
        else:
            self.fail("Closing the panel must release its frontend")

    async def test_catalog_uses_device_protocol(self):
        catalog = await self.command("catalog")
        self.assertEqual(catalog["domains"], ["Runtime"])
        domain = await self.command("catalog", domain="Runtime")
        self.assertEqual(domain["commands"][0]["method"], "Runtime.evaluate")
        with self.assertRaises(RpcError):
            await self.command("catalog", domain="Nope")


class SupervisorRoutingTests(unittest.IsolatedAsyncioTestCase):
    async def test_android_web_inspector_bypasses_device_worker(self):
        supervisor = Supervisor()
        supervisor.android = SimpleNamespace(adb_path="/fake/adb")
        supervisor._record = MagicMock(return_value=SimpleNamespace(
            udid="android:serial-1", platform="android", adb_state="device", adb_serial="serial-1"))
        supervisor._worker = AsyncMock(side_effect=AssertionError("Android pages must not start an iOS worker"))
        inspector = AsyncMock()
        inspector.serial = "serial-1"
        inspector.command.return_value = {"pages": []}
        supervisor.android_inspectors["android:serial-1"] = inspector
        reply = await supervisor.dispatch("webInspector", {"udid": "android:serial-1", "action": "list"}, None)
        self.assertEqual(reply, {"pages": []})
        inspector.command.assert_awaited_once_with({"action": "list"})


if __name__ == "__main__":
    unittest.main()
