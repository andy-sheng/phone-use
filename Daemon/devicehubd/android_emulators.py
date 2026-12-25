"""Android Virtual Devices (AVDs) installed on this Mac; importing this module never starts one.

A booted emulator is an ordinary ADB device, ``android:emulator-5554``. Any other AVD is listed as
``avd:<name>`` with the power state an iOS simulator would report, so that a client can start it,
wait for it or manage it. Clients do those through the Android SDK themselves.
"""

import ctypes
import os
import re
from dataclasses import dataclass, replace
from pathlib import Path

EMULATOR = "emulator"
PREFIX = "avd:"
BOOTED, BOOTING, SHUTDOWN, SHUTTING_DOWN = "Booted", "Booting", "Shutdown", "Shutting Down"
_NAME = re.compile(r"[A-Za-z0-9._][A-Za-z0-9._-]{0,127}")


def is_valid_name(name: str) -> bool:
    return _NAME.fullmatch(name) is not None


@dataclass(frozen=True)
class AVD:
    identifier: str
    name: str
    directory: Path
    version: str | None = None
    state: str = SHUTDOWN

    @property
    def udid(self) -> str:
        return PREFIX + self.identifier


def find_emulator(adb_path: str) -> Path | None:
    """The SDK's emulator tool, from the SDK the environment names, the one that holds adb, or
    Android Studio's default one. ``AndroidEmulators.emulatorPath`` looks in the same places."""
    roots = [Path(value) for variable in ("ANDROID_HOME", "ANDROID_SDK_ROOT") if (value := os.environ.get(variable))]
    roots += [Path(adb_path).resolve().parent.parent, Path.home() / "Library/Android/sdk"]
    return next((path for root in roots if os.access(path := root / "emulator/emulator", os.X_OK)), None)


def avd_home() -> Path:
    """The one folder the SDK tools keep AVDs in."""
    if value := os.environ.get("ANDROID_AVD_HOME"):
        return Path(value)
    if value := os.environ.get("ANDROID_USER_HOME"):
        return Path(value) / "avd"
    return Path.home() / ".android/avd"


def read_ini(path: Path) -> dict[str, str]:
    lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    pairs = (line.split("=", 1) for line in lines if "=" in line and not line.lstrip().startswith("#"))
    return {key.strip(): value.strip() for key, value in pairs}


def _process_path(pid: int) -> str:
    buffer = ctypes.create_string_buffer(4096)
    length = ctypes.CDLL("/usr/lib/libproc.dylib").proc_pidpath(pid, buffer, len(buffer))
    return os.fsdecode(buffer.value) if length > 0 else ""


def emulator_pid(directory: Path) -> int | None:
    """The live emulator process that holds this AVD. One that crashed leaves its lock behind."""
    try:
        pid = int((directory / "hardware-qemu.ini.lock").read_text().strip("\0 \n"))
    except (OSError, ValueError):
        return None
    return pid if pid > 0 and "qemu" in _process_path(pid) else None


class AVDInventory:
    def __init__(self) -> None:
        self._parsed: dict[Path, tuple[tuple[int, ...], AVD]] = {}
        self._booted: dict[str, int] = {}

    def installed(self, adb_path: str) -> list[AVD]:
        """Every AVD the SDK's emulator could start; none without that tool."""
        emulator = find_emulator(adb_path)
        if emulator is None:
            return []
        avds = {}
        for ini in sorted(avd_home().glob("*.ini")):
            try:
                if is_valid_name(ini.stem):
                    avds[ini] = self._read(ini, emulator.parent.parent)
            except OSError:
                # Half created, half deleted, or on a disk that is not connected.
                continue
        self._parsed = {ini: self._parsed[ini] for ini in avds}
        return [replace(avd, state=self._state(avd)) for avd in avds.values()]

    def booted(self, avd: AVD) -> None:
        """Tells an emulator that is shutting down from one that is starting: both run without ADB."""
        if pid := emulator_pid(avd.directory):
            self._booted[avd.identifier] = pid

    def _state(self, avd: AVD) -> str:
        pid = emulator_pid(avd.directory)
        if pid is None:
            self._booted.pop(avd.identifier, None)
            return SHUTDOWN
        return SHUTTING_DOWN if self._booted.get(avd.identifier) == pid else BOOTING

    def _read(self, ini: Path, sdk: Path) -> AVD:
        """Reads an AVD's files again only once one of them changed."""
        cached = self._parsed.get(ini)
        if cached and cached[0] == self._stamp(ini, cached[1].directory):
            return cached[1]
        directory = Path(read_ini(ini).get("path") or ini.with_suffix(".avd"))
        if not directory.is_dir():
            directory = ini.with_suffix(".avd")
        config = read_ini(directory / "config.ini")
        avd = AVD(ini.stem, config.get("avd.ini.displayname") or ini.stem.replace("_", " "), directory,
                  self._version(config, sdk))
        self._parsed[ini] = (self._stamp(ini, directory), avd)
        return avd

    @staticmethod
    def _stamp(ini: Path, directory: Path) -> tuple[int, ...]:
        files = [ini.stat(), (directory / "config.ini").stat()]
        return tuple(value for file in files for value in (file.st_mtime_ns, file.st_size, file.st_ino))

    @staticmethod
    def _version(config: dict[str, str], sdk: Path) -> str | None:
        """The Android version of the system image; the AVD itself records only an API level."""
        if not (image := config.get("image.sysdir.1")):
            return None
        try:
            properties = read_ini(sdk / image / "build.prop")
        except OSError:
            return None
        return properties.get("ro.build.version.release") or properties.get("ro.system.build.version.release")
