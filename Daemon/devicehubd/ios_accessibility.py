"""Explicit physical iOS accessibility tests. Never used for passive UI snapshots."""
import asyncio
import contextlib
import math
import re
from collections import Counter
from typing import Any

from bpylist2 import archiver
from pymobiledevice3.dtx.ns_types import patch_class_hierarchy
from pymobiledevice3.services.accessibilityaudit import (
    AccessibilityAudit, AXAuditInspectorFocus_v1, AXAuditIssue_v1, Direction, deserialize_object,
)

from devicehubd.ios_ui import IOSUI, attribute, element, field, token, unwrap
from devicehubd.protocol import RpcError


CHECKS = {
    "contrast": "testTypeContrast",
    "hit_region": "testTypeHitRegion",
    "description": "testTypeSufficientElementDescription",
    "element_detection": "testTypeElementDetection",
    "traits": "testTypeTrait",
    "text_clipped": "testTypeTextClipped",
    "dynamic_text": "testTypeDynamicText",
}
DEFAULT_CHECKS = ["contrast", "hit_region", "description"]
ISSUE_LIMIT = 100
INSPECTOR_IDLE_TIMEOUT = 120.0
NOTIFICATION_LIMIT = 64

# Apple AccessibilityAudit.framework (AXAuditIssueDescriptionManager + AuditIssues.strings)
# classification -> (code_name, severity, title, description, fix_suggestion)
ISSUE_DETAILS: dict[int, tuple[str, str, str, str, str]] = {
    10: (
        "contrastUnknown", "warning",
        "Unknown contrast",
        "Unable to determine the contrast in this region.",
        "Check foreground and background RGB colors manually and verify WCAG contrast ratio (at least 4.5:1 for normal text or 3.0:1 for large text).",
    ),
    11: (
        "contrastAAPass", "info",
        "Contrast passed (AA)",
        "Contrast meets WCAG AA.",
        "Consider upgrading to WCAG AAA contrast ratio above 7.0:1.",
    ),
    12: (
        "contrastAAPartialPass", "warning",
        "Contrast nearly passed",
        "Contrast is not high enough for this element unless the font size is larger.",
        "Ensure the text font size is at least 18 pt regular or 14 pt bold, or adjust foreground/background colors to reach a contrast ratio above 4.5:1.",
    ),
    13: (
        "contrastAAFail", "error",
        "Contrast failed",
        "Color contrast between foreground and background is below WCAG AA.",
        "Adjust either the text color or the background color so the contrast ratio is at least 4.5:1 for normal text (or 3.0:1 for large text / UI components).",
    ),
    14: (
        "contrastAAAPass", "info",
        "Contrast passed (AAA)",
        "Contrast meets WCAG AAA.",
        "No change needed.",
    ),
    15: (
        "contrastAAAPartialPass", "warning",
        "Contrast nearly passed (AAA)",
        "Contrast is not high enough for WCAG AAA unless the font size is larger.",
        "Ensure the text font size is at least 18 pt regular or 14 pt bold, or pick colors with a contrast ratio above 7.0:1.",
    ),
    16: (
        "contrastAAAFail", "warning",
        "Contrast failed (AAA)",
        "Color contrast is below WCAG AAA.",
        "Adjust the text color or background color so the contrast ratio is above 4.5:1 (or 7.0:1 for WCAG AAA).",
    ),
    100: (
        "hitRegionTooSmall", "error",
        "Hit area is too small",
        "The interactive size of this element is too small for comfortable touch interaction.",
        "Increase both interactive width and height to at least 44x44 pt (for example by expanding control bounds or touch insets).",
    ),
    1000: (
        "elementLabelAndValueEmpty", "error",
        "Element has no description",
        "This element is missing useful accessibility information (label and value are empty).",
        "Set a clear, localized accessibilityLabel describing the element's purpose.",
    ),
    1001: (
        "elementLabelUsesImageName", "error",
        "Image name used in description",
        "The accessibilityLabel of this element appears to be an image file or asset name.",
        "Set a human-readable, localized accessibilityLabel instead of an asset filename.",
    ),
    1002: (
        "elementLabelNotHumanReadable", "error",
        "Label not human-readable",
        "The accessibilityLabel of this element is not human-readable.",
        "Choose a clear, localized accessibilityLabel that makes sense when read visually and spoken by VoiceOver.",
    ),
    1003: (
        "elementMissingTraitNotEnabled", "warning",
        "Missing trait: UIAccessibilityTraitNotEnabled",
        "This element is disabled, but it is missing the UIAccessibilityTraitNotEnabled trait.",
        "Add UIAccessibilityTraitNotEnabled (.notEnabled) to this element's accessibilityTraits while disabled.",
    ),
    1004: (
        "elementLabelDuplicateTraitString", "warning",
        "Label duplicates traits",
        "The accessibilityLabel duplicates role or state information already provided by accessibilityTraits.",
        "Remove redundant role/state words (such as 'button' or 'selected') from accessibilityLabel and rely on accessibilityTraits.",
    ),
    1005: (
        "elementValueDuplicateTraitString", "warning",
        "Value duplicates traits",
        "The accessibilityValue duplicates information already provided by accessibilityTraits.",
        "Keep only the element's dynamic state or numeric value in accessibilityValue and convey the control type via accessibilityTraits.",
    ),
    1006: (
        "potentialElement", "warning",
        "Potentially inaccessible element",
        "This element contains content that could potentially form one or more separate accessibility elements.",
        "Determine whether parts of this view should be exposed as distinct accessibility children or elements.",
    ),
    1007: (
        "potentialTextElement", "warning",
        "Potentially inaccessible text",
        "This region appears to display text that should be represented using the accessibility API.",
        "Expose the visible text via UILabel/SwiftUI Text or assign an accessibilityLabel on the corresponding element.",
    ),
    2000: (
        "hitTestButNotInSwipeOrder", "error",
        "Not in navigation order",
        "This element can be touched, but cannot be reached via linear navigation (VoiceOver swipe or keyboard).",
        "Review ancestor container accessibilityElements and shouldGroupAccessibilityChildren so this element is included in linear focus order.",
    ),
    2001: (
        "inSwipeOrderButNotHitTested", "warning",
        "Not hit-testable",
        "Users can navigate to this element linearly, but cannot touch to select it directly.",
        "Ensure accessibilityFrame matches the element's visible screen area and is not occluded by an overlapping accessibility container.",
    ),
    2002: (
        "swipeOrderForwardReverseMismatch", "error",
        "Navigation order mismatch",
        "Forward and backward linear navigation order is inconsistent around this element.",
        "Review custom accessibilityElements ordering so previous/next traversal visits elements in symmetric order.",
    ),
    3001: (
        "dynamicTextUnsupported", "error",
        "Dynamic Type font sizes are unsupported",
        "Users will not be able to scale the font size of this element with Dynamic Type.",
        "Use UIFont.preferredFont(forTextStyle:) / UIFontMetrics or SwiftUI Dynamic Type fonts and set adjustsFontForContentSizeCategory = true.",
    ),
    3002: (
        "dynamicTextPartiallyUnsupported", "warning",
        "Dynamic Type font sizes are partially unsupported",
        "This text does not scale across all Dynamic Type font size categories.",
        "Use UIFontMetrics / preferred fonts and adjustsFontForContentSizeCategory = true across all standard and Accessibility size categories.",
    ),
    3003: (
        "textIsClipped", "error",
        "Text clipped",
        "Text of this element may be clipped or truncated at larger Dynamic Type sizes.",
        "Use flexible multi-line layouts (numberOfLines = 0), stackable containers, and avoid fixed heights on text views.",
    ),
    5000: (
        "elementLabelAndValueEmptyWithMLGeneratedDesc", "error",
        "Element has no description",
        "This element is missing useful accessibility information.",
        "Set a clear, localized accessibilityLabel describing this element's purpose.",
    ),
    100000: (
        "elementLabelAndValueEmpty", "error",
        "Element has no description",
        "This element is missing useful accessibility information.",
        "Set a clear, localized accessibilityLabel describing this element's purpose.",
    ),
}

