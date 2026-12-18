"""Override the default display's logical size (``wm size``) for the lifetime of a session."""

import re
import subprocess
import time

from devicehubd.protocol import RpcError

# Smaller logical displays leave too little room for system bars; larger ones exceed what
# SurfaceFlinger and scrcpy's encoder accept on common devices.
MIN_SIDE, MAX_SIDE = 240, 8192
_SIZE = re.compile(r"(\d+)x(\d+)")


def parse_wm_size(output: str) -> tuple[tuple[int, int], tuple[int, int] | None]:
    """The physical size and any override, both in the display's natural orientation."""
    physical = override = None
    for line in output.splitlines():
        size = _SIZE.search(line)
        if not size:
            continue
        value = (int(size[1]), int(size[2]))
        if line.strip().startswith("Physical size:"):
            physical = value
        elif line.strip().startswith("Override size:"):
            override = value
    if physical is None or min(physical) <= 0:
        raise RpcError("displaySizeFailed", "Android did not report its display size")
    return physical, override


class AndroidDisplaySize:
    def __init__(self, adb_path, serial):
        self.adb_path, self.serial = adb_path, serial
        self.physical: tuple[int, int] | None = None
        # The override in place before this worker changed it; None when there was none.
        self.original: tuple[int, int] | None = None
        self.owner: str | None = None
        self.current: tuple[int, int] | None = None

    @property
    def is_overridden(self) -> bool:
        return self.owner is not None

    @property
    def natural_landscape(self) -> bool | None:
        return None if self.physical is None else self.physical[0] > self.physical[1]

    def _shell(self, *args) -> str:
        try:
            result = subprocess.run([self.adb_path, "-s", self.serial, "shell", *args],
                                    capture_output=True, text=True, timeout=3, check=False)
        except (OSError, subprocess.TimeoutExpired) as error:
            raise RpcError("displaySizeFailed", f"Android display size change failed: {error}") from error
        output = (result.stdout + result.stderr).strip()
        if result.returncode or any(word in output.lower() for word in ("error", "exception", "unknown command")):
            raise RpcError("displaySizeFailed", output[:500] or "Android rejected the display size")
        return output

    def _apply(self, size: tuple[int, int] | None) -> None:
        self._shell("wm", "size", f"{size[0]}x{size[1]}" if size else "reset")

    @staticmethod
    def validate(width: int, height: int) -> None:
        if not (MIN_SIDE <= width <= MAX_SIDE and MIN_SIDE <= height <= MAX_SIDE):
            raise RpcError("invalidParams", f"Android display width and height must be {MIN_SIDE} to {MAX_SIDE} pixels")

    def change(self, owner: str, size: tuple[int, int] | None, read_geometry):
        """Applies ``size`` (natural orientation) or the original size, then waits for the
        input viewport to report it. ``read_geometry`` reads the current viewport."""
        if self.owner is not None and self.owner != owner:
            raise RpcError("invalidState", "Another session is controlling the Android display size")
        if size is not None:
            self.validate(*size)
        physical, override = parse_wm_size(self._shell("wm", "size"))
        first_change = self.owner is None
        if first_change:
            if size is None:
                return None
            self.physical, self.original = physical, override
        target = size if size is not None else self.original
        try:
            self._apply(target)
            expected = target or physical
            geometry = self._settle(read_geometry, expected)
        except Exception:
            # Leave the display as the session found it.
            restore = self.original if first_change else self.current
            try:
                self._apply(restore)
            finally:
                if first_change:
                    self.owner = self.original = self.current = None
            raise
        if size is None:
            self.owner = self.original = self.current = None
        else:
            self.owner, self.current = owner, size
        return geometry

    @staticmethod
    def _settle(read_geometry, expected: tuple[int, int]):
        """Waits until the viewport shows ``expected`` in either orientation and stops changing."""
        deadline = time.monotonic() + 4
        previous = None
        while True:
            geometry = read_geometry()
            if sorted((geometry.width, geometry.height)) == sorted(expected) and geometry == previous:
                return geometry
            previous = geometry
            if time.monotonic() >= deadline:
                raise RpcError("displaySizeFailed", "Android did not switch to the requested display size")
            time.sleep(0.1)

    def restore(self, owner=None) -> bool:
        """Puts back the size this worker replaced. Returns whether anything was restored."""
        if self.owner is None or (owner is not None and self.owner != owner):
            return False
        original = self.original
        self.owner = self.original = self.current = None
        self._apply(original)
        return True
