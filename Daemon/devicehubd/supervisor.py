"""Supervisor: tracks attached devices and their readiness, and runs one worker per open device.

Clients (the app, the MCP server, the CLI) connect to a Unix socket and speak the framing in
`protocol`. Methods:

* ``hello``, ``listDevices``, ``subscribe`` (then ``devicesChanged`` notifications)
* ``pair``, ``revealDeveloperMode``, ``mountDeveloperImage``, ``setSystemWifi`` -- onboarding steps
* ``setRemoteAddress`` (``address``, or null to clear) -> ``{remoteAddress}``: where to reach an
  iOS device beyond the local network, such as its Tailscale name
* ``startWirelessPairing``, ``wirelessPairingStatus``, ``pairNearbyDevice``, ``stopWirelessPairing``
* ``openDevice`` -> ``{udid, productVersion, services}``; ``closeDevice``
* ``openService`` -> ``{port}``: a loopback port relaying to that device service
* ``startMirror`` -> ``{port, path}`` (iOS 27+); ``stopMirror``
* ``accessibilitySettings`` -> ``{settings}``; ``setAccessibilitySetting`` (``name``, JSON ``value``)
* ``simulateLocation`` (``latitude``, ``longitude``); ``clearLocation``
* ``androidCommand`` -> platform-neutral screenshot/input replies (Android only)
* ``devicePerformance`` -> one sample of CPU, memory, frame rate, battery, thermal state and the busiest
  processes (Android over ADB, physical iOS through its worker; simulators are sampled by the client)

Available iOS simulators are listed with connection ``simulator``. Clients control them in-process
through CoreSimulator; ``openDevice`` acknowledges them without starting a worker.
Installed Android emulators that have not booted are listed as ``avd:<name>``.
"""

import asyncio
import base64
import contextlib
import json
import logging
import os
import signal
import sys
from dataclasses import dataclass, field, replace
from pathlib import Path
from typing import Any, Optional

from packaging.version import Version
from pymobiledevice3.exceptions import AlreadyMountedError
from pymobiledevice3.services.amfi import AmfiService
from pymobiledevice3.services.mobile_image_mounter import (
    MobileImageMounterService,
    auto_mount,
    image_type_for_device,
)

from devicehubd import VERSION, android_sandbox, identity, protocol
from devicehubd.android import AndroidAttachment, AndroidDiscovery
from devicehubd.android_emulators import AVD, BOOTED, BOOTING, EMULATOR, PREFIX as AVD_PREFIX, AVDInventory
from devicehubd.android_web_inspector import AndroidWebInspector
from devicehubd.android_ui import DUMP_COMMAND, ui_tree
from devicehubd.android_unlock import parse_identity, parse_keyguard, parse_screen_on
from devicehubd.app_install import install_apk, package_file
from devicehubd.crash_reports import AndroidCrashReports, SimulatorCrashReports
from devicehubd.device_logs import AndroidLogSource, DeviceLogs, SimulatorLogSource
from devicehubd.performance import ANDROID_SAMPLE_SCRIPT, parse_android_sample
from devicehubd.protocol import RpcError
from devicehubd.simulator import PREFIX, SIMULATOR, SimulatorAttachment, SimulatorDiscovery
from devicehubd.transports import (
    DISCOVERIES,
    ENDPOINTS_ENV,
    NETWORK,
    USB,
    WIRELESS_REJECTED,
    NetworkDiscovery,
    discovery_for,
    forget_wireless_pairing,
    has_wireless_pairing,
    pair_wireless,
    wireless_identities,
    wireless_rejected,
)
from devicehubd.wireless_pairing import PairedDevice, WirelessPairing

logger = logging.getLogger("devicehubd")

POLL_INTERVAL = 1.5
REPROBE_INTERVAL = 5.0
WORKER_START_TIMEOUT = 90.0
# A transient `adb devices` failure (server restart, timeout) must not close every
# Android session; only this many consecutive failures count as detachment.
ANDROID_DISCOVERY_FAILURE_LIMIT = 3
# The same tolerance for `simctl`, which can stall while CoreSimulator restarts.
SIMULATOR_DISCOVERY_FAILURE_LIMIT = 3
ANDROID_STATE_ERRORS = {
    "unauthorized": "Unlock the Android device and accept this computer's USB debugging authorization",
    "offline": "ADB reports this Android device offline; reconnect it and check USB debugging",
    "noPermissions": "ADB cannot access this device; check host USB permissions or drivers",
}
WORKER_STOP_GRACE = 5.0
WORKER_TERMINATE_GRACE = 1.0
WORKER_KILL_GRACE = 2.0
# Device settings the worker serves over its tunnel, used when Xcode's devicectl is not available.
WORKER_UI_METHODS = {"describeUI", "activateUI", "typeText", "keyboardInput", "readPasteboard", "writePasteboard",
                     "inspectAccessibility", "auditAccessibility",
                     "navigateAccessibility", "observeAccessibilityEvents"}
WORKER_SETTINGS_METHODS = {"accessibilitySettings", "setAccessibilitySetting", "simulateLocation", "clearLocation",
                           "networkCondition", "enableNetworkCondition", "disableNetworkCondition",
                           "trafficCapture"}
# Native-resolution PNG responses can be several MB; asyncio's default is 64 KB.
WORKER_READ_LIMIT = 64 * 1024 * 1024
TUNNEL_MOUNTS_VERSION = Version("27.0")
# What USB probes learned, so devices that show up only on the network still have a name.
CACHED_FIELDS = ("name", "product_type", "product_version", "build_version", "developer_mode")