STANDARD_ACTIONS: dict[str, tuple[str, str]] = {
    "activate": ("Activate", "AXAction-2010"),
    "increment": ("Increment", "AXAction-2004"),
    "decrement": ("Decrement", "AXAction-2005"),
    "scroll up": ("Scroll up", "AXAction-2006"),
    "scroll_up": ("Scroll up", "AXAction-2006"),
    "scroll down": ("Scroll down", "AXAction-2007"),
    "scroll_down": ("Scroll down", "AXAction-2007"),
    "scroll left": ("Scroll left", "AXAction-2008"),
    "scroll_left": ("Scroll left", "AXAction-2008"),
    "scroll right": ("Scroll right", "AXAction-2009"),
    "scroll_right": ("Scroll right", "AXAction-2009"),
    "scroll previous": ("Scroll previous", "AXAction-2019"),
    "scroll_previous": ("Scroll previous", "AXAction-2019"),
    "scroll next": ("Scroll next", "AXAction-2020"),
    "scroll_next": ("Scroll next", "AXAction-2020"),
}

_SECURE_KEYWORDS = ("secure", "password", "密码", "密碼", "安全文本", "安全文字")
_RECT_RE = re.compile(
    r"\{\s*\{\s*([-+]?\d+(?:\.\d+)?(?:[eE][-+]?\d+)?)\s*,\s*([-+]?\d+(?:\.\d+)?(?:[eE][-+]?\d+)?)\s*\}\s*,\s*"
    r"\{\s*([-+]?\d+(?:\.\d+)?(?:[eE][-+]?\d+)?)\s*,\s*([-+]?\d+(?:\.\d+)?(?:[eE][-+]?\d+)?)\s*\}\s*\}"
)
_HEX_COLOR_RE = re.compile(r"^#?(?:([0-9a-fA-F]{3})|([0-9a-fA-F]{6})(?:[0-9a-fA-F]{2})?)$")
_RGB_COLOR_RE = re.compile(r"^rgba?\(\s*(\d+(?:\.\d+)?)\s*,\s*(\d+(?:\.\d+)?)\s*,\s*(\d+(?:\.\d+)?)(?:\s*,\s*[\d.]+)?\s*\)$")
_CONTENT_SIZE_RE = re.compile(r"^UICT?ContentSizeCategory[A-Za-z0-9]+$")
_RAW_ACTION_RE = re.compile(r"^(?:AXAction-\d{4}|AXCustomAction-.+)$")


class NSValuePoint:
    """NSKeyedArchive proxy for Objective-C NSValue wrapping a CGPoint ({CGPoint=dd})."""

    def __init__(self, x: float, y: float) -> None:
        self.x = float(x)
        self.y = float(y)

    def encode_archive(self, archive_obj: archiver.ArchivingObject) -> None:
        archive_obj.encode("NS.special", 1)
        archive_obj.encode("NS.pointval", f"{{{self.x}, {self.y}}}")
        patch_class_hierarchy(archive_obj, "NSValue", ["NSValue", "NSObject"])


archiver.ARCHIVE_CLASS_MAP[NSValuePoint] = "NSValue"  # type: ignore[index]


def _text(value: Any) -> str | None:
    return value[:512] if isinstance(value, str) and value else None


def _strings(value: Any) -> list[str]:
    return [text for item in value[:32] if (text := _text(item))] if isinstance(value, list) else []


def _is_secure(description: str) -> bool:
    lowered = description.casefold()
    return any(word in lowered for word in _SECURE_KEYWORDS)


def _parse_rect(value: Any) -> dict[str, float] | None:
    """Parse an Apple NSRect/CGRect string, AXAuditRect_v1 transport dict, or {x,y,width,height}."""
    raw = unwrap(value)
    if isinstance(raw, dict):
        if "RectValue_v1" in raw:
            return _parse_rect(raw["RectValue_v1"])
        coords = [raw.get(k) for k in ("x", "y", "width", "height")]
        if all(type(c) in (int, float) and math.isfinite(c) for c in coords):
            x, y, w, h = (float(c) for c in coords)
            if w >= 0 and h >= 0:
                return {"x": round(x, 2), "y": round(y, 2), "width": round(w, 2), "height": round(h, 2)}
        return None
    if not isinstance(raw, str) or not raw:
        return None
    match = _RECT_RE.search(raw)
    if not match:
        return None
    x, y, w, h = (float(part) for part in match.groups())
    if not all(math.isfinite(v) for v in (x, y, w, h)) or w < 0 or h < 0:
        return None
    return {"x": round(x, 2), "y": round(y, 2), "width": round(w, 2), "height": round(h, 2)}


