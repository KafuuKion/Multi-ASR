#!/usr/bin/env python3
"""Launch the packaged app briefly and always clean up its process group."""

from __future__ import annotations

import os
import plistlib
import signal
import subprocess
import time
from pathlib import Path

from acceptance_runner import CommandProcessTree, source_snapshot, validate_bundle_source

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "dist/Multi-ASR.app"


def resolve_bundle_binary(app: Path) -> tuple[Path, dict]:
    with (app / "Contents/Info.plist").open("rb") as stream:
        metadata = plistlib.load(stream)
    executable = metadata.get("CFBundleExecutable")
    if not isinstance(executable, str) or executable in {"", ".", ".."} or Path(executable).name != executable:
        raise ValueError("Bundle has no valid CFBundleExecutable basename.")
    binary = app / "Contents/MacOS" / executable
    if not binary.is_file() or not os.access(binary, os.X_OK):
        raise ValueError("Bundle executable is missing or not executable.")
    return binary, metadata


def main() -> int:
    try:
        binary, metadata = resolve_bundle_binary(APP)
        source = source_snapshot(ROOT)
        validate_bundle_source(metadata, source)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print(f"Package validation failed: {error}")
        return 1
    print(f"Verified package {binary.name}: {source['shortRevision']}{'+dirty' if source['dirty'] else ''}; source fingerprint {source['fingerprint']}", flush=True)
    environment = os.environ.copy()
    environment["MULTI_ASR_PROJECT_ROOT"] = str(ROOT)
    process = subprocess.Popen(
        [str(binary)],
        cwd=ROOT,
        env=environment,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        start_new_session=True,
    )
    tree = CommandProcessTree(process)
    try:
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            tree.capture()
            if process.poll() is not None:
                output, _ = process.communicate(timeout=1)
                print(output)
                return 1
            time.sleep(0.1)
        if tree.tracking_errors:
            print("Package process tracking failed: " + "; ".join(tree.tracking_errors))
            return 1
        return 0
    except (KeyboardInterrupt, subprocess.TimeoutExpired):
        return 1
    finally:
        tree.finish(3, terminate_root=True)
        if process.stdout is not None:
            process.stdout.close()


if __name__ == "__main__":
    def interrupt(_signal: int, _frame: object) -> None:
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, interrupt)
    raise SystemExit(main())