@dataclass
class DeviceRecord:
    udid: str
    connection: str
    attached: bool = True
    name: Optional[str] = None
    product_type: Optional[str] = None
    product_version: Optional[str] = None
    build_version: Optional[str] = None
    paired: Optional[bool] = None
    developer_mode: Optional[bool] = None
    developer_image: Optional[bool] = None
    wireless: Optional[bool] = None
    # Whether macOS itself may reach the device over Wi-Fi (Finder's "Show this iPhone when on
    # Wi-Fi"), read while it is on USB.
    system_wifi: Optional[bool] = None
    # Where the device can be reached beyond the local network, as the user typed it.
    remote_address: Optional[str] = None
    session: str = "closed"
    error: Optional[str] = None
    probed_at: float = 0.0
    # A record lives for one attachment, so a replugged device is checked again.
    wireless_checked: bool = False
    # The device refused this Mac's RemotePairing record over Wi-Fi.
    wireless_rejected: bool = False
    platform: str = "ios"
    adb_serial: Optional[str] = None
    adb_state: Optional[str] = None
    # The power state of an iOS simulator, or of an emulator whose AVD is installed on this Mac.
    simulator_state: Optional[str] = None
    # The AVD an Android emulator runs, or would run.
    avd: Optional[str] = None

    @property
    def is_simulator(self) -> bool:
        return self.connection == SIMULATOR

    @property
    def is_unbooted_emulator(self) -> bool:
        return self.udid.startswith(AVD_PREFIX)

    @property
    def image_needs_tunnel(self) -> bool:
        return self.platform == "ios" and self.product_version is not None and Version(self.product_version) >= TUNNEL_MOUNTS_VERSION

    @property
    def state(self) -> str:
        if not self.attached or self.is_unbooted_emulator:
            return "disconnected"
        if self.platform == "android":
            return {"device": "ready", "unauthorized": "unauthorized", "offline": "offline"}.get(self.adb_state, "probing")
        if self.is_simulator:
            return "ready" if self.simulator_state == "Booted" else "disconnected"
        if self.wireless_rejected and self.connection == NETWORK:
            return "wirelessPairingExpired"
        if self.paired is None:
            return "probing"
        if not self.paired:
            return "untrusted"
        if not self.developer_mode:
            return "developerModeOff"
        if not self.developer_image and not self.image_needs_tunnel:
            return "developerImageMissing"
        return "ready"

    def to_json(self) -> dict[str, Any]:
        return {
            "udid": self.udid,
            "platform": self.platform,
            "adbSerial": self.adb_serial,
            "adbState": self.adb_state,
            "simulatorState": self.simulator_state if self.attached else None,
            "avd": self.avd,
            "connection": self.connection,
            "name": self.name or self.product_type or self.udid,
            "productType": self.product_type,
            "productVersion": self.product_version,
            "buildVersion": self.build_version,
            "state": self.state,
            "paired": self.paired,
            "developerMode": self.developer_mode,
            "developerImage": self.developer_image,
            "wireless": self.wireless,
            "systemWifi": self.system_wifi,
            "remoteAddress": self.remote_address,
            "session": self.session,
            "error": self.error,
        }


def _network_discovery() -> Optional[NetworkDiscovery]:
    network = discovery_for(NETWORK)
    return network if isinstance(network, NetworkDiscovery) else None


def _load_cache() -> dict[str, dict[str, Any]]:
    try:
        cache = json.loads(identity.device_cache().read_text())
    except (OSError, ValueError):
        return {}
    return cache if isinstance(cache, dict) else {}


def _save_cache(cache: dict[str, dict[str, Any]]) -> None:
    try:
        path = identity.device_cache()
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(cache, indent=2, ensure_ascii=False))
    except OSError as e:
        logger.warning("saving the device cache failed: %r", e)


@dataclass
class WorkerHandle:
    process: asyncio.subprocess.Process
    ready: asyncio.Future[dict[str, Any]]
    pending: dict[int, asyncio.Future[Any]] = field(default_factory=dict)
    next_id: int = 1
    info: dict[str, Any] = field(default_factory=dict)
    command_lock: asyncio.Lock = field(default_factory=asyncio.Lock)
    hierarchy_lock: asyncio.Lock = field(default_factory=asyncio.Lock)
    stopping: bool = False
    stop_task: Optional[asyncio.Task[None]] = None

    async def call(self, method: str, params: dict[str, Any], timeout: float = 60.0) -> Any:
        if self.stopping or self.process.returncode is not None or self.process.stdin is None:
            raise RpcError("disconnected", "The device worker has exited")
        request_id = self.next_id
        self.next_id += 1
        future: asyncio.Future[Any] = asyncio.get_running_loop().create_future()
        self.pending[request_id] = future
        self.process.stdin.write(protocol.encode({"id": request_id, "method": method, "params": params}))
        await self.process.stdin.drain()
        try:
            return await asyncio.wait_for(future, timeout)
        finally:
            self.pending.pop(request_id, None)

    def stop(self) -> None:
        if self.stopping:
            return
        self.stopping = True
        if self.process.returncode is None and self.process.stdin is not None:
            self.process.stdin.close()
        self.stop_task = asyncio.create_task(self._reap())
        # Discovery may initiate a stop without a waiter. Consume/log exceptions
        # while retaining the failed task, so reopen still observes the failure.
        self.stop_task.add_done_callback(self._stop_finished)

    @staticmethod
    def _stop_finished(task: asyncio.Task[None]) -> None:
        if not task.cancelled() and (error := task.exception()) is not None:
            logger.warning("device worker shutdown failed: %s", error)

    async def _reap(self) -> None:
        # Completion means the process has actually exited, including controller
        # destruction and its final contact release; closing stdin alone is not enough.
        for timeout, signal_process in (
            (WORKER_STOP_GRACE, None),
            (WORKER_TERMINATE_GRACE, self.process.terminate),
            (WORKER_KILL_GRACE, self.process.kill),
        ):
            if self.process.returncode is not None:
                await self.process.wait()
                return
            if signal_process is not None:
                with contextlib.suppress(ProcessLookupError):
                    signal_process()
            try:
                await asyncio.wait_for(self.process.wait(), timeout)
                return
            except asyncio.TimeoutError:
                continue
        raise RpcError("workerStopTimeout", "The previous device worker has not exited; a replacement session was not started")

    async def wait_closed(self) -> None:
        self.stop()
        assert self.stop_task is not None
        # A cancelled client request must not cancel the shared shutdown barrier.
        await asyncio.shield(self.stop_task)