def _parse_rgb(color: Any) -> tuple[float, float, float] | None:
    if not isinstance(color, str):
        return None
    text = color.strip()
    match = _HEX_COLOR_RE.match(text)
    if match:
        short, full = match.groups()
        if short:
            r, g, b = (int(ch * 2, 16) / 255.0 for ch in short)
            return r, g, b
        r = int(full[0:2], 16) / 255.0
        g = int(full[2:4], 16) / 255.0
        b = int(full[4:6], 16) / 255.0
        return r, g, b
    match = _RGB_COLOR_RE.match(text)
    if match:
        vals = [float(part) for part in match.groups()]
        if all(0 <= v <= 255 for v in vals):
            return vals[0] / 255.0, vals[1] / 255.0, vals[2] / 255.0
    return None


def _relative_luminance(rgb: tuple[float, float, float]) -> float:
    def linear(c: float) -> float:
        return c / 12.92 if c <= 0.03928 else ((c + 0.055) / 1.055) ** 2.4

    r, g, b = (linear(ch) for ch in rgb)
    return 0.2126 * r + 0.7152 * g + 0.0722 * b


def _contrast_ratio(fg: Any, bg: Any) -> float | None:
    fg_rgb = _parse_rgb(fg)
    bg_rgb = _parse_rgb(bg)
    if fg_rgb is None or bg_rgb is None:
        return None
    l1 = _relative_luminance(fg_rgb)
    l2 = _relative_luminance(bg_rgb)
    lighter, darker = (l1, l2) if l1 >= l2 else (l2, l1)
    return round((lighter + 0.05) / (darker + 0.05), 2)


def _whitelisted_font_sizes(extra_info: Any) -> list[str]:
    if not isinstance(extra_info, list):
        return []
    found = []
    for entry in extra_info[:32]:
        text = unwrap(entry)
        if isinstance(text, str) and _CONTENT_SIZE_RE.match(text) and text not in found:
            found.append(text)
    return found


def _section_attributes(focus: Any) -> list[dict[str, Any]] | None:
    sections = getattr(focus, "_fields", {}).get("InspectorSectionsValue_v1")
    if not isinstance(sections, list):
        return None
    result = []
    for section in sections:
        attributes = getattr(section, "_fields", {}).get("ElementAttributesValue_v1")
        if not isinstance(attributes, list):
            continue
        for attr in attributes:
            fields = getattr(attr, "_fields", None)
            if isinstance(fields, dict):
                result.append(fields)
    return result


def _action_entries(focus: Any) -> list[tuple[str, str | None]] | None:
    attrs = _section_attributes(focus)
    if attrs is None:
        return None
    entries: list[tuple[str, str | None]] = []
    seen: set[str] = set()
    for fields in attrs:
        if fields.get("PerformsActionValue_v1"):
            name = _text(fields.get("HumanReadableNameValue_v1"))
            raw_name = _text(fields.get("AttributeNameValue_v1"))
            if name and name not in seen:
                seen.add(name)
                entries.append((name, raw_name))
                if len(entries) == 32:
                    return entries
    return entries


def _actions(focus: Any) -> list[str] | None:
    entries = _action_entries(focus)
    return [name for name, _ in entries] if entries is not None else None


def _advertises_frame(focus: Any) -> bool:
    attrs = _section_attributes(focus)
    if not attrs:
        return False
    return any(
        not fields.get("PerformsActionValue_v1") and fields.get("AttributeNameValue_v1") == "Frame"
        for fields in attrs
    )


def _synthesize_spoken(row: dict[str, Any]) -> str | None:
    parts: list[str] = []
    if label := row.get("label"):
        parts.append(label)
    if value := row.get("value"):
        parts.append(value)
    for trait in row.get("traits") or []:
        if trait != "Static Text":
            parts.append(trait)
    if hint := row.get("hint"):
        parts.append(hint)
    return _text(", ".join(parts)) if parts else None


def _extract_event_payload(args: Any) -> Any:
    if not isinstance(args, list):
        return args
    if not args:
        return None
    payload: Any = args[0] if len(args) == 1 else args
    if isinstance(payload, list) and payload and isinstance(payload[0], dict) and "value" in payload[0]:
        return [x["value"] for x in payload]
    return payload


def _parse_notification(payload: Any) -> dict[str, Any] | None:
    value = unwrap(payload)
    if isinstance(value, list) and len(value) == 1:
        value = unwrap(value[0])
    if isinstance(value, str) and value:
        return {"notification": _text(value)}
    if not isinstance(value, dict):
        return None
    out: dict[str, Any] = {}
    for key in ("notification", "label", "value", "hint", "identifier", "traits"):
        raw = unwrap(value.get(key))
        if isinstance(raw, str) and raw:
            out[key] = _text(raw)
        elif isinstance(raw, list):
            items = _strings(raw)
            if items:
                out[key] = items
    if not out:
        return None
    desc = " ".join([
        " ".join(out["traits"]) if isinstance(out.get("traits"), list) else str(out.get("traits") or ""),
        str(out.get("label") or ""),
    ])
    if _is_secure(desc):
        out.pop("value", None)
        out.pop("label", None)
        out.pop("hint", None)
        out["redacted"] = True
    return out


