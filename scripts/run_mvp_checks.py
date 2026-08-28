#!/usr/bin/env python3
"""Run all Multi-ASR MVP checks with hard timeouts and process-group cleanup."""

from __future__ import annotations

import json
import os
import signal
import subprocess
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
RESULT_PATH = ROOT / "data" / "results" / "mvp-check-latest.json"


def run(name: str, command: list[str], timeout: float, env: dict[str, str] | None = None) -> dict[str, object]:
    started = time.monotonic()
    process = subprocess.Popen(
        command,
        cwd=ROOT,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        start_new_session=True,
    )
    try:
        output, _ = process.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        os.killpg(process.pid, signal.SIGKILL)
        output, _ = process.communicate()
        result = {
            "name": name,
            "status": "timeout",
            "elapsedSeconds": time.monotonic() - started,
            "timeoutSeconds": timeout,
            "output": output,
        }
        print(f"[TIMEOUT] {name} ({timeout:.0f}s)")
        return result
    status = "passed" if process.returncode == 0 else "failed"
    print(f"[{status.upper()}] {name} ({time.monotonic() - started:.2f}s)")
    if process.returncode != 0:
        print(output)
    return {
        "name": name,
        "status": status,
        "exitCode": process.returncode,
        "elapsedSeconds": time.monotonic() - started,
        "timeoutSeconds": timeout,
        "output": output,
    }


def main() -> int:
    environment = os.environ.copy()
    environment["PYTHONPATH"] = str(ROOT / "backend" / "src")
    environment["DEVELOPER_DIR"] = "/Applications/Xcode.app/Contents/Developer"
    checks = [
        run(
            "backend-unit-tests",
            [str(ROOT / "backend/.venv/bin/python"), "-m", "unittest", "discover", "-s", "tests/backend"],
            45,
            environment,
        ),
        run(
            "swift-tests-including-real-asr",
            [
                "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift",
                "test", "--package-path", str(ROOT / "app"),
                "--disable-sandbox", "--jobs", "1",
            ],
            120,
            environment,
        ),
        run("package-local-app", [str(ROOT / "scripts/package_app.sh")], 120, environment),
        run(
            "packaged-app-smoke",
            [str(ROOT / "backend/.venv/bin/python"), str(ROOT / "scripts/smoke_packaged_app.py")],
            15,
            environment,
        ),
    ]
    RESULT_PATH.parent.mkdir(parents=True, exist_ok=True)
    RESULT_PATH.write_text(
        json.dumps(
            {
                "generatedAt": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
                "checks": checks,
            },
            ensure_ascii=False,
            indent=2,
        ) + "\n"
    )
    return 0 if all(check["status"] == "passed" for check in checks) else 1


if __name__ == "__main__":
    raise SystemExit(main())
