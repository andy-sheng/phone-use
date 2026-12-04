import unittest
from unittest.mock import AsyncMock, MagicMock, patch

from devicehubd.ios_orientation import InterfaceOrientation
from devicehubd.protocol import RpcError


class InterfaceOrientationTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.services = []

        def make(_rsd):
            service = MagicMock()
            service.__aenter__ = AsyncMock(return_value=service)
            service.__aexit__ = AsyncMock(return_value=False)
            service.get_interface_orientation = AsyncMock(return_value=1)
            self.services.append(service)
            return service

        self.factory = patch("devicehubd.ios_orientation.SpringBoardServicesService", side_effect=make)
        self.factory.start()
        self.addCleanup(self.factory.stop)
        self.orientation = InterfaceOrientation(object())

    async def test_maps_interface_values_to_device_orientations(self):
        expected = {1: "portrait", 2: "portraitUpsideDown", 3: "landscapeLeft", 4: "landscapeRight"}
        await self.orientation.get()
        for value, name in expected.items():
            self.services[0].get_interface_orientation.return_value = value
            self.assertEqual(await self.orientation.get(), {"orientation": name})
        self.assertEqual(len(self.services), 1, "polling reuses one SpringBoard service")

    async def test_reopens_service_once_after_failure(self):
        await self.orientation.get()
        self.services[0].get_interface_orientation.side_effect = ConnectionError("tunnel dropped")
        self.assertEqual(await self.orientation.get(), {"orientation": "portrait"})
        self.assertEqual(len(self.services), 2)
        self.services[0].__aexit__.assert_awaited_once()

    async def test_reports_unavailable_after_retry_and_closes(self):
        with patch("devicehubd.ios_orientation.SpringBoardServicesService",
                   side_effect=ConnectionError("no service")):
            with self.assertRaises(RpcError) as raised:
                await self.orientation.get()
        self.assertEqual(raised.exception.code, "orientationUnavailable")
        self.assertIsNone(self.orientation.service)

    async def test_close_releases_open_service(self):
        await self.orientation.get()
        await self.orientation.close()
        self.services[0].__aexit__.assert_awaited_once()
        self.assertIsNone(self.orientation.service)
