import io
import unittest
from unittest.mock import patch

from devicehubd import worker as worker_module
from devicehubd.worker import Worker


class FakeChannel:
    opened = 0
    instances: list["FakeChannel"] = []

    def __init__(self, dvt):
        self.points = []
        self.cleared = False
        self.fail = False
        FakeChannel.instances.append(self)

    async def __aenter__(self):
        FakeChannel.opened += 1
        return self

    async def __aexit__(self, *exc):
        return False

    async def set(self, latitude, longitude):
        if self.fail:
            raise OSError("channel closed")
        self.points.append((latitude, longitude))

    async def clear(self):
        self.cleared = True


class FakeProvider:
    def __init__(self, rsd):
        pass

    async def __aenter__(self):
        return self

    async def __aexit__(self, *exc):
        return False


class LocationSimulationTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        FakeChannel.opened = 0
        FakeChannel.instances = []
        for name, value in (("LocationSimulation", FakeChannel), ("DvtProvider", FakeProvider)):
            patcher = patch.object(worker_module, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        self.worker = Worker("udid", "usb", io.BytesIO())
        self.worker._rsd = object()
        self.addAsyncCleanup(self.worker._stop_location)

    async def test_route_updates_reuse_the_open_channel(self):
        for step in range(5):
            await self.worker.simulate_location(31.0 + step / 1000, 121.0)
        self.assertEqual(FakeChannel.opened, 1)
        self.assertEqual(len(FakeChannel.instances[0].points), 5)
        self.assertEqual(FakeChannel.instances[0].points[-1], (31.004, 121.0))

    async def test_failed_channel_is_reopened_and_clear_releases_it(self):
        await self.worker.simulate_location(31.0, 121.0)
        FakeChannel.instances[0].fail = True
        await self.worker.simulate_location(31.1, 121.1)
        self.assertEqual(FakeChannel.opened, 2)
        self.assertEqual(FakeChannel.instances[-1].points, [(31.1, 121.1)])
        await self.worker.clear_location()
        self.assertTrue(FakeChannel.instances[-1].cleared)
        self.assertIsNone(self.worker._location_channel)
        await self.worker.simulate_location(31.2, 121.2)
        self.assertEqual(FakeChannel.opened, 4)


if __name__ == "__main__":
    unittest.main()
