"""Per-device worker: holds one tunnel and exposes the device's services on loopback ports.

pymobiledevice3's userspace TCP/IP stack is a process-wide singleton, so every device gets
its own worker process. The supervisor talks to it over stdin/stdout with the JSON framing
in `protocol`; closing stdin shuts the worker down.
"""

import argparse
import asyncio
import contextlib
import json
import logging
import os
import socket
import sys
import time
from typing import Any, Optional

from packaging.version import Version
from pymobiledevice3.exceptions import AlreadyMountedError
from pymobiledevice3.remote.remote_service_discovery import RemoteServiceDiscoveryService
from pymobiledevice3.services.accessibilityaudit import AccessibilityAudit
from pymobiledevice3.services.dvt.instruments.dvt_provider import DvtProvider
from pymobiledevice3.services.dvt.instruments.location_simulation import LocationSimulation
from pymobiledevice3.services.mobile_image_mounter import auto_mount

from devicehubd import protocol
from devicehubd.app_icons import AppIcons
from devicehubd.ios_orientation import InterfaceOrientation
from devicehubd.app_install import install_ipa, package_file
from devicehubd.crash_reports import IOSCrashReports
from devicehubd.device_logs import DeviceLogs, IOSLogSource
from devicehubd.ios_accessibility import AccessibilityInspectorSession, accessibility_test
from devicehubd.ios_ui import IOSUI, selector_from
from devicehubd.keyboard import preview_keys
from devicehubd.ios_keyboard import paste_text, read_pasteboard, stage_pasteboard, text_keys, type_keys, write_pasteboard
from devicehubd.lifetime import WORKER_EXIT_DEADLINE, exit_after
from devicehubd.network_condition import NetworkCondition
from devicehubd.performance import IOSPerformanceMonitor
from devicehubd.protocol import RpcError
from devicehubd.sandbox_mounts import SandboxMounts
from devicehubd.traffic_capture import TrafficCapture
from devicehubd.transports import Tunnel, make_tunnel
from devicehubd.web_inspector import DeviceWebInspector

logger = logging.getLogger("devicehubd.worker")

MIRROR_MIN_VERSION = Version("27.0")
# Served by dtuhidd from the Developer Disk Image; its absence means the image is not mounted.
DDI_MARKER_SERVICE = "com.apple.coredevice.hid.universalhidservice"
MIRROR_START_TIMEOUT = 40.0
LOCATION_START_TIMEOUT = 20.0
# Settings the accessibility audit service accepts, with the value type each one takes.
ACCESSIBILITY_SETTINGS = {
    "INCREASE_CONTRAST": bool,
    "REDUCE_MOTION": bool,
    "REDUCE_TRANSPARENCY": bool,
    "BUTTON_SHAPES": bool,
    "GRAYSCALE": bool,
    "INVERT_COLORS": bool,
    "ON_OFF_LABELS": bool,
    "DIFFERENTIATE_WITHOUT_COLOR": bool,
    "DYNAMIC_TYPE": float,
}


def accessibility_value(name: Any, raw: Any) -> tuple[str, Any]:
    """Validates a setting update from a client, whose value arrives JSON-encoded."""
    kind = ACCESSIBILITY_SETTINGS.get(name)
    if kind is None:
        raise RpcError("invalidParams", f"Unknown accessibility setting {name}")
    try:
        value = json.loads(raw) if isinstance(raw, str) else raw
    except ValueError:
        raise RpcError("invalidParams", f"Invalid value for {name}") from None
    if kind is bool and isinstance(value, bool):
        return name, value
    if kind is float and isinstance(value, (int, float)) and not isinstance(value, bool) and 0 <= value <= 1:
        return name, float(value)
    raise RpcError("invalidParams", f"Invalid value for {name}")


def coordinate(params: dict[str, Any]) -> tuple[float, float]:
    try:
        latitude, longitude = float(params["latitude"]), float(params["longitude"])
    except (KeyError, TypeError, ValueError):
        raise RpcError("invalidParams", "latitude and longitude are required") from None
    if not (-90 <= latitude <= 90 and -180 <= longitude <= 180):
        raise RpcError("invalidParams", "Coordinates are out of range")
    return latitude, longitude


