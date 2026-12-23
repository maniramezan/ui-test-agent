import json
import subprocess
import sys
import tempfile
import unittest
from argparse import Namespace
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "plugins/ui-test-agent/skills/writing-ui-tests/scripts"))

import native_results
import validate_report


def instrumentation(status=0, name="com.example.app.FilterTest"):
    record = f"INSTRUMENTATION_STATUS: class={name}\nINSTRUMENTATION_STATUS: test=testFilter\n"
    return (record + "INSTRUMENTATION_STATUS_CODE: 1\n" + record +
            f"INSTRUMENTATION_STATUS_CODE: {status}\nINSTRUMENTATION_CODE: -1\n")


class NativeResultsTests(unittest.TestCase):
    def test_android(self):
        name = "com.example.app.FilterTest"
        self.assertTrue(native_results.android_result(instrumentation(), name))
        self.assertFalse(native_results.android_result(instrumentation(-2), name))
        for text in [instrumentation(-3), instrumentation(-4), instrumentation(name="Other"),
                     instrumentation() * 2, instrumentation()[:-5], "OK (1 test)"]:
            with self.assertRaises(ValueError):
                native_results.android_result(text, name)

    def test_android_process_crash(self):
        name = "com.example.app.FilterTest"
        start = instrumentation().split("INSTRUMENTATION_STATUS_CODE: 1\n")[0] + "INSTRUMENTATION_STATUS_CODE: 1\n"
        crash = "INSTRUMENTATION_RESULT: shortMsg=Process crashed.\nINSTRUMENTATION_CODE: 0\n"
        self.assertFalse(native_results.android_result(start + crash, name))
        for text in [start, start + "INSTRUMENTATION_CODE: 0\n", crash, start + crash[:-5]]:
            with self.assertRaises(ValueError):
                native_results.android_result(text, name)

    def test_requested_devices(self):
        with tempfile.TemporaryDirectory() as folder:
            source = Path(folder) / "FilterTest.kt"
            source.write_text("package com.example.app\nclass FilterTest")
            logs = [Path(folder) / serial for serial in ["a", "b"]]
            for log in logs:
                log.write_text(instrumentation())
            test = {"file": str(source), "run": {"devices": 2, "passed": 2}}
            report = {"generated_test": test, "platform": "android", "status": "passed"}
            args = Namespace(device=["a", "b"], require_native=True, ios_results=None,
                             android_result=[f"a={logs[0]}", f"b={logs[1]}"])
            native_results.verify(report, args, None)
            for values in [[], [f"a={logs[0]}"], [f"a={logs[0]}", f"b={logs[0]}"],
                           [f"a={logs[0]}", f"c={logs[1]}"]]:
                args.android_result = values
                with self.assertRaises(ValueError):
                    native_results.verify(report, args, None)

    def test_validator_cli(self):
        scripts = Path(native_results.__file__).parent
        doc = (scripts.parent / "references/report.md").read_text()
        report = json.loads(doc.split("```json")[1].split("```")[0])
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            source = root / "FilterTest.swift"
            source.write_text("class FilterTest {}")
            report["generated_test"]["file"] = str(source)
            (root / "report.json").write_text(json.dumps(report))
            devices = [{"deviceId": serial, "deviceName": serial} for serial in ("a", "b")]
            children = [{"nodeType": "Device", "name": serial, "result": "Passed"} for serial in ("a", "b")]
            case = {"nodeType": "Test Case", "nodeIdentifier": "FilterTest/testFilter()", "children": children}
            (root / "tests.json").write_text(json.dumps({"testNodes": [case], "devices": devices}))
            command = [sys.executable, scripts / "validate_report.py", "report.json", "--require-native"]
            self.assertEqual(subprocess.run(command, cwd=root, capture_output=True).returncode, 1)
            command.extend(["--device", "a", "--device", "b", "--ios-results", "tests.json"])
            subprocess.run(command, cwd=root, check=True)
            command.extend(["--device", "c"])
            self.assertEqual(subprocess.run(command, cwd=root, capture_output=True).returncode, 1)

    def test_repeat_outcomes(self):
        def summary(**outcome):
            run = {"run": 1, "passed": False, "exitStatus": 0, **outcome}
            return {"runs": 1, "passed": int(run["passed"]), "outcomes": [run]}

        missing = {"kind": "report_missing"}
        for valid in [summary(passed=True), summary(failure=missing), summary(exitStatus=1),
                      summary(exitStatus=1, failure={"step": 3, "kind": "selector_miss"}),
                      summary(exitStatus=1, failure={"step": 3, "reason": "assertion"}),
                      summary(exitStatus=124, failure={"reason": "timeout"})]:
            validate_report.check_outcomes(valid)
        self.assertEqual(validate_report.check_outcomes(summary(exitStatus=1, failure={"reason": "setup"})), {"setup": 1})
        self.assertEqual(validate_report.check_outcomes(summary(exitStatus=1)), {None: 1})
        self.assertEqual(validate_report.check_outcomes(summary(passed=True)), {})
        for invalid in [summary(), summary(failure={}), summary(failure="missing"),
                        summary(passed=True, exitStatus=1), summary(passed=True, failure=missing),
                        summary(exitStatus=1, failure={"reason": "other"}), summary(exitStatus=1, failure={"reason": None}),
                        summary(exitStatus=1, failure={"reason": "timeout"}), summary(exitStatus=1, failure="setup")]:
            with self.assertRaises(ValueError):
                validate_report.check_outcomes(invalid)

    def test_ios(self):
        nodes = [{"nodeType": "Device", "name": "First", "result": "Passed"},
                 {"nodeType": "Device", "name": "Second", "result": "Failed"}]
        case = {"nodeType": "Test Case", "nodeIdentifier": "FilterTest/testFilter()", "children": nodes}
        data = {"testNodes": [case], "devices": [{"deviceId": "a", "deviceName": "First"},
                                                 {"deviceId": "b", "deviceName": "Second"}]}
        self.assertEqual(native_results.ios_results(data, "FilterTest"), {"a": True, "b": False})
        nodes[1]["result"] = "Skipped"
        self.assertEqual(native_results.ios_results(data, "FilterTest"), {"a": True})
        with self.assertRaises(ValueError):
            native_results.ios_results(data, "OtherTest")
        nodes[1] = nodes[0]
        with self.assertRaises(ValueError):
            native_results.ios_results(data, "FilterTest")


if __name__ == "__main__":
    unittest.main()
