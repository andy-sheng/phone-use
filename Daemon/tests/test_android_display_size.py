import unittest
from unittest.mock import MagicMock

from devicehubd.android_display import DisplayGeometry, DisplayPanel
from devicehubd.android_display_size import AndroidDisplaySize, parse_wm_size
from devicehubd.android_worker import AndroidDevice
from devicehubd.protocol import RpcError


class WmSizeTests(unittest.TestCase):
    def test_reads_physical_size_and_override(self):
        self.assertEqual(parse_wm_size("Physical size: 1080x2400\n"), ((1080, 2400), None))
        self.assertEqual(parse_wm_size("Physical size: 1080x2400\nOverride size: 900x1600\n"),
                         ((1080, 2400), (900, 1600)))

    def test_missing_physical_size_fails(self):
        for output in ("", "Override size: 900x1600", "Physical size: 0x2400"):
            with self.subTest(output=output), self.assertRaises(RpcError):
                parse_wm_size(output)


class DisplaySizeTests(unittest.TestCase):
    def control(self, wm_size="Physical size: 1080x2400"):
        size = AndroidDisplaySize("/adb", "serial")
        size._shell = MagicMock(side_effect=lambda *args: wm_size if args == ("wm", "size") else "")
        return size

    def commands(self, size):
        return [call.args for call in size._shell.call_args_list if call.args != ("wm", "size")]

    def test_applies_waits_for_the_viewport_and_restores_the_original_override(self):
        size = self.control("Physical size: 1080x2400\nOverride size: 1000x2000")
        readings = iter([DisplayGeometry(1000, 2000, 0), DisplayGeometry(900, 1600, 0), DisplayGeometry(900, 1600, 0)])
        geometry = size.change("preview", (900, 1600), lambda: next(readings))
        self.assertEqual(geometry, DisplayGeometry(900, 1600, 0))
        self.assertTrue(size.is_overridden)
        self.assertFalse(size.natural_landscape)
        self.assertEqual(size.current, (900, 1600))
        self.assertFalse(size.restore("other"))
        self.assertTrue(size.restore("preview"))
        self.assertEqual(self.commands(size), [("wm", "size", "900x1600"), ("wm", "size", "1000x2000")])
        self.assertFalse(size.is_overridden)

    def test_a_turned_viewport_matches_the_natural_size(self):
        size = self.control()
        self.assertEqual(size.change("preview", (900, 1600), lambda: DisplayGeometry(1600, 900, 1)),
                         DisplayGeometry(1600, 900, 1))

    def test_reset_returns_to_the_size_found_and_releases_ownership(self):
        size = self.control()
        size.change("preview", (900, 1600), lambda: DisplayGeometry(900, 1600, 0))
        self.assertEqual(size.change("preview", None, lambda: DisplayGeometry(1080, 2400, 0)),
                         DisplayGeometry(1080, 2400, 0))
        self.assertFalse(size.is_overridden)
        self.assertEqual(self.commands(size)[-1], ("wm", "size", "reset"))
        self.assertFalse(size.restore())

    def test_reset_without_an_override_changes_nothing(self):
        size = self.control()
        self.assertIsNone(size.change("preview", None, MagicMock()))
        self.assertEqual(self.commands(size), [])

    def test_other_owner_and_out_of_range_sizes_are_refused(self):
        size = self.control()
        for bad in [(100, 1600), (900, 9000)]:
            with self.subTest(size=bad), self.assertRaises(RpcError):
                size.change("preview", bad, MagicMock())
        size.change("preview", (900, 1600), lambda: DisplayGeometry(900, 1600, 0))
        with self.assertRaisesRegex(RpcError, "Another session"):
            size.change("agent", (800, 1600), MagicMock())

    def test_a_size_that_never_appears_is_undone(self):
        size = self.control()
        size._settle = MagicMock(side_effect=RpcError("displaySizeFailed", "no"))
        with self.assertRaises(RpcError):
            size.change("preview", (900, 1600), MagicMock())
        self.assertEqual(self.commands(size), [("wm", "size", "900x1600"), ("wm", "size", "reset")])
        self.assertFalse(size.is_overridden)


class WorkerDisplaySizeTests(unittest.TestCase):
    def setUp(self):
        from test_android import FakeDriver
        self.driver = FakeDriver()
        # The viewport follows `wm size`, like the device.
        self.screen = (1080, 2400)
        self.geometry_reader = MagicMock(side_effect=lambda *_, **__: DisplayGeometry(*self.screen, 0))
        self.device = AndroidDevice("/adb", "serial", driver_factory=lambda *_: self.driver,
                                    permission_checker=MagicMock(), geometry_reader=self.geometry_reader,
                                    panel_reader=MagicMock(return_value=DisplayPanel([[0.45, 0.01, 0.1, 0.03]], 480)),
                                    tap_hold=0, swipe_step=0.01)
        self.device.start()
        self.device._input_starting.join()
        self.size = AndroidDisplaySize("/adb", "serial")

        def shell(*args):
            if args == ("wm", "size"):
                return "Physical size: 1080x2400"
            if args[:2] == ("wm", "size"):
                self.screen = (1080, 2400) if args[2] == "reset" else tuple(map(int, args[2].split("x")))
            return ""
        self.size._shell = MagicMock(side_effect=shell)
        self.device.size_control = self.size

    def tearDown(self):
        self.device.close()

    def test_new_size_issues_new_geometry_and_hides_cutouts_until_restored(self):
        old = self.device.geometry_id
        display = self.device.command({"action": "setDisplaySize", "owner": "preview", "geometryID": old,
                                       "width": "1600", "height": "900"})["display"]
        self.assertEqual((display["pixelWidth"], display["pixelHeight"]), (1600, 900))
        self.assertEqual(display["screenSizeOverride"], [1600, 900])
        self.assertEqual(display["screenCutouts"], [])
        # A landscape-shaped logical display on a portrait panel is still upright at rotation 0.
        self.assertIs(display["androidNaturalLandscape"], False)
        self.assertNotEqual(display["geometryID"], old)
        with self.assertRaisesRegex(RpcError, "rotation changed"):
            self.device.command({"action": "tap", "x": "0.5", "y": "0.5", "geometryID": old})

        restored = self.device.command({"action": "restoreRotation", "owner": "preview"})["display"]
        self.assertEqual((restored["pixelWidth"], restored["pixelHeight"]), (1080, 2400))
        self.assertNotIn("screenSizeOverride", restored)
        self.assertEqual(restored["screenCutouts"], [[0.45, 0.01, 0.1, 0.03]])

    def test_reset_and_invalid_parameters(self):
        geometry = self.device.geometry_id
        with self.assertRaisesRegex(RpcError, "whole number"):
            self.device.command({"action": "setDisplaySize", "owner": "preview", "geometryID": geometry,
                                 "width": "900.5", "height": "1600"})
        with self.assertRaisesRegex(RpcError, "owner"):
            self.device.command({"action": "setDisplaySize", "geometryID": geometry, "reset": "true"})
        display = self.device.command({"action": "setDisplaySize", "owner": "preview", "geometryID": geometry,
                                       "reset": "true"})["display"]
        self.assertEqual(display["geometryID"], geometry)

    def test_closing_the_worker_restores_the_size(self):
        self.device.command({"action": "setDisplaySize", "owner": "preview", "geometryID": self.device.geometry_id,
                             "width": "900", "height": "1600"})
        self.device.close()
        self.assertEqual(self.size._shell.call_args_list[-1].args, ("wm", "size", "reset"))


if __name__ == "__main__":
    unittest.main()
