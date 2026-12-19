"""Generate every example test in a new scratch tree for native builds."""

import argparse
import shutil
import subprocess
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1] / "examples"
    output = args.output.resolve()
    output.mkdir(parents=True)
    files = subprocess.check_output(["git", "ls-files", "-z"], cwd=root).decode().split("\0")
    for file in filter(None, files):
        if file.startswith(("apps/ios/UITests/", "apps/android/app/src/androidTest/", "server/")):
            continue
        target = output / file
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(root / file, target)

    def run(*command):
        subprocess.run(command, cwd=output, check=True)

    flows = sorted(output.glob("flows/*/*.amoo.json"))
    if not flows:
        raise ValueError("No example flows")
    run("uita", "lint", *flows, "--for-generation", "--bundle", "mocks/example.moqproj")
    for flow in flows:
        android = flow.parent.name == "android"
        case, backend, _, _ = flow.name.split(".")
        name = case.title().replace("-", "") + ("Mocked" if backend == "moq" else "")
        plan = output / "plans" / flow.parent.name / flow.name
        destination = output / ("apps/android/app/src/androidTest/kotlin" if android else "apps/ios/UITests")
        expected = destination / (name + ("Test.kt" if android else "Test.swift"))
        if expected.exists():
            raise ValueError(f"Duplicate output {expected}")
        run("amoo", "generate", "plan", "--from-flow", flow.relative_to(output), "--out", plan)
        run("amoo", "generate", "test", "--plan", plan / "plan.json", "--test-name", name,
            "--out", destination, *(["--ui-toolkit", "compose"] if android else []))
        if not expected.is_file() or not expected.stat().st_size:
            raise ValueError(f"Missing generated test {expected}")
    print(f"Generated {len(flows)} tests under {output}")


if __name__ == "__main__":
    main()
