#!/usr/bin/env python3
"""Install a verified standalone Python and rebind a venv without reinstalling packages."""

from __future__ import annotations

import argparse
import datetime
import fcntl
import hashlib
import json
import os
import platform
import shutil
import stat
import subprocess
import tarfile
import tempfile
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class RuntimeSetupError(RuntimeError):
    pass


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def probe_python(executable: Path) -> dict:
    script = "import sys,platform,json,ssl,sqlite3,ctypes,venv,sysconfig; from pathlib import Path; print(json.dumps({'version':list(sys.version_info[:3]),'implementation':platform.python_implementation(),'architecture':platform.machine(),'executable':sys.executable,'realExecutable':str(Path(sys.executable).resolve()),'prefix':sys.prefix,'basePrefix':sys.base_prefix,'stdlib':sysconfig.get_path('stdlib')}))"
    try:
        result = subprocess.run([str(executable), "-I", "-c", script], capture_output=True, text=True, timeout=20, check=True)
        info = json.loads(result.stdout)
    except (OSError, subprocess.SubprocessError, ValueError) as error:
        raise RuntimeSetupError(f"Cannot inspect Python at {executable}: {error}") from error
    if info["version"][:2] != [3, 12] or info["implementation"] != "CPython" or info["architecture"] != "arm64":
        raise RuntimeSetupError("The backend requires native arm64 CPython 3.12.x.")
    for key in ("realExecutable", "basePrefix", "stdlib"):
        if any(part.lower().endswith(".app") for part in Path(info[key]).parts):
            raise RuntimeSetupError(f"Python {key} still depends on an application bundle: {info[key]}")
    return info


def verify_archive(path: Path, expected_sha256: str) -> None:
    if sha256_file(path) != expected_sha256:
        raise RuntimeSetupError(f"Standalone Python checksum mismatch; the archive was preserved at {path}.")


def extract_runtime(archive_path: Path, destination: Path) -> None:
    """Extract only regular files, directories and links staying inside staging."""
    staging_root = destination.resolve()
    with tarfile.open(archive_path, "r:gz") as archive:
        for member in archive:
            target = (staging_root / member.name).resolve()
            if target != staging_root and staging_root not in target.parents:
                raise RuntimeSetupError("Standalone Python archive contains a path outside staging.")
            if not (member.isfile() or member.isdir() or member.issym() or member.islnk()):
                raise RuntimeSetupError("Standalone Python archive contains an unsupported file type.")
            if member.issym() or member.islnk():
                link = Path(member.linkname)
                resolved_link = ((target.parent if member.issym() else staging_root) / link).resolve()
                if link.is_absolute() or (resolved_link != staging_root and staging_root not in resolved_link.parents):
                    raise RuntimeSetupError("Standalone Python archive contains a link outside staging.")
            if hasattr(tarfile, "data_filter"):
                archive.extract(member, staging_root, filter="data")
            else:
                archive.extract(member, staging_root)


def install_runtime(root: Path, manifest: dict, *, archive_path: Path | None = None, offline: bool = False) -> tuple[Path, dict]:
    runtime_directory = root / "backend/.runtime" / manifest["directory"]
    executable = runtime_directory / "bin/python3.12"
    if executable.is_file():
        info = probe_python(executable)
        if info["version"] != [int(value) for value in manifest["version"].split(".")]:
            raise RuntimeSetupError("The existing managed Python differs from the pinned version.")
        return executable, info
    if runtime_directory.exists():
        raise RuntimeSetupError(f"Incomplete runtime preserved at {runtime_directory}; move it to __deprecated before retrying.")
    downloads = root / "backend/.runtime/downloads"
    downloads.mkdir(parents=True, exist_ok=True)
    selected_archive = archive_path or downloads / manifest["archive"]
    if not selected_archive.is_file():
        if offline or archive_path is not None:
            raise RuntimeSetupError(f"No standalone Python archive is available at {selected_archive}.")
        partial = selected_archive.with_name(selected_archive.name + ".partial-" + uuid.uuid4().hex)
        try:
            subprocess.run(["curl", "--fail", "--location", "--silent", "--show-error", "--connect-timeout", "15", "--max-time", "180", "--output", str(partial), manifest["url"]], check=True)
        except (OSError, subprocess.SubprocessError) as error:
            raise RuntimeSetupError(f"Python download failed; partial data remains at {partial}: {error}") from error
        verify_archive(partial, manifest["sha256"])
        os.replace(partial, selected_archive)
    verify_archive(selected_archive, manifest["sha256"])
    with tempfile.TemporaryDirectory(prefix=".runtime-stage-", dir=runtime_directory.parent) as directory:
        staging = Path(directory)
        extract_runtime(selected_archive, staging)
        extracted = staging / "python"
        info = probe_python(extracted / "bin/python3.12")
        if info["version"] != [int(value) for value in manifest["version"].split(".")]:
            raise RuntimeSetupError("Downloaded Python does not match the pinned version.")
        os.replace(extracted, runtime_directory)
    info = probe_python(executable)
    return executable, info


