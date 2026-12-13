import asyncio
import json
import os
from pathlib import Path
import socket
import tempfile
import unittest
from unittest import mock
import urllib.error
import urllib.parse
import urllib.request

import bridge
import models
from bridge import Telemetry, load_low_battery, load_serial, make_read_only, nut_client
from eflib.devices._delta3_base import Delta3Base
from eflib.devices import delta3_plus

NUT_BIN = Path(r"C:\NUT\bin")


class SafetyTests(unittest.TestCase):
    def setUp(self):
        self.state = Telemetry()
        self.state.connected = True
        self.state.update("battery_level", 90, now=100)
        self.state.update("plugged_in_ac", 1, now=100)

    def test_zero_input_watts_is_not_an_outage(self):
        self.state.update("ac_input_power", 0, now=100)
        self.assertEqual(self.state.nut_values(101)["ups.status"], "OL")

    def test_low_battery_requires_confirmed_ac_loss(self):
        self.state.update("battery_level", 10, now=100)
        self.assertEqual(self.state.nut_values(101)["ups.status"], "OL")
        self.state.update("plugged_in_ac", 0, now=100)
        self.assertEqual(self.state.nut_values(101)["ups.status"], "OB LB")

    def test_old_ac_flag_cannot_be_refreshed_by_other_packets(self):
        self.state.update("battery_level", 10, now=160)
        self.assertIsNone(self.state.nut_values(160))

    def test_disconnect_immediately_invalidates_cached_readings(self):
        self.state.connected = False
        self.assertIsNone(self.state.nut_values(101))

    def test_invalid_values_are_unavailable(self):
        for value in (-1, 101, float("nan"), float("inf")):
            self.state.update("battery_level", value, now=100)
            self.assertIsNone(self.state.nut_values(101))

    def test_firmware_without_plug_flag_uses_measured_ac_power(self):
        self.state.updated.pop("plugged_in_ac")
        self.state.update("ac_input_power", 254, now=100)
        self.assertEqual(self.state.nut_values(101)["ups.status"], "OL")

    def test_zero_watts_without_plug_flag_is_not_an_outage(self):
        self.state.updated.pop("plugged_in_ac")
        self.state.update("ac_input_power", 0, now=100)
        self.assertIsNone(self.state.nut_values(101))

    def test_battery_power_must_corroborate_ac_loss_and_persist(self):
        self.state.updated.pop("plugged_in_ac")
        self.state.update("ac_input_power", 0, now=100)
        self.state.update("battery_net_power", -270, now=100)
        self.state.update("output_power", 254, now=100)
        self.state.update("battery_level", 10, now=100)
        self.assertIsNone(self.state.nut_values(101))
        self.assertEqual(self.state.nut_values(104)["ups.status"], "OB LB")
        self.state.update("ac_input_power", 254, now=105)
        self.assertEqual(self.state.nut_values(105)["ups.status"], "OL")


class SerialConfigTests(unittest.TestCase):
    def load(self, content, env=None):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "serial.txt"
            if content is not None:
                path.write_bytes(content)
            environment = {key: value for key, value in os.environ.items() if key != "ECOFLOW_SERIAL"}
            if env is not None:
                environment["ECOFLOW_SERIAL"] = env
            with mock.patch.dict(os.environ, environment, clear=True):
                return load_serial(path)

    def test_missing_serial_is_empty(self):
        self.assertEqual(self.load(None), "")

    def test_file_variants(self):
        self.assertEqual(self.load(b"ABC123\r\n"), "ABC123")
        self.assertEqual(self.load(b"\xef\xbb\xbfABC123"), "ABC123")
        self.assertEqual(self.load("ABC123\r\n".encode("utf-16")), "ABC123")

    def test_environment_wins_and_garbage_is_rejected(self):
        self.assertEqual(self.load(b"ABC123", env="XYZ789"), "XYZ789")
        self.assertEqual(self.load(b"not a serial"), "")
        self.assertEqual(self.load(b"A" * 17), "")