def active_display_id(displays: Any) -> int:
    """Pick the active built-in display ID from CoreDevice `getdisplayinfo` output."""
    if not isinstance(displays, list):
        return 1
    integrated = [
        d for d in displays
        if isinstance(d, dict) and not d.get("external")
        and isinstance(d.get("displayId"), int) and not isinstance(d.get("displayId"), bool) and d["displayId"] > 0
    ]
    for predicate in (
        lambda d: d.get("active") is True,
        lambda d: d.get("backlightState") not in (None, "off"),
        lambda d: d.get("primary") is True,
    ):
        for display in integrated:
            if predicate(display):
                return int(display["displayId"])
    return int(integrated[0]["displayId"]) if integrated else 1


class Worker:
    def __init__(self, udid: str, connection: str, out: Any) -> None:
        self.udid = udid
        self.connection = connection
        self._out = out
        self._out_lock = asyncio.Lock()
        self._tunnel: Tunnel = make_tunnel(connection, udid)
        self._rsd: Optional[RemoteServiceDiscoveryService] = None
        self._forwards: dict[str, asyncio.AbstractServer] = {}
        self._mirror_task: Optional[asyncio.Task[None]] = None
        self._mirror_port: Optional[int] = None
        self._mirror_display_id: Optional[int] = None
        self._mirror_started = 0.0
        self._mirror_lock = asyncio.Lock()
        self._location_task: Optional[asyncio.Task[None]] = None
        self._location_channel: Optional[LocationSimulation] = None
        self._location_lock = asyncio.Lock()
        self._network_condition: NetworkCondition | None = None
        self._traffic: TrafficCapture | None = None
        self._audit: Optional[AccessibilityAudit] = None
        self._audit_lock = asyncio.Lock()
        self._a11y_inspector: Optional[AccessibilityInspectorSession] = None
        self._sandbox_mounts: SandboxMounts | None = None
        self._web_inspector: DeviceWebInspector | None = None
        self._app_icons: AppIcons | None = None
        self._orientation: InterfaceOrientation | None = None
        self._performance: IOSPerformanceMonitor | None = None
        self._crash_reports: IOSCrashReports | None = None
        self._logs: DeviceLogs | None = None

    async def emit(self, message: dict[str, Any]) -> None:
        async with self._out_lock:
            self._out.write(protocol.encode(message))
            self._out.flush()

    @property
    def rsd(self) -> RemoteServiceDiscoveryService:
        if self._rsd is None:
            raise RpcError("disconnected", "The device tunnel is closed")
        return self._rsd

    def services(self) -> list[str]:
        return sorted((self.rsd.peer_info or {}).get("Services", {}).keys())

    async def start(self) -> None:
        started = time.monotonic()
        logger.info("tunnel.open.begin connection=%s", self.connection)
        self._rsd = await self._tunnel.open()
        logger.info("tunnel.open.ok connection=%s elapsed_ms=%.0f os=%s", self.connection,
                    (time.monotonic() - started) * 1000, self._rsd.product_version)
        if DDI_MARKER_SERVICE not in self.services():
            # iOS 27 installs the image as a cryptex, which needs the tunnel; older systems were
            # already mounted over lockdown by the supervisor.
            with contextlib.suppress(AlreadyMountedError):
                await auto_mount(self._rsd)
            self._rsd = await self._rediscover()
        if DDI_MARKER_SERVICE not in self.services():
            raise RpcError("developerImageMissing", "The Developer Disk Image services are not available")

    async def _rediscover(self) -> RemoteServiceDiscoveryService:
        """Services published by a freshly mounted image only show up in a new RSD handshake."""
        old = self.rsd
        rsd = RemoteServiceDiscoveryService(old.service.address, open_connection=old.open_connection)
        await rsd.connect()
        return rsd

    async def forward(self, service: str) -> int:
        """Listen on a loopback port that relays each connection to ``service`` on the device."""
        server = self._forwards.get(service)
        if server is None:
            device_port = self.rsd.get_service_port(service)
            server = await asyncio.start_server(
                lambda reader, writer: self._relay(reader, writer, device_port), "127.0.0.1", 0
            )
            self._forwards[service] = server
        return server.sockets[0].getsockname()[1]

    async def _relay(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter, device_port: int) -> None:
        try:
            device_reader, device_writer = await self.rsd.open_connection(self.rsd.service.address[0], device_port)
        except Exception as e:
            logger.warning("relay to port %d failed: %r", device_port, e)
            writer.close()
            return

        async def pump(source: asyncio.StreamReader, sink: asyncio.StreamWriter) -> None:
            try:
                while chunk := await source.read(65536):
                    sink.write(chunk)
                    await sink.drain()
            except (ConnectionError, OSError, asyncio.IncompleteReadError):
                pass
            finally:
                with contextlib.suppress(Exception):
                    sink.close()

        await asyncio.gather(pump(reader, device_writer), pump(device_reader, writer))

    async def _active_display_id(self) -> int:
        from pymobiledevice3.remote.core_device.core_device_service import CoreDeviceService

        try:
            async with asyncio.timeout(5):
                async with CoreDeviceService(self.rsd, "com.apple.coredevice.deviceinfo") as info:
                    output = await info.invoke("com.apple.coredevice.feature.getdisplayinfo", {})
            return active_display_id(output.get("displays") if isinstance(output, dict) else None)
        except Exception as error:
            logger.debug("falling back to display 1 for %s: %s", self.udid, error)
            return 1

    async def start_mirror(self, display_id: Optional[int] = None) -> int:
        """Serve the screen as length-prefixed HEVC access units at ``/stream.bin``.

        On iOS 27 an active media stream is also what authenticates host HID input, so this is
        started before touches as well. Passing ``display_id`` targets a specific built-in panel
        (e.g. cover vs inner screen on a foldable iPhone) and restarts the server when switching.
        """
        if Version(self.rsd.product_version) < MIRROR_MIN_VERSION:
            raise RpcError("unsupported", f"Screen mirroring needs iOS 27; this device runs {self.rsd.product_version}")
        if display_id is not None and (isinstance(display_id, bool) or not isinstance(display_id, int) or display_id <= 0):
            raise RpcError("invalidParams", "displayID must be a positive integer")
        async with self._mirror_lock:
            if self._mirror_task is not None and not self._mirror_task.done() and self._mirror_port:
                if display_id is None or display_id == self._mirror_display_id:
                    return self._mirror_port
                old_task = self._mirror_task
                self._mirror_task, self._mirror_port, self._mirror_display_id = None, None, None
                old_task.cancel()
                with contextlib.suppress(BaseException):
                    await old_task
            from pymobiledevice3.remote.core_device.screen_stream import ScreenStreamServer

            target_display = display_id if display_id is not None else await self._active_display_id()
            port = _free_port()
            server = ScreenStreamServer(
                self.rsd,
                bind="127.0.0.1",
                http_port=port,
                display_id=target_display,
                audio_default_on=False,
            )
            self._mirror_task = asyncio.create_task(server.serve())
            loop = asyncio.get_running_loop()
            deadline = loop.time() + MIRROR_START_TIMEOUT
            while loop.time() < deadline:
                if self._mirror_task.done():
                    error = self._mirror_task.exception()
                    self._mirror_task = None
                    raise RpcError("mirrorFailed", f"Screen mirroring failed to start: {error}")
                with contextlib.suppress(OSError):
                    _, writer = await asyncio.open_connection("127.0.0.1", port)
                    writer.close()
                    self._mirror_started = loop.time()
                    self._mirror_port = port
                    self._mirror_display_id = target_display
                    return port
                await asyncio.sleep(0.3)
            self._mirror_task.cancel()
            with contextlib.suppress(BaseException):
                await self._mirror_task
            self._mirror_task = None
            raise RpcError("timeout", "Screen mirroring did not start in time")

    async def stop_mirror(self) -> None:
        async with self._mirror_lock:
            task, self._mirror_task, self._mirror_port, self._mirror_display_id = self._mirror_task, None, None, None
        if task is not None:
            task.cancel()
            with contextlib.suppress(BaseException):
                await task

    async def accessibility_settings(self) -> dict[str, Any]:
        async with self._audit_lock:
            return await self._with_audit(lambda audit: self._read_settings(audit))

    async def set_accessibility_setting(self, name: str, value: Any) -> dict[str, Any]:
        async def update(audit: AccessibilityAudit) -> dict[str, Any]:
            await audit.set_setting(name, value)
            # The update has no reply; this read makes sure the channel delivered it, but may
            # still report the previous value.
            return await self._read_settings(audit)

        async with self._audit_lock:
            return await self._with_audit(update)

    @staticmethod
    async def _read_settings(audit: AccessibilityAudit) -> dict[str, Any]:
        return {setting.key: setting.value for setting in await audit.settings()}

    async def _with_audit(self, operation: Any) -> Any:
        """The device keeps settings changed over the audit channel only while it stays open,
        so one channel is held for the worker's lifetime; closing it restores the device's own."""
        if self._audit is None:
            audit = AccessibilityAudit(self.rsd)
            await audit.__aenter__()
            self._audit = audit
        try:
            return await operation(self._audit)
        except Exception:
            await self._close_audit()
            raise

    async def _close_audit(self) -> None:
        audit, self._audit = self._audit, None
        if audit is not None:
            with contextlib.suppress(Exception):
                await asyncio.wait_for(audit.__aexit__(None, None, None), timeout=3)

    async def ui_command(self, method: str, params: dict[str, Any]) -> dict[str, Any]:
        # Validate before opening inspector, focusing a target, or authenticating HID.
        selector = selector_from(params.get("selector")) if method == "activateUI" or "selector" in params else None
        keys = None
        # ``clipboard`` is pasted with Command-V after it reaches the device pasteboard; ``text``
        # then holds only the keys pressed after it, such as a final Return.
        clipboard = paste_text(params["clipboard"]) if method == "typeText" and "clipboard" in params else None
        if method == "typeText":
            keys = text_keys(params.get("text")) if clipboard is None or "text" in params else []
        if method == "keyboardInput":
            keys = preview_keys(params.get("keys"))
        audit = None
        inspector = None
        # Includes lock wait: an expired queued command must never execute later.
        try:
            async with asyncio.timeout(30):
                async with self._audit_lock:
                    if clipboard is not None:
                        # Before focusing anything: a failure here leaves the device untouched.
                        await stage_pasteboard(self.rsd, clipboard)
                    try:
                        if keys is None or selector is not None:
                            # Separate from the persistent settings channel, which must stay open.
                            if a11y := getattr(self, "_a11y_inspector", None):
                                await a11y.close_if_active_locked()
                            audit = AccessibilityAudit(self.rsd)
                            await audit.__aenter__()
                            inspector = IOSUI(audit)
                            await inspector.prepare()
                        if method == "describeUI":
                            tree, _ = await inspector.fetch()
                            return tree
                        if selector is not None:
                            await inspector.activate(selector, text_target=keys is not None)
                        if keys is not None:
                            # iOS 27 accepts host HID only while a media stream runs; earlier
                            # systems take the keyboard without one. Reuse existing preview
                            # authentication and never stop another consumer's stream.
                            if Version(self.rsd.product_version) >= MIRROR_MIN_VERSION:
                                await self.start_mirror()
                                remaining = self._mirror_started + 0.5 - asyncio.get_running_loop().time()
                                if remaining > 0:
                                    await asyncio.sleep(remaining)
                            await type_keys(self.rsd, keys, paste=clipboard is not None)
                        return {}
                    finally:
                        if inspector is not None:
                            await inspector.finish()
                        if audit is not None:
                            with contextlib.suppress(Exception):
                                await asyncio.wait_for(audit.close(), 1)
        except TimeoutError as error:
            message = "UI request timed out. "
            message += ("Unlock the device and use a development-signed foreground app." if method == "describeUI"
                        else "Input may have been sent; inspect the screen before retrying. The action was not replayed.")
            raise RpcError("uiTimeout", message) from error

    async def simulate_location(self, latitude: float, longitude: float) -> None:
        """The device keeps a simulated location only while its DVT channel stays open."""
        async with self._location_lock:
            channel, task = self._location_channel, self._location_task
            if channel is not None and task is not None and not task.done():
                # Route playback moves once a second; reuse the open channel.
                try:
                    await asyncio.wait_for(channel.set(latitude, longitude), LOCATION_START_TIMEOUT)
                    return
                except Exception as e:
                    logger.info("reopening location simulation for %s: %s", self.udid, e)
            await self._stop_location()
            ready: asyncio.Future[None] = asyncio.get_running_loop().create_future()
            task = asyncio.create_task(self._hold_location(latitude, longitude, ready))
            self._location_task = task
            try:
                await asyncio.wait_for(asyncio.shield(ready), LOCATION_START_TIMEOUT)
            except BaseException:
                await self._stop_location()
                raise

    async def _hold_location(self, latitude: float, longitude: float, ready: "asyncio.Future[None]") -> None:
        try:
            async with DvtProvider(self.rsd) as dvt, LocationSimulation(dvt) as simulation:
                await simulation.set(latitude, longitude)
                self._location_channel = simulation
                ready.set_result(None)
                await asyncio.Event().wait()
        except asyncio.CancelledError:
            raise
        except Exception as e:
            if not ready.done():
                ready.set_exception(RpcError("locationFailed", str(e)))
            else:
                logger.warning("location simulation for %s ended: %s", self.udid, e)

    async def clear_location(self) -> None:
        async with self._location_lock:
            await self._stop_location()
            async with DvtProvider(self.rsd) as dvt, LocationSimulation(dvt) as simulation:
                await simulation.clear()

    async def _stop_location(self) -> None:
        self._location_channel = None
        task, self._location_task = self._location_task, None
        if task is not None:
            task.cancel()
            with contextlib.suppress(BaseException):
                await task

    async def handle(self, message: dict[str, Any]) -> None:
        request_id = message.get("id")
        method = message.get("method")
        params = message.get("params") or {}
        try:
            if method == "forward":
                result: Any = {"port": await self.forward(params["service"])}
            elif method == "webInspector":
                if self._web_inspector is None:
                    self._web_inspector = DeviceWebInspector(self.rsd)
                result = await self._web_inspector.command(params)
            elif method == "mountSandbox":
                if self._sandbox_mounts is None:
                    self._sandbox_mounts = SandboxMounts(self.rsd)
                result = await self._sandbox_mounts.mount(params.get("bundleID"), params.get("label"))
            elif method == "installApp":
                try:
                    async with asyncio.timeout(600):
                        await install_ipa(self.rsd, package_file(params.get("path"), ".ipa"))
                except TimeoutError as error:
                    raise RpcError("installTimeout", "Installation timed out. Check the device for the installed app.") from error
                result = {}
            elif method == "appIcon":
                if self._app_icons is None:
                    self._app_icons = AppIcons(self.rsd)
                result = await self._app_icons.get(params.get("bundleID"), params.get("version", ""))
            elif method == "interfaceOrientation":
                if self._orientation is None:
                    self._orientation = InterfaceOrientation(self.rsd)
                result = await self._orientation.get()
            elif method == "sandboxMounts":
                result = {"mounts": self._sandbox_mounts.snapshot() if self._sandbox_mounts else []}
            elif method == "unmountSandbox":
                if self._sandbox_mounts:
                    await self._sandbox_mounts.unmount(params.get("token"))
                result = {}
            elif method == "startMirror":
                result = {"port": await self.start_mirror(params.get("displayID")), "path": "/stream.bin"}
            elif method == "stopMirror":
                await self.stop_mirror()
                result = {}
            elif method in {"describeUI", "activateUI", "typeText", "keyboardInput"}:
                result = await self.ui_command(method, params)
            elif method in {"inspectAccessibility", "auditAccessibility"}:
                if a11y := getattr(self, "_a11y_inspector", None):
                    await a11y.close()
                result = await accessibility_test(self.rsd, self._audit_lock, method, params)
            elif method in {"navigateAccessibility", "observeAccessibilityEvents"}:
                if getattr(self, "_a11y_inspector", None) is None:
                    self._a11y_inspector = AccessibilityInspectorSession(self.rsd, self._audit_lock)
                if method == "navigateAccessibility":
                    result = await self._a11y_inspector.navigate(params)
                else:
                    result = await self._a11y_inspector.observe_events(params)
            elif method == "readPasteboard":
                # Never mid-way through text input staging its own pasteboard contents.
                async with self._audit_lock:
                    result = await read_pasteboard(self.rsd)
            elif method == "writePasteboard":
                async with self._audit_lock:
                    await write_pasteboard(self.rsd, params["file"])
                result = {}
            elif method == "accessibilitySettings":
                result = {"settings": await self.accessibility_settings()}
            elif method == "setAccessibilitySetting":
                name, value = accessibility_value(params.get("name"), params.get("value"))
                result = {"settings": await self.set_accessibility_setting(name, value)}
            elif method in {"networkCondition", "enableNetworkCondition", "disableNetworkCondition"}:
                if self._network_condition is None:
                    self._network_condition = NetworkCondition(self.rsd)
                result = await self._network_condition.command(method, params)
            elif method == "performance":
                if self._performance is None:
                    self._performance = IOSPerformanceMonitor(self.rsd)
                result = await self._performance.sample()
            elif method == "crashReports":
                if self._crash_reports is None:
                    self._crash_reports = IOSCrashReports(self.rsd)
                result = await self._crash_reports.command(params)
            elif method == "deviceLogs":
                if self._logs is None:
                    self._logs = DeviceLogs(IOSLogSource(self.rsd))
                result = await self._logs.command(params)
            elif method == "trafficCapture":
                if self._traffic is None:
                    self._traffic = TrafficCapture(self.udid)
                result = await self._traffic.command(params)
            elif method == "simulateLocation":
                await self.simulate_location(*coordinate(params))
                result = {}
            elif method == "clearLocation":
                await self.clear_location()
                result = {}
            else:
                raise RpcError("unknownMethod", f"Unknown worker method {method}")
            await self.emit({"id": request_id, "result": result})
        except RpcError as e:
            await self.emit({"id": request_id, "error": e.to_json()})
        except Exception as e:
            logger.exception("worker request %s failed", method)
            await self.emit({"id": request_id, "error": {"code": "internal", "message": str(e)}})

    async def watch_tunnel(self) -> None:
        while self._tunnel.rsd is not None:
            await asyncio.sleep(1)

    async def close(self) -> None:
        if self._logs:
            await self._logs.close()
        if self._performance:
            await self._performance.close()
        if self._orientation:
            await self._orientation.close()
        if self._traffic:
            await self._traffic.close()
        if self._network_condition:
            await self._network_condition.close()
        if self._web_inspector:
            await self._web_inspector.close()
        if self._sandbox_mounts:
            await self._sandbox_mounts.close()
        await self.stop_mirror()
        await self._stop_location()
        if a11y := getattr(self, "_a11y_inspector", None):
            await a11y.close()
        await self._close_audit()
        for server in self._forwards.values():
            server.close()
        with contextlib.suppress(Exception):
            await asyncio.wait_for(self._tunnel.close(), timeout=3)


