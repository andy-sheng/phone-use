"""Bounded protocol event, console and large-reply buffers shared by WebKit and Chrome sessions."""

import json
import uuid
from collections import OrderedDict, deque

from devicehubd.protocol import RpcError


def display_text(value, limit):
    # JS strings can contain lone surrogates. The daemon wire format requires UTF-8.
    return str(value)[:limit].encode("utf-8", "replace").decode()


def evaluation_output(remote):
    """A by-value RemoteObject, limited so one reply stays readable by an agent."""
    output = {key: remote[key] for key in ("type", "subtype", "value", "description") if key in remote}
    if "unserializableValue" in remote and "value" not in remote:
        # CDP reports NaN, Infinity, -0 and BigInt values separately from JSON values.
        output.setdefault("description", remote["unserializableValue"])
    encoded = json.dumps(output, ensure_ascii=False, allow_nan=False).encode("utf-8", "replace")
    if len(encoded) > 32 * 1024:
        raise RpcError("resultTooLarge", "Result exceeds 32 KiB. Return a smaller value.")
    return json.loads(encoded)


class InspectorBuffers:
    def __init__(self):
        self.events = deque(maxlen=256)
        self.event_cursor = 0
        self.payloads = OrderedDict()
        self.payload_size = 0
        self.messages = deque(maxlen=256)
        self.sequence = 0

    def _clear_buffers(self):
        self.events.clear()
        self.event_cursor = 0
        self.payloads.clear()
        self.payload_size = 0
        self.messages.clear()
        self.sequence = 0

    def _pack(self, value):
        # ASCII JSON permits exact reassembly at any offset, including inside a Unicode escape.
        encoded = json.dumps(value, separators=(",", ":"), allow_nan=False)
        if len(encoded) <= 16384:
            return {"result": json.loads(json.dumps(value, ensure_ascii=False).encode("utf-8", "replace"))}
        budget = 64 * 1024 * 1024
        if len(encoded) > budget:
            raise RpcError("resultTooLarge", "Inspector payload exceeds 64 MiB.")
        while self.payloads and (len(self.payloads) >= 64 or self.payload_size + len(encoded) > budget):
            _, old = self.payloads.popitem(last=False)
            self.payload_size -= len(old)
        key = str(uuid.uuid4())
        self.payloads[key] = encoded
        self.payload_size += len(encoded)
        return {"data_id": key, "length": len(encoded)}

    def _record_event(self, method, params, target):
        self.event_cursor += 1
        entry = {"cursor": self.event_cursor, "method": method, "target": target or "root"}
        try:
            entry.update(self._pack(params))
        except RpcError as error:
            entry["error"] = str(error)
        self.events.append(entry)

    def _record_console(self, event, *, level=None, text=None, count=None, **fields):
        self.sequence += 1
        entry = {"cursor": self.sequence, "event": event}
        if level is not None or text is not None:
            entry.update(level=level, text=display_text(text or "", 2048))
        for key in ("source", "url", "line", "column", "timestamp"):
            value = fields.get(key)
            if value is not None:
                entry[key] = display_text(value, 512) if isinstance(value, str) else value
        if count is not None:
            entry["count"] = count
        self.messages.append(entry)

    def _logs(self, after):
        if type(after) is not int or not 0 <= after <= self.sequence:
            raise RpcError("invalidParams", "Use zero or a cursor returned by this session.")
        entries = [entry for entry in self.messages if entry["cursor"] > after][:32]
        cursor = entries[-1]["cursor"] if entries else after
        return {"messages": entries, "next_cursor": cursor, "has_more": cursor < self.sequence,
                "dropped": max(0, self.sequence - len(self.messages) - after)}

    def _read_events(self, params):
        after = params.get("after", 0)
        if type(after) is not int or not 0 <= after <= self.event_cursor:
            raise RpcError("invalidParams", "Invalid event cursor for this session.")
        domain = params.get("domain")
        rows = [e for e in self.events if e["cursor"] > after and
                (not domain or e["method"].split(".")[0] == domain)]
        batch = rows[:16]
        return {"events": batch, "next_cursor": batch[-1]["cursor"] if len(rows) > 16 else self.event_cursor,
                "has_more": len(rows) > 16, "dropped": max(0, self.event_cursor - len(self.events) - after)}

    def _read_data(self, params):
        raw = self.payloads.get(params.get("data_id"))
        if raw is None:
            raise RpcError("expiredData", "Inspector data has expired.")
        offset = params.get("offset", 0)
        if type(offset) is not int or not 0 <= offset <= len(raw):
            raise RpcError("invalidParams", "Invalid data offset.")
        chunk = raw[offset:offset + 16384]
        return {"text": chunk, "next_offset": offset + len(chunk), "length": len(raw)}
