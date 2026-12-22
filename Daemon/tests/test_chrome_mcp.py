"""The Chrome DevTools MCP bridge on top of the library's browser-level CDP endpoint."""

import importlib.util
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, MagicMock

from pymobiledevice3.services.web_protocol.cdp_browser import _PageAttachment

SOURCE = Path(__file__).parents[2] / "Sources/PhoneUseApp/Resources/phoneuse_chrome_mcp.py"
spec = importlib.util.spec_from_file_location("phoneuse_chrome_mcp", SOURCE)
chrome_mcp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(chrome_mcp)


class DeviceBrowserTests(unittest.IsolatedAsyncioTestCase):
    async def test_browser_level_storage_commands_reach_an_attached_page(self):
        writer = MagicMock(drain=AsyncMock())
        browser = chrome_mcp.DeviceBrowser(MagicMock(send_json=AsyncMock()), "/nowhere", "udid")
        browser._attachments["page"] = _PageAttachment("page", chrome_mcp.PageChannel(None, writer), MagicMock())
        await browser._handle({"id": 7, "method": "Storage.getCookies"})
        self.assertIn(b"Storage.getCookies", writer.write.call_args.args[0])


if __name__ == "__main__":
    unittest.main()
