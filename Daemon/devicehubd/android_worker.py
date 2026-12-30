"""One serialized Android device per worker: scrcpy input plus native-pixel screenshots."""

import argparse
import asyncio
import base64
import contextlib
import io
import logging
import math
import os
import re
import signal
import subprocess
import sys
import threading
import time
import unicodedata
import uuid
from typing import Any

from devicehubd import android_unlock, protocol
from devicehubd.android_control import ACTION_DOWN, ACTION_MOVE, ACTION_UP, KEY_DOWN, KEY_UP, AdbDriver
from devicehubd.android_display import DisplayPanel, read_display_geometry, read_display_panel
from devicehubd.android_display_size import AndroidDisplaySize
from devicehubd.android_rotation import AndroidRotation
from devicehubd.android_video import (
    WAKEFULNESS_COMMAND, WAKEFULNESS_TIMEOUT, AndroidVideoManager, parse_display_on,
)
from devicehubd.keyboard import preview_keys
from devicehubd.lifetime import WORKER_EXIT_DEADLINE, exit_after
from devicehubd.protocol import RpcError

logger = logging.getLogger("devicehubd.android")
# "wake" is KEYCODE_WAKEUP: it turns a sleeping display on and, unlike Home or the power button,
# does nothing when the display is on already. Home does not wake Android. "screenshot" is
# KEYCODE_SYSRQ, the system screenshot key: unlike screencap it saves the picture on the device.
KEYS = {"home": 3, "back": 4, "volume_up": 24, "volume_down": 25, "lock": 26, "screenshot": 120, "app_switch": 187,
        "wake": 224}
# Up to Android 11 the screenshot combination acts only once its keys have been down for 500 ms.
COMBINATION_HOLD = 0.6
# USB HID usage -> Android KeyEvent.KEYCODE_* on the US keyboard.
KEYBOARD_CODES = {
    **{usage: 29 + usage - 4 for usage in range(4, 30)},   # A–Z
    **{usage: 8 + usage - 30 for usage in range(30, 39)},  # 1–9
    39: 7, 40: 66, 41: 111, 42: 67, 43: 61, 44: 62,      # 0, Enter, Escape, Backspace, Tab, Space
    45: 69, 46: 70, 47: 71, 48: 72, 49: 73, 51: 74, 52: 75, 53: 68, 54: 55, 55: 56, 56: 76,
    74: 122, 75: 92, 76: 112, 77: 123, 78: 93, 79: 22, 80: 21, 81: 20, 82: 19,
}
KEYCODE_TAB, KEYCODE_ENTER, KEYCODE_PASTE = 61, 66, 279
# Newlines and tabs that end the text are pressed after the paste, so they submit or move focus.
TRAILING_KEYS = {"\n": KEYCODE_ENTER, "\t": KEYCODE_TAB}
TEXT_LIMIT = 10_000
# Android 7 (API 24) is the first release whose text views handle KEYCODE_PASTE.
PASTE_MIN_SDK = 24
TAP_HOLD = 0.05
# Reads of the PIN bouncer, re-showing it between reads, and 0.25 s checks for the unlock afterwards.
UNLOCK_KEYPAD_ATTEMPTS = 3
UNLOCK_VERIFY_POLLS = 16
SWIPE_STEP = 0.01
# scrcpy's PointersState.MAX_POINTERS.
MAX_FINGERS = 10
INPUT_START_WAIT = 20


