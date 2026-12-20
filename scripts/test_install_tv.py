import unittest
from unittest.mock import patch

import install_tv as tv


class TvUpdateTest(unittest.TestCase):
    def setUp(self):
        self.info = dict(device_id="tv", app_version="1.0.1-debug", cast_state="IDLE",
                         app_in_foreground=True, has_first_frame=False)
        self.new = dict(self.info, app_version="1.0.2-debug")
        self.args = ("192.0.2.1", "update.apk", (100002, "1.0.2-debug"), False)
        self.serial = "192.0.2.1:5555"
        self.calls = []
        for name, effect in (("status", [self.info, self.info, self.new]), ("run", self.command)):
            mock = patch.object(tv, name, side_effect=effect)
            mock.start()
            self.addCleanup(mock.stop)

    def command(self, *args, **kwargs):
        self.calls.append(args)
        if args == ("adb", "devices"):
            return self.serial + "\tdevice"
        if "dumpsys" in args:
            return "versionCode=100001 minSdk=26\nversionName=1.0.1-debug"
        if "install" in args:
            return "Success"
        if "am" in args:
            return "Starting"
        raise AssertionError(args)

    def test_direct(self):
        self.assertIn("已验证", tv.update(*self.args))
        self.assertEqual(self.calls[-2], ("adb", "-s", self.serial, "install", "-r", "update.apk"))
        self.assertIn("am", self.calls[-1])
        self.assertEqual(tv.status.call_count, 3)

    def test_current(self):
        tv.status.side_effect = [self.new]
        self.assertIn("跳过", tv.update(*self.args))
        tv.run.assert_not_called()

    def test_no_install_after_state_change(self):
        for change in [dict(app_in_foreground=False), dict(has_first_frame=True),
                       dict(cast_state="CASTING"), dict(device_id="other")]:
            tv.status.side_effect = [self.info, dict(self.info, **change)]
            with self.assertRaises(RuntimeError):
                tv.update(*self.args)
        self.assertFalse(any("install" in cmd for cmd in self.calls))

    def test_check_never_installs(self):
        tv.update(*self.args[:3], True)
        self.assertEqual(self.calls, [("adb", "devices")])

    def test_no_downgrade(self):
        with self.assertRaises(RuntimeError):
            tv.update(*self.args[:2], (100000, "1.0.0-debug"), False)
        self.assertIn("dumpsys", self.calls[-1])

    def test_offline_no_fallback(self):
        with patch.object(tv, "connect", return_value=None), self.assertRaises(RuntimeError):
            tv.update(*self.args)
        tv.run.assert_not_called()

    def test_wireless_debugging_reuses_verified_service_serial_with_spaces(self):
        serial = "adb-tv (2)._adb-tls-connect._tcp"
        tv.run.side_effect = [serial + "\tdevice", "adb-tv (2)\t_adb-tls-connect._tcp\t192.0.2.1:41581",
                              "16: wlan0    inet 192.0.2.1/24 scope global wlan0"]
        self.assertEqual(tv.connect("192.0.2.1"), serial)
        self.assertEqual(tv.run.call_args_list[2].args[:4], ("adb", "-s", serial, "shell"))

    def test_wrong_address_on_old_mdns_record_is_not_reused(self):
        serial = "adb-tv._adb-tls-connect._tcp"
        tv.run.side_effect = [serial + "\tdevice", "adb-tv\t_adb-tls-connect._tcp\t192.0.2.1:41581",
                              "16: wlan0    inet 192.0.2.10/24 scope global wlan0",
                              "connected", "192.0.2.1:41581\tdevice"]
        self.assertEqual(tv.connect("192.0.2.1"), "192.0.2.1:41581")

    def test_live_wireless_transport_outlives_mdns_cache(self):
        serial = "adb-tv (2)._adb-tls-connect._tcp"
        tv.run.side_effect = [serial + "\tdevice", "List of discovered mdns services",
                              "16: wlan0    inet 192.0.2.1/24 scope global wlan0"]
        self.assertEqual(tv.connect("192.0.2.1"), serial)

    def test_mdns_uses_only_target_connect_address(self):
        endpoint = "192.0.2.1:38800"
        tv.run.side_effect = ["", "name _adb-tls-connect._tcp 192.0.2.10:3000\n"
                              "name _adb-tls-pairing._tcp 192.0.2.1:38801\n"
                              "name _adb-tls-connect._tcp. " + endpoint,
                              "", endpoint + "\tdevice"]
        self.assertEqual(tv.connect("192.0.2.1"), endpoint)
        self.assertEqual(tv.run.call_args_list[2].args, ("adb", "connect", endpoint))


if __name__ == "__main__":
    unittest.main()