class ModelTableTests(unittest.TestCase):
    def test_p351_is_delta3_plus(self):
        device, name = models.resolve("P351ZEHAXXXXXXX")
        self.assertIs(device, delta3_plus.Device)
        self.assertEqual(name, "DELTA 3 Plus")

    def test_expected_prefixes(self):
        expected = {"P321": "DELTA 3 Classic", "P322": "DELTA 3 Classic", "P231": "DELTA 3",
                    "P351": "DELTA 3 Plus", "D3N1": "DELTA 3 Max", "D3M1": "DELTA 3 Max Plus",
                    "PR11": "DELTA 3 Air", "PR12": "DELTA 3 Air", "PR21": "DELTA 3 Air",
                    "D751": "DELTA 3 Ultra", "D511": "DELTA 3 Ultra Plus"}
        self.assertEqual({prefix: name for prefix, (_, name) in models.MODELS.items()}, expected)

    def test_every_entry_is_delta3_base_matching_its_sn_prefix(self):
        for prefix, (device, _) in models.MODELS.items():
            self.assertTrue(issubclass(device, Delta3Base), prefix)
            self.assertIn(prefix.encode(), device.SN_PREFIX)
            self.assertIs(models.resolve(prefix + "ABCDEF")[0], device)

    def test_unknown_prefix_is_rejected(self):
        for serial in ("", "ZZZZ12345", "P35", "R331XXXX"):
            self.assertIsNone(models.resolve(serial))

    def test_read_only_subclass_blocks_writes_for_every_model(self):
        for prefix, (device, _) in models.MODELS.items():
            read_only = make_read_only(device)
            self.assertTrue(issubclass(read_only, device), prefix)
            self.assertIs(read_only._send_config_packet, bridge.ReadOnlyMixin._send_config_packet)
            self.assertIs(read_only.data_parse, bridge.ReadOnlyMixin.data_parse)
            with self.assertRaises(PermissionError):
                asyncio.run(read_only._send_config_packet(None, None))

    def test_telemetry_reports_model_name(self):
        state = Telemetry("DELTA 3 Max Plus")
        state.connected = True
        state.update("battery_level", 90, now=100)
        state.update("plugged_in_ac", 1, now=100)
        values = state.nut_values(101)
        self.assertEqual(values["device.model"], "DELTA 3 Max Plus")
        self.assertEqual(values["ups.model"], "DELTA 3 Max Plus")