class Supervisor:
    def __init__(self) -> None:
        self.records: dict[str, DeviceRecord] = {}
        self.workers: dict[str, WorkerHandle] = {}
        self.subscribers: set[asyncio.StreamWriter] = set()
        self._device_locks: dict[str, asyncio.Lock] = {}
        self._probing: set[str] = set()
        self._cache: dict[str, dict[str, Any]] = _load_cache()
        self.android = AndroidDiscovery()
        self.android_mounts: dict[str, android_sandbox.AndroidMounts] = {}
        self.android_inspectors: dict[str, AndroidWebInspector] = {}
        # Android and simulator logs; a physical iPhone's are read by its worker.
        self.device_logs: dict[str, DeviceLogs] = {}
        self._android_seen: dict[str, AndroidAttachment] = {}
        self._android_failures = 0
        self.emulators = AVDInventory()
        self.simulators = SimulatorDiscovery()
        self._simulators_seen: dict[str, SimulatorAttachment] = {}
        self._simulator_failures = 0
        self._wireless_pairing: Optional[WirelessPairing] = None
        self._wireless_owner: Optional[asyncio.StreamWriter] = None
        self._wireless_lock = asyncio.Lock()

    # MARK: Device tracking

    def _lock(self, udid: str) -> asyncio.Lock:
        return self._device_locks.setdefault(udid, asyncio.Lock())

    async def monitor(self) -> None:
        while True:
            await self.poll_devices()
            await asyncio.sleep(POLL_INTERVAL)

    async def poll_devices(self) -> None:
        loop = asyncio.get_running_loop()
        seen: dict[str, str] = {}
        for discovery in DISCOVERIES:
            try:
                for attachment in await discovery.attached():
                    seen.setdefault(attachment.udid, attachment.connection)
            except Exception as e:
                logger.debug("%s discovery failed: %r", discovery.connection, e)
        android = dict(await self._discover_android())
        avds = self._unbooted_emulators(android)
        seen.update({udid: item.connection for udid, item in android.items()})
        seen.update({udid: EMULATOR for udid in avds})
        simulators = await self._discover_simulators()
        seen.update({udid: SIMULATOR for udid in simulators})
        # A live Wi-Fi worker holds a tunnel to the device, which is better evidence than a
        # Bonjour/usbmuxd listing that drops sleeping devices. If the tunnel breaks the worker
        # exits, and the next poll detaches the device as usual.
        for udid, worker in self.workers.items():
            record = self.records.get(udid)
            if (udid not in seen and record is not None and record.attached and record.platform == "ios"
                    and record.connection == NETWORK and not worker.stopping and worker.process.returncode is None):
                seen[udid] = NETWORK
        changed = False
        for udid, connection in seen.items():
            record = self.records.get(udid)
            if record is None or not record.attached or record.connection != connection:
                if record is not None and record.attached:
                    worker = self.workers.get(udid)
                    if worker is not None:
                        worker.stop()
                self.records[udid] = record = DeviceRecord(
                    udid, connection, name=record.name if record else None,
                    platform="android" if udid in android or udid in avds else "ios",
                )
                if record.platform == "ios" and not record.is_simulator and (network := _network_discovery()):
                    record.remote_address = network.remote.address(udid)
                changed = True
            if udid in simulators:
                changed |= self._update_simulator_record(record, simulators[udid])
            elif udid in avds:
                changed |= self._update_emulator_record(record, avds[udid])
            elif udid in android:
                changed |= self._update_android_record(record, android[udid])
                if record.state == "ready" and not record.product_version and loop.time() - record.probed_at > REPROBE_INTERVAL:
                    self._schedule_probe(udid)
            elif record.state != "ready" and loop.time() - record.probed_at > REPROBE_INTERVAL:
                self._schedule_probe(udid)
        for udid, record in list(self.records.items()):
            if record.attached and udid not in seen:
                record.attached = False
                record.session = "closed"
                changed = True
                worker = self.workers.get(udid)
                if worker is not None:
                    worker.stop()
            # A simulator absent from the inventory is gone, rather than a phone that may
            # reconnect later. Do not leave deleted simulators in the disconnected list.
            # The same goes for an AVD, and for an emulator whose AVD took its place in the list.
            listed_as_avd = udid not in seen and record.avd is not None and AVD_PREFIX + record.avd in avds
            if (record.is_simulator and udid not in simulators) or (
                    record.is_unbooted_emulator and udid not in avds) or listed_as_avd:
                del self.records[udid]
                changed = True
        for udid in list(self.android_mounts):
            if udid not in android or android[udid].state != "device":
                await self.android_mounts.pop(udid).close()
        for udid, inspector in list(self.android_inspectors.items()):
            if udid not in android or android[udid].state != "device" or android[udid].serial != inspector.serial:
                del self.android_inspectors[udid]
                await inspector.close()
        for udid in list(self.device_logs):
            record = self.records.get(udid)
            if record is None or record.state != "ready":
                await self.device_logs.pop(udid).close()
        if changed:
            await self.broadcast()

    async def _discover_android(self) -> dict[str, AndroidAttachment]:
        try:
            attached = await self.android.attached()
        except Exception as e:
            self._android_failures += 1
            logger.warning("ADB discovery failed (%d in a row): %r", self._android_failures, e)
            if self._android_failures < ANDROID_DISCOVERY_FAILURE_LIMIT:
                return self._android_seen
            attached = []
        self._android_failures = 0
        self._android_seen = {attachment.udid: attachment for attachment in attached}
        return self._android_seen

    def _unbooted_emulators(self, android: dict[str, AndroidAttachment]) -> dict[str, AVD]:
        """The installed AVDs no booted emulator runs. Takes the ones still booting out of ``android``
        and gives the booted ones their AVD's name: ADB calls every emulator by the same model."""
        if self.android.adb_path is None:
            return {}
        unbooted = {}
        running = {item.avd: item for item in android.values() if item.avd}
        for avd in self.emulators.installed(self.android.adb_path):
            emulator = running.get(avd.identifier)
            if emulator is None:
                unbooted[avd.udid] = avd
            elif emulator.booted or emulator.state == "unauthorized":
                self.emulators.booted(avd)
                android[emulator.udid] = replace(emulator, name=avd.name)
            else:
                del android[emulator.udid]
                unbooted[avd.udid] = replace(avd, state=BOOTING)
        return unbooted

    async def _discover_simulators(self) -> dict[str, SimulatorAttachment]:
        try:
            attached = await self.simulators.attached()
        except Exception as e:
            self._simulator_failures += 1
            logger.debug("simulator discovery failed (%d in a row): %r", self._simulator_failures, e)
            if self._simulator_failures < SIMULATOR_DISCOVERY_FAILURE_LIMIT:
                return self._simulators_seen
            attached = []
        self._simulator_failures = 0
        self._simulators_seen = {attachment.udid: attachment for attachment in attached}
        return self._simulators_seen

    @staticmethod
    def _update_simulator_record(record: DeviceRecord, attachment: SimulatorAttachment) -> bool:
        """Applies an available simulator; only booted devices can open sessions."""
        before = record.to_json()
        record.name, record.product_type = attachment.name, attachment.product_type
        record.product_version = attachment.product_version
        record.simulator_state = attachment.state
        if attachment.state != "Booted":
            record.session = "closed"
        record.paired = record.developer_mode = True
        record.wireless = False
        record.error = None
        return record.to_json() != before

    @staticmethod
    def _update_emulator_record(record: DeviceRecord, avd: AVD) -> bool:
        before = record.to_json()
        record.name, record.avd = avd.name, avd.identifier
        record.product_version, record.simulator_state = avd.version, avd.state
        return record.to_json() != before

    def _update_android_record(self, record: DeviceRecord, attachment: AndroidAttachment) -> bool:
        """Applies one `adb devices` row; returns whether the published record changed."""
        before = record.to_json()
        ready = attachment.state == "device"
        record.adb_serial, record.adb_state = attachment.serial, attachment.state
        record.name, record.product_type = attachment.name, attachment.model
        record.avd, record.simulator_state = attachment.avd, BOOTED if attachment.avd else None
        record.paired = record.developer_mode = ready
        record.wireless = record.connection == NETWORK
        if not ready:
            record.error = ANDROID_STATE_ERRORS.get(attachment.state, f"Android device is not ready: {attachment.state}")
        elif before["adbState"] != "device":
            record.error = None
        if record.state != "ready":
            worker = self.workers.get(record.udid)
            if worker is not None:
                worker.stop()
                record.session = "closed"
        return record.to_json() != before

    def _schedule_probe(self, udid: str) -> None:
        if udid in self._probing:
            return
        self._probing.add(udid)

        async def run() -> None:
            try:
                await self.probe(udid)
            finally:
                self._probing.discard(udid)

        asyncio.create_task(run())

    async def probe(self, udid: str) -> None:
        record = self.records.get(udid)
        if record is None or not record.attached:
            return
        record.probed_at = asyncio.get_running_loop().time()
        before = record.to_json()
        if record.platform == "android":
            if record.adb_state == "device" and record.adb_serial:
                try:
                    record.product_version = await self.android.version(record.adb_serial)
                except Exception as e:
                    logger.debug("Android version probe failed: %r", e)
        elif (record.connection == NETWORK
              and not discovery_for(NETWORK).has_system_connection(record.udid)):
            self._probe_network(record)
        else:
            await self._probe_lockdown(record)
        if record.to_json() != before:
            await self.broadcast()

    def _probe_network(self, record: DeviceRecord) -> None:
        """Use cached metadata for authenticated RemotePairing peers without a system lockdown link."""
        for key, value in self._cache.get(record.udid, {}).items():
            if key in CACHED_FIELDS and value is not None:
                setattr(record, key, value)
        record.paired = True
        record.wireless_rejected = wireless_rejected(record.udid)
        record.wireless = not record.wireless_rejected
        if record.developer_mode is None:
            record.developer_mode = True
        # The worker mounts the image over the tunnel when it is missing.
        record.developer_image = True

    async def _probe_lockdown(self, record: DeviceRecord) -> None:
        udid = record.udid
        try:
            lockdown = await discovery_for(record.connection).lockdown(udid)
        except Exception as e:
            logger.debug("probe of %s failed: %r", udid, e)
            return
        try:
            values = lockdown.all_values
            record.name = values.get("DeviceName") or record.name
            record.product_type = values.get("ProductType")
            record.product_version = values.get("ProductVersion")
            record.build_version = values.get("BuildVersion")
            record.paired = await lockdown.validate_pairing() if not lockdown.paired else True
            if record.paired:
                record.name = lockdown.all_values.get("DeviceName") or record.name
                if record.connection == NETWORK:
                    record.wireless = True
                else:
                    await self._ensure_wireless(record, lockdown)
                    with contextlib.suppress(Exception):
                        record.system_wifi = await lockdown.get_enable_wifi_connections()
                async with MobileImageMounterService(lockdown=lockdown) as mounter:
                    record.developer_mode = bool(await mounter.query_developer_mode_status())
                    if record.developer_mode and not record.image_needs_tunnel:
                        record.developer_image = await mounter.is_image_mounted(image_type_for_device(lockdown))
            if record.state == "developerImageMissing":
                # A reboot unmounts the image; put it back without asking.
                await self._mount_over_lockdown(record, lockdown)
        except Exception as e:
            logger.warning("probe of %s incomplete: %r", udid, e)
        finally:
            with contextlib.suppress(Exception):
                await lockdown.close()
        self._remember(record)

    async def _ensure_wireless(self, record: DeviceRecord, lockdown: Any) -> None:
        """Checks the Wi-Fi pairing once per cable attachment and pairs again if the device refuses it.

        An existing record is not proof: the device may have forgotten this Mac. Plugging in once
        repairs it without a prompt on the device.
        """
        udid = record.udid
        if not record.wireless_checked:
            record.wireless_checked = True
            reason = "rejectedOverWifi" if wireless_rejected(udid) else "refused" if has_wireless_pairing(udid) else "missing"
            try:
                if reason == "rejectedOverWifi":
                    # The cable may still verify a record Wi-Fi refused; only a new pairing helps.
                    forget_wireless_pairing(udid)
                if await pair_wireless(lockdown):
                    logger.info("wireless.repaired udid=%s reason=%s", udid, reason)
            except Exception as e:
                logger.warning("wireless.repair.failed udid=%s reason=%s error=%r", udid, reason, e)
        record.wireless = has_wireless_pairing(udid) and not wireless_rejected(udid)

    def _remember(self, record: DeviceRecord) -> None:
        entry = {key: getattr(record, key) for key in CACHED_FIELDS}
        if record.product_type is None or self._cache.get(record.udid) == entry:
            return
        self._cache[record.udid] = entry
        _save_cache(self._cache)

    async def _mount_over_lockdown(self, record: DeviceRecord, lockdown: Any) -> None:
        try:
            with contextlib.suppress(AlreadyMountedError):
                await auto_mount(lockdown)
            record.developer_image = True
            record.error = None
        except Exception as e:
            record.error = f"Mounting the Developer Disk Image failed: {e}"
            logger.warning("mount on %s failed: %r", record.udid, e)

    def _record(self, udid: Optional[str]) -> DeviceRecord:
        if not udid:
            raise RpcError("invalidParams", "Missing udid")
        record = self.records.get(udid)
        if record is None or not record.attached:
            raise RpcError("deviceNotFound", f"Device {udid} is not attached")
        return record

    async def broadcast(self) -> None:
        message = protocol.encode({"method": "devicesChanged", "params": {"devices": self.device_list()}})
        for writer in list(self.subscribers):
            try:
                writer.write(message)
                await writer.drain()
            except Exception:
                self.subscribers.discard(writer)

    def device_list(self) -> list[dict[str, Any]]:
        return [record.to_json() for record in self.records.values()]

    # MARK: Onboarding

    async def start_wireless_pairing(self, writer: asyncio.StreamWriter) -> dict[str, Any]:
        async with self._wireless_lock:
            # serve_client dispatches requests in tasks. EOF can close the
            # socket before a queued start request gets its first turn.
            if writer.is_closing():
                raise RpcError("disconnected", "The nearby pairing client disconnected")
            if self._wireless_pairing is not None:
                if self._wireless_pairing.active:
                    raise RpcError("pairingBusy", "A nearby pairing window is already open")
                await self._wireless_pairing.close()
            pairing = WirelessPairing(self._wireless_paired)
            self._wireless_pairing, self._wireless_owner = pairing, writer
            try:
                await pairing.start()
            except Exception as e:
                raise RpcError("discoveryFailed", f"Cannot start nearby pairing. Check local network access for {identity.display_name()}.") from e
            return pairing.snapshot()

    def wireless_pairing(self, params: dict[str, Any], writer: asyncio.StreamWriter) -> WirelessPairing:
        pairing = self._wireless_pairing
        if (pairing is None or self._wireless_owner is not writer
                or params.get("sessionID") != pairing.session_id):
            raise RpcError("pairingNotFound", "This nearby pairing session has ended")
        return pairing

    async def stop_wireless_pairing(self, writer: asyncio.StreamWriter, session_id: Optional[str] = None) -> None:
        async with self._wireless_lock:
            pairing = self._wireless_pairing
            if (pairing is not None and self._wireless_owner is writer
                    and (session_id is None or session_id == pairing.session_id)):
                await pairing.close()
                self._wireless_pairing = self._wireless_owner = None

    async def _wireless_paired(self, device: PairedDevice) -> None:
        for discovery in DISCOVERIES:
            if isinstance(discovery, NetworkDiscovery):
                discovery.remember(device.identifier)
        record = self.records.get(device.identifier)
        if record is None or not record.attached:
            record = DeviceRecord(device.identifier, NETWORK)
            self.records[device.identifier] = record
        record.paired = record.wireless = True
        if record.connection == NETWORK:
            self._probe_network(record)
            record.developer_mode = True
        record.name, record.product_type = device.name, device.model
        self._remember(record)
        await self.broadcast()

    def _ios_record(self, udid: Optional[str]) -> DeviceRecord:
        record = self._record(udid)
        if record.platform != "ios":
            raise RpcError("unsupported", "This service is only available for iOS devices; Android uses USB debugging")
        if record.is_simulator:
            raise RpcError("unsupported", "iOS simulators are controlled through CoreSimulator, not device services")
        return record

    async def pair(self, udid: str) -> None:
        record = self._ios_record(udid)
        lockdown = await discovery_for(record.connection).lockdown(udid)
        try:
            if not lockdown.paired:
                await lockdown.pair(timeout=120)
        except Exception as e:
            raise RpcError("pairingFailed", f"Pairing was not accepted on the device: {e}") from e
        finally:
            with contextlib.suppress(Exception):
                await lockdown.close()
        await self.probe(udid)

    async def device_renamed(self, udid: str, name: Any) -> None:
        record = self.records.get(udid)
        if record is None or record.platform != "ios" or record.is_simulator:
            raise RpcError("deviceNotFound", "The renamed iPhone or iPad is no longer listed")
        if not isinstance(name, str) or not name.strip():
            raise RpcError("invalidParams", "Missing device name")
        record.name = name
        self._remember(record)
        await self.broadcast()

    async def set_system_wifi(self, udid: str, enabled: Any) -> None:
        """What Finder's "Show this iPhone when on Wi-Fi" does; it needs the cable."""
        if not isinstance(enabled, bool):
            raise RpcError("invalidParams", "Missing enabled")
        record = self._ios_record(udid)
        if record.connection != USB:
            raise RpcError("needsUsb", "This step needs the device connected to this Mac with a USB cable")
        lockdown = await discovery_for(USB).lockdown(udid)
        try:
            await lockdown.set_enable_wifi_connections(enabled)
        finally:
            with contextlib.suppress(Exception):
                await lockdown.close()
        record.system_wifi = enabled
        await self.broadcast()

    async def set_remote_address(self, udid: Any, address: Any) -> dict[str, Any]:
        """Store where a physical iOS device is reachable beyond the local network.

        It is used only with this Mac's own RemotePairing record, as any Wi-Fi connection is. The
        device need not be attached: it may be away already, which is the point.
        """
        if not isinstance(udid, str) or not udid:
            raise RpcError("invalidParams", "Missing udid")
        if address is not None and not isinstance(address, str):
            raise RpcError("invalidParams", "The address must be a string, or null to clear it")
        record = self.records.get(udid)
        if record is not None and (record.platform != "ios" or record.is_simulator):
            raise RpcError("unsupported", "Remote addresses are for physical iPhone and iPad devices")
        if record is None and udid not in wireless_identities():
            raise RpcError("deviceNotFound", f"Device {udid} is not known; connect it with USB once first")
        network = _network_discovery()
        if network is None:
            raise RpcError("unsupported", "Network discovery is not available")
        try:
            stored = network.remote.set(udid, address)
        except ValueError as error:
            raise RpcError("invalidParams", str(error)) from None
        network.remote_address_changed(udid)
        logger.info("remote.address.%s udid=%s", "set" if stored else "cleared", udid)
        if record is not None:
            record.remote_address = stored
            await self.broadcast()
        return {"remoteAddress": stored}

    async def reveal_developer_mode(self, udid: str) -> None:
        record = self._ios_record(udid)
        lockdown = await discovery_for(record.connection).lockdown(udid)
        try:
            await AmfiService(lockdown).reveal_developer_mode_option_in_ui()
        finally:
            with contextlib.suppress(Exception):
                await lockdown.close()

    async def mount_developer_image(self, udid: str) -> None:
        record = self._ios_record(udid)
        if record.image_needs_tunnel:
            await self.open_device(udid)
            return
        async with self._lock(udid):
            lockdown = await discovery_for(record.connection).lockdown(udid)
            try:
                await self._mount_over_lockdown(record, lockdown)
            finally:
                with contextlib.suppress(Exception):
                    await lockdown.close()
        await self.broadcast()
        if record.error:
            raise RpcError("mountFailed", record.error)

    # MARK: Workers

    async def open_device(self, udid: str) -> dict[str, Any]:
        record = self._record(udid)
        if record.is_simulator:
            # The client drives the simulator in-process; there is no worker to start.
            if record.state != "ready":
                raise RpcError("deviceNotReady", f"{record.name} is not booted")
            return {"udid": udid, "platform": record.platform,
                    "productVersion": record.product_version, "services": []}
        async with self._lock(udid):
            record = self._record(udid)
            worker = self.workers.get(udid)
            if worker is not None and worker.stopping:
                await worker.wait_closed()
                if self.workers.get(udid) is worker:
                    del self.workers[udid]
                worker = None
                record = self._record(udid)
            if worker is None or worker.process.returncode is not None:
                if record.state == "probing" or record.state == "developerImageMissing":
                    await self.probe(udid)
                if record.state != "ready":
                    raise RpcError("notReady", f"{record.to_json()['name']} is not ready: {record.state}")
                worker = await self._spawn_worker(record)
        info = await asyncio.wait_for(asyncio.shield(worker.ready), WORKER_START_TIMEOUT)
        async with self._lock(udid):
            self._record(udid)
            if self.workers.get(udid) is not worker or worker.stopping or worker.process.returncode is not None:
                raise RpcError("disconnected", "The device session closed while it was opening")
        result = {"udid": udid, "platform": record.platform,
                  "productVersion": info.get("productVersion") or record.product_version, "services": info.get("services", [])}
        if record.platform == "android":
            result["display"] = info["display"]
        return result

    async def _spawn_worker(self, record: DeviceRecord) -> WorkerHandle:
        if record.platform == "android":
            if not self.android.adb_path or not record.adb_serial:
                raise RpcError("adbUnavailable", "ADB not found; install Android platform-tools or set PHONEUSE_ADB")
            arguments = ["devicehubd.android_worker", "--adb", self.android.adb_path, "--serial", record.adb_serial]
        else:
            arguments = ["devicehubd.worker", "--udid", record.udid, "--connection", record.connection]
        environment = None
        network = discovery_for(NETWORK) if record.platform == "ios" and record.connection == NETWORK else None
        if isinstance(network, NetworkDiscovery):
            environment = {**os.environ, ENDPOINTS_ENV: json.dumps(network.endpoints(record.udid))}
        process = await asyncio.create_subprocess_exec(
            sys.executable, "-m", *arguments,
            stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, env=environment,
            limit=WORKER_READ_LIMIT,
        )
        loop = asyncio.get_running_loop()
        worker = WorkerHandle(process, loop.create_future())
        self.workers[record.udid] = worker
        record.session = "opening"
        record.error = None
        await self.broadcast()
        asyncio.create_task(self._read_worker(record, worker))
        return worker

    async def _read_worker(self, record: DeviceRecord, worker: WorkerHandle) -> None:
        assert worker.process.stdout is not None
        failure: Optional[dict[str, Any]] = None
        while True:
            try:
                line = await worker.process.stdout.readline()
            except (ValueError, OSError, asyncio.IncompleteReadError) as error:
                failure = {"code": "workerProtocolError", "message": f"Cannot read device worker reply: {error}"}
                worker.stop()
                break
            if not line:
                break
            try:
                message = protocol.decode(line)
            except ValueError:
                continue
            event = message.get("event")
            if event == "ready":
                worker.info = message
                if not worker.ready.done():
                    if worker.stopping:
                        worker.ready.set_exception(RpcError("disconnected", "The device session is closing"))
                    else:
                        worker.ready.set_result(message)
                if self.workers.get(record.udid) is worker and not worker.stopping:
                    record.session = "open"
                    if record.platform == "ios":
                        record.developer_image = True
                    record.product_version = message.get("productVersion") or record.product_version
                    if record.platform == "ios" and not record.is_simulator:
                        record.name = message.get("deviceName") or record.name
                        record.product_type = message.get("productType") or record.product_type
                        record.build_version = message.get("buildVersion") or record.build_version
                        self._remember(record)
                    await self.broadcast()
            elif event in ("failed", "closed"):
                failure = message.get("error")
            elif "id" in message:
                future = worker.pending.get(message["id"])
                if future is not None and not future.done():
                    if "error" in message:
                        error = message["error"]
                        future.set_exception(RpcError(error.get("code", "internal"), error.get("message", "")))
                    else:
                        future.set_result(message.get("result"))
        await worker.process.wait()
        error = RpcError(
            (failure or {}).get("code", "disconnected"),
            (failure or {}).get("message", "The device worker exited"),
        )
        if not worker.ready.done():
            worker.ready.set_exception(error)
        for future in worker.pending.values():
            if not future.done():
                future.set_exception(error)
        if failure and failure.get("code") == WIRELESS_REJECTED and record.connection == NETWORK:
            record.wireless_rejected = True
            record.wireless = False
        if self.workers.get(record.udid) is worker:
            del self.workers[record.udid]
            record.session = "failed" if failure and failure.get("code") != "disconnected" else "closed"
            record.error = failure.get("message") if failure else None
            await self.broadcast()

    async def _worker(self, udid: str) -> WorkerHandle:
        await self.open_device(udid)
        worker = self.workers.get(udid)
        if worker is None:
            raise RpcError("disconnected", "The device worker has exited")
        return worker

    async def close_device(self, udid: str) -> None:
        if not udid:
            raise RpcError("invalidParams", "Missing udid")
        async with self._lock(udid):
            worker = self.workers.get(udid)
            if worker is not None:
                # Keep the worker registered and the device lock held until exit.
                # A simultaneous open must not overlap a late touch release from
                # the old input channel with input from a replacement channel.
                await worker.wait_closed()
                if self.workers.get(udid) is worker:
                    del self.workers[udid]
            record = self.records.get(udid)
            if record is not None:
                record.session = "closed"
                await self.broadcast()

    # MARK: Client connections

    async def android_command(self, params: dict[str, Any]) -> Any:
        if any(not isinstance(value, str) for value in params.values()):
            raise RpcError("invalidParams", "Android command parameters must be strings")
        record = self._record(params.get("udid"))
        if record.platform != "android":
            raise RpcError("unsupported", "androidCommand requires an Android device")
        worker = await self._worker(record.udid)
        action = params.get("action")
        if action == "describeUI":
            # UI Automator waits for idle. Keep preview touches and key releases responsive.
            try:
                async with asyncio.timeout(15), worker.hierarchy_lock:
                    dump = await self.android.command("-s", record.adb_serial, "shell", "-tt", *DUMP_COMMAND, timeout=10)
                    return ui_tree(dump)
            except TimeoutError:
                raise RpcError("timeout", "Android UI hierarchy timed out. Retry when the screen is settled.") from None
            except OSError:
                raise RpcError("uiHierarchyUnavailable", "Cannot read the UI hierarchy through ADB. Check the device connection.") from None
        # Unlock also uses UI Automator, which allows only one inspection at a time.
        inspection = worker.hierarchy_lock if action in {"prepareUnlock", "submitUnlockPIN"} else contextlib.nullcontext()
        async with inspection, worker.command_lock:
            try:
                result = await worker.call("androidCommand", params, timeout=65)
                if params.get("action") in {"rotate", "restoreRotation"} and "display" in result:
                    worker.ready.result()["display"] = result["display"]
                return result
            except asyncio.TimeoutError as error:
                # The action may already have executed. Close the session rather
                # than replaying it or letting subsequent input race a late result.
                worker.stop()
                raise RpcError("timeout", "Android command timed out; the session was closed without replaying it") from error

    async def android_video(self, method: str, params: dict[str, Any]) -> Any:
        """Starts or stops an Android video or audio relay in the device's worker."""
        if any(not isinstance(value, str) for value in params.values()):
            raise RpcError("invalidParams", "Android video parameters must be strings")
        udid = params.get("udid")
        if method in {"stopAndroidVideo", "stopAndroidAudio"}:
            if not isinstance(udid, str) or not udid.startswith("android:") or not params.get("token"):
                raise RpcError("invalidParams", "Missing Android device or video token")
            # A delayed stop must never open a replacement device worker. The
            # worker additionally checks the instance token before stopping it.
            worker = self.workers.get(udid)
            if worker is None or worker.stopping or worker.process.returncode is not None:
                return {}
            return await worker.call(method, {"token": params["token"]}, timeout=35)
        record = self._record(udid)
        if record.platform != "android":
            raise RpcError("unsupported", "Android video requires an Android device")
        worker = await self._worker(record.udid)
        # Serialize with control requests so worker stdin has no hidden queue of
        # long-running actions ahead of the bounded video startup timeout.
        async with worker.command_lock:
            return await worker.call(method, {}, timeout=35)

    async def android_web_inspector(self, params):
        record = self._record(params.get("udid"))
        serial = record.adb_serial
        if record.platform != "android" or record.adb_state != "device" or not serial:
            raise RpcError("notReady", "A ready, authorized ADB device is required")
        if not self.android.adb_path:
            raise RpcError("adbUnavailable", "ADB not found; install Android platform-tools or set PHONEUSE_ADB")
        inspector = self.android_inspectors.get(record.udid)
        if inspector is None or inspector.serial != serial:
            if inspector is not None:
                await inspector.close()
            inspector = self.android_inspectors[record.udid] = AndroidWebInspector(self.android, serial)
        return await inspector.command({key: value for key, value in params.items() if key != "udid"})

    async def android_files(self, method, params):
        record = self._record(params.get("udid"))
        serial = record.adb_serial
        if record.platform != "android" or record.adb_state != "device" or not serial:
            raise RpcError("notReady", "A ready, authorized ADB device is required")
        if method == "androidSandboxApps":
            return await android_sandbox.apps(self.android, serial)
        if method in {"mountSandbox", "sandboxMounts", "unmountSandbox"}:
            if method == "sandboxMounts" and record.udid not in self.android_mounts:
                return {"mounts": []}
            user = await android_sandbox.current_user(self.android, serial)
            manager = self.android_mounts.get(record.udid)
            if manager and manager.user != user:
                del self.android_mounts[record.udid]
                await manager.close()
                manager = self.android_mounts.get(record.udid)
            if method == "sandboxMounts":
                return {"mounts": manager.snapshot() if manager else []}
            if method == "unmountSandbox":
                if manager:
                    await manager.unmount(params.get("token"))
                return {}
            if manager is None:
                manager = self.android_mounts[record.udid] = android_sandbox.AndroidMounts(self.android, serial, user)
            return await manager.mount(params.get("bundleID"), params.get("label"))
        user = await android_sandbox.current_user(self.android, serial)
        sandbox = android_sandbox.AndroidSandbox(self.android, serial, params.get("bundleID"), user)
        if method == "androidSandboxList":
            return await sandbox.files(params.get("path", "."))
        if params.get("user", user) != user:
            raise RpcError("deviceChanged", "The active Android user changed during the download")
        data = await sandbox.read(params.get("path"), params.get("offset"), params.get("size"))
        return {"data": base64.b64encode(data).decode("ascii"), "user": user}

    async def device_performance(self, udid: Optional[str]) -> Any:
        record = self._record(udid)
        if record.platform == "android":
            if record.adb_state != "device" or not record.adb_serial:
                raise RpcError("deviceNotReady", "Android device is not ready")
            try:
                output = await self.android.command("-s", record.adb_serial, "shell", ANDROID_SAMPLE_SCRIPT, timeout=10)
            except TimeoutError:
                raise RpcError("timeout", "Android performance sampling timed out") from None
            except (OSError, ConnectionError) as error:
                raise RpcError("performanceUnavailable", f"Cannot read Android performance through ADB: {error}") from None
            return parse_android_sample(output)
        self._ios_record(udid)
        worker = await self._worker(record.udid)
        return await worker.call("performance", {}, timeout=20)

    async def device_diagnostics(self, method: str, params: dict[str, Any]) -> Any:
        """Crash reports and logs, for every platform."""
        record = self._record(params.get("udid"))
        params = {key: value for key, value in params.items() if key != "udid"}
        if record.platform == "ios" and not record.is_simulator:
            worker = await self._worker(record.udid)
            return await worker.call(method, params, timeout=60)
        serial = record.adb_serial
        if record.state != "ready" or (record.platform == "android" and not serial):
            raise RpcError("deviceNotReady", "The device is not ready")
        identifier = record.udid.removeprefix(PREFIX)
        try:
            if method == "crashReports":
                reports = SimulatorCrashReports(identifier) if record.is_simulator else AndroidCrashReports(self.android, serial)
                return await reports.command(params)
            logs = self.device_logs.get(record.udid)
            if logs is None:
                source = SimulatorLogSource(identifier) if record.is_simulator else AndroidLogSource(self.android, serial)
                logs = self.device_logs[record.udid] = DeviceLogs(source)
            return await logs.command(params)
        except TimeoutError:
            raise RpcError("timeout", "The device did not answer in time") from None
        except (OSError, ConnectionError) as error:
            raise RpcError("diagnosticsUnavailable", f"Cannot read the device's diagnostics: {error}") from None

    async def dispatch(self, method: str, params: dict[str, Any], writer: asyncio.StreamWriter) -> Any:
        udid = params.get("udid")
        if method == "devicePerformance":
            return await self.device_performance(udid)
        if method in {"crashReports", "deviceLogs"}:
            return await self.device_diagnostics(method, params)
        if method == "hello":
            return {"version": VERSION, "pid": os.getpid()}
        if method == "listDevices":
            return {"devices": self.device_list()}
        if method == "subscribe":
            self.subscribers.add(writer)
            return {"devices": self.device_list()}
        if method in {"androidLockState", "androidUnlockIdentity"}:
            record = self._record(udid)
            if record.platform != "android" or record.adb_state != "device" or not record.adb_serial:
                raise RpcError("deviceNotReady", "Android device is not ready")
            if method == "androidUnlockIdentity":
                output = await self.android.command("-s", record.adb_serial, "shell", "settings", "get", "secure", "android_id", timeout=3)
                return {"identity": parse_identity(output)}
            output = await self.android.command("-s", record.adb_serial, "shell", "dumpsys", "window", "policy", timeout=3)
            state = {"locked": parse_keyguard(output)}
            display_on = parse_screen_on(output)
            if display_on is not None:
                state["displayOn"] = display_on
            return state
        if method == "installApp":
            record = self._record(udid)
            if record.state != "ready" or record.is_simulator:
                raise RpcError("deviceNotReady", "Installation requires a ready physical device or Android emulator")
            if record.platform == "android":
                if not record.adb_serial:
                    raise RpcError("deviceNotReady", "Missing Android device serial")
                await install_apk(self.android, record.adb_serial, package_file(params.get("path"), ".apk"))
                return {}
            path = package_file(params.get("path"), ".ipa")
            worker = await self._worker(udid)
            return await worker.call(method, {"path": str(path)}, timeout=615)
        if method == "androidTools":
            # Clients that drive Android themselves must use this same adb: a second adb
            # version would restart the shared server and drop every device connection.
            if not self.android.adb_path:
                raise RpcError("adbUnavailable", "ADB not found; install Android platform-tools or set PHONEUSE_ADB")
            return {"adb": self.android.adb_path}
        if method == "startWirelessPairing":
            return await self.start_wireless_pairing(writer)
        if method == "wirelessPairingStatus":
            return self.wireless_pairing(params, writer).snapshot()
        if method == "pairNearbyDevice":
            identifier = params.get("deviceID")
            if not isinstance(identifier, str) or not identifier:
                raise RpcError("invalidParams", "Missing nearby device ID")
            self.wireless_pairing(params, writer).pair(identifier)
            return {}
        if method == "stopWirelessPairing":
            session_id = params.get("sessionID")
            if not isinstance(session_id, str) or not session_id:
                raise RpcError("invalidParams", "Missing nearby pairing session ID")
            await self.stop_wireless_pairing(writer, session_id)
            return {}
        if method == "pair":
            await self.pair(udid)
            return {}
        if method == "revealDeveloperMode":
            await self.reveal_developer_mode(udid)
            return {}
        if method == "setSystemWifi":
            await self.set_system_wifi(udid, params.get("enabled"))
            return {}
        if method == "setRemoteAddress":
            return await self.set_remote_address(udid, params.get("address"))
        if method == "mountDeveloperImage":
            await self.mount_developer_image(udid)
            return {}
        if method == "deviceRenamed":
            await self.device_renamed(udid, params.get("name"))
            return {}
        if method == "openDevice":
            return await self.open_device(udid)
        if method == "androidCommand":
            return await self.android_command(params)
        if method in {"startAndroidVideo", "stopAndroidVideo", "startAndroidAudio", "stopAndroidAudio"}:
            return await self.android_video(method, params)
        if method == "openService":
            self._ios_record(udid)
            worker = await self._worker(udid)
            return await worker.call("forward", {"service": params.get("service")})
        if method == "startMirror":
            self._ios_record(udid)
            worker = await self._worker(udid)
            forwarded = {"displayID": params["displayID"]} if params.get("displayID") is not None else {}
            return await worker.call("startMirror", forwarded, timeout=60)
        if method in {"androidSandboxApps", "androidSandboxList", "androidSandboxRead"} or (
                method in {"mountSandbox", "sandboxMounts", "unmountSandbox"} and
                isinstance(udid, str) and udid.startswith("android:")):
            return await self.android_files(method, params)
        if method == "interfaceOrientation":
            self._ios_record(udid)
            worker = await self._worker(udid)
            return await worker.call(method, {}, timeout=10)
        if method in {"mountSandbox", "sandboxMounts", "unmountSandbox", "appIcon"}:
            self._ios_record(udid)
            worker = await self._worker(udid) if method in {"mountSandbox", "appIcon"} else self.workers.get(udid or "")
            if worker is None:
                return {"mounts": []} if method == "sandboxMounts" else {}
            forwarded = {key: value for key, value in params.items() if key != "udid"}
            return await worker.call(method, forwarded, timeout=45)
        if method == "stopMirror":
            self._ios_record(udid)
            worker = self.workers.get(udid or "")
            if worker is not None:
                await worker.call("stopMirror", {})
            return {}
        if method == "webInspector" and isinstance(udid, str) and udid.startswith("android:"):
            return await self.android_web_inspector(params)
        if method in WORKER_SETTINGS_METHODS | WORKER_UI_METHODS | {"webInspector"}:
            self._ios_record(udid)
            worker = await self._worker(udid)
            forwarded = {key: value for key, value in params.items() if key != "udid"}
            return await worker.call(method, forwarded, timeout=40)
        if method == "closeDevice":
            await self.close_device(udid)
            return {}
        raise RpcError("unknownMethod", f"Unknown method {method}")

    async def serve_client(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        write_lock = asyncio.Lock()

        async def reply(message: dict[str, Any]) -> None:
            async with write_lock:
                writer.write(protocol.encode(message))
                await writer.drain()

        async def handle(message: dict[str, Any]) -> None:
            request_id = message.get("id")
            try:
                result = await self.dispatch(message.get("method", ""), message.get("params") or {}, writer)
                await reply({"id": request_id, "result": result})
            except RpcError as e:
                await reply({"id": request_id, "error": e.to_json()})
            except Exception as e:
                logger.exception("request %s failed", message.get("method"))
                await reply({"id": request_id, "error": {"code": "internal", "message": str(e)}})

        try:
            while line := await reader.readline():
                try:
                    message = protocol.decode(line)
                except ValueError:
                    continue
                asyncio.create_task(handle(message))
        except (ConnectionError, OSError):
            pass
        finally:
            self.subscribers.discard(writer)
            await self.stop_wireless_pairing(writer)
            with contextlib.suppress(Exception):
                writer.close()

    async def shutdown(self) -> None:
        workers = list(self.workers.values())
        # Start every worker's stop escalation first so a slow pairing teardown cannot delay it.
        for worker in workers:
            worker.stop()
        if self._wireless_owner is not None:
            await self.stop_wireless_pairing(self._wireless_owner)
        await asyncio.gather(*(worker.wait_closed() for worker in workers),
                             *(manager.close() for manager in self.android_mounts.values()),
                             *(inspector.close() for inspector in self.android_inspectors.values()),
                             *(logs.close() for logs in self.device_logs.values()), return_exceptions=True)
        self.android_mounts.clear()
        self.android_inspectors.clear()
        self.device_logs.clear()

    def kill_workers(self) -> None:
        """Last resort on daemon exit, safe from any thread: never leave device workers orphaned."""
        workers: list[WorkerHandle] = []
        with contextlib.suppress(RuntimeError):
            workers = list(self.workers.values())
        for worker in workers:
            if worker.process.returncode is None:
                with contextlib.suppress(OSError):
                    os.kill(worker.process.pid, signal.SIGKILL)
