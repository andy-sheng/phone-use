import subprocess
import unittest
from types import SimpleNamespace
from unittest.mock import patch

from devicehubd.android_display import (DisplayGeometry, DisplayPanel, parse_display_geometry, parse_screen_cutouts,
                                        parse_screen_density, read_display_geometry, read_display_panel)
from devicehubd.protocol import RpcError


class DisplayGeometryTests(unittest.TestCase):
    def test_uses_default_viewport_instead_of_virtual_or_inactive_displays(self):
        output = """
  Viewport VIRTUAL: displayId=10, orientation=0, logicalFrame=[0, 0, 640, 480], isActive=[1]
  Viewport INTERNAL: displayId=0, orientation=0, logicalFrame=[0, 0, 480, 640], isActive=[0]
  Viewport INTERNAL: displayId=0, uniqueId=local:123, orientation=1, logicalFrame=[0, 0, 2400, 1080], physicalFrame=[0, 0, 2400, 1080], deviceSize=[1080, 2400], isActive=[1]
"""
        self.assertEqual(parse_display_geometry(output), DisplayGeometry(2400, 1080, 1, "123"))

    def test_sleeping_default_viewport_is_only_used_when_requested_and_no_active_match_exists(self):
        sleeping = "Viewport INTERNAL: displayId=0, uniqueId=local:123, orientation=0, logicalFrame=[0, 0, 1188, 2790], isActive=[0]"
        secondary = sleeping.replace("displayId=0", "displayId=2").replace("isActive=[0]", "isActive=[1]")
        output = sleeping + "\n" + secondary
        with self.assertRaises(RpcError):
            parse_display_geometry(output)
        self.assertEqual(parse_display_geometry(output, allow_inactive=True), DisplayGeometry(1188, 2790, 0, "123", False))
        active = sleeping.replace("isActive=[0]", "isActive=[1]")
        self.assertTrue(parse_display_geometry(output + "\n" + active, allow_inactive=True).active)

    def test_older_viewport_format_and_nonzero_frame_origin(self):
        self.assertEqual(parse_display_geometry("Viewport: displayId=0, orientation=2, logicalFrame=[10, 20, 1090, 2420]"),
                         DisplayGeometry(1080, 2400, 2))

    def test_missing_or_invalid_default_display_fails_without_guessing(self):
        for output in ("", "Viewport: displayId=1, orientation=0, logicalFrame=[0, 0, 1080, 2400]",
                       "Viewport: displayId=0, orientation=9, logicalFrame=[0, 0, 1080, 2400]",
                       "Viewport: displayId=0, orientation=0, logicalFrame=[0, 0, 0, 2400]"):
            with self.subTest(output=output), self.assertRaises(RpcError) as caught:
                parse_display_geometry(output)
            self.assertEqual(caught.exception.code, "displayCheckFailed")

    def test_probe_reads_metadata_with_bounded_timeout_and_no_shell_interpolation(self):
        output = "Viewport: displayId=0, orientation=0, logicalFrame=[0, 0, 1080, 2400]"
        with patch("devicehubd.android_display.subprocess.run", return_value=SimpleNamespace(returncode=0, stdout=output)) as run:
            self.assertEqual(read_display_geometry("/a path/adb", "serial:5555"), DisplayGeometry(1080, 2400, 0))
        self.assertEqual(run.call_args.args[0], ["/a path/adb", "-s", "serial:5555", "shell", "dumpsys", "input"])
        self.assertEqual(run.call_args.kwargs["timeout"], 2)
        self.assertNotIn("shell", run.call_args.kwargs)

    def test_probe_errors_are_not_replaced_with_cached_geometry(self):
        for error in (OSError("offline"), subprocess.TimeoutExpired("adb", 2)):
            with self.subTest(error=error), patch("devicehubd.android_display.subprocess.run", side_effect=error), self.assertRaises(RpcError):
                read_display_geometry("/adb", "serial")
        with patch("devicehubd.android_display.subprocess.run", return_value=SimpleNamespace(returncode=1, stdout="", stderr="device offline")), self.assertRaisesRegex(RpcError, "device offline"):
            read_display_geometry("/adb", "serial")


# Trimmed from a Nubia NX732J (Android 15) `dumpsys display`: its panel, a rear display, and scrcpy.
PANEL = ('  DisplayDeviceInfo{"内置屏幕": uniqueId="local:4627039422300187648", 1188 x 2790, modeId 3, '
         'renderFrameRate 60.0, density 520, cutout DisplayCutout{insets=Rect(0, 85 - 0, 0) '
         'waterfall=Insets{left=0, top=0, right=0, bottom=0} boundingRect={Bounds=[Rect(0, 0 - 0, 0), '
         'Rect(529, 0 - 659, 85), Rect(0, 0 - 0, 0), Rect(0, 0 - 0, 0)]} cutoutPathParserInfo={CutoutPathParserInfo{'
         'displayWidth=1188 displayHeight=2790 cutoutSpec={M 0,0 L -20, 0 L -20, 26 L 20, 26 L 20, 0 Z @dp} '
         'rotation={0}}} sideOverrides={}}, touch INTERNAL, rotation 0, type INTERNAL}')
