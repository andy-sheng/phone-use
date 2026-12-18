import os
import unittest
from pathlib import Path
from unittest import mock

from devicehubd import identity

IDENTITY_VARIABLES = ("PHONEUSE_HOME", "PHONEUSE_LOG_DIR", "PHONEUSE_DISPLAY_NAME")


def environment(**values):
    base = {key: value for key, value in os.environ.items() if key not in IDENTITY_VARIABLES}
    return mock.patch.dict(os.environ, {**base, **values}, clear=True)


class IdentityTests(unittest.TestCase):
    def test_defaults_keep_phone_use_locations(self):
        with environment():
            support = Path.home() / "Library" / "Application Support" / "PhoneUse"
            self.assertEqual(identity.home(), support)
            self.assertEqual(identity.default_socket(), support / "devicehubd.sock")
            self.assertEqual(identity.device_cache(), support / "devices.json")
            self.assertEqual(identity.log_directory(), Path.home() / "Library" / "Logs" / "PhoneUse")
            self.assertEqual(identity.display_name(), "PhoneUse")

    def test_launching_app_identity_moves_all_state(self):
        with environment(PHONEUSE_HOME="/tmp/other-home", PHONEUSE_LOG_DIR="/tmp/other-logs",
                         PHONEUSE_DISPLAY_NAME="Other"):
            self.assertEqual(identity.default_socket(), Path("/tmp/other-home/devicehubd.sock"))
            self.assertEqual(identity.device_cache(), Path("/tmp/other-home/devices.json"))
            self.assertEqual(identity.log_directory(), Path("/tmp/other-logs"))
            self.assertEqual(identity.display_name(), "Other")

    def test_home_without_log_directory_keeps_logs_beside_state(self):
        with environment(PHONEUSE_HOME="/tmp/other-home"):
            self.assertEqual(identity.log_directory(), Path("/tmp/other-home/Logs"))


if __name__ == "__main__":
    unittest.main()
