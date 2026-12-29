"""Ownership and failure-path checks for retained-app comparisons."""
import argparse
import importlib.util
import json
from pathlib import Path
import re
import runpy
import subprocess
import tempfile
import unittest
from unittest.mock import Mock, patch


spec = importlib.util.spec_from_file_location("compare_runtime", Path(__file__).resolve().parents[1] / "compare-runtime.py")
compare = importlib.util.module_from_spec(spec)
spec.loader.exec_module(compare)


class RuntimeComparisonTests(unittest.TestCase):
    def test_comparator_must_use_sampler_boundary(self):
        source = Path(compare.__file__).read_text()
        self.assertIsNone(re.search(r"\bjson\s*\.\s*loads?\(", source))

    def test_owned_report_projection(self):
        sampler = runpy.run_path(str(Path(compare.__file__).with_name("measure-runtime.py")))
        samples = [dict(
            elapsed_seconds=t, proc_start_abstime=1, user_time=t * 100, system_time=t * 20,
            pkg_idle_wakeups=t, interrupt_wakeups=t, resident_size=1024, phys_footprint=2048,
        ) for t in (0, 1, 2)]
        summary = {
            "pid": 42, "cpu_time_unit": "nanoseconds (converted from Mach ticks)",
            "host_load_start": [1, 2, 3], "host_load_end": [2, 3, 4], **sampler["summarize"](samples),
        }
        payload = dict(summary, measurements=samples, label="other", variant="other", status="complete")
        self.assertEqual(compare.parse_report(json.dumps(payload), 42), summary)
        for change in [
            {"pid": 99}, {"pid": 42.0}, {"samples": 1}, {"samples": 3.0}, {"wall_seconds": 9},
            {"average_cpu_percent": float("nan")}, {"host_load_end": [1, 2, True]},
            {"host_load_start": [0, float("inf"), 1]}, {"cpu_time_unit": "other"},
            {"measurements": [None]}, {"measurements": [*samples[:2], dict(samples[-1], user_time=-1)]},
            {"measurements": [*samples[:2], dict(samples[-1], proc_start_abstime=2)]},
        ]:
            with self.subTest(field=next(iter(change))), self.assertRaises(ValueError):
                compare.parse_report(json.dumps({**payload, **change}), 42)

    def test_invalid_sampler_report_still_stops_owned_process(self):
        process = Mock(pid=123)
        process.poll.return_value = None
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            (output / "A1-usage.json").write_text('{"pid":999,"label":"wrong"}')
            args = argparse.Namespace(settle=1, duration=1, interval=1)
            with patch.object(compare, "require_no_running_app"), patch.object(compare, "process_count", return_value=99), \
                    patch.object(compare.time, "sleep"), patch.object(compare.subprocess, "Popen", return_value=process), \
                    patch.object(compare.subprocess, "run") as run:
                with self.assertRaises(ValueError):
                    compare.run_window({"app": directory, "variant": "baseline"}, "A1", output, args, {"windows": []})
            run.assert_called_once()
            process.terminate.assert_called_once_with()
            window = json.loads((output / "summary.json").read_text())["windows"][0]
            self.assertEqual((window["pid"], window["label"], window["status"]), (123, "A1", "failed"))

    def test_loaded_image_requires_bundled_path_and_matching_library_uuid(self):
        identity = {"app": "/bundle/Aetower.app", "rust_uuid": "ABCD-1234"}
        sample = "0x100 +libaetower_ffi.dylib (0) <ABCD-1234> /redacted/*/libaetower_ffi.dylib"
        bundled = "n/bundle/Aetower.app/Contents/Frameworks/libaetower_ffi.dylib\n"
        self.assertTrue(compare.loaded_library_verified(identity, sample, bundled))
        self.assertFalse(compare.loaded_library_verified(identity, sample, "n/tmp/rust/target/libaetower_ffi.dylib\n"))
        self.assertFalse(compare.loaded_library_verified(identity, sample.replace("ABCD-1234", "EEEE-0000"), bundled))
        self.assertFalse(compare.loaded_library_verified(identity, "unrelated image <ABCD-1234>", bundled))

    def test_requires_verified_absence_of_an_existing_app(self):
        for status in (0, 1, 2):
            with self.subTest(status=status), patch.object(compare.subprocess, "run", return_value=Mock(returncode=status)):
                if status == 1:
                    compare.require_no_running_app()
                else:
                    with self.assertRaises(RuntimeError):
                        compare.require_no_running_app()

    def test_sampler_failure_stops_only_the_owned_child_and_saves_status(self):
        process = Mock()
        process.poll.return_value = None
        process.pid = 123
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            report = {"status": "running", "windows": []}
            args = argparse.Namespace(settle=1, duration=1, interval=1)
            with patch.object(compare, "require_no_running_app"), patch.object(compare, "process_count", return_value=99), patch.object(compare.time, "sleep"), patch.object(compare.subprocess, "Popen", return_value=process), patch.object(compare.subprocess, "run", side_effect=subprocess.CalledProcessError(1, ["sampler"])):
                with self.assertRaises(subprocess.CalledProcessError):
                    compare.run_window({"app": directory, "variant": "baseline"}, "A1", output, args, report)
            process.terminate.assert_called_once_with()
            process.kill.assert_not_called()
            saved = json.loads((output / "summary.json").read_text())
            self.assertEqual(saved["windows"][0]["status"], "failed")

    def test_stop_waits_and_escalates_only_for_its_owned_process(self):
        process = Mock()
        process.poll.return_value = None
        process.wait.side_effect = [subprocess.TimeoutExpired("app", 15), 0]
        compare.stop_owned_app(process)
        process.terminate.assert_called_once_with()
        process.kill.assert_called_once_with()
        self.assertEqual(process.wait.call_count, 2)
        process.reset_mock()
        process.poll.return_value = 0
        compare.stop_owned_app(process)
        process.terminate.assert_not_called()
        process.kill.assert_not_called()


if __name__ == "__main__":
    unittest.main()
