"""Read the default display's live geometry without transferring a screenshot."""

from dataclasses import dataclass, field
import re
import subprocess

from devicehubd.protocol import RpcError


@dataclass(frozen=True)
class DisplayGeometry:
    width: int
    height: int
    rotation: int
    physical_id: str | None = None
    active: bool = True


@dataclass(frozen=True)
class DisplayPanel:
    """What the preview draws a panel with; neither value affects input."""
    cutouts: list[list[float]] = field(default_factory=list)
    # Pixels per 160 dp as the panel was built, whatever display size the user picked.
    density: int | None = None


def parse_display_geometry(output: str, *, allow_inactive: bool = False) -> DisplayGeometry:
    sleeping = None
    for line in output.splitlines():
        if "Viewport" not in line or not re.search(r"\bdisplayId=0(?!\d)", line):
            continue
        active = not re.search(r"\bisActive=(?:false|\[0\])", line)
        if not active and not allow_inactive:
            continue
        orientation = re.search(r"\borientation=([0-3])\b", line)
        frame = re.search(r"\blogicalFrame=\[\s*(-?\d+),\s*(-?\d+),\s*(-?\d+),\s*(-?\d+)\s*\]", line)
        if orientation and frame:
            left, top, right, bottom = map(int, frame.groups())
            if right > left and bottom > top:
                physical = re.search(r"\buniqueId=local:(\d+)\b", line)
                geometry = DisplayGeometry(right - left, bottom - top, int(orientation[1]),
                                           physical[1] if physical else None, active)
                if active:
                    return geometry
                sleeping = geometry
    if sleeping is not None:
        return sleeping
    raise RpcError("displayCheckFailed", "Cannot read Android's default display geometry; no input was sent")


def read_display_geometry(adb_path: str, serial: str, *, allow_inactive: bool = False) -> DisplayGeometry:
    try:
        result = subprocess.run(
            [adb_path, "-s", serial, "shell", "dumpsys", "input"],
            capture_output=True, text=True, encoding="utf-8", errors="replace",
            timeout=2, check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        raise RpcError("displayCheckFailed", f"Cannot verify Android display geometry: {error}") from error
    if result.returncode:
        detail = (result.stderr or result.stdout).strip()[:1000]
        raise RpcError("displayCheckFailed", f"Cannot verify Android display geometry: {detail or 'ADB command failed'}")
    return parse_display_geometry(result.stdout, allow_inactive=allow_inactive)


_RECT = re.compile(r"Rect\((-?\d+), (-?\d+) - (-?\d+), (-?\d+)\)")
_DISPLAY_DEVICE = re.compile(r'DisplayDeviceInfo\{.*?uniqueId="([^"]*)", (\d+) x (\d+)')
_DENSITY = re.compile(r"\bdensity (\d+)\b")


def _panel_info(output: str, physical_id: str | None):
    """The built-in panel's info line and where its uniqueId and size match in it."""
    for line in output.splitlines():
        device = _DISPLAY_DEVICE.search(line)
        if not device or not device[1].startswith("local:"):
            continue
        if physical_id is None or device[1] == f"local:{physical_id}":
            return line, device
    return None


def parse_screen_cutouts(output: str, physical_id: str | None = None) -> list[list[float]]:
    """Punch holes and notches of the built-in panel, as ``[x, y, width, height]`` fractions
    of its upright portrait screen.

    The physical display's info lists the cutout's bounds in its natural orientation, so
    they hold however the device is turned. A landscape-natural panel turns into the
    portrait pose that Android reaches at ROTATION_90.
    """
    info = _panel_info(output, physical_id)
    if info is None:
        return []
    line, device = info
    width, height = int(device[2]), int(device[3])
    cutout = line.find("boundingRect=", device.end())
    if width <= 0 or height <= 0 or cutout < 0:
        return []
    bounds = line[cutout:line.find("}", cutout)]
    cutouts = []
    for match in _RECT.finditer(bounds):
        left, top = max(int(match[1]), 0), max(int(match[2]), 0)
        right, bottom = min(int(match[3]), width), min(int(match[4]), height)
        if right <= left or bottom <= top:
            continue
        if width > height:
            rect = (top / height, (width - right) / width, (bottom - top) / height, (right - left) / width)
        else:
            rect = (left / width, top / height, (right - left) / width, (bottom - top) / height)
        cutouts.append([round(value, 5) for value in rect])
    return cutouts


def parse_screen_density(output: str, physical_id: str | None = None) -> int | None:
    """The built-in panel's own density, or None when Android does not report one."""
    info = _panel_info(output, physical_id)
    density = _DENSITY.search(info[0], info[1].end()) if info else None
    return int(density[1]) or None if density else None


def read_display_panel(adb_path: str, serial: str, physical_id: str | None = None) -> DisplayPanel:
    """Only sizes and draws the preview, so an unreadable panel just reports nothing."""
    try:
        result = subprocess.run(
            [adb_path, "-s", serial, "shell", "dumpsys", "display"],
            capture_output=True, text=True, encoding="utf-8", errors="replace",
            timeout=2, check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return DisplayPanel()
    if result.returncode:
        return DisplayPanel()
    return DisplayPanel(parse_screen_cutouts(result.stdout, physical_id),
                        parse_screen_density(result.stdout, physical_id))
