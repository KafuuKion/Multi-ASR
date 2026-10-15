#!/usr/bin/env python3
"""Snapshot explicit model-free reports and source hashes without running checks."""
from __future__ import annotations

import argparse
import datetime
import hashlib
import json
import subprocess
from pathlib import Path
from zoneinfo import ZoneInfo

ROOT = Path(__file__).resolve().parents[1]


def git(*arguments: str) -> str:
    return subprocess.check_output(["git", *arguments], cwd=ROOT, text=True).strip()


def digest(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def report(path: Path) -> dict:
    path = path.resolve()
    value = json.loads(path.read_text())
    if value.get("pendingCheck") or not value.get("checks"):
        raise ValueError(f"Incomplete report: {path}")
    checks = value["checks"]
    if any(check.get("status") != "passed" or check.get("testCount", 0) < 1 for check in checks):
        raise ValueError(f"The selected final report did not pass: {path}")
    if value.get("loadsModels") is not False or value.get("launchesApp") is not False:
        raise ValueError(f"The selected report is outside the model-free scope: {path}")
    return {"path": str(path.relative_to(ROOT)), "sha256": digest(path), "sourceRevision": value.get("sourceRevision"), "checks": [{key: check.get(key) for key in ("name", "status", "testCount", "elapsedSeconds", "timeoutSeconds")} for check in checks]}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", required=True)
    parser.add_argument("--backend-report", type=Path, required=True)
    parser.add_argument("--swift-report", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    reports = [report(args.backend_report), report(args.swift_report)]
    candidates = set(git("diff", "--name-only", args.baseline, "--").splitlines())
    candidates.update(git("ls-files", "--others", "--exclude-standard").splitlines())
    source_prefixes = ("app/Sources/", "app/Tests/", "backend/src/", "scripts/", "tests/backend/")
    source_files = sorted(path for path in candidates if path.startswith(source_prefixes) or path in {".gitignore", "backend/python-runtime.json", "backend/model_catalog.json"})
    source_hashes = {path: digest(ROOT / path) for path in source_files if (ROOT / path).is_file()}
    bundle_revision = subprocess.check_output(["/usr/libexec/PlistBuddy", "-c", "Print :MultiASRSourceRevision", str(ROOT / "dist/Multi-ASR.app/Contents/Info.plist")], text=True).strip()
    result = {
        "generatedAt": datetime.datetime.now(ZoneInfo("Asia/Singapore")).isoformat(),
        "scope": "explicit model-free regression allowlist; source snapshot is not full test coverage",
        "baseline": git("rev-parse", args.baseline), "sourceRevision": git("rev-parse", "HEAD"),
        "workingTree": git("status", "--short"), "reports": reports,
        "totalTestCount": sum(check["testCount"] for item in reports for check in item["checks"]),
        "totalElapsedSeconds": round(sum(check["elapsedSeconds"] for item in reports for check in item["checks"]), 3),
        "loadsModels": False, "downloadsModelWeights": False, "launchesApp": False,
        "usesRealMicrophone": False, "encodesRealMedia": False, "operatesScreen": False,
        "releaseBundleUpdated": False, "releaseBundleSourceRevision": bundle_revision,
        "sourceSHA256": source_hashes,
        "runtimeEvidence": [{"path": str(path.relative_to(ROOT)), "sha256": digest(path)} for path in (ROOT / "data/results/python-runtime-install-20261015.json", ROOT / "data/results/python-runtime-verification-20261015.json")],
        "limits": ["Real ASR and aligner weights are incomplete; no model invocation was attempted.", "Low-memory weights and high-accuracy quality/resource validation remain pending.", "Native interaction, real codecs/timeline synchronization, devices, long media and release acceptance remain pending."],
    }
    args.output.parent.mkdir(parents=True, exist_ok=True)
    temporary = args.output.with_suffix(args.output.suffix + ".tmp")
    temporary.write_text(json.dumps(result, ensure_ascii=False, indent=2) + "\n")
    temporary.replace(args.output)
    print(json.dumps({"path": str(args.output), "testCount": result["totalTestCount"], "elapsedSeconds": result["totalElapsedSeconds"]}))


if __name__ == "__main__":
    main()