def check_input_permission(adb_path: str, serial: str) -> None:
    """Injection is unacknowledged, so a denied INJECT_EVENTS permission would fail silently.

    KEYCODE_UNKNOWN has no visible action. Run this only when the caller first
    requests input, so connecting, screenshots and app launches stay independent
    of permission to inject touch/key events.
    """
    try:
        result = subprocess.run(
            [adb_path, "-s", serial, "shell", "input", "keyevent", "0"],
            capture_output=True, text=True, encoding="utf-8", errors="replace",
            timeout=5, check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        raise RpcError("inputCheckFailed", f"Cannot verify Android input permission: {error}") from error
    detail = (result.stdout + "\n" + result.stderr).strip()
    if "INJECT_EVENTS" in detail or "SecurityException" in detail:
        raise RpcError(
            "inputNotAllowed",
            "Android refused to inject touches or keys. Turn on “USB debugging (Security settings)” in "
            "Developer options (a separate switch on Xiaomi, Redmi and similar devices), confirm on the "
            "phone and try again. Restart the phone if the system asks for it.",
        )
    if result.returncode:
        raise RpcError("inputCheckFailed", f"Cannot verify Android input permission: {detail[:2000] or 'ADB command failed'}")


def read_display_awake(adb_path: str, serial: str) -> bool | None:
    """Whether Android considers the default display on, from the power service; None when unknown.
    A panel turned off with SET_DISPLAY_POWER still counts as on."""
    try:
        result = subprocess.run([adb_path, "-s", serial, "shell", WAKEFULNESS_COMMAND], capture_output=True,
                                timeout=WAKEFULNESS_TIMEOUT, check=False)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return parse_display_on(result.stdout)


def clipboard_text(text: Any) -> tuple[str, list[int]]:
    """Splits text into the part pasted in one go and the Enter/Tab keys pressed after it.

    The paste inserts the text regardless of the active input method, which would otherwise
    compose typed letters (for example into Pinyin candidates).
    """
    if not isinstance(text, str) or not 1 <= len(text) <= TEXT_LIMIT:
        raise RpcError("invalidParams", f"Text must contain 1–{TEXT_LIMIT} Unicode code points per call")
    if any(unicodedata.category(char) in ("Cc", "Cs") and char not in TRAILING_KEYS for char in text):
        raise RpcError("invalidParams", "Unsupported control character in text. Only newline and tab are accepted")
    body = text.rstrip("".join(TRAILING_KEYS))
    return body, [TRAILING_KEYS[char] for char in text[len(body):]]


class AndroidDevice:
    """The GUI preview and other sessions share this device through separate owners.

    Each request carries the sending session's ``owner``. A touch held by one owner can
    only be moved or lifted by that owner; internal cleanup (rotation, close) lifts it
    regardless. Keys are held only within a single command, so they have no owner.
    """

    def __init__(self, adb_path: str, serial: str, *, driver_factory=AdbDriver,
                 permission_checker=check_input_permission,
                 geometry_reader=read_display_geometry,
                 panel_reader=read_display_panel,
                 awake_reader=read_display_awake,
                 stopped: threading.Event | None = None,
                 tap_hold: float = TAP_HOLD, swipe_step: float = SWIPE_STEP) -> None:
        self.adb_path, self.serial = adb_path, serial
        self._factory = driver_factory
        self._permission_checker = permission_checker
        self._geometry_reader = geometry_reader
        self._panel_reader = panel_reader
        self._awake_reader = awake_reader
        self.panel = DisplayPanel()
        self._tap_hold, self._swipe_step = tap_hold, swipe_step
        self._rotation: int | None = None
        self.rotation_control = AndroidRotation(adb_path, serial)
        self.size_control = AndroidDisplaySize(adb_path, serial)
        self.geometry_id = uuid.uuid4().hex
        # Every token this worker has handed out. A session opened with an earlier worker for this
        # device carries one it never issued: that session has expired, the display has not turned.
        self._issued_geometry_ids = {self.geometry_id}
        self._requires_geometry_id = False
        self._input_checked = False
        self._input_starting: threading.Thread | None = None
        self.stopped = stopped or threading.Event()
        self.driver = None
        self.width = self.height = 0
        self.held = False
        self.touch_owner: str | None = None
        self.touch_points: list[tuple[int, int]] = []  # Each finger that is down, in order.
        self.held_keys: set[int] = set()
        self.geometry_changed = False
        self.failed = False

    def start(self) -> dict[str, Any]:
        self.driver = self._factory(self.adb_path, self.serial)
        geometry = self._geometry_reader(self.adb_path, self.serial, allow_inactive=True)
        self.physical_id = geometry.physical_id
        self.width, self.height, self._rotation = geometry.width, geometry.height, geometry.rotation
        # The preview draws punch holes and notches, so it shows which way up the phone is, and
        # sizes the phone by its density, so it lines up with other devices.
        self.panel = self._panel_reader(self.adb_path, self.serial, geometry.physical_id)
        # A sleeping display has no live frame. Open from its viewport so prepareUnlock can wake it.
        if geometry.active:
            self._capture()
            self._check_geometry()
        # Start the input channel now so the first touch does not wait for it. Its failure only
        # surfaces when input is requested; screenshots and launches never need it.
        self._input_starting = threading.Thread(target=self._start_input_quietly, name="android-input-start",
                                                daemon=True)
        self._input_starting.start()
        return {"services": [], "display": self.display_info()}

    def display_info(self):
        info = {"pixelWidth": self.width, "pixelHeight": self.height, "pointScale": 1,
                "androidRotation": self._rotation, "geometryID": self.geometry_id,
                "screenCutouts": self.panel.cutouts}
        if self.panel.density:
            info["androidDensity"] = self.panel.density
        if self.size_control.is_overridden:
            # The panel letterboxes a logical display of another shape, so its cutouts no longer
            # line up, and the logical shape no longer tells which way up the panel is.
            info["screenCutouts"] = []
            info["screenSizeOverride"] = list(self.size_control.current)
            info["androidNaturalLandscape"] = self.size_control.natural_landscape
        return info

    def _adopt_geometry(self, geometry):
        self.physical_id = geometry.physical_id
        self.width, self.height, self._rotation = geometry.width, geometry.height, geometry.rotation
        self.geometry_changed = False
        self._requires_geometry_id = True
        self.geometry_id = uuid.uuid4().hex
        self._issued_geometry_ids.add(self.geometry_id)
        return {"display": self.display_info()}

    def _rotate(self, params, owner):
        direction = params.get("direction")
        if direction not in ("left", "right") or not owner:
            raise RpcError("invalidParams", "Rotation requires an owner and a left or right direction")
        self.release(owner)
        self._idle_touch()
        self._check_geometry()
        # Android ROTATION_90 is the device turned counterclockwise from its natural orientation.
        target = (self._rotation + (1 if direction == "left" else -1)) % 4
        geometry = self.rotation_control.turn(owner, target, lambda: self._geometry_reader(self.adb_path, self.serial))
        return self._adopt_geometry(geometry)

    def _set_display_size(self, params, owner):
        if not owner:
            raise RpcError("invalidParams", "Changing the display size requires an owner")
        size = None
        if params.get("reset") != "true":
            size = (self._side(params, "width"), self._side(params, "height"))
        self.release(owner)
        self._idle_touch()
        self._check_geometry()
        geometry = self.size_control.change(owner, size, lambda: self._geometry_reader(self.adb_path, self.serial))
        return {"display": self.display_info()} if geometry is None else self._adopt_geometry(geometry)

    def _side(self, params: dict[str, str], key: str) -> int:
        value = self._number(params, key, 1, 100_000)
        if not value.is_integer():
            raise RpcError("invalidParams", f"{key} must be a whole number of pixels")
        return int(value)

    def _restore_rotation(self, params, owner):
        """Restores this owner's rotation and display size."""
        restored = False
        if owner:
            try:
                restored = self.rotation_control.restore(owner)
            finally:
                restored = self.size_control.restore(owner) or restored
        if restored:
            self.geometry_changed = True
            # WindowManager applies restored sensor/app preferences asynchronously.
            # Wait for a stable viewport before advertising geometry to the next preview.
            geometry = self._geometry_reader(self.adb_path, self.serial)
            for _ in range(8):
                time.sleep(0.12)
                next_geometry = self._geometry_reader(self.adb_path, self.serial)
                if next_geometry == geometry:
                    return self._adopt_geometry(geometry)
                geometry = next_geometry
            raise RpcError("displayChanged", "Android display is still changing; reconnect the preview")
        return {}

    def _start_input_quietly(self) -> None:
        try:
            self.driver.start_input()
        except Exception as error:
            logger.info("Android input channel will retry on first input: %s", error)

    def _call(self, operation, *args):
        try:
            return operation(*args)
        except RpcError as error:
            if error.code == "timeout":
                self.failed = True
            raise

    def _capture(self):
        image = self._call(self.driver.capture, self.physical_id)
        width, height = image.size
        if width <= 0 or height <= 0:
            raise RpcError("invalidScreenshot", "Screenshot dimensions do not match the native display")
        # Screenshots validate their own dimensions. Coordinate-bearing input
        # separately checks live display metadata, including 180-degree turns.
        if self.geometry_changed or (width, height) != (self.width, self.height):
            self.geometry_changed = True
            with contextlib.suppress(Exception):
                self.release()
            raise RpcError("displayChanged", "Android screen size or orientation changed; close and reopen the device")
        return image

    @staticmethod
    def _number(params: dict[str, str], key: str, minimum: float, maximum: float,
                default: str | None = None) -> float:
        value = params.get(key, default)
        try:
            number = float(value) if isinstance(value, str) else math.nan
        except ValueError:
            number = math.nan
        if not math.isfinite(number) or not minimum <= number <= maximum:
            raise RpcError("invalidParams", f"{key} must be a string number in [{minimum}, {maximum}]")
        return number

    def _point(self, params: dict[str, str], x: str = "x", y: str = "y") -> tuple[int, int]:
        nx = self._number(params, x, 0, 1)
        ny = self._number(params, y, 0, 1)
        # Swift uses pixel / dimension; preserve those pixels and clamp the 1.0 edge.
        return min(round(nx * self.width), self.width - 1), min(round(ny * self.height), self.height - 1)

    def _idle_touch(self) -> None:
        if self.held:
            raise RpcError("invalidState", "A touch is already held; release it before starting another gesture")

    def _check_input(self) -> None:
        if not self._input_checked:
            self._permission_checker(self.adb_path, self.serial)
            # Failed checks are deliberately not cached: the user can grant the
            # device-side permission and retry in this same connected session.
            self._input_checked = True
        if self.stopped.is_set():
            raise RpcError("disconnected", "The Android session is closing")
        starting, self._input_starting = self._input_starting, None
        if starting is not None:
            starting.join(INPUT_START_WAIT)
        # Restarts a channel that failed to start or ended since.
        self.driver.start_input()
        if self.stopped.is_set():
            raise RpcError("disconnected", "The Android session is closing")

    def _check_geometry(self) -> None:
        # A screenshot on some phones takes over a second, stretching each drag into a long
        # press. Read live input-display metadata instead, including rotation.
        geometry = self._geometry_reader(self.adb_path, self.serial)
        if (self.geometry_changed or (geometry.width, geometry.height) != (self.width, self.height)
                or self._rotation is not None and geometry.rotation != self._rotation):
            self.geometry_changed = True
            raise RpcError("displayChanged", "Android screen size or orientation changed; close and reopen the device")
        self._rotation = geometry.rotation

    def _prepare_input(self) -> None:
        self._check_geometry()
        self._check_input()

    def _send_touch(self, action: int, point: tuple[int, int], finger: int = 0) -> None:
        self.touch_points[finger:finger + 1] = [point]
        self.driver.touch(action, *point, self.width, self.height, finger)

    def _lift(self) -> None:
        """The last finger that went down lifts first."""
        while self.touch_points:
            point = self.touch_points.pop()
            self.driver.touch(ACTION_UP, *point, self.width, self.height, len(self.touch_points))

    def release(self, owner: str | None = None) -> None:
        """Without an owner (internal cleanup), lifts any held touch."""
        if self.driver is None:
            return
        if self.held and (owner is None or self.touch_owner in (None, owner)):
            try:
                self._lift()
            finally:
                # A failed lift means the channel is gone; the next input starts a new one.
                self.held, self.touch_owner = False, None
                self.touch_points.clear()
        for key in list(self.held_keys):
            try:
                self.driver.key(KEY_UP, key)
            finally:
                self.held_keys.discard(key)

    def command(self, params: dict[str, str]) -> dict[str, Any]:
        if not isinstance(params, dict) or any(not isinstance(v, str) for v in params.values()):
            raise RpcError("invalidParams", "Android command parameters must be strings")
        action = params.get("action")
        owner = params.get("owner", "")
        if action == "release":
            self.release(owner)
            return {}
        if self.driver is None or self.stopped.is_set():
            raise RpcError("disconnected", "The Android session is closed")
        if self.failed:
            raise RpcError("invalidState", "An Android operation timed out; close and reopen the device")
        if (action in {"tap", "swipe", "touchPaths", "screenshot", "rotate", "setDisplaySize"}
                or action == "touch" and params.get("phase") != "ended"):
            token = params.get("geometryID")
            if (token is not None or self._requires_geometry_id) and token != self.geometry_id:
                if token is not None and token not in self._issued_geometry_ids:
                    raise RpcError("sessionExpired", "This Android session was opened before the device "
                                   "reconnected; open the device session again. Nothing was sent")
                raise RpcError("displayChanged", "Android rotation changed; reconnect this device session")
        handler = {
            "unlockIdentity": self._unlock_identity, "prepareUnlock": self._prepare_unlock,
            "submitUnlockPIN": self._submit_unlock_pin,
            "screenshot": self._screenshot, "touch": self._touch, "tap": self._tap,
            "swipe": self._swipe, "touchPaths": self._touch_paths, "press": self._press,
            "keyboardInput": self._keyboard_input, "launch": self._launch,
            "typeText": self._type_text, "readClipboard": self._read_clipboard,
            "writeClipboard": self._write_clipboard,
            "rotate": self._rotate, "restoreRotation": self._restore_rotation,
            "setDisplaySize": self._set_display_size, "setDisplayPower": self._set_display_power,
        }.get(action)
        if handler is None:
            raise RpcError("unknownMethod", f"Unknown Android action: {action}")
        try:
            return handler(params, owner) or {}
        except Exception:
            # Never replay a failed action. Only best-effort release of this owner's input is safe.
            with contextlib.suppress(Exception):
                self.release(owner)
            raise

    def _unlock_identity(self, params, owner):
        return {"identity": android_unlock.identity(self.adb_path, self.serial)}

    def _prepare_unlock(self, params, owner):
        adb, serial = self.adb_path, self.serial
        self._idle_touch()
        stage = params.get("stage")
        if stage != "keypad":
            android_unlock.shell(adb, serial, "input", "keyevent", "KEYCODE_WAKEUP")
            if not android_unlock.locked(adb, serial):
                return {"status": "already_unlocked"}
            android_unlock.shell(adb, serial, "wm", "dismiss-keyguard")
            self._pause(0.5)
            if not android_unlock.locked(adb, serial):
                return {"status": "unlocked"}
            # Read the keypad after any Keychain approval so its positions are fresh.
            if stage == "wake":
                return {"status": "needs_saved_pin"}
        ready = android_unlock.read_pin_keys(adb, serial) and android_unlock.locked(adb, serial)
        return {"status": "needs_saved_pin" if ready else "needs_user_unlock"}

    def _submit_unlock_pin(self, params, owner):
        pin = params.get("pin", "")
        if not re.fullmatch(r"(?:[0-9]{4}|[0-9]{6})", pin):
            raise RpcError("invalidParams", "Expected a numeric device PIN")
        self._idle_touch()
        self._check_input()
        adb, serial = self.adb_path, self.serial
        if params.get("identity") != android_unlock.identity(adb, serial):
            return {"status": "needs_user_unlock"}
        keys, status = self._unlock_keypad(adb, serial)
        if not keys or any(x >= self.width or y >= self.height for x, y in keys.values()):
            return {"status": status or "needs_user_unlock"}
        tracks_prompt = android_unlock.pin_prompt_visible(adb, serial)

        for index, digit in enumerate(pin):
            if index:
                self._pause(0.025)
            if not android_unlock.locked(adb, serial):
                return {"status": "unlock_unconfirmed" if index else "already_unlocked"}
            if tracks_prompt:
                visible = android_unlock.pin_prompt_visible(adb, serial)
            else:
                # Older SystemUI builds may omit the flag. Verify the same pad before continuing.
                visible = index == 0 or android_unlock.read_pin_keys(adb, serial, filled=True) == keys
            if not visible:
                return {"status": "unlock_unconfirmed" if index else "needs_user_unlock"}
            with self._momentary_touch(owner, keys[digit]):
                self._pause(self._tap_hold)

        self._pause(0.5)
        if not android_unlock.locked(adb, serial):
            return {"status": "unlocked"}
        # Only send Enter if the system still shows a filled PIN field.
        if android_unlock.read_pin_keys(adb, serial, filled=True) and android_unlock.locked(adb, serial):
            self.held_keys.add(66)
            self.driver.key(KEY_DOWN, 66)
            self.driver.key(KEY_UP, 66)
            self.held_keys.discard(66)
        # Some devices take a few seconds to verify a PIN after boot or a long sleep.
        for _ in range(UNLOCK_VERIFY_POLLS):
            self._pause(0.25)
            if not android_unlock.locked(adb, serial):
                return {"status": "unlocked"}
        return {"status": "unlock_unconfirmed"}

    def _unlock_keypad(self, adb, serial):
        """Reads the bouncer, showing it again if it is still animating in or the display slept
        while the PIN was fetched. Only an empty keypad is returned, so nothing is ever typed twice.
        Returns the keys, or None and the status to report instead."""
        for attempt in range(UNLOCK_KEYPAD_ATTEMPTS):
            if attempt:
                if not android_unlock.locked(adb, serial):
                    return None, "already_unlocked"
                android_unlock.shell(adb, serial, "input", "keyevent", "KEYCODE_WAKEUP")
                android_unlock.shell(adb, serial, "wm", "dismiss-keyguard")
                self._pause(0.6)
            keys = android_unlock.read_pin_keys(adb, serial)
            if keys:
                return keys, None
        return None, "needs_user_unlock"

    def _screenshot(self, params: dict[str, str], owner: str) -> dict[str, Any]:
        image = self._capture()
        buffer = io.BytesIO()
        image.save(buffer, format="PNG", compress_level=1)
        return {"png": base64.b64encode(buffer.getvalue()).decode("ascii"),
                "width": self.width, "height": self.height}

    def _touch(self, params: dict[str, str], owner: str) -> None:
        phase = params.get("phase")
        if phase == "ended":
            self.release(owner)
            return
        if phase not in {"began", "moved"}:
            raise RpcError("invalidParams", "Touch phase must be began, moved or ended")
        point = self._point(params)
        if phase == "began":
            self._idle_touch()
        elif not self.held:
            raise RpcError("invalidState", "No touch is held")
        elif self.touch_owner not in (None, owner):
            raise RpcError("invalidState", "The held touch belongs to another session")
        self._prepare_input()
        if phase == "began":
            self.held, self.touch_owner = True, owner  # Also released when the operation reports failure.
            self._send_touch(ACTION_DOWN, point)
        else:
            self._send_touch(ACTION_MOVE, point)

    @contextlib.contextmanager
    def _momentary_touch(self, owner: str, *starts: tuple[int, int]):
        """Presses a finger at each start for one gesture; on failure they stay held for command() to release."""
        self._idle_touch()
        self._prepare_input()
        self.held, self.touch_owner = True, owner
        for finger, start in enumerate(starts):
            self._send_touch(ACTION_DOWN, start, finger)
        yield
        self._lift()
        self.held, self.touch_owner = False, None

    def _pause(self, seconds: float) -> None:
        if self.stopped.wait(seconds):
            raise RpcError("disconnected", "The Android session is closing")

    def _tap(self, params: dict[str, str], owner: str) -> None:
        point = self._point(params)
        with self._momentary_touch(owner, point):
            self._pause(self._tap_hold)

    def _swipe(self, params: dict[str, str], owner: str) -> None:
        start = self._point(params, "fromX", "fromY")
        end = self._point(params, "toX", "toY")
        duration = round(self._number(params, "durationMs", 1, 30_000, "300")) / 1000
        with self._momentary_touch(owner, start):
            if start == end:
                self._pause(duration)  # A swipe that does not move is a long press.
                return
            steps = max(1, round(duration / self._swipe_step))
            for index in range(1, steps + 1):
                self._pause(duration / steps)
                fraction = index / steps
                point = (round(start[0] + (end[0] - start[0]) * fraction),
                         round(start[1] + (end[1] - start[1]) * fraction))
                self._send_touch(ACTION_MOVE, point)

    def _touch_paths(self, params: dict[str, str], owner: str) -> None:
        """Fingers go down together, follow a path each and lift together.

        ``paths`` is ``x,y x,y;x,y x,y``: fingers separated by semicolons, points by spaces. Every
        finger takes the whole duration, in equal time per segment.
        """
        paths = []
        for finger in params.get("paths", "").split(";"):
            points = [dict(zip(("x", "y"), point.split(","))) for point in finger.split(" ")]
            paths.append([self._point(point) for point in points])
        if len(paths) > MAX_FINGERS:
            raise RpcError("invalidParams", f"Android takes at most {MAX_FINGERS} fingers")
        duration = round(self._number(params, "durationMs", 1, 30_000, "500")) / 1000
        steps = max(1, round(duration / self._swipe_step), *(len(path) - 1 for path in paths))
        with self._momentary_touch(owner, *(path[0] for path in paths)):
            for index in range(1, steps + 1):
                self._pause(duration / steps)
                for finger, path in enumerate(paths):
                    point = self._along(path, index / steps)
                    if point != self.touch_points[finger]:
                        self._send_touch(ACTION_MOVE, point, finger)

    @staticmethod
    def _along(path: list[tuple[int, int]], progress: float) -> tuple[int, int]:
        segment, fraction = divmod(progress * (len(path) - 1), 1)
        start = path[int(segment)]
        end = path[min(int(segment) + 1, len(path) - 1)]
        return tuple(round(a + (b - a) * fraction) for a, b in zip(start, end))

    def _press(self, params: dict[str, str], owner: str) -> None:
        """Buttons joined with "+" go down in order, are held together and come up in reverse."""
        keys = [KEYS.get(name) for name in params.get("button", "").split("+")]
        if None in keys or len(set(keys)) != len(keys):
            raise RpcError("unsupported", "Unsupported Android hardware button")
        hold = COMBINATION_HOLD if len(keys) > 1 else 0
        if "durationMs" in params:
            hold = self._number(params, "durationMs", 1, 30_000) / 1000
        self._check_input()
        for key in keys:
            self.held_keys.add(key)
            self.driver.key(KEY_DOWN, key)
        if hold:
            self._pause(hold)
        for key in reversed(keys):
            self.driver.key(KEY_UP, key)
            self.held_keys.discard(key)

    def _stroke(self, code: int, meta: int = 0) -> None:
        self.held_keys.add(code)
        self.driver.key(KEY_DOWN, code, meta)
        self.driver.key(KEY_UP, code, meta)
        self.held_keys.discard(code)

    def _keyboard_input(self, params, owner):
        strokes = preview_keys(params.get("keys"))
        self._check_input()
        for usage, shift in strokes:
            self._stroke(KEYBOARD_CODES[usage], 0x41 if shift else 0)  # META_SHIFT_ON | META_SHIFT_LEFT_ON

    def _type_text(self, params, owner):
        """Pastes the text through the device clipboard, replacing what it held."""
        body, keys = clipboard_text(params.get("text"))
        self._check_input()
        if body and self.driver.sdk_version() < PASTE_MIN_SDK:
            raise RpcError("unsupported", "Android text input needs Android 7 or later. Use the on-screen keyboard")
        if body:
            try:
                self.driver.stage_clipboard(body)
            except RpcError as error:
                raise RpcError(error.code, f"{error.message}. No paste was sent") from error
        try:
            for code in ([KEYCODE_PASTE] if body else []) + keys:
                self._stroke(code)
        except RpcError as error:
            raise RpcError("textInputUncertain", "Text input may be partial. Inspect the field before retrying; "
                           f"input was not replayed ({error.message})") from error

    def _read_clipboard(self, params, owner):
        self._check_input()
        return {"text": self.driver.read_clipboard()}

    def _write_clipboard(self, params, owner):
        """Puts the text of a UTF-8 file on the clipboard: it can be longer than a request line."""
        with open(params["file"], encoding="utf-8", newline="") as file:
            text = file.read()
        self._check_input()
        self.driver.stage_clipboard(text)

    def _set_display_power(self, params, owner):
        """Turns the panel off, or back on, while video and input continue. Any session may light
        it; the worker also lights it when it closes."""
        on = params.get("on")
        if on not in ("true", "false"):
            raise RpcError("invalidParams", "on must be true or false")
        if on == "true":
            self._light_display()
        else:
            self._check_input()
            self.driver.set_display_power(False)
        return {"displayOff": self.driver.display_off}

    def _light_display(self) -> None:
        """Lights the panel this worker turned off. A device that slept since lights its panel when
        it wakes, and powering the panel now would light a display Android considers off."""
        if self.driver is None or not self.driver.display_off:
            return
        if self._awake_reader(self.adb_path, self.serial) is False:
            self.driver.forget_display_power()
        else:
            self.driver.set_display_power(True)

    def _launch(self, params: dict[str, str], owner: str) -> None:
        bundle = params.get("bundleID", "")
        if not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_.]*(?:/[A-Za-z0-9_.]+)?", bundle):
            raise RpcError("invalidParams", "bundleID must be an Android package name or package/activity")
        self._call(self.driver.launch, bundle)

    def close(self) -> None:
        with contextlib.suppress(Exception):
            self.release()
        try:
            # The input channel's clean-up would light it too, once its server is gone.
            self._light_display()
        except Exception as error:
            logger.warning("Could not turn the Android display back on: %s", error)
        try:
            self.rotation_control.restore()
        except RpcError as error:
            logger.warning("Could not restore Android rotation: %s", error)
        try:
            self.size_control.restore()
        except RpcError as error:
            logger.warning("Could not restore Android display size: %s", error)
        driver, self.driver = self.driver, None
        if driver is not None:
            with contextlib.suppress(Exception):
                driver.close()