async def _inspect_element(
    audit: AccessibilityAudit,
    handle: bytes,
    identifier: Any,
    *,
    focus: Any = None,
    include_value: bool = False,
    include_spoken: bool = False,
    include_developer: bool = False,
) -> dict[str, Any]:
    # Read only named attributes while the element has focus. Secure fields never
    # read Label, Value, Hint, or expose spoken descriptions.
    role = _text(await audit.element_attribute(handle, "_AXHumanReadableRoleDescription"))
    traits = await audit.element_attribute(handle, "Traits")
    names = _strings(await audit.element_attribute(handle, "TraitsHumanReadable"))
    description = " ".join([role or "", *names])
    secure = _is_secure(description)
    row: dict[str, Any] = {
        "role": role,
        "traits": names,
        "id": _text(identifier),
        "enabled": not bool(traits & 256) if type(traits) is int else None,
    }
    if secure:
        return {**row, "label": None, "redacted": True}
    if not row["id"]:
        row["id"] = _text(await audit.element_attribute(handle, "Identifier"))
    row["label"] = _text(await audit.element_attribute(handle, "Label"))
    row["hint"] = _text(await audit.element_attribute(handle, "Hint"))
    row["user_input_labels"] = _strings(await audit.element_attribute(handle, "UserInputLabels"))
    if include_value:
        raw_value = await audit.element_attribute(handle, "Value")
        row["value"] = _text(raw_value) if isinstance(raw_value, str) else (
            _text(str(raw_value)) if type(raw_value) in (int, float, bool) else None
        )
    if include_spoken:
        spoken = _text(getattr(focus, "spoken_description", None)) if focus is not None else None
        row["spoken_description"] = spoken or _synthesize_spoken(row)
    if _advertises_frame(focus):
        parsed_frame = _parse_rect(await audit.element_attribute(handle, "Frame"))
        if parsed_frame is not None:
            row["frame"] = parsed_frame
    if include_developer:
        header = _text(await audit.element_attribute(handle, "Header"))
        if header is not None:
            row["header"] = header
        cls_name = _text(await audit.element_attribute(handle, "ElementClassName"))
        vc_name = _text(await audit.element_attribute(handle, "ElementViewControllerClassName"))
        row["developer_attributes_allowed"] = cls_name is not None or vc_name is not None
        if cls_name is not None:
            row["class_name"] = cls_name
        if vc_name is not None:
            row["view_controller"] = vc_name
    return row


async def _walk(
    audit: AccessibilityAudit,
    direction: str,
    limit: int,
    *,
    include_value: bool = False,
    include_spoken: bool = False,
) -> dict[str, Any]:
    reverse = direction == "backward"
    start, step = (Direction.Last, Direction.Previous) if reverse else (Direction.First, Direction.Next)
    boundary = token(await audit._invoke("deviceFetchSpecialElement:", 0 if reverse else 1))
    seen: set[bytes] = set()
    rows: list[dict[str, Any]] = []
    reason = "limit"
    try:
        async with asyncio.timeout(15):
            for index in range(limit):
                try:
                    focus = await audit.move_focus_and_wait(step if index else start, timeout=1)
                except TimeoutError:
                    if index:
                        reason = "focus_timeout"
                        break
                    # Already at the requested end: iOS may omit a redundant focus event.
                    focus = None
                    first = await audit._invoke("deviceFetchSpecialElement:", 1 if reverse else 0)
                    handle = token(first)
                    identifier = field(first, "AccessibilityIdentifier_v1")
                else:
                    item = getattr(getattr(focus, "element", None), "_fields", {})
                    handle = item.get("PlatformElementValue_v1")
                    identifier = item.get("AccessibilityIdentifier_v1")
                if not isinstance(handle, bytes) or not handle:
                    reason = "focus_unavailable"
                    break
                if handle in seen:
                    reason = "repeated_element"
                    break
                seen.add(handle)
                row = await _inspect_element(
                    audit,
                    handle,
                    identifier,
                    focus=focus,
                    include_value=include_value,
                    include_spoken=include_spoken,
                )
                if not row.get("redacted"):
                    row["actions"] = _actions(focus)
                rows.append(row)
                if handle == boundary:
                    reason = "end"
                    break
    except TimeoutError:
        reason = "timeout"
    if not rows:
        raise RpcError("accessibilityUnavailable", "No inspectable element. Unlock the device and open the screen to test.")
    return {
        "direction": direction,
        "elements": rows,
        "truncated": reason != "end",
        "stop_reason": reason,
        "frame_available": any("frame" in row for row in rows),
    }


def _issue(issue: AXAuditIssue_v1, *, index: int | None = None) -> dict[str, Any]:
    if not isinstance(issue, AXAuditIssue_v1):
        raise RpcError("accessibilityMalformedReply", "iOS returned an invalid audit issue.")
    fields = issue._fields
    classification = fields.get("IssueClassificationValue_v1")
    if type(classification) not in (int, str) or classification == "":
        raise RpcError("accessibilityMalformedReply", "iOS returned an unclassified audit issue.")
    # A classification can belong to several tests. Prefer the device's test name
    # over the library's classification lookup, which differs across iOS releases.
    test = _text(fields.get("auditTestTypeValue_v1")) or issue.issue_type
    check = next((key for key, name in CHECKS.items() if name == test), None)
    row: dict[str, Any] = {"check": check, "classification": classification}
    if index is not None:
        row["index"] = index
    if check is None and isinstance(test, str):
        row["native_test"] = test
    if type(classification) is int and classification in ISSUE_DETAILS:
        code_name, severity, title, description, fix_suggestion = ISSUE_DETAILS[classification]
        row["code_name"] = code_name
        row["severity"] = severity
        row["title"] = title
        row["description"] = description
        row["fix_suggestion"] = fix_suggestion
    item = fields.get("AuditElementValue_v1")
    if identifier := _text(getattr(item, "_fields", {}).get("AccessibilityIdentifier_v1")):
        row["id"] = identifier
    if type(fields.get("IsDuplicateValue_v1")) is bool:
        row["duplicate"] = fields["IsDuplicateValue_v1"]
    # Preserve native rects alongside parsed structured frames. Omit arbitrary free-form payloads.
    for key, value in (("rect", issue.rect), ("font_size", issue.font_size),
                       ("foreground_color", issue.foreground_color), ("background_color", issue.background_color)):
        if isinstance(value, str) and value:
            row[key] = _text(value)
        elif type(value) in (int, float) and math.isfinite(value):
            row[key] = value
    if (parsed_frame := _parse_rect(issue.rect)) is not None:
        row["frame"] = parsed_frame
    if (ratio := _contrast_ratio(row.get("foreground_color"), row.get("background_color"))) is not None:
        row["contrast_ratio"] = ratio
    if classification == 3002:
        if sizes := _whitelisted_font_sizes(fields.get("ElementLongDescExtraInfo_v1")):
            row["unsupported_font_sizes"] = sizes
    return row


