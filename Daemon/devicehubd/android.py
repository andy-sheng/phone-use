"""ADB discovery only; importing this module never starts device-side code or changes a device."""

import asyncio
import os
import re
import shutil
from dataclasses import dataclass, replace
from pathlib import Path

from devicehubd.android_emulators import EMULATOR, is_valid_name

EMULATOR_PROPERTIES = "getprop sys.boot_completed; getprop ro.boot.qemu.avd_name; getprop ro.kernel.qemu.avd_name"


def android_assets_dir() -> Path | None:
    """The packaged app's ``Contents/Resources/android``; unset in development."""
    value = os.environ.get("PHONEUSE_ANDROID_ASSETS")
    return Path(value).expanduser() if value else None


def find_adb() -> str | None:
    """An explicit override wins, including when it is invalid (do not silently switch servers).

    A user-installed adb is preferred over the bundled copy. adb clients kill a running
    server of a different version, so a bundled adb that differs from Android Studio's
    would repeatedly restart the user's server and drop every device connection.
    """
    override = os.environ.get("PHONEUSE_ADB")
    if override:
        candidate = Path(override).expanduser()
        resolved = str(candidate) if candidate.is_file() else shutil.which(override)
        return resolved if resolved and os.access(resolved, os.X_OK) else None
    candidates = [shutil.which("adb")]
    for variable in ("ANDROID_HOME", "ANDROID_SDK_ROOT"):
        if os.environ.get(variable):
            candidates.append(str(Path(os.environ[variable]) / "platform-tools" / "adb"))
    candidates += [
        str(Path.home() / "Library/Android/sdk/platform-tools/adb"),
        str(Path.home() / "Android/Sdk/platform-tools/adb"),
        "/opt/homebrew/bin/adb", "/usr/local/bin/adb",
    ]
    if bundled := android_assets_dir():
        candidates.append(str(bundled / "platform-tools" / "adb"))
    else:
        # setup-dev.sh prepares the standalone tools here; no Android Studio or PATH
        # changes are needed when running directly from the checkout.
        candidates.append(str(Path(__file__).resolve().parents[2] / ".build/android/platform-tools/adb"))
    return next((path for path in candidates if path and Path(path).is_file() and os.access(path, os.X_OK)), None)


@dataclass(frozen=True)
class AndroidAttachment:
    serial: str
    state: str
    connection: str
    name: str
    model: str | None = None
    # Counts connections to this ADB server; another emulator can take over a serial.
    transport: str | None = None
    # The AVD an emulator runs, once known, and whether its Android has finished booting.
    avd: str | None = None
    booted: bool = True

    @property
    def udid(self) -> str:
        return "android:" + self.serial


def parse_devices(output: str) -> list[AndroidAttachment]:
    devices = []
    for line in output.splitlines():
        line = line.strip()
        if not line or line.startswith(("List of devices", "*", "adb:")):
            continue
        fields = line.split()
        if len(fields) < 2:
            continue
        serial, state = fields[:2]
        # adb emits "no permissions (...)" as a multi-word state.
        if state == "no" and len(fields) > 2 and fields[2] == "permissions":
            state = "noPermissions"
        properties = dict(field.split(":", 1) for field in fields[2:] if ":" in field)
        model = properties.get("model")
        if serial.startswith("emulator-"):
            connection = EMULATOR
        elif "usb" in properties:
            connection = "usb"
        elif re.search(r":\d+$", serial) or "._tcp" in serial:
            connection = "network"
        else:
            connection = "usb"
        devices.append(AndroidAttachment(serial, state, connection,
                                         (model or serial).replace("_", " "), model,
                                         properties.get("transport_id")))
    return devices


class AndroidDiscovery:
    def __init__(self) -> None:
        self.adb_path: str | None = None
        self._emulators: dict[str, AndroidAttachment] = {}

    async def attached(self) -> list[AndroidAttachment]:
        self.adb_path = find_adb()
        if self.adb_path is None:
            return []
        devices = await asyncio.gather(*map(self._identify, parse_devices(await self.command("devices", "-l"))))
        self._emulators = {device.serial: device for device in devices if device.connection == EMULATOR}
        return devices

    async def _identify(self, device: AndroidAttachment) -> AndroidAttachment:
        """Adds the AVD of an emulator, and whether it has booted. Both are asked for until known."""
        if device.connection != EMULATOR:
            return device
        known = self._emulators.get(device.serial)
        if known is None or known.transport != device.transport:
            known = replace(device, avd=None, booted=False)
        avd, booted = known.avd, known.booted and device.state == "device"
        try:
            if device.state == "device" and not (avd and booted):
                output = await self.command("-s", device.serial, "shell", EMULATOR_PROPERTIES, timeout=3)
                completed, *names = [line.strip() for line in output.splitlines()] or [""]
                booted = completed == "1"
                avd = avd or next(filter(is_valid_name, names), None)
            if avd is None:
                # The emulator's console answers before Android accepts ADB.
                names = (await self.command("-s", device.serial, "emu", "avd", "name", timeout=3)).split()
                avd = next((name for name in names[:1] if name != "OK" and is_valid_name(name)), None)
        except (OSError, asyncio.TimeoutError):
            pass
        return replace(device, avd=avd, booted=booted)

    async def command(self, *arguments: str, timeout: float = 8) -> str:
        return (await self.command_bytes(*arguments, timeout=timeout)).decode("utf-8", errors="replace")

    async def command_bytes(self, *arguments: str, timeout: float = 8) -> bytes:
        if not self.adb_path:
            raise FileNotFoundError("ADB not found; install Android platform-tools or set PHONEUSE_ADB")
        process = await asyncio.create_subprocess_exec(
            self.adb_path, *arguments, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
        )
        try:
            stdout, stderr = await asyncio.wait_for(process.communicate(), timeout)
        except BaseException:
            if process.returncode is None:
                process.kill()
            await process.wait()
            raise
        if process.returncode:
            raise ConnectionError(stderr.decode("utf-8", errors="replace").strip() or "ADB command failed")
        return stdout

    async def version(self, serial: str) -> str | None:
        return (await self.command("-s", serial, "shell", "getprop", "ro.build.version.release")).strip() or None
