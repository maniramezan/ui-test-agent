"""Check a schema 3 report and its claims against the run summaries."""

import argparse
import json
import sys
from collections import Counter
from pathlib import Path

sys.dont_write_bytecode = True
import native_results

REASONS = ("setup", "missing_evidence", "unsupported_capability", "assertion", "timeout", "cleanup")


def require(condition, message):
    if not condition:
        raise ValueError(message)


def unique_keys(pairs):
    result = dict(pairs)
    require(len(result) == len(pairs), "Duplicate JSON key")
    return result


def read(path):
    return json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=unique_keys)


def check_shape(value, node, definitions, path="$"):
    if "$ref" in node:
        node = definitions[node["$ref"].split("/")[-1]]
    if "anyOf" in node:
        for branch in node["anyOf"]:
            if value is None and branch.get("type") == "null":
                return
        node = next(branch for branch in node["anyOf"] if branch.get("type") != "null")
        return check_shape(value, node, definitions, path)
    types = {dict: "object", list: "array", str: "string", int: "integer", type(None): "null"}
    allowed = node["type"]
    require(types.get(type(value)) in (allowed if isinstance(allowed, list) else [allowed]),
            f"{path} has the wrong type")
    if "enum" in node:
        require(value in node["enum"], f"{path} has an unsupported value")
    if isinstance(value, dict):
        require(value.keys() == set(node["required"]), f"{path} has missing or unexpected fields")
        for key, item in value.items():
            check_shape(item, node["properties"][key], definitions, f"{path}.{key}")
    elif isinstance(value, list):
        for index, item in enumerate(value):
            check_shape(item, node["items"], definitions, f"{path}[{index}]")
    elif isinstance(value, int):
        require(value >= 0, f"{path} cannot be negative")
    elif isinstance(value, str):
        # A hand edit that adds a line has no generated code, and one that deletes a line has no expected code.
        require(value.strip() or path.rsplit(".", 1)[-1] in ("generated", "expected"), f"{path} cannot be blank")


def check_test(test, platform):
    require((test["framework"] == "xcuitest") == (platform == "ios"),
            "Generated framework disagrees with platform")
    edits = test["hand_edits"]
    totals = dict.fromkeys(edits["counts"], 0)
    for item in edits["items"]:
        require(item["occurrences"] > 0, "An edit needs at least one occurrence")
        require(len(item["generated"].splitlines()) <= 15, "Generated excerpt exceeds 15 lines")
        require((item["flow_step"] is None) == (item["step_tool"] is None) and item["flow_step"] != 0,
                "Supply both the one-based step and its tool, or neither")
        totals[item["category"]] += item["occurrences"]
    require(totals == edits["counts"], "Hand edit counts disagree with the items")
    return test["run"]


def reason_counts(repeat):
    items = repeat["failure_reasons"]
    counts = {item["reason"]: item["runs"] for item in items}
    require(len(counts) == len(items), "List each failure reason once")
    require(all(counts.values()), "A failure reason needs at least one run")
    require(sum(counts.values()) == repeat["runs"] - repeat["passed"],
            "Failure reasons must account for every failed run")
    return counts


def check_result(report):
    status = report["status"]
    require((status == "blocked") == (report["blocked_by"] is not None),
            "Only blocked reports need a reason")
    if status != "blocked":
        require(all(report[key] for key in ("case", "platform", "backend", "flow")),
                "A completed run needs its case, platform, backend and flow")
    if report["backend"] == "real":
        require(report["versions"]["moqserver"] is None and not report["bundle_changes"],
                "Real backend reports must omit mock versions and changes")
    for finding in report["findings"]:
        require((finding["kind"] == "tool") == (finding["evidence_level"] is not None),
                "Only tool findings require an evidence level")
    lint, repeat, test = report["lint"], report["repeat"], report["generated_test"]
    run = check_test(test, report["platform"]) if test else None
    for counts, total in ((repeat, "runs"), (run, "devices")):
        if counts:
            require(0 < counts[total] and counts["passed"] <= counts[total],
                    f"Invalid {total} or passed count")
    if repeat:
        reason_counts(repeat)
    repeat_failed = repeat and repeat["passed"] < repeat["runs"]
    test_failed = run and run["passed"] < run["devices"]
    if status == "blocked":
        require(not (repeat_failed or test_failed), "A failed run takes precedence over a blocker")
    if status == "passed":
        require(lint and lint["errors"] == 0, "A pass needs lint with zero errors")
        require(repeat and repeat["runs"] >= 2 and not repeat_failed, "A pass needs repeated successes")
        require(run and run["devices"] >= 2 and not test_failed, "A pass needs success on multiple devices")
    if status == "failed":
        require(repeat_failed or test_failed, "A failure needs a failed repeat or device run")
        require(report["findings"], "Include the failures in findings")


