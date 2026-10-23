#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
python3 - "$ROOT" <<'PY'
import datetime
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import uuid

root = Path(sys.argv[1])
sys.path.insert(0, str(root / "scripts"))
from acceptance_runner import source_snapshot, validate_bundle_source

before = source_snapshot(root)
environment = os.environ.copy()
environment["DEVELOPER_DIR"] = "/Applications/Xcode.app/Contents/Developer"
subprocess.run([
    "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift",
    "build", "--package-path", str(root / "app"), "--configuration", "release", "--disable-sandbox", "--jobs", "1",
], check=True, env=environment)
after_build = source_snapshot(root)
def source_identity(snapshot):
    return tuple(snapshot[key] for key in ("revision", "dirty", "fingerprint"))

if source_identity(after_build) != source_identity(before):
    raise SystemExit("Source files changed while building; no application bundle was replaced.")

app = root / "dist/Multi-ASR.app"
with tempfile.TemporaryDirectory(prefix="multi-asr-package-") as directory:
    staging = Path(directory) / "Multi-ASR.app"
    macos = staging / "Contents/MacOS"
    macos.mkdir(parents=True)
    shutil.copy2(root / "app/.build/release/Multi-ASR", macos / "Multi-ASR")
    metadata = {
        "CFBundleDevelopmentRegion": "zh_CN",
        "CFBundleExecutable": "Multi-ASR",
        "CFBundleIdentifier": "local.multi-asr.app",
        "CFBundleName": "Multi-ASR",
        "CFBundleDisplayName": "Multi-ASR",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "0.1.0",
        "CFBundleVersion": "1",
        "LSMinimumSystemVersion": "26.0",
        "NSHighResolutionCapable": True,
        "NSMicrophoneUsageDescription": "Multi-ASR使用麦克风在本机进行近实时语音转录，音频不会上传到云端。",
        "MultiASRSourceRevision": before["shortRevision"],
        "MultiASRSourceDirty": before["dirty"],
        "MultiASRSourceFingerprint": before["fingerprint"],
        "MultiASRRepositoryHead": after_build["headRevision"],
    }
    with (staging / "Contents/Info.plist").open("wb") as stream:
        plistlib.dump(metadata, stream)
    subprocess.run(["codesign", "--force", "--deep", "--sign", "-", str(staging)], check=True)
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(staging)], check=True)
    validate_bundle_source(metadata, source_snapshot(root))
    app.parent.mkdir(parents=True, exist_ok=True)
    previous = None
    if app.exists():
        stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S") + "-" + uuid.uuid4().hex[:8]
        previous = root / "__deprecated/app-bundles" / stamp / app.name
        previous.parent.mkdir(parents=True, exist_ok=True)
        app.rename(previous)
    try:
        shutil.move(str(staging), str(app))
    except BaseException:
        if app.exists():
            failed = root / "__deprecated/app-bundles" / ("failed-" + uuid.uuid4().hex) / app.name
            failed.parent.mkdir(parents=True, exist_ok=True)
            app.rename(failed)
        if previous is not None:
            previous.rename(app)
        raise
print(f"{app} ({before['shortRevision']}{'+dirty' if before['dirty'] else ''})")
PY
