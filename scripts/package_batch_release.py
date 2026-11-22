#!/usr/bin/env python3
"""Build the portable Apple Silicon CLI release from an explicit source list."""

from __future__ import annotations

import argparse
import gzip
import hashlib
import io
import json
import os
import re
import subprocess
import tarfile
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
FILES = (
    "backend/licenses/mlx-qwen3-asr.txt",
    "backend/model_catalog.json",
    "backend/pyproject.toml",
    "backend/python-runtime.json",
    "backend/uv.lock",
    "docs/BATCH_RELEASE.md",
    "scripts/bootstrap_runtime.py",
    "scripts/install_batch.sh",
    "scripts/multi-asr",
)
BACKEND_MODULES = (
    "__init__.py",
    "__main__.py",
    "alignment.py",
    "batch.py",
    "cli.py",
    "diagnostics.py",
    "exporters.py",
    "karaoke.py",
    "karaoke_video_fallback.py",
    "local_streaming_session.py",
    "media_probe.py",
    "model_catalog.py",
    "model_download.py",
    "output_transactions.py",
    "playback.py",
    "project_commands.py",
    "realtime.py",
    "recording.py",
    "runtime_metrics.py",
    "transcription.py",
    "waveform.py",
)
EXECUTABLES = {"scripts/install_batch.sh", "scripts/multi-asr"}


def git(*arguments: str) -> str:
    return subprocess.check_output(["git", "-C", str(ROOT), *arguments], text=True).strip()


def read_sources(names: tuple[str, ...]) -> dict[str, bytes]:
    sources = {}
    for name in names:
        path = ROOT / name
        if not path.is_file() or path.resolve() != path:
            raise ValueError(f"Expected a regular release input at {name}")
        sources[name] = path.read_bytes()
    return sources


def write_archive(path: Path, prefix: str, sources: dict[str, bytes]) -> None:
    with path.open("wb") as output, gzip.GzipFile(filename="", fileobj=output, mode="wb", mtime=0) as compressed:
        with tarfile.open(fileobj=compressed, mode="w") as archive:
            for name, content in sorted(sources.items()):
                entry = tarfile.TarInfo(f"{prefix}/{name}")
                entry.size = len(content)
                entry.mode = 0o755 if name in EXECUTABLES else 0o644
                archive.addfile(entry, io.BytesIO(content))


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--version", required=True, help="Release version, e.g. v0.2.0")
    parser.add_argument("--output-dir", type=Path, default=ROOT / "dist")
    args = parser.parse_args()
    if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+(?:-[a-zA-Z0-9]+(?:[.-][a-zA-Z0-9]+)*)?", args.version):
        parser.error("Expected a version of the form v0.2.0 or v0.2.0-rc.1.")
    names = FILES + tuple(f"backend/src/multi_asr_backend/{name}" for name in BACKEND_MODULES)
    prefix = f"Multi-ASR-{args.version}-macos-arm64"
    destination = args.output_dir.expanduser().resolve()
    archive = destination / f"{prefix}.tar.gz"
    checksum = archive.with_name(archive.name + ".sha256")

    try:
        sources = read_sources(names)
        sources["RELEASE.json"] = (json.dumps({
            "version": args.version,
            "platform": "macos-arm64",
            "repositoryHead": git("rev-parse", "HEAD"),
            "containsWorkingTreeChanges": bool(git("status", "--porcelain", "--untracked-files=all", "--", *names)),
            "files": {name: hashlib.sha256(content).hexdigest() for name, content in sorted(sources.items())},
        }, indent=2) + "\n").encode()
        destination.mkdir(parents=True, exist_ok=True)
        if archive.exists() or checksum.exists():
            raise FileExistsError(f"{archive.name} or its checksum already exists; choose another output directory.")
        with tempfile.TemporaryDirectory(prefix=".multi-asr-release-", dir=destination) as stage:
            staged_archive = Path(stage) / archive.name
            staged_checksum = Path(stage) / checksum.name
            write_archive(staged_archive, prefix, sources)
            digest = hashlib.sha256(staged_archive.read_bytes()).hexdigest()
            staged_checksum.write_text(f"{digest}  {archive.name}\n", encoding="ascii")
            os.link(staged_archive, archive)
            os.link(staged_checksum, checksum)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(2, f"{parser.prog}: {error}\n")

    print(archive)
    print(checksum)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