def _free_port() -> int:
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def device_metadata(rsd: Any) -> dict[str, str]:
    """What the tunnel learned about the device, so one known only over Wi-Fi still gets a name."""
    values = getattr(rsd, "all_values", None) or {}
    properties = (getattr(rsd, "peer_info", None) or {}).get("Properties") or {}
    metadata = {
        "deviceName": values.get("DeviceName"),
        "productType": values.get("ProductType") or properties.get("ProductType"),
        "buildVersion": values.get("BuildVersion") or properties.get("BuildVersion"),
    }
    return {key: value for key, value in metadata.items() if isinstance(value, str) and value}

async def run(udid: str, connection: str, out: Any) -> int:
    worker = Worker(udid, connection, out)
    try:
        await worker.start()
    except RpcError as e:
        logger.warning("worker.start.failed connection=%s code=%s error=%s", connection, e.code, e)
        await worker.emit({"event": "failed", "error": e.to_json()})
        return 1
    except Exception as e:
        logger.exception("worker for %s failed to start", udid)
        await worker.emit({"event": "failed", "error": {"code": "tunnelFailed", "message": str(e)}})
        return 1

    await worker.emit({
        "event": "ready",
        "productVersion": worker.rsd.product_version,
        "services": worker.services(),
        **device_metadata(worker.rsd),
    })

    loop = asyncio.get_running_loop()
    reader = asyncio.StreamReader()
    await loop.connect_read_pipe(lambda: asyncio.StreamReaderProtocol(reader), sys.stdin)

    async def commands() -> None:
        while line := await reader.readline():
            with contextlib.suppress(ValueError):
                asyncio.create_task(worker.handle(protocol.decode(line)))

    command_task = asyncio.create_task(commands())
    tunnel_task = asyncio.create_task(worker.watch_tunnel())
    done, _ = await asyncio.wait({command_task, tunnel_task}, return_when=asyncio.FIRST_COMPLETED)
    # The supervisor escalates to SIGKILL on its own; this covers a supervisor that is already gone.
    exit_after(WORKER_EXIT_DEADLINE)
    if tunnel_task in done:
        logger.warning("tunnel.closed connection=%s", connection)
        await worker.emit({"event": "closed", "error": {"code": "disconnected", "message": "The device tunnel closed"}})
    command_task.cancel()
    tunnel_task.cancel()
    await worker.close()
    return 0


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--udid", required=True)
    parser.add_argument("--connection", default="usb")
    args = parser.parse_args()
    logging.basicConfig(level=logging.INFO, format=f"%(asctime)s [worker {args.udid[-6:]} pid=%(process)d] %(levelname)s %(name)s: %(message)s")

    # Library code may print; keep the protocol stream on a private copy of stdout.
    out = os.fdopen(os.dup(sys.stdout.fileno()), "wb", buffering=0)
    os.dup2(sys.stderr.fileno(), sys.stdout.fileno())
    # pymobiledevice3 may leave background tasks around; skip asyncio.run teardown, which would
    # wait for them, because the supervisor only needs us gone.
    code = asyncio.Runner().run(run(args.udid, args.connection, out))
    os._exit(code)


if __name__ == "__main__":
    main()