async def _audit(audit: AccessibilityAudit, checks: list[str] | None) -> dict[str, Any]:
    supported = await audit.supported_audits_types()
    if not isinstance(supported, list):
        raise RpcError("accessibilityMalformedReply", "No list of supported checks received from iOS.")
    available = [key for key, name in CHECKS.items() if name in supported]
    selected = checks if checks is not None else [key for key in DEFAULT_CHECKS if key in available]
    if not selected or not set(selected).issubset(available):
        raise RpcError("accessibilityUnsupported", "Requested checks unavailable. Supported checks: " +
                       (", ".join(available) or "none"))
    issues = await audit.run_audit([CHECKS[key] for key in selected])
    if not isinstance(issues, list):
        raise RpcError("accessibilityMalformedReply", "No audit result received from iOS.")
    counts: Counter[str] = Counter()
    severity_counts: Counter[str] = Counter()
    rows: list[dict[str, Any]] = []
    for idx, issue in enumerate(issues, start=1):
        row = _issue(issue, index=idx)
        counts[row["check"] or str(row["classification"])] += 1
        if severity := row.get("severity"):
            severity_counts[severity] += 1
        if len(rows) < ISSUE_LIMIT:
            rows.append(row)
    return {
        "checks": selected,
        "available_checks": available,
        "issue_count": len(issues),
        "counts": dict(counts),
        "severity_counts": dict(severity_counts),
        "issues": rows,
        "truncated": len(issues) > ISSUE_LIMIT,
    }


async def accessibility_test(rsd: Any, lock: asyncio.Lock, method: str, params: dict[str, Any]) -> dict[str, Any]:
    inspect = method == "inspectAccessibility"
    if inspect:
        direction = params.get("direction", "forward")
        limit = params.get("limit", 10)
        include_value = params.get("include_value", False)
        include_spoken = params.get("include_spoken", False)
        if (set(params) - {"direction", "limit", "include_value", "include_spoken"}
                or direction not in ("forward", "backward")
                or type(limit) is not int or not 1 <= limit <= 50
                or type(include_value) is not bool
                or type(include_spoken) is not bool):
            raise RpcError("invalidParams", "Specify direction forward or backward, a limit from 1 to 50, and boolean include_value/include_spoken.")
    elif method == "auditAccessibility":
        checks = params.get("checks")
        if set(params) - {"checks"} or ("checks" in params and (
                not isinstance(checks, list) or not 1 <= len(checks) <= len(CHECKS)
                or any(not isinstance(key, str) or key not in CHECKS for key in checks)
                or len(set(checks)) != len(checks))):
            raise RpcError("invalidParams", "Specify a non-empty list of unique accessibility checks.")
    else:
        raise RpcError("unknownMethod", "Unknown accessibility test.")
    try:
        # Include queue time. A test must never start after its caller's deadline.
        async with asyncio.timeout(30), lock, AccessibilityAudit(rsd) as audit:
            if not inspect:
                return await _audit(audit, checks)
            inspector = IOSUI(audit)
            try:
                await inspector.prepare()
                return await _walk(
                    audit,
                    direction,
                    limit,
                    include_value=include_value,
                    include_spoken=include_spoken,
                )
            finally:
                await inspector.finish()
    except TimeoutError as error:
        raise RpcError("accessibilityTimeout", "Accessibility test timed out. Check the device before retrying.") from error


