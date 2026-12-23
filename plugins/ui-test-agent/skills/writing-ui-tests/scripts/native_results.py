"""Verify one generated test on explicitly requested devices."""

import re
from pathlib import Path


def require(condition, message):
    if not condition:
        raise ValueError(message)


def descendants(nodes):
    for node in nodes:
        yield node
        yield from descendants(node.get("children", []))


def ios_results(data, name):
    devices = data["devices"]
    cases = [node for node in descendants(data["testNodes"]) if node["nodeType"] == "Test Case"
             and name in node.get("nodeIdentifier", "").split("/")[:-1]]
    require(len(cases) == 1, f"Expected one selected test case for {name}")
    require(cases[0].get("result") in (None, "Passed", "Failed"), "Test case did not execute")
    results = {}
    seen = set()
    for node in descendants(cases[0].get("children", [])):
        if node["nodeType"] != "Device":
            continue
        matches = [item["deviceId"] for item in devices
                   if item["deviceId"] in (node.get("nodeIdentifier"), node["name"])]
        if not matches:
            matches = [item["deviceId"] for item in devices if item["deviceName"] == node["name"]]
        require(len(matches) == 1, "Ambiguous or unknown xcresult device")
        device = matches[0]
        require(device not in seen, "Duplicate xcresult device")
        seen.add(device)
        if node.get("result") in ("Passed", "Failed"):
            results[device] = node["result"] == "Passed"
    if cases[0].get("result") == "Failed":
        require(False in results.values(), "Failed test has no matching device failure")
    return results


def android_result(text, name):
    records = []
    fields = {}
    for line in text.splitlines():
        if line.startswith("INSTRUMENTATION_STATUS: "):
            key, _, value = line.partition(": ")[2].partition("=")
            fields[key] = value
        elif line.startswith("INSTRUMENTATION_STATUS_CODE: "):
            records.append((fields.get("class"), fields.get("test"), int(line.split(": ")[1])))
            fields = {}
    started = records and records[0][0] == name and records[0][1] and records[0][2] == 1
    # A process that dies mid-test reports the crash for the run and never finishes the test.
    if (started and len(records) == 1 and "INSTRUMENTATION_RESULT: shortMsg=Process crashed" in text
            and text.strip().endswith("INSTRUMENTATION_CODE: 0")):
        return False
    require(started and len(records) == 2 and records[0][:2] == records[1][:2],
            f"Expected one start and finish for {name}")
    status = records[1][2]
    if status in (-1, -2):
        return False
    require(status == 0 and text.strip().endswith("INSTRUMENTATION_CODE: -1")
            and "INSTRUMENTATION_FAILED" not in text, "Skipped or incomplete instrumentation")
    return True


def verify(report, args, read):
    test = report["generated_test"]
    run = test and test["run"]
    if not (args.device or args.ios_results or args.android_result):
        require(not args.require_native or not run, "Missing native device evidence")
        return
    require(test and args.device and len(args.device) == len(set(args.device)), "Supply distinct requested devices")
    source = Path(test["file"])
    require(source.is_file(), "Missing generated source file")
    name = source.stem
    if report["platform"] == "ios":
        require(args.ios_results and not args.android_result, "Supply --ios-results")
        results = ios_results(read(args.ios_results), name)
    else:
        require(args.android_result and not args.ios_results, "Supply --android-result")
        package = re.search(r"(?m)^\s*package\s+([\w.]+)", source.read_text(encoding="utf-8"))
        if package:
            name = package[1] + "." + name
        results = {}
        files = set()
        for item in args.android_result:
            device, separator, path = item.partition("=")
            require(separator and device and device not in results, "Expected unique serial=log")
            file = Path(path)
            stat = file.stat()
            key = (stat.st_dev, stat.st_ino)
            require(key not in files, "Cannot reuse instrumentation evidence")
            files.add(key)
            results[device] = android_result(file.read_text(encoding="utf-8"), name)
    require(results.keys() <= set(args.device), "Unexpected device in native evidence")
    if report["status"] == "passed":
        require(results.keys() == set(args.device), "Missing requested device result")
    counts = {"devices": len(results), "passed": sum(results.values())} if results else None
    require(run == counts, "Generated test counts disagree with native results")
