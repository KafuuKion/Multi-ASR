#!/usr/bin/env python3
"""Run MVP checks serially, stopping at the first failure and retaining reports."""

from __future__ import annotations

import datetime
import os
import signal
from pathlib import Path
from zoneinfo import ZoneInfo

from acceptance_runner import atomic_report, run_command, source_snapshot

ROOT = Path(__file__).resolve().parents[1]
RESULT_PATH = ROOT / "data" / "results" / "mvp-check-latest.json"


def run(name: str, command: list[str], timeout: float, env: dict[str, str] | None = None) -> dict[str, object]:
    result = {"name": name, **run_command(command, cwd=ROOT, env=env, timeout=timeout)}
    print(f"[{str(result['status']).upper()}] {name} ({result['elapsedSeconds']:.2f}s)", flush=True)
    if result["status"] != "passed":
        print(result["output"], flush=True)
    return result


def main() -> int:
    environment = os.environ.copy()
    environment["PYTHONPATH"] = str(ROOT / "backend" / "src")
    environment["DEVELOPER_DIR"] = "/Applications/Xcode.app/Contents/Developer"
    plans = [
        (
            "backend-unit-tests",
            [str(ROOT / "backend/.venv/bin/python"), "-m", "unittest", "discover", "-s", "tests/backend"],
            45,
            environment,
        ),
        (
            "swift-tests-including-real-asr",
            [
                "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift",
                "test", "--package-path", str(ROOT / "app"),
                "--disable-sandbox", "--jobs", "1",
            ],
            120,
            environment,
        ),
        ("package-local-app", [str(ROOT / "scripts/package_app.sh")], 120, environment),
        (
            "packaged-app-smoke",
            [str(ROOT / "backend/.venv/bin/python"), str(ROOT / "scripts/smoke_packaged_app.py")],
            15,
            environment,
        ),
    ]
    report = {"generatedAt": datetime.datetime.now(ZoneInfo("Asia/Singapore")).isoformat(), "source": source_snapshot(ROOT), "checks": []}
    def interrupt(_signal: int, _frame: object) -> None:
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, interrupt)
    for name, command, timeout, env in plans:
        report["pendingCheck"] = name
        atomic_report(RESULT_PATH, report)
        report["checks"].append(run(name, command, timeout, env))
        report.pop("pendingCheck", None)
        atomic_report(RESULT_PATH, report)
        if report["checks"][-1]["status"] != "passed":
            break
    return 0 if len(report["checks"]) == len(plans) and all(check["status"] == "passed" for check in report["checks"]) else 1


if __name__ == "__main__":
    raise SystemExit(main())
