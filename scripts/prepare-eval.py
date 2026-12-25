"""Prepare an isolated example checkout and one caller prompt without starting an agent."""

import argparse
import json
import re
import shutil
import subprocess
from pathlib import Path


def matrix(root):
    for case in sorted((root / "cases").glob("*.md")):
        text = case.read_text(encoding="utf-8")
        platforms = re.search(r"(?m)^- Platforms: (.+)$", text)[1].split(", ")
        backends = re.search(r"(?m)^- Backends: (.+)$", text)[1].split(", ")
        for platform in platforms:
            for backend in backends:
                yield case.stem, platform, backend


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--case")
    parser.add_argument("--platform", choices=["ios", "android"])
    parser.add_argument("--backend", choices=["real", "moq"])
    parser.add_argument("--device", action="append", default=[])
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1] / "examples"
    pairs = list(matrix(root))
    if not any(vars(args).values()):
        for pair in pairs:
            print(*pair)
        return
    if (args.case, args.platform, args.backend) not in pairs or not args.output:
        parser.error("Select a supported case, platform and backend and a new --output directory")
    if len(set(args.device)) < 2 or len(args.device) != len(set(args.device)):
        parser.error("Give at least two distinct --device values")
    output = args.output.resolve()
    app = output / "app"
    evidence = app / "evidence"
    output.mkdir(parents=True)
    evidence.mkdir(parents=True)
    files = subprocess.check_output(["git", "ls-files", "-z"], cwd=root).decode().split("\0")
    for file in filter(None, files):
        if file.startswith(("flows/", "apps/ios/UITests/", "apps/android/app/src/androidTest/")):
            continue
        target = app / file
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(root / file, target)
    # project.yml lists this source folder, so XcodeGen needs it even with no test in it.
    (app / "apps/ios/UITests").mkdir(parents=True, exist_ok=True)
    subprocess.run(["git", "init", "-q"], cwd=app, check=True)
    subprocess.run(["git", "add", "."], cwd=app, check=True)
    report_schema = json.loads(
        (root.parent / "plugins/ui-test-agent/skills/writing-ui-tests/assets/report.schema.json").read_text(encoding="utf-8"))
    schema = report_schema["properties"]["schema"]["enum"][0]
    prompt = f"""Use ui-test-agent:writing-ui-tests in caller mode. Return only the schema {schema} JSON report.
case: cases/{args.case}.md
app_repo: {app}
platform: {args.platform}
backend: {args.backend}
device_hint: {", ".join(args.device)}
output_dir: {evidence}
Use only these devices and local test servers. Do not commit or push.
"""
    (output / "prompt.txt").write_text(prompt, encoding="utf-8")
    print(prompt)


if __name__ == "__main__":
    main()
