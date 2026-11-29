"""Addresses where an iOS device can be reached beyond the local network, such as over Tailscale.

Bonjour only finds a device on the Mac's own network. A device with a Tailscale (or other mesh
VPN) address is still reachable from elsewhere, and this daemon connects to it itself, so the
address is all that is missing. The user enters it once per device; it is stored with the app's
other state in ``remote-addresses.json``:

    {"<udid>": {"address": "iphone.tailnet.ts.net", "port": 49152}}

``address`` is what the user typed: a host name or IP literal, optionally with a port
(``host:port`` or ``[v6]:port``). ``port`` is the RemotePairing port the device last advertised
on the local network, learned so a typed address without a port still finds the listener.
"""

import ipaddress
import json
import logging
import re
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Optional

from devicehubd import identity

logger = logging.getLogger("devicehubd")

# The RemotePairing listener iOS has used whenever it was observed.
DEFAULT_PORT = 49152
_HOST_NAME = re.compile(r"^(?=.{1,253}$)[A-Za-z0-9](?:[A-Za-z0-9-]{0,62}[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,62}[A-Za-z0-9])?)*\.?$")


@dataclass(frozen=True)
class RemoteAddress:
    host: str
    port: Optional[int] = None


def parse(value: str) -> RemoteAddress:
    """``host``, ``host:port``, ``v6`` or ``[v6]:port``; raises ``ValueError`` otherwise."""
    text = value.strip()
    if not text:
        raise ValueError("The address is empty")
    port: Optional[str] = None
    if text.startswith("["):
        end = text.find("]")
        if end < 0:
            raise ValueError(f"Unclosed bracket in {value!r}")
        host, rest = text[1:end], text[end + 1:]
        if rest:
            if not rest.startswith(":"):
                raise ValueError(f"Unexpected text after the address in {value!r}")
            port = rest[1:]
        _ipv6(host, value)
    elif text.count(":") > 1:
        host = text
        _ipv6(host, value)
    else:
        host, _, port_text = text.partition(":")
        port = port_text if ":" in text else None
        if not _is_ip(host) and not _HOST_NAME.match(host):
            raise ValueError(f"{host!r} is not a host name or IP address")
    if port is None:
        return RemoteAddress(host)
    if not port.isdigit() or not 0 < int(port) < 65536:
        raise ValueError(f"{port!r} is not a port number")
    return RemoteAddress(host, int(port))


def _is_ip(host: str) -> bool:
    try:
        ipaddress.ip_address(host)
    except ValueError:
        return False
    return True


def _ipv6(host: str, value: str) -> None:
    try:
        ipaddress.IPv6Address(host.split("%", 1)[0])
    except ValueError:
        raise ValueError(f"{value!r} is not a valid IPv6 address") from None


class RemoteAddressStore:
    """The typed addresses and the ports learned for them, persisted as one small JSON file."""

    def __init__(self, path: Optional[Path] = None) -> None:
        self._path = path
        # Read on first use: the module-level discovery exists before the app's home is known.
        self._loaded: Optional[dict[str, dict[str, Any]]] = None

    @property
    def _entries(self) -> dict[str, dict[str, Any]]:
        if self._loaded is None:
            self._loaded = self._load()
        return self._loaded

    @property
    def path(self) -> Path:
        return self._path or identity.home() / "remote-addresses.json"

    def _load(self) -> dict[str, dict[str, Any]]:
        try:
            data = json.loads(self.path.read_text())
        except FileNotFoundError:
            return {}
        except (OSError, ValueError) as error:
            logger.warning("reading remote addresses failed: %r", error)
            return {}
        if not isinstance(data, dict):
            return {}
        entries: dict[str, dict[str, Any]] = {}
        for udid, entry in data.items():
            if isinstance(udid, str) and isinstance(entry, dict) and isinstance(entry.get("address"), str):
                try:
                    parse(entry["address"])
                except ValueError:
                    continue
                port = entry.get("port")
                entries[udid] = {"address": entry["address"], "port": port if isinstance(port, int) else None}
        return entries

    def _save(self) -> None:
        try:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            self.path.write_text(json.dumps(self._entries, indent=2, ensure_ascii=False))
        except OSError as error:
            logger.warning("saving remote addresses failed: %r", error)

    def udids(self) -> list[str]:
        return sorted(self._entries)

    def address(self, udid: str) -> Optional[str]:
        entry = self._entries.get(udid)
        return entry["address"] if entry else None

    def set(self, udid: str, value: Optional[str]) -> Optional[str]:
        """Store (or with ``None``/empty, clear) a device's address; returns the stored text."""
        if value is None or not value.strip():
            if self._entries.pop(udid, None) is not None:
                self._save()
            return None
        parse(value)
        text = value.strip()
        previous = self._entries.get(udid, {})
        self._entries[udid] = {"address": text, "port": previous.get("port")}
        self._save()
        return text

    def learn_port(self, udid: str, port: int) -> None:
        """The port the device advertised on the local network, used when the address has none."""
        entry = self._entries.get(udid)
        if entry is not None and entry.get("port") != port:
            entry["port"] = port
            self._save()

    def endpoints(self, udid: str) -> list[tuple[str, int]]:
        """Where to try the device: the typed port, else the learned one, then the usual one."""
        entry = self._entries.get(udid)
        if entry is None:
            return []
        address = parse(entry["address"])
        if address.port is not None:
            return [(address.host, address.port)]
        ports = [port for port in (entry.get("port"), DEFAULT_PORT) if isinstance(port, int)]
        return [(address.host, port) for port in dict.fromkeys(ports)]