class HealthThrottleTests(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        patcher = mock.patch.object(bridge, "ROOT", Path(self.folder.name))
        patcher.start()
        self.addCleanup(patcher.stop)
        self.addCleanup(self.folder.cleanup)
        self.path = Path(self.folder.name) / "health.json"
        self.state = Telemetry()
        self.state.connection = "authenticated"
        self.state.connected = True

    def test_unchanged_state_is_not_rewritten_within_30_seconds(self):
        self.assertTrue(self.state.write_health(now=1000))
        self.path.unlink()
        for now in (1001, 1015, 1029.9):
            self.assertFalse(self.state.write_health(now=now))
        self.assertFalse(self.path.exists())
        self.assertTrue(self.state.write_health(now=1030))
        self.assertTrue(self.path.exists())

    def test_fresh_transition_is_written_immediately(self):
        self.assertTrue(self.state.write_health(now=1000))       # connected, nothing fresh yet
        self.assertFalse(json.loads(self.path.read_text())["fresh"])
        self.state.update("battery_level", 90, now=1001)
        self.state.update("plugged_in_ac", 1, now=1001)
        self.assertTrue(self.state.write_health(now=1002))
        self.assertTrue(json.loads(self.path.read_text())["fresh"])
        # and going stale (45 s without updates) is written at once too
        self.assertTrue(self.state.write_health(now=1001 + bridge.STALE_SECONDS + 1))
        self.assertFalse(json.loads(self.path.read_text())["fresh"])

    def test_connection_change_is_written_immediately(self):
        self.assertTrue(self.state.write_health(now=1000))
        self.state.connection = "disconnected"
        self.state.connected = False
        self.assertTrue(self.state.write_health(now=1001))
        self.assertEqual(json.loads(self.path.read_text())["connection"], "disconnected")
        self.assertFalse((Path(self.folder.name) / "health.json.tmp").exists())


class FirmwareFieldsTests(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        patcher = mock.patch.object(bridge, "ROOT", Path(self.folder.name))
        patcher.start()
        self.addCleanup(patcher.stop)
        self.addCleanup(self.folder.cleanup)
        self.path = Path(self.folder.name) / "firmware-fields.json"
        self.state = Telemetry()

    def test_written_only_when_the_union_of_names_grows(self):
        ac_in = {"pow_get_ac_in": {"field": 1, "value": 5}}
        plug = {"plug_in_info_ac_charger_flag": {"field": 2, "value": 1}}
        self.assertTrue(self.state.write_firmware_fields({**ac_in, **plug}))
        self.path.unlink()
        # same names with different values, or a partial upload (subset of names seen): no rewrite
        self.assertFalse(self.state.write_firmware_fields({"pow_get_ac_in": {"field": 1, "value": 9}}))
        self.assertFalse(self.state.write_firmware_fields(plug))
        self.assertFalse(self.state.write_firmware_fields({**ac_in, **plug}))
        self.assertFalse(self.path.exists())
        # a new field name appears: rewrite, keeping the names seen earlier
        flow = {"flow_info_ac_in": {"field": 3, "value": 2}}
        self.assertTrue(self.state.write_firmware_fields(flow))
        self.assertEqual(set(json.loads(self.path.read_text())), set(ac_in) | set(plug) | set(flow))

    def test_reconnect_resets_the_remembered_set(self):
        fields = {"pow_get_ac_in": {"field": 1, "value": 5}}
        self.state.write_firmware_fields(fields)
        self.state.firmware_fields = None      # what connect_once does
        self.state.firmware_data = {}
        self.assertTrue(self.state.write_firmware_fields(fields))


class LowBatteryConfigTests(unittest.TestCase):
    def load(self, content):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "low-battery.txt"
            if content is not None:
                path.write_bytes(content)
            return load_low_battery(path)

    def test_default_when_missing(self):
        self.assertEqual(self.load(None), 15)

    def test_valid_values_and_encodings(self):
        self.assertEqual(self.load(b"25"), 25)
        self.assertEqual(self.load(b" 40 \r\n"), 40)
        self.assertEqual(self.load(b"\xef\xbb\xbf30"), 30)
        self.assertEqual(self.load("20\r\n".encode("utf-16")), 20)
        self.assertEqual(self.load(b"5"), 5)
        self.assertEqual(self.load(b"90"), 90)

    def test_invalid_values_fall_back_to_15_with_warning(self):
        for content in (b"4", b"91", b"0", b"-10", b"abc", b"", b"12.5", b"20 30"):
            with self.assertLogs("ecoflow_bridge", level="WARNING"):
                self.assertEqual(self.load(content), 15, content)
            # remembered so __main__ can log it once logging is configured
            self.assertIn("expected an integer from 5 to 90", bridge.LOW_BATTERY_WARNING)

    def test_threshold_drives_lb_and_battery_charge_low(self):
        state = Telemetry(low_battery=30)
        state.connected = True
        state.update("battery_level", 25, now=100)
        state.update("plugged_in_ac", 0, now=100)
        values = state.nut_values(101)
        self.assertEqual(values["ups.status"], "OB LB")
        self.assertEqual(values["battery.charge.low"], "30")
        state.update("battery_level", 31, now=100)
        self.assertEqual(state.nut_values(101)["ups.status"], "OB")

    def test_default_threshold_is_unchanged(self):
        state = Telemetry()
        state.connected = True
        state.update("plugged_in_ac", 0, now=100)
        state.update("battery_level", 15, now=100)
        self.assertEqual(state.nut_values(101)["ups.status"], "OB LB")
        state.update("battery_level", 16, now=100)
        self.assertEqual(state.nut_values(101)["ups.status"], "OB")
        self.assertEqual(state.nut_values(101)["battery.charge.low"], "15")


class NutDescriptionTests(unittest.IsolatedAsyncioTestCase):
    async def ask(self, model, request):
        server = await asyncio.start_server(
            lambda r, w: nut_client(r, w, Telemetry(model)), "127.0.0.1", 0)
        port = server.sockets[0].getsockname()[1]
        async with server:
            reader, writer = await asyncio.open_connection("127.0.0.1", port)
            writer.write(request)
            await writer.drain()
            lines = []
            while True:
                line = (await asyncio.wait_for(reader.readline(), 5)).decode().rstrip("\n")
                lines.append(line)
                if line.startswith(("END", "UPSDESC", "ERR")):
                    break
            writer.close()
            await writer.wait_closed()
            return lines

    async def test_list_ups_line_is_exact(self):
        self.assertEqual(await self.ask("DELTA 3 Plus", b"LIST UPS\n"),
                         ["BEGIN LIST UPS", 'UPS ecoflow_ble "EcoFlow DELTA 3 Plus Bluetooth"', "END LIST UPS"])

    async def test_get_upsdesc_line_is_exact(self):
        self.assertEqual(await self.ask("DELTA 3 Max Plus", b"GET UPSDESC ecoflow_ble\n"),
                         ['UPSDESC ecoflow_ble "EcoFlow DELTA 3 Max Plus Bluetooth"'])


@unittest.skipUnless((NUT_BIN / "upsc.exe").exists() and (NUT_BIN / "dummy-ups.exe").exists(),
                     r"needs NUT for Windows in C:\NUT")
class NutProtocolTests(unittest.IsolatedAsyncioTestCase):
    async def test_windows_nut_repeater_reads_source(self):
        state = Telemetry()
        state.connected = True
        state.update("battery_level", 90)
        state.update("plugged_in_ac", 1)
        server = await asyncio.start_server(lambda r, w: nut_client(r, w, state), "127.0.0.1", 0)
        port = server.sockets[0].getsockname()[1]
        async with server:
            proc = await asyncio.create_subprocess_exec(
                r"C:\NUT\bin\dummy-ups.exe", "-s", "ecoflow_ble_probe", "-d", "1",
                "-x", f"port=ecoflow_ble@127.0.0.1:{port}", "-x", "mode=repeater",
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
            try:
                output, error = await asyncio.wait_for(proc.communicate(), 15)
            except TimeoutError:
                proc.kill()
                await proc.wait()
                raise
            self.assertEqual(proc.returncode, 0, error.decode())
            self.assertIn(b"ups.status: OL", output)

    async def test_windows_upsc_and_fail_closed_stale(self):
        state = Telemetry()
        state.connected = True
        state.update("battery_level", 90)
        state.update("plugged_in_ac", 1)
        server = await asyncio.start_server(lambda r, w: nut_client(r, w, state), "127.0.0.1", 0)
        port = server.sockets[0].getsockname()[1]
        async with server:
            proc = await asyncio.create_subprocess_exec(
                r"C:\NUT\bin\upsc.exe", f"ecoflow_ble@127.0.0.1:{port}",
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
            output, error = await asyncio.wait_for(proc.communicate(), 10)
            self.assertEqual(proc.returncode, 0, error.decode())
            self.assertIn(b"ups.status: OL", output)
            state.connected = False
            reader, writer = await asyncio.open_connection("127.0.0.1", port)
            writer.write(b"LIST VAR ecoflow_ble\n")
            await writer.drain()
            self.assertEqual(await reader.readline(), b"ERR DATA-STALE\n")
            writer.write(b"INSTCMD ecoflow_ble load.off\n")
            await writer.drain()
            self.assertEqual(await reader.readline(), b"ERR FEATURE-NOT-SUPPORTED\n")
            writer.close()
            await writer.wait_closed()


@unittest.skipUnless((NUT_BIN / "dummy-ups.exe").exists(), r"needs NUT for Windows in C:\NUT")
class DummyUpsLowBatteryOverrideTests(unittest.IsolatedAsyncioTestCase):
    """Proves the ups.conf written by Install-EcoFlowBLE.ps1 (ignorelb + override.battery.charge.low) works.

    Runs a throwaway dummy-ups in repeater mode against a fake bridge on a free port and dumps what it
    would publish (`-d 1`), exactly as NutProtocolTests does. upsd cannot be run beside the installed
    service for this: on Windows its control pipe has the fixed name "upsd", so a second upsd
    fails to start. upsd serves the driver's variables unchanged, so the driver dump is the evidence.
    Never touches ports 3493/3494 or the installed service.
    """
    async def repeated(self, charge, override, plugged=0):
        state = Telemetry()
        state.connected = True
        state.update("battery_level", charge)
        state.update("plugged_in_ac", plugged)     # 0 = on battery
        server = await asyncio.start_server(lambda r, w: nut_client(r, w, state), "127.0.0.1", 0)
        port = server.sockets[0].getsockname()[1]
        with tempfile.TemporaryDirectory() as folder:
            env = dict(os.environ, NUT_STATEPATH=folder)
            async with server:
                proc = await asyncio.create_subprocess_exec(
                    str(NUT_BIN / "dummy-ups.exe"), "-s", "ecoflow_ble_lbprobe", "-d", "1",
                    "-x", f"port=ecoflow_ble@127.0.0.1:{port}", "-x", "mode=repeater",
                    "-x", "ignorelb", "-x", f"override.battery.charge.low={override}",
                    "-x", "override.battery.runtime.low=0",
                    env=env, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
                try:
                    output, error = await asyncio.wait_for(proc.communicate(), 15)
                except TimeoutError:
                    proc.kill()
                    await proc.wait()
                    raise
        self.assertEqual(proc.returncode, 0, error.decode())
        return output.decode()

    @staticmethod
    def field(output, name):
        for line in output.splitlines():
            if line.startswith(name + ":"):
                return line.split(":", 1)[1].strip()

    async def test_override_raises_lb_below_threshold(self):
        # The bridge's own threshold is 15, so charge 20 alone is plain OB; the override of 25 must add LB.
        output = await self.repeated(20, 25)
        self.assertEqual(self.field(output, "battery.charge"), "20")
        self.assertIn("LB", self.field(output, "ups.status").split(), output)
        self.assertEqual(self.field(output, "battery.charge.low"), "25")

    async def test_override_does_not_raise_lb_above_threshold(self):
        output = await self.repeated(30, 25)
        self.assertEqual(self.field(output, "battery.charge"), "30")
        self.assertEqual(self.field(output, "ups.status"), "OB", output)
        self.assertEqual(self.field(output, "battery.charge.low"), "25")

    async def test_lb_is_flagged_on_mains_and_comparison_is_strict(self):
        # With ignorelb NUT raises LB below the threshold even on mains (upsmon only acts on OB+LB).
        self.assertEqual(self.field(await self.repeated(24, 25, plugged=1), "ups.status"), "OL LB")
        self.assertEqual(self.field(await self.repeated(25, 25, plugged=1), "ups.status"), "OL")

    async def test_ignorelb_drops_the_bridges_own_lb(self):
        # Bridge threshold 15 raises LB at 10 %; with ignorelb the (lower) NUT override decides instead.
        output = await self.repeated(10, 5)
        self.assertEqual(self.field(output, "ups.status"), "OB", output)


def verify_setup_form():
    url = Path(__file__).with_name("setup-url.txt").read_text().strip()
    page = urllib.request.urlopen(url).read()
    assert b'name="csrf"' in page
    request = urllib.request.Request(url, data=urllib.parse.urlencode({"csrf": url.rsplit("/", 1)[-1]}).encode())
    try:
        urllib.request.urlopen(request)
        raise AssertionError("Empty form must not be accepted")
    except urllib.error.HTTPError as error:
        assert error.code == 400
        assert b"Enter your EcoFlow email" in error.read()
    print("Setup form submission passed without an Origin header.")


if __name__ == "__main__":
    import sys
    if "--setup" in sys.argv:
        verify_setup_form()
    else:
        unittest.main()
