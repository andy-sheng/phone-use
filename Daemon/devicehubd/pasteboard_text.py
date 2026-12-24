"""The text and images of an iOS pasteboard copy, taken from the primary type of each item.

The device sends other types only after loading all of them, which can block its pasteboard service
for minutes, so a rich copy is read from its HTML rather than from the plain text offered beside it.
"""
import base64
import codecs
import plistlib
import re
from html.parser import HTMLParser
from typing import Any, Optional
from urllib.parse import urljoin

from pymobiledevice3.remote.core_device.pasteboard_service import IMAGE_UTIS, UTI_URL, snapshot_text

UTI_HTML = "public.html"
# A reply is one line of JSON, which the supervisor reads up to 64 MiB.
IMAGE_LIMIT = 32 * 1024 * 1024
VOID_TAGS = frozenset("area base br col embed hr img input link meta source track wbr".split())
HIDDEN_TAGS = frozenset("script style title template noscript".split())
BLOCK_TAGS = frozenset(
    "address article aside blockquote body dd div dl dt fieldset figcaption figure footer form h1 h2 h3 h4 h5 h6 "
    "header hr li main nav ol p pre section table tr ul".split())
SPACES = re.compile(r"[ \t\r\n\f]+")
PRESERVED = re.compile(r"white-space\s*:\s*(?:pre|break-spaces)", re.IGNORECASE)


class _PlainText(HTMLParser):
    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self.parts: list[str] = []
        self.last = "\n"
        # Open elements as (tag, hidden, keeps white space); both flags are inherited.
        self.open: list[tuple[str, bool, bool]] = []

    def _write(self, text: str) -> None:
        if text:
            self.parts.append(text)
            self.last = text[-1]

    def _break(self, separator: str = "\n") -> None:
        if self.last == " ":
            self.parts[-1] = self.parts[-1][:-1]
        self._write(separator)

    def _start_line(self) -> None:
        if self.last != "\n":
            self._break()

    def handle_starttag(self, tag: str, attrs: list[tuple[str, Optional[str]]]) -> None:
        _, hidden, preserved = self.open[-1] if self.open else ("", False, False)
        if tag not in VOID_TAGS:
            style = dict(attrs).get("style") or ""
            self.open.append((tag, hidden or tag in HIDDEN_TAGS, preserved or tag == "pre" or bool(PRESERVED.search(style))))
        if hidden:
            return
        if tag == "br":
            self._break()
        elif tag in BLOCK_TAGS:
            self._start_line()
        elif tag in ("td", "th") and self.last != "\n":
            self._break("\t")

    def handle_endtag(self, tag: str) -> None:
        index = next((i for i in range(len(self.open) - 1, -1, -1) if self.open[i][0] == tag), None)
        if index is None:
            return
        hidden = self.open[index][1]
        del self.open[index:]
        if tag in BLOCK_TAGS and not hidden:
            self._start_line()

    def handle_data(self, data: str) -> None:
        _, hidden, preserved = self.open[-1] if self.open else ("", False, False)
        if hidden:
            return
        if not preserved:
            data = SPACES.sub(" ", data)
            if self.last in "\n\t ":
                data = data.removeprefix(" ")
        self._write(data.replace("\r\n", "\n").replace("\xa0", " "))


def html_text(data: bytes) -> Optional[str]:
    """The readable text of an HTML copy, or ``None`` when it has none."""
    try:
        source = data.decode("utf-16" if data.startswith((codecs.BOM_UTF16_LE, codecs.BOM_UTF16_BE)) else "utf-8-sig")
    except UnicodeDecodeError:
        return None
    parser = _PlainText()
    parser.feed(source)
    parser.close()
    text = "".join(parser.parts)
    return text.strip("\n").rstrip(" ") if text.strip() else None


def _url_text(data: bytes) -> Optional[str]:
    """A link is its text, or the property list ``[URL, base URL, …]`` that UIKit writes for one."""
    try:
        if data.startswith(b"bplist"):
            url, base = (plistlib.loads(data) + [""])[:2]
            url = urljoin(base, url)
        else:
            url = data.decode("utf-8").strip()
    except Exception:
        return None
    return url if ":" in url and url.isprintable() else None


def _inline(item: dict[str, Any], uti: str) -> Optional[bytes]:
    data = ((item.get("data") or {}).get(uti) or {}).get("data")
    return bytes(data) if isinstance(data, (bytes, bytearray)) and data else None


def _item_text(item: dict[str, Any]) -> str:
    text = snapshot_text({"items": [item]})
    for uti, read in ((UTI_HTML, html_text), (UTI_URL, _url_text)):
        if text is None and (data := _inline(item, uti)) is not None:
            text = read(data)
    return text or ""


def clipboard_contents(snapshot: dict[str, Any]) -> dict[str, Any]:
    """Every item with its ``text``, empty when none can be read, the ``types`` it offers and its
    ``image``. Images past ``IMAGE_LIMIT`` in all are described without their data."""
    items, remaining = [], IMAGE_LIMIT
    for item in (snapshot.get("pasteboard") or snapshot).get("items") or []:
        content: dict[str, Any] = {"text": _item_text(item), "types": list(item.get("types") or [])}
        uti, data = next(((uti, data) for uti in IMAGE_UTIS if (data := _inline(item, uti)) is not None), ("", b""))
        if data:
            content["image"] = {"type": uti, "bytes": len(data)}
            if len(data) <= remaining:
                remaining -= len(data)
                content["image"]["data"] = base64.b64encode(data).decode("ascii")
        items.append(content)
    return {"items": items}