REAR = ('  DisplayDeviceInfo{"内置屏幕": uniqueId="local:4627039422300187651", 422 x 682, cutout DisplayCutout{'
        'insets=Rect(0, 0 - 0, 0) boundingRect={Bounds=[Rect(10, 10 - 20, 20)]}}, touch INTERNAL}')
MIRROR = ('  DisplayDeviceInfo{"scrcpy": uniqueId="virtual:com.android.shell,2000,scrcpy,39", 816 x 1920, '
          'cutout DisplayCutout{insets=Rect(0, 0 - 0, 0) boundingRect={Bounds=[Rect(0, 0 - 816, 40)]}}}')


class ScreenCutoutTests(unittest.TestCase):
    def test_reads_the_built_in_panel_matching_the_input_viewport(self):
        output = "\n".join([MIRROR, REAR, PANEL])
        notch = [round(529 / 1188, 5), 0.0, round(130 / 1188, 5), round(85 / 2790, 5)]
        self.assertEqual(parse_screen_cutouts(output, "4627039422300187648"), [notch])
        self.assertEqual(parse_screen_cutouts(output, "4627039422300187651"), [[0.02370, 0.01466, 0.0237, 0.01466]])
        # Without a viewport id, the first built-in panel is the default display.
        self.assertEqual(parse_screen_cutouts("\n".join([MIRROR, PANEL, REAR])), [notch])
        self.assertEqual(parse_screen_cutouts(output, "1"), [])

    def test_landscape_panel_turns_into_its_upright_portrait_pose(self):
        # A punch hole near the natural top-left corner lands near the upright bottom-left.
        tablet = 'DisplayDeviceInfo{"Built-in": uniqueId="local:7", 2000 x 1000, cutout DisplayCutout{boundingRect={Bounds=[Rect(100, 50 - 200, 150)]}}}'
        self.assertEqual(parse_screen_cutouts(tablet, "7"), [[0.05, 0.9, 0.1, 0.05]])

    def test_panels_without_cutouts_report_none(self):
        for line in ('DisplayDeviceInfo{"Built-in": uniqueId="local:7", 1080 x 2400, cutout null, touch INTERNAL}',
                     'DisplayDeviceInfo{"Built-in": uniqueId="local:7", 1080 x 2400, cutout DisplayCutout{insets=Rect(0, 0 - 0, 0) '
                     'boundingRect={Bounds=[Rect(0, 0 - 0, 0), Rect(0, 0 - 0, 0), Rect(0, 0 - 0, 0), Rect(0, 0 - 0, 0)]}}}',
                     ""):
            with self.subTest(line=line):
                self.assertEqual(parse_screen_cutouts(line, "7"), [])

    def test_reads_the_density_of_the_built_in_panel(self):
        output = "\n".join([MIRROR.replace("cutout", "density 1, cutout", 1), REAR, PANEL])
        self.assertEqual(parse_screen_density(output, "4627039422300187648"), 520)
        self.assertIsNone(parse_screen_density(output, "4627039422300187651"))
        self.assertIsNone(parse_screen_density(output, "1"))
        self.assertIsNone(parse_screen_density(PANEL.replace("density 520", "density 0")))

    def test_unreadable_panels_draw_no_cutout_instead_of_failing(self):
        for error in (OSError("offline"), subprocess.TimeoutExpired("adb", 2)):
            with self.subTest(error=error), patch("devicehubd.android_display.subprocess.run", side_effect=error):
                self.assertEqual(read_display_panel("/adb", "serial"), DisplayPanel())
        with patch("devicehubd.android_display.subprocess.run",
                   return_value=SimpleNamespace(returncode=1, stdout=PANEL)):
            self.assertEqual(read_display_panel("/adb", "serial"), DisplayPanel())
        with patch("devicehubd.android_display.subprocess.run",
                   return_value=SimpleNamespace(returncode=0, stdout=PANEL)) as run:
            panel = read_display_panel("/a path/adb", "serial:5555", "4627039422300187648")
        self.assertEqual((len(panel.cutouts), panel.density), (1, 520))
        self.assertEqual(run.call_args.args[0], ["/a path/adb", "-s", "serial:5555", "shell", "dumpsys", "display"])
        self.assertEqual(run.call_args.kwargs["timeout"], 2)
