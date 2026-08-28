#!/usr/bin/env python3
"""Launch the packaged app briefly and always clean up its process group."""

from __future__ import annotations

import os
import signal
import subprocess
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BINARY = ROOT / "dist/Multi-ASR.app/Contents/MacOS/MultiASRApp"


def main() -> int:
    environment = os.environ.copy()
    environment["MULTI_ASR_PROJECT_ROOT"] = str(ROOT)
    process = subprocess.Popen(
        [str(BINARY)],
        cwd=ROOT,
        env=environment,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        start_new_session=True,
    )
    try:
        time.sleep(3)
        if process.poll() is not None:
            output, _ = process.communicate()
            print(output)
            return 1
        os.killpg(process.pid, signal.SIGTERM)
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGKILL)
            process.wait()
        return 0
    finally:
        if process.poll() is None:
            os.killpg(process.pid, signal.SIGKILL)
            process.wait()


if __name__ == "__main__":
    raise SystemExit(main())