class AccessibilityInspectorSession:
    """Persistent physical iOS Accessibility Inspector session for step-by-step navigation,
    point inspection, action execution, and VoiceOver event observation.

    Uses a dedicated AccessibilityAudit channel separate from the worker's persistent
    settings channel, and cleans itself up automatically after idle timeout.
    """

    def __init__(self, rsd: Any, lock: asyncio.Lock, *, idle_timeout: float = INSPECTOR_IDLE_TIMEOUT) -> None:
        self._rsd = rsd
        self._lock = lock
        self._idle_timeout = idle_timeout
        self._audit_cm: AccessibilityAudit | None = None
        self._audit: AccessibilityAudit | None = None
        self._inspector: IOSUI | None = None
        self._current_handle: bytes | None = None
        self._current_identifier: str | None = None
        self._current_focus: Any = None
        self._current_actions: dict[str, tuple[str, str]] = {}
        self._seen_handles: set[bytes] = set()
        self._step_index = 0
        self._highlighted = False
        self._notifications: list[dict[str, Any]] = []
        self._idle_task: asyncio.Task[None] | None = None

    @property
    def active(self) -> bool:
        return self._audit is not None

    def _cancel_idle_timer(self) -> None:
        task, self._idle_task = self._idle_task, None
        if task is not None and task is not asyncio.current_task():
            task.cancel()

    def _schedule_idle_timer(self) -> None:
        self._cancel_idle_timer()
        if self._audit is None or self._idle_timeout <= 0:
            return
        self._idle_task = asyncio.create_task(self._expire_after_idle())

    async def _expire_after_idle(self) -> None:
        try:
            await asyncio.sleep(self._idle_timeout)
        except asyncio.CancelledError:
            return
        async with self._lock:
            await self._close_locked()

    async def close(self) -> None:
        async with self._lock:
            await self._close_locked()

    async def close_if_active_locked(self) -> None:
        """Close while caller already holds self._lock."""
        if self._audit is not None:
            await self._close_locked()

    async def _close_locked(self) -> None:
        self._cancel_idle_timer()
        inspector, audit, audit_cm = self._inspector, self._audit, self._audit_cm
        self._inspector = None
        self._audit = None
        self._audit_cm = None
        self._current_handle = None
        self._current_identifier = None
        self._current_focus = None
        self._current_actions.clear()
        self._seen_handles.clear()
        self._step_index = 0
        self._highlighted = False
        self._notifications.clear()
        if inspector is not None:
            if audit is not None:
                with contextlib.suppress(Exception):
                    await asyncio.wait_for(audit.set_show_visuals(False), 0.5)
            await inspector.finish()
        if audit_cm is not None:
            with contextlib.suppress(Exception):
                await asyncio.wait_for(audit_cm.__aexit__(None, None, None), 1.0)

    async def _ensure_open_locked(self) -> AccessibilityAudit:
        if self._audit is not None:
            return self._audit
        audit_cm = AccessibilityAudit(self._rsd)
        audit = await audit_cm.__aenter__()
        inspector = IOSUI(audit)
        try:
            await inspector.prepare()
            await audit.set_monitored_event_type(0)
        except BaseException:
            await inspector.finish()
            with contextlib.suppress(Exception):
                await asyncio.wait_for(audit_cm.__aexit__(None, None, None), 1.0)
            raise
        self._audit_cm = audit_cm
        self._audit = audit
        self._inspector = inspector
        self._highlighted = False
        return audit

    async def _set_highlight_locked(self, audit: AccessibilityAudit, highlight: bool) -> None:
        if highlight != self._highlighted:
            await audit.set_show_visuals(highlight)
            self._highlighted = highlight

    def _record_notification(self, raw_args: Any) -> None:
        payload = _extract_event_payload(raw_args)
        if payload is None:
            return
        parsed = _parse_notification(payload)
        if parsed is None:
            return
        self._notifications.append(parsed)
        if len(self._notifications) > NOTIFICATION_LIMIT:
            del self._notifications[:-NOTIFICATION_LIMIT]

    def _take_notifications(self) -> list[dict[str, Any]]:
        items = list(self._notifications)
        self._notifications.clear()
        return items

    @staticmethod
    def _decode_focus(args: list[Any]) -> AXAuditInspectorFocus_v1 | None:
        payload = _extract_event_payload(args)
        if payload is None:
            return None
        data = deserialize_object(payload)
        if isinstance(data, list):
            if not data:
                return None
            data = data[0]
        return data if isinstance(data, AXAuditInspectorFocus_v1) else None

    async def _wait_for_focus_event(self, audit: AccessibilityAudit, timeout: float = 1.2) -> AXAuditInspectorFocus_v1 | None:
        queue = getattr(audit, "_event_queue", None)
        if not isinstance(queue, asyncio.Queue):
            return None
        loop = asyncio.get_running_loop()
        deadline = loop.time() + timeout
        while True:
            remaining = deadline - loop.time()
            if remaining <= 0:
                return None
            try:
                name, args = await asyncio.wait_for(queue.get(), timeout=remaining)
            except TimeoutError:
                return None
            if name == "hostInspectorNotificationReceived:":
                self._record_notification(args)
                continue
            if name == "hostInspectorCurrentElementChanged:":
                focus = self._decode_focus(args)
                if focus is not None:
                    return focus

    async def _drain_events(self, audit: AccessibilityAudit, wait_seconds: float = 0.0) -> AXAuditInspectorFocus_v1 | None:
        queue = getattr(audit, "_event_queue", None)
        if not isinstance(queue, asyncio.Queue):
            return None
        latest_focus: AXAuditInspectorFocus_v1 | None = None
        loop = asyncio.get_running_loop()
        deadline = loop.time() + max(0.0, wait_seconds)
        while True:
            remaining = deadline - loop.time()
            try:
                if remaining > 0:
                    name, args = await asyncio.wait_for(queue.get(), timeout=remaining)
                else:
                    name, args = queue.get_nowait()
            except (TimeoutError, asyncio.QueueEmpty):
                break
            if name == "hostInspectorNotificationReceived:":
                self._record_notification(args)
            elif name == "hostInspectorCurrentElementChanged:":
                focus = self._decode_focus(args)
                if focus is not None:
                    latest_focus = focus
        return latest_focus

    def _update_actions_cache(self, focus: Any) -> None:
        self._current_actions.clear()
        entries = _action_entries(focus)
        if not entries:
            return
        for display_name, raw_name in entries:
            if raw_name:
                self._current_actions[display_name] = (display_name, raw_name)

    def _resolve_action(self, requested: str) -> tuple[str, str]:
        needle = requested.strip()
        # 1. Exact or case-insensitive match against the focused element's advertised actions (including custom actions)
        if needle in self._current_actions:
            return self._current_actions[needle]
        lowered = needle.casefold()
        for display_name, raw_name in self._current_actions.values():
            if display_name.casefold() == lowered or raw_name.casefold() == lowered:
                return display_name, raw_name
        # 2. Well-known standard iOS AX actions
        if lowered in STANDARD_ACTIONS:
            return STANDARD_ACTIONS[lowered]
        # 3. Raw AXAction-dddd or AXCustomAction-...
        if _RAW_ACTION_RE.match(needle):
            return needle, needle
        available = sorted(self._current_actions.keys())
        hint = f" Available actions on focused element: {', '.join(available)}." if available else ""
        raise RpcError("invalidParams", f"Unknown accessibility action '{needle}'.{hint}")

    async def _boundary_for_locked(self, audit: AccessibilityAudit, handle: bytes) -> str | None:
        first_handle = token(await audit._invoke("deviceFetchSpecialElement:", 0))
        if first_handle == handle:
            return "first"
        last_handle = token(await audit._invoke("deviceFetchSpecialElement:", 1))
        if last_handle == handle:
            return "last"
        return None

    async def _build_element_row(
        self,
        audit: AccessibilityAudit,
        handle: bytes,
        identifier: Any,
        focus: Any,
        *,
        include_value: bool,
        include_spoken: bool,
    ) -> dict[str, Any]:
        row = await _inspect_element(
            audit,
            handle,
            identifier,
            focus=focus,
            include_value=include_value,
            include_spoken=include_spoken,
            include_developer=True,
        )
        if not row.get("redacted"):
            row["actions"] = _actions(focus)
        return row

    async def navigate(self, params: dict[str, Any]) -> dict[str, Any]:
        action = params.get("action")
        valid_actions = {"first", "last", "next", "previous", "current", "point", "perform_action", "stop"}
        allowed_keys = {"action", "x", "y", "element_action", "highlight", "include_value", "include_spoken", "settle_seconds"}
        if set(params) - allowed_keys or action not in valid_actions:
            raise RpcError("invalidParams", "Specify a valid navigate_accessibility action: first, last, next, previous, current, point, perform_action, or stop.")

        highlight = params.get("highlight", False)
        include_value = params.get("include_value", True)
        include_spoken = params.get("include_spoken", True)
        settle_seconds = params.get("settle_seconds", 0.4)
        if (type(highlight) is not bool or type(include_value) is not bool or type(include_spoken) is not bool
                or type(settle_seconds) not in (int, float) or type(settle_seconds) is bool
                or not math.isfinite(settle_seconds) or not 0.0 <= float(settle_seconds) <= 5.0):
            raise RpcError("invalidParams", "highlight/include_value/include_spoken must be booleans; settle_seconds must be 0 to 5.")

        if action == "point":
            x, y = params.get("x"), params.get("y")
            if (type(x) not in (int, float) or type(y) not in (int, float)
                    or type(x) is bool or type(y) is bool
                    or not math.isfinite(x) or not math.isfinite(y)
                    or not (0.0 <= float(x) <= 1.0 and 0.0 <= float(y) <= 1.0)):
                raise RpcError("invalidParams", "Point inspection requires normalized x and y coordinates between 0 and 1.")
        elif "x" in params or "y" in params:
            raise RpcError("invalidParams", "x and y are only valid with action='point'.")

        if action == "perform_action":
            element_action = params.get("element_action")
            if not isinstance(element_action, str) or not element_action.strip():
                raise RpcError("invalidParams", "perform_action requires a non-empty element_action.")
        elif "element_action" in params:
            raise RpcError("invalidParams", "element_action is only valid with action='perform_action'.")

        if action == "stop":
            await self.close()
            return {"session_active": False, "action": "stop", "stopped": True}

        try:
            async with asyncio.timeout(25), self._lock:
                self._cancel_idle_timer()
                try:
                    result = await self._navigate_locked(
                        action=action,
                        x=float(params["x"]) if action == "point" else None,
                        y=float(params["y"]) if action == "point" else None,
                        element_action=params.get("element_action"),
                        highlight=highlight,
                        include_value=include_value,
                        include_spoken=include_spoken,
                        settle_seconds=float(settle_seconds),
                    )
                except RpcError:
                    if self._audit is not None:
                        self._schedule_idle_timer()
                    raise
                except BaseException:
                    await self._close_locked()
                    raise
                self._schedule_idle_timer()
                return result
        except TimeoutError as error:
            await self.close()
            raise RpcError("accessibilityTimeout", "Accessibility navigation timed out. Check the device before retrying.") from error

    async def _navigate_locked(
        self,
        *,
        action: str,
        x: float | None,
        y: float | None,
        element_action: str | None,
        highlight: bool,
        include_value: bool,
        include_spoken: bool,
        settle_seconds: float,
    ) -> dict[str, Any]:
        if action in ("current", "perform_action"):
            if self._audit is None or self._current_handle is None:
                raise RpcError(
                    "accessibilitySessionInactive",
                    "No focused accessibility element. Call navigate_accessibility with first, last, next, previous, or point first.",
                )
            audit = self._audit
            previously_highlighted = self._highlighted
            await self._set_highlight_locked(audit, highlight)
            if action == "current":
                if highlight and not previously_highlighted:
                    await audit._invoke("deviceInspectorFocusOnElement:", element(self._current_handle), expects_reply=False)
                    await self._drain_events(audit, 0.15)
                else:
                    await self._drain_events(audit, 0.0)
                row = await self._build_element_row(
                    audit,
                    self._current_handle,
                    self._current_identifier,
                    self._current_focus,
                    include_value=include_value,
                    include_spoken=include_spoken,
                )
                return {
                    "session_active": True,
                    "action": "current",
                    "element": row,
                    "step_index": self._step_index,
                    "visited_count": len(self._seen_handles),
                    "at_boundary": await self._boundary_for_locked(audit, self._current_handle),
                    "highlighted": self._highlighted,
                    "notifications": self._take_notifications(),
                }

            assert element_action is not None
            display_name, raw_action = self._resolve_action(element_action)
            cls_name = _text(await audit.element_attribute(self._current_handle, "ElementClassName"))
            vc_name = _text(await audit.element_attribute(self._current_handle, "ElementViewControllerClassName"))
            if cls_name is None and vc_name is None:
                raise RpcError(
                    "accessibilityActionUnsupported",
                    "Direct Accessibility Inspector actions require a development-signed app (get-task-allow=true). "
                    "For App Store, TestFlight, or system apps, enable VoiceOver and use voiceover_accessibility(action='activate') or tap by coordinates.",
                )
            await self._drain_events(audit, 0.0)
            self._notifications.clear()
            await audit._invoke(
                "deviceElement:performAction:withValue:",
                element(self._current_handle),
                attribute(raw_action, action=True),
                0,
                expects_reply=False,
            )
            new_focus = await self._drain_events(audit, settle_seconds)
            if new_focus is not None:
                item = getattr(getattr(new_focus, "element", None), "_fields", {})
                if isinstance(item.get("PlatformElementValue_v1"), bytes) and item["PlatformElementValue_v1"]:
                    self._current_handle = item["PlatformElementValue_v1"]
                    self._current_identifier = _text(item.get("AccessibilityIdentifier_v1"))
                    self._current_focus = new_focus
                    self._update_actions_cache(new_focus)
            row = await self._build_element_row(
                audit,
                self._current_handle,
                self._current_identifier,
                self._current_focus,
                include_value=include_value,
                include_spoken=include_spoken,
            )
            notifications = self._take_notifications()
            return {
                "session_active": True,
                "action": "perform_action",
                "performed_action": display_name,
                "native_action": raw_action,
                "focus_changed": new_focus is not None,
                "element": row,
                "highlighted": self._highlighted,
                "notifications": notifications,
                "announcements": [n for n in notifications if "announcement" in (n.get("notification") or "").casefold()],
            }

        audit = await self._ensure_open_locked()
        await self._set_highlight_locked(audit, highlight)
        await self._drain_events(audit, 0.0)
        self._notifications.clear()

        if action == "point":
            assert x is not None and y is not None
            raw_element = await audit._invoke("deviceFetchElementAtNormalizedDeviceCoordinate:", NSValuePoint(x, y))
            handle = token(raw_element)
            identifier = field(raw_element, "AccessibilityIdentifier_v1")
            if not isinstance(handle, bytes) or not handle:
                raise RpcError("accessibilityUnavailable", "No accessibility element found at that screen coordinate.")
            previous_handle = self._current_handle
            await audit._invoke("deviceInspectorFocusOnElement:", element(handle), expects_reply=False)
            focus = await self._wait_for_focus_event(audit, timeout=1.5)
            if focus is not None:
                item = getattr(getattr(focus, "element", None), "_fields", {})
                if isinstance(item.get("PlatformElementValue_v1"), bytes) and item["PlatformElementValue_v1"]:
                    handle = item["PlatformElementValue_v1"]
                    identifier = item.get("AccessibilityIdentifier_v1") or identifier
            elif handle == previous_handle:
                focus = self._current_focus
            repeated = handle in self._seen_handles
            self._seen_handles.add(handle)
            self._step_index += 1
            self._current_handle = handle
            self._current_identifier = _text(identifier)
            self._current_focus = focus
            self._update_actions_cache(focus)
            row = await self._build_element_row(
                audit,
                handle,
                identifier,
                focus,
                include_value=include_value,
                include_spoken=include_spoken,
            )
            return {
                "session_active": True,
                "action": "point",
                "normalized_point": {"x": round(x, 4), "y": round(y, 4)},
                "element": row,
                "moved": handle != previous_handle,
                "repeated": repeated,
                "step_index": self._step_index,
                "visited_count": len(self._seen_handles),
                "at_boundary": await self._boundary_for_locked(audit, handle),
                "highlighted": self._highlighted,
                "notifications": self._take_notifications(),
            }

        # Directional focus navigation: first, last, next, previous
        if action == "first":
            direction = Direction.First
        elif action == "last":
            direction = Direction.Last
        elif action == "next":
            direction = Direction.First if self._current_handle is None else Direction.Next
        else:
            direction = Direction.Last if self._current_handle is None else Direction.Previous

        previous_handle = self._current_handle
        focus: Any = None
        if isinstance(getattr(audit, "_event_queue", None), asyncio.Queue):
            await audit.move_focus(direction)
            focus = await self._wait_for_focus_event(audit, timeout=1.2)
        else:
            with contextlib.suppress(TimeoutError):
                focus = await audit.move_focus_and_wait(direction, timeout=1.2)

        handle: bytes | None = None
        identifier: Any = None
        if focus is not None:
            item = getattr(getattr(focus, "element", None), "_fields", {})
            handle = item.get("PlatformElementValue_v1")
            identifier = item.get("AccessibilityIdentifier_v1")
        elif direction in (Direction.First, Direction.Last):
            special = await audit._invoke("deviceFetchSpecialElement:", 1 if direction == Direction.Last else 0)
            handle = token(special)
            identifier = field(special, "AccessibilityIdentifier_v1")
            if handle == previous_handle:
                focus = self._current_focus
        elif previous_handle is not None:
            # No focus change event when already at the end of linear navigation.
            handle = previous_handle
            identifier = self._current_identifier
            focus = self._current_focus

        if not isinstance(handle, bytes) or not handle:
            raise RpcError("accessibilityUnavailable", "No inspectable element. Unlock the device and open the screen to test.")

        moved = handle != previous_handle
        repeated = handle in self._seen_handles
        self._seen_handles.add(handle)
        self._step_index += 1
        self._current_handle = handle
        self._current_identifier = _text(identifier)
        self._current_focus = focus
        self._update_actions_cache(focus)

        row = await self._build_element_row(
            audit,
            handle,
            identifier,
            focus,
            include_value=include_value,
            include_spoken=include_spoken,
        )
        return {
            "session_active": True,
            "action": action,
            "element": row,
            "moved": moved,
            "repeated": repeated,
            "step_index": self._step_index,
            "visited_count": len(self._seen_handles),
            "at_boundary": await self._boundary_for_locked(audit, handle),
            "highlighted": self._highlighted,
            "notifications": self._take_notifications(),
        }

    async def observe_events(self, params: dict[str, Any]) -> dict[str, Any]:
        """Prepare or collect accessibility focus and notification events around VoiceOver gestures."""
        action = params.get("action")
        allowed_keys = {"action", "wait_seconds", "include_value", "include_spoken"}
        if set(params) - allowed_keys or action not in {"prepare", "collect", "stop"}:
            raise RpcError("invalidParams", "Specify observeAccessibilityEvents action: prepare, collect, or stop.")
        wait_seconds = params.get("wait_seconds", 0.6)
        include_value = params.get("include_value", True)
        include_spoken = params.get("include_spoken", True)
        if (type(include_value) is not bool or type(include_spoken) is not bool
                or type(wait_seconds) not in (int, float) or type(wait_seconds) is bool
                or not math.isfinite(wait_seconds) or not 0.0 <= float(wait_seconds) <= 5.0):
            raise RpcError("invalidParams", "wait_seconds must be between 0 and 5; include_value/include_spoken must be booleans.")

        if action == "stop":
            await self.close()
            return {"session_active": False, "stopped": True}

        try:
            async with asyncio.timeout(20), self._lock:
                self._cancel_idle_timer()
                try:
                    audit = await self._ensure_open_locked()
                    if action == "prepare":
                        await self._set_highlight_locked(audit, False)
                        await self._drain_events(audit, 0.0)
                        self._notifications.clear()
                        return {"session_active": True, "ready": True}

                    new_focus = await self._drain_events(audit, float(wait_seconds))
                    focus_changed = new_focus is not None
                    if new_focus is not None:
                        item = getattr(getattr(new_focus, "element", None), "_fields", {})
                        if isinstance(item.get("PlatformElementValue_v1"), bytes) and item["PlatformElementValue_v1"]:
                            self._current_handle = item["PlatformElementValue_v1"]
                            self._current_identifier = _text(item.get("AccessibilityIdentifier_v1"))
                            self._current_focus = new_focus
                            self._update_actions_cache(new_focus)
                    row = None
                    if self._current_handle is not None:
                        row = await self._build_element_row(
                            audit,
                            self._current_handle,
                            self._current_identifier,
                            self._current_focus,
                            include_value=include_value,
                            include_spoken=include_spoken,
                        )
                    notifications = self._take_notifications()
                    announcements = [
                        n for n in notifications
                        if "announcement" in (n.get("notification") or "").casefold()
                    ]
                    return {
                        "session_active": True,
                        "focus_changed": focus_changed,
                        "element": row,
                        "spoken_description": row.get("spoken_description") if isinstance(row, dict) else None,
                        "notifications": notifications,
                        "announcements": announcements,
                    }
                finally:
                    if self._audit is not None:
                        self._schedule_idle_timer()
        except TimeoutError as error:
            await self.close()
            raise RpcError("accessibilityTimeout", "Accessibility observation timed out.") from error