def bind_venv(root: Path, executable: Path, info: dict) -> dict:
    """Archive only replaced config, links and small launchers; retain all packages."""
    venv = root / "backend/.venv"
    binary_directory = venv / "bin"
    binary_directory.mkdir(parents=True, exist_ok=True)
    site_packages = venv / "lib/python3.12/site-packages"
    site_inode = site_packages.stat().st_ino if site_packages.is_dir() else None
    config_path = venv / "pyvenv.cfg"
    previous = config_path.read_text() if config_path.is_file() else ""
    configuration = {}
    for line in previous.splitlines():
        if "=" in line:
            key, value = line.split("=", 1)
            configuration[key.strip()] = value.strip()
    configuration.update({
        "home": str(executable.parent), "implementation": "CPython",
        "version": ".".join(str(value) for value in info["version"]),
        "version_info": ".".join(str(value) for value in info["version"]),
        "include-system-site-packages": "false", "executable": str(executable),
        "prompt": "multi-asr-backend",
    })
    # No stale command or custom base-prefix key may retain another application's path.
    configuration = {key: value for key, value in configuration.items() if not any(part.lower().endswith(".app") for part in Path(value).parts)}
    new_configuration = "".join(f"{key} = {value}\n" for key, value in configuration.items())
    replacements: list[tuple[Path, bytes | str, int | None]] = []
    if previous != new_configuration:
        replacements.append((config_path, new_configuration.encode(), None))
    for name, target in (("python", os.path.relpath(executable, binary_directory)), ("python3", "python"), ("python3.12", "python")):
        path = binary_directory / name
        if not path.is_symlink() or os.readlink(path) != target:
            replacements.append((path, target, None))
    desired_shebang = f"#!{binary_directory / 'python'}\n".encode()
    for path in sorted(binary_directory.iterdir()):
        if not path.is_file() or path.is_symlink() or path.name in {"python", "python3", "python3.12"}:
            continue
        with path.open("rb") as stream:
            first_line = stream.readline(4096)
            if not first_line.startswith(b"#!") or b"python" not in first_line.lower() or first_line == desired_shebang:
                continue
            if path.stat().st_size > 1024 * 1024:
                raise RuntimeSetupError(f"Refusing to rewrite an unexpectedly large Python launcher: {path}")
            replacements.append((path, desired_shebang + stream.read(), stat.S_IMODE(path.stat().st_mode)))
    archive = root / "__deprecated/backend-runtime" / (datetime.datetime.now().strftime("%Y%m%d-%H%M%S-") + uuid.uuid4().hex[:8])
    saved: list[tuple[Path, Path | None]] = []
    try:
        for path, content, mode in replacements:
            backup = None
            if path.exists() or path.is_symlink():
                if not path.is_symlink() and path.stat().st_size > 1024 * 1024:
                    raise RuntimeSetupError(f"Refusing to archive an unexpectedly large interpreter file: {path}")
                backup = archive / path.relative_to(venv)
                backup.parent.mkdir(parents=True, exist_ok=True)
                os.replace(path, backup)
            saved.append((path, backup))
            if isinstance(content, str):
                path.symlink_to(content)
            else:
                path.write_bytes(content)
                if mode is not None:
                    path.chmod(mode)
        rebound = probe_python(binary_directory / "python")
        if Path(rebound["prefix"]).resolve() != venv.resolve() or Path(rebound["realExecutable"]).resolve() != executable.resolve():
            raise RuntimeSetupError("The repaired venv did not use the selected standalone interpreter.")
        if site_inode is not None and site_packages.stat().st_ino != site_inode:
            raise RuntimeSetupError("The existing site-packages directory unexpectedly changed.")
    except BaseException:
        for path, backup in reversed(saved):
            if path.exists() or path.is_symlink():
                failed = archive / "failed" / path.relative_to(venv)
                failed.parent.mkdir(parents=True, exist_ok=True)
                os.replace(path, failed)
            if backup is not None:
                os.replace(backup, path)
        raise
    return {
        "venv": str(venv), "python": str(binary_directory / "python"),
        "basePython": str(executable), "version": rebound["version"],
        "archive": str(archive) if replacements else None,
        "changedFiles": [str(path.relative_to(venv)) for path, _, _ in replacements],
        "sitePackagesPreserved": True,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--python", type=Path, help="Reuse an independent native CPython 3.12 executable")
    parser.add_argument("--archive", type=Path, help="Use an existing archive; the pinned checksum is still required")
    parser.add_argument("--offline", action="store_true")
    parser.add_argument("--runtime-only", action="store_true", help="Launcher flag: preserve current packages without uv sync")
    options = parser.parse_args()
    if platform.system() != "Darwin" or platform.machine() != "arm64":
        parser.error("Multi-ASR requires an Apple Silicon Mac.")
    manifest = json.loads((ROOT / "backend/python-runtime.json").read_text())
    runtime_root = ROOT / "backend/.runtime"
    runtime_root.mkdir(parents=True, exist_ok=True)
    try:
        with (runtime_root / "bootstrap.lock").open("a") as lock:
            try:
                fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as error:
                raise RuntimeSetupError("Another runtime setup is already running.") from error
            if options.python:
                executable = options.python.expanduser().resolve()
                info = probe_python(executable)
            else:
                executable, info = install_runtime(ROOT, manifest, archive_path=options.archive, offline=options.offline)
            result = bind_venv(ROOT, executable, info)
        report = {"event": "runtime.ready", **result, "source": manifest if not options.python else None, "loadsModels": False, "updatesDependencies": False}
        report_directory = ROOT / "data/results"
        report_directory.mkdir(parents=True, exist_ok=True)
        (report_directory / "python-runtime-install-latest.json").write_text(json.dumps(report, indent=2) + "\n")
        print(json.dumps(report, separators=(",", ":")))
        return 0
    except (RuntimeSetupError, OSError) as error:
        print(json.dumps({"event": "runtime.error", "message": str(error)}))
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