def same_file(first, second):
    """Paths as typed to uita and in the report, resolved against the directory the commands ran in."""
    return isinstance(first, str) and isinstance(second, str) and Path(first).resolve() == Path(second).resolve()


def check_outcomes(summary):
    """Checks each run's outcome and returns how many failed for each reason, None for no reason."""
    outcomes = summary.get("outcomes")
    require(isinstance(outcomes, list) and len(outcomes) == summary["runs"],
            "Repeat needs one outcome per run")
    passed = 0
    reasons = Counter()
    for number, outcome in enumerate(outcomes, 1):
        require(type(outcome["run"]) is int and outcome["run"] == number,
                "Repeat outcomes must be numbered consecutively from 1")
        require(type(outcome["exitStatus"]) is int and type(outcome["passed"]) is bool,
                f"Run {number} lacks its exit status or result")
        failure = outcome.get("failure")
        if outcome["passed"]:
            require(outcome["exitStatus"] == 0, f"Run {number} passed with a nonzero exit status")
            require(failure is None, f"Run {number} passed with a failure")
        elif outcome["exitStatus"] == 0:
            # A zero exit isn't a pass on its own: uita says what the run's report.json lacked.
            require(isinstance(failure, dict) and failure, f"Run {number} exited 0 and failed without a failure")
        if not outcome["passed"]:
            require(failure is None or isinstance(failure, dict), f"Run {number} has an invalid failure")
            reason = failure.get("reason") if failure else None
            if failure and "reason" in failure:
                require(reason in REASONS, f"Run {number} has an unknown failure reason")
                require(reason != "timeout" or outcome["exitStatus"] == 124,
                        f"Run {number} timed out without exit status 124")
            reasons[reason] += 1
        passed += outcome["passed"]
    require(passed == summary["passed"], "Repeat pass count disagrees with outcomes")
    return reasons


def check_summaries(report, lint_path, repeat_path, require_summaries):
    if require_summaries:
        require(report["lint"] is None or lint_path, "Missing --lint for reported lint counts")
        require(report["repeat"] is None or repeat_path, "Missing --repeat for reported repeat counts")
    if lint_path:
        lint = read(lint_path)
        matches = [findings for flow, findings in lint.items() if same_file(flow, report["flow"])]
        require(len(matches) == 1 and isinstance(matches[0], list), "Lint output lacks this flow")
        findings = matches[0]
        counts = {"errors": 0, "warnings": 0}
        for finding in findings:
            counts[finding["severity"] + "s"] += 1
        require(report["lint"] == counts, "Lint counts disagree with uita")
    if repeat_path:
        summary = read(repeat_path)
        require(same_file(summary["flow"], report["flow"]), "Repeat output is for another flow")
        counts = {key: summary[key] for key in ("runs", "passed")}
        repeat = report["repeat"]
        require(repeat and all(type(value) is int and repeat[key] == value for key, value in counts.items()),
                "Repeat counts disagree with uita")
        if require_summaries or "outcomes" in summary:
            require(reason_counts(repeat) == check_outcomes(summary), "Failure reasons disagree with uita")
        require(type(summary.get("expectSystemDialog", False)) is bool, "Invalid dialog expectation")
        if summary.get("expectSystemDialog") and report["status"] == "passed":
            require(any(type(item.get("dismissedDialog")) is int and item["dismissedDialog"] > 0
                        for item in summary.get("outcomes", [])),
                    "No run answered the required system dialog")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("report", type=Path)
    parser.add_argument("--lint", type=Path)
    parser.add_argument("--repeat", type=Path)
    parser.add_argument("--require-summaries", action="store_true",
                        help="Require saved uita output for every reported count and verify individual repeat outcomes")
    parser.add_argument("--require-native", action="store_true")
    parser.add_argument("--device", action="append", default=[])
    parser.add_argument("--ios-results", type=Path)
    parser.add_argument("--android-result", action="append", default=[])
    args = parser.parse_args()
    try:
        schema = read(Path(__file__).resolve().parents[1] / "assets/report.schema.json")
        report = read(args.report)
        check_shape(report, schema, schema["$defs"])
        check_result(report)
        check_summaries(report, args.lint, args.repeat, args.require_summaries)
        native_results.verify(report, args, read)
    except (OSError, ValueError, RecursionError) as error:
        sys.exit(str(error))
    except (IndexError, KeyError, TypeError, AttributeError):
        sys.exit("Invalid summary format")


if __name__ == "__main__":
    main()
