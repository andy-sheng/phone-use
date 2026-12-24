"""Bounded, single-delivery text input through a temporary universal HID keyboard.

Text outside the US keyboard is put on the device pasteboard first, then pasted with Command-V,
so the active input method cannot recompose it.
"""
import asyncio
import contextlib
import secrets
import unicodedata

from pymobiledevice3.remote.core_device.hid_service import (
    ASCII_TO_HID, KEY_LEFT_GUI, KEY_LEFT_SHIFT, KEY_V, UniversalHIDServiceService,
)
from pymobiledevice3.remote.core_device.pasteboard_service import (
    POLICY_PROMISE_SECONDARY, PasteboardService, snapshot_text,
)
from devicehubd.pasteboard_text import clipboard_contents
from devicehubd.protocol import RpcError

# Command-V: the modifier goes down first, as on a real keyboard.
PASTE_CHORD = ([KEY_LEFT_GUI], [KEY_LEFT_GUI, KEY_V])
PASTE_TEXT_LIMIT = 10_000
PASTEBOARD_TIMEOUT = 5
# Photos take a while to arrive, above all over Wi-Fi.
PASTEBOARD_READ_TIMEOUT = 20


def text_keys(text):
    if not isinstance(text, str) or not text or len(text) > 500:
        raise RpcError("invalidParams", "Physical iOS type_text accepts 1–500 US keyboard characters per call")
    if any(char not in ASCII_TO_HID for char in text):
        raise RpcError("invalidParams", "Unsupported text: use US keyboard characters or the on-screen input method. No input was sent")
    return [ASCII_TO_HID[char] for char in text]


def paste_text(text):
    """Text pasted whole; only Return and Tab of the control characters may appear in it."""
    if not isinstance(text, str) or not text or len(text) > PASTE_TEXT_LIMIT:
        raise RpcError("invalidParams", f"Physical iOS type_text accepts 1–{PASTE_TEXT_LIMIT} characters per call")
    if any(unicodedata.category(char) in ("Cc", "Cs") and char not in "\n\t" for char in text):
        raise RpcError("invalidParams", "Unsupported control character in text. No input was sent")
    return text


async def stage_pasteboard(rsd, text):
    """Replaces the general pasteboard with ``text`` and reads it back over the device's tunnel.

    Fails with ``pasteboardUnavailable`` before any input, so the caller may still type the text
    as keys. The read-back loads only the primary type: a full pull can stall for a minute on
    representations another app advertised but cannot produce.
    """
    pasteboard = PasteboardService(rsd)
    try:
        async with asyncio.timeout(PASTEBOARD_TIMEOUT):
            await pasteboard.connect()
            await pasteboard.set_text(text)
            staged = snapshot_text(await pasteboard.get(data_policy=POLICY_PROMISE_SECONDARY))
    except Exception as error:
        raise RpcError("pasteboardUnavailable", f"The device pasteboard did not take the text ({error or type(error).__name__}). No input was sent") from error
    finally:
        with contextlib.suppress(Exception):
            await asyncio.wait_for(pasteboard.close(), 1)
    if staged != text:
        raise RpcError("pasteboardUnavailable", "Device pasteboard verification failed. No input was sent")


async def read_pasteboard(rsd):
    """The general pasteboard's ``items``, as ``clipboard_contents`` describes them.

    Only reads, and loads only the primary type, for the same reason as ``stage_pasteboard``.
    """
    pasteboard = PasteboardService(rsd)
    try:
        async with asyncio.timeout(PASTEBOARD_READ_TIMEOUT):
            await pasteboard.connect()
            snapshot = await pasteboard.get(data_policy=POLICY_PROMISE_SECONDARY)
    except Exception as error:
        raise RpcError("pasteboardUnavailable", f"Cannot read the device pasteboard ({error or type(error).__name__})") from error
    finally:
        with contextlib.suppress(Exception):
            await asyncio.wait_for(pasteboard.close(), 1)
    # A large copy takes a while to convert; touches and video go on meanwhile.
    return await asyncio.to_thread(clipboard_contents, snapshot)


async def type_keys(rsd, keys, *, paste=False):
    """Presses Command-V first when ``paste`` is set, then each ``(usage, shifted)`` key."""
    keyboard = UniversalHIDServiceService(rsd)
    service_id = None
    try:
        try:
            await keyboard.connect()
            # Independent app workers must not overwrite one another's keyboard surface.
            service_id = await keyboard.create_keyboard_service(service_id=(1 << 63) | secrets.randbits(48))
        except Exception as error:
            raise RpcError("keyboardUnavailable", f"The device did not accept a host keyboard ({error}). No input was sent") from error
        try:
            if paste:
                for report in PASTE_CHORD:
                    await keyboard.send_keyboard(service_id, report)
                    await asyncio.sleep(0.02)
                await keyboard.send_keyboard(service_id, [])
                await asyncio.sleep(0.01)
            for code, shifted in keys:
                await keyboard.send_keyboard(service_id, [KEY_LEFT_SHIFT, code] if shifted else [code])
                await asyncio.sleep(0.01)
                await keyboard.send_keyboard(service_id, [])
                await asyncio.sleep(0.01)
        except (Exception, asyncio.CancelledError) as error:
            raise RpcError("textInputUncertain", "Text input may be partial. Inspect the field before retrying; input was not replayed") from error
    finally:
        if service_id is not None:
            with contextlib.suppress(Exception):
                await asyncio.wait_for(keyboard.send_keyboard(service_id, []), 1)
        with contextlib.suppress(Exception):
            await asyncio.wait_for(keyboard.close(), 1)