MEDIA_METHODS = {"startAndroidVideo", "stopAndroidVideo", "startAndroidAudio", "stopAndroidAudio"}


async def run(adb_path: str, serial: str, out: Any) -> int:
    stopped = threading.Event()
    device = AndroidDevice(adb_path, serial, stopped=stopped)
    video = AndroidVideoManager(adb_path, serial)
    audio = AndroidVideoManager(adb_path, serial, media="audio")
    media = {"Video": video, "Audio": audio}
    media_operations: set[asyncio.Task] = set()
    video_closing = None
    messages: asyncio.Queue = asyncio.Queue()
    loop = asyncio.get_running_loop()
    reader = asyncio.StreamReader()
    await loop.connect_read_pipe(lambda: asyncio.StreamReaderProtocol(reader), sys.stdin)

    def stop() -> None:
        nonlocal video_closing
        stopped.set()
        messages.put_nowait(None)
        for operation in media_operations:
            operation.cancel()
        if video_closing is None:
            # Start video and audio teardown immediately, even if an ADB input call
            # is still returning in its thread. Neither owns input state.
            video_closing = asyncio.gather(video.close(), audio.close())

    async def read() -> None:
        try:
            while line := await reader.readline():
                try:
                    messages.put_nowait(protocol.decode(line))
                except ValueError:
                    continue
        finally:
            stop()

    def emit(message: dict[str, Any]) -> None:
        out.write(protocol.encode(message))
        out.flush()

    for signum in (signal.SIGTERM, signal.SIGINT):
        loop.add_signal_handler(signum, stop)
    reading = asyncio.create_task(read())
    try:
        info = await asyncio.to_thread(device.start)
        emit({"event": "ready", **info})
        while not stopped.is_set():
            message = await messages.get()
            if message is None or stopped.is_set():
                break
            try:
                method = message.get("method")
                params = message.get("params") or {}
                if method == "androidCommand":
                    result = await asyncio.to_thread(device.command, params)
                elif method in MEDIA_METHODS:
                    manager = media[method.removeprefix("startAndroid").removeprefix("stopAndroid")]
                    operation = asyncio.create_task(manager.start() if method.startswith("start")
                                                    else manager.stop(params.get("token")))
                    media_operations.add(operation)
                    try:
                        result = await operation
                    finally:
                        media_operations.discard(operation)
                else:
                    raise RpcError("unknownMethod", f"Unknown Android worker method: {method}")
                emit({"id": message.get("id"), "result": result})
            except asyncio.CancelledError:
                if stopped.is_set():
                    break
                raise
            except RpcError as error:
                emit({"id": message.get("id"), "error": error.to_json()})
            except Exception as error:
                logger.exception("Android command failed")
                emit({"id": message.get("id"), "error": {"code": "androidCommandFailed", "message": str(error)}})
        return 0
    except Exception as error:
        detail = error.to_json() if isinstance(error, RpcError) else {"code": "androidConnectionFailed", "message": str(error)}
        emit({"event": "failed", "error": detail})
        return 1
    finally:
        # The supervisor escalates to SIGKILL on its own; this covers a supervisor that is already gone.
        exit_after(WORKER_EXIT_DEADLINE)
        stopped.set()
        reading.cancel()
        await video.close()
        await audio.close()
        if video_closing is not None:
            await video_closing
        await asyncio.to_thread(device.close)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--adb", required=True)
    parser.add_argument("--serial", required=True)
    args = parser.parse_args()
    logging.basicConfig(level=logging.INFO, format="[android worker] %(levelname)s %(message)s")
    # Child processes and libraries may write directly to fd 1; preserve a private
    # protocol fd and redirect every other stdout write to stderr.
    out = os.fdopen(os.dup(sys.stdout.fileno()), "wb", buffering=0)
    os.dup2(sys.stderr.fileno(), sys.stdout.fileno())
    # Skip asyncio.run teardown: it would wait for an ADB call still blocked in an executor thread.
    code = asyncio.Runner().run(run(args.adb, args.serial, out))
    os._exit(code)


if __name__ == "__main__":
    main()
