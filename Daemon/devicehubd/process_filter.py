"""Which processes a log or crash report request is about.

People name an app by its bundle identifier, while logs and reports carry executable paths and
process names. An installed app is matched by its ``.app`` directory, which also covers its
extensions and survives the new container path of a reinstall. Anything else is a process name.
"""

import re
from dataclasses import dataclass
from pathlib import PurePosixPath
from typing import Any, Optional

from pymobiledevice3.services.installation_proxy import InstallationProxyService

from devicehubd.protocol import RpcError
from devicehubd.simulator import SimulatorDiscovery, find_xcrun

# Memory reports cut process names at this length.
JETSAM_NAME_LENGTH = 32


@dataclass(frozen=True)
class ProcessFilter:
    query: str
    # ``WeChat.app`` and ``WeChat`` of an installed app; both None for a plain process name.
    app: Optional[str] = None
    executable: Optional[str] = None

    @property
    def name(self) -> str:
        return self.executable or self.query

    def matches_path(self, path: str) -> bool:
        if self.app:
            return f"/{self.app}/" in path
        return path.rsplit("/", 1)[-1].lower() == self.query.lower()

    def matches_name(self, name: Optional[str]) -> bool:
        return bool(name) and name.lower()[:JETSAM_NAME_LENGTH] == self.name.lower()[:JETSAM_NAME_LENGTH]

    def matches_bundle(self, bundle_id: Optional[str]) -> bool:
        """The bundle itself or an extension of it, also after the app was removed."""
        return bool(bundle_id) and (bundle_id == self.query or bundle_id.startswith(self.query + "."))


def process_query(value: Any) -> Optional[str]:
    if value is None:
        return None
    # Quotes and backslashes never occur in process names and would end a log predicate's string.
    if not isinstance(value, str) or not value.strip() or len(value) > 256 or re.search(r'["\\\x00-\x1f\x7f]', value):
        raise RpcError("invalidParams", "'process' must be a bundle identifier, package or process name")
    return value.strip()


def _app(query: str, path: str, executable: Optional[str] = None) -> ProcessFilter:
    bundle = PurePosixPath(path).name
    return ProcessFilter(query, bundle, executable or bundle.removesuffix(".app"))


async def ios_process(rsd: Any, query: str) -> ProcessFilter:
    async with InstallationProxyService(rsd) as installer:
        found = await installer.lookup({"BundleIDs": [query], "ReturnAttributes": ["Path", "CFBundleExecutable"]})
    if (app := (found or {}).get(query)) and app.get("Path"):
        return _app(query, app["Path"], app.get("CFBundleExecutable"))
    return ProcessFilter(query)


async def simulator_process(identifier: str, query: str) -> ProcessFilter:
    try:
        path = await SimulatorDiscovery.command(find_xcrun() or "xcrun", "simctl", "get_app_container",
                                                identifier, query, "app")
    except ConnectionError:
        return ProcessFilter(query)
    return _app(query, path.strip())
