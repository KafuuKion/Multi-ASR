from __future__ import annotations

import hashlib
import importlib.util
import io
import json
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("multi_asr_bootstrap_runtime", ROOT / "scripts/bootstrap_runtime.py")
runtime = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(runtime)


class BackendRuntimeTests(unittest.TestCase):
    def test_checksum_mismatch_preserves_the_original_archive(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            archive = Path(directory) / "python.tar.gz"
            archive.write_bytes(b"small-test-archive")
            runtime.verify_archive(archive, hashlib.sha256(archive.read_bytes()).hexdigest())
            with self.assertRaises(runtime.RuntimeSetupError):
                runtime.verify_archive(archive, "0" * 64)
            self.assertEqual(archive.read_bytes(), b"small-test-archive")

    def test_archive_cannot_escape_staging_through_paths_or_links(self) -> None:
        for name, target in (("../escape", None), ("python/bin/escape", "../../../escape")):
            with self.subTest(name=name), tempfile.TemporaryDirectory() as directory:
                base = Path(directory)
                archive = base / "archive.tar.gz"
                with tarfile.open(archive, "w:gz") as output:
                    member = tarfile.TarInfo(name)
                    if target is None:
                        member.size = 1
                        output.addfile(member, io.BytesIO(b"x"))
                    else:
                        member.type = tarfile.SYMTYPE
                        member.linkname = target
                        output.addfile(member)
                staging = base / "stage"
                staging.mkdir()
                with self.assertRaises(runtime.RuntimeSetupError):
                    runtime.extract_runtime(archive, staging)
                self.assertFalse((base / "escape").exists())

    def test_app_bundled_python_is_rejected_without_importing_models(self) -> None:
        info = {"version": [3, 12, 15], "implementation": "CPython", "architecture": "arm64", "realExecutable": "/Applications/Other.app/bin/python3.12", "basePrefix": "/Applications/Other.app", "stdlib": "/Applications/Other.app/lib/python3.12"}
        with patch.object(runtime.subprocess, "run", return_value=SimpleNamespace(stdout=json.dumps(info))) as execute:
            with self.assertRaises(runtime.RuntimeSetupError):
                runtime.probe_python(Path("/fake/python"))
        command = execute.call_args.args[0]
        self.assertEqual(command[1], "-I")
        self.assertNotIn("mlx", command[-1])

    def _venv_fixture(self, root: Path) -> tuple[Path, Path, dict]:
        executable = root / "backend/.runtime/python/bin/python3.12"
        executable.parent.mkdir(parents=True)
        executable.touch()
        venv = root / "backend/.venv"
        (venv / "bin").mkdir(parents=True)
        (venv / "pyvenv.cfg").write_text("home = /Applications/Other.app/bin\nversion_info = 3.12.13\n")
        (venv / "bin/python").symlink_to("/Applications/Other.app/bin/python3.12")
        (venv / "bin/python3").symlink_to("python")
        (venv / "bin/python3.12").symlink_to("python")
        launcher = venv / "bin/example"
        launcher.write_text("#!/Applications/Other.app/bin/python3.12\nprint('small launcher')\n")
        launcher.chmod(0o755)
        packages = venv / "lib/python3.12/site-packages"
        packages.mkdir(parents=True)
        (packages / "keep.bin").write_bytes(b"preserve-installed-package")
        info = {"version": [3, 12, 15], "prefix": str(venv), "realExecutable": str(executable)}
        return venv, executable, info

    def test_rebinding_archives_only_small_files_and_keeps_packages_in_place(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            venv, executable, info = self._venv_fixture(root)
            packages = venv / "lib/python3.12/site-packages"
            before_inode = packages.stat().st_ino
            with patch.object(runtime, "probe_python", return_value=info):
                result = runtime.bind_venv(root, executable, info)
            self.assertEqual(packages.stat().st_ino, before_inode)
            self.assertEqual((packages / "keep.bin").read_bytes(), b"preserve-installed-package")
            self.assertEqual((venv / "bin/python").resolve(), executable.resolve())
            self.assertNotIn(".app/", (venv / "pyvenv.cfg").read_text())
            self.assertEqual((venv / "bin/example").read_text().splitlines()[0], f"#!{venv / 'bin/python'}")
            archive = Path(result["archive"])
            self.assertEqual(os.readlink(archive / "bin/python"), "/Applications/Other.app/bin/python3.12")
            self.assertTrue(result["sitePackagesPreserved"])
            self.assertFalse((archive / "lib").exists())

    def test_failed_rebinding_restores_old_configuration_links_and_launchers(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            venv, executable, info = self._venv_fixture(root)
            original = (venv / "pyvenv.cfg").read_bytes()
            with patch.object(runtime, "probe_python", side_effect=runtime.RuntimeSetupError("simulated validation failure")):
                with self.assertRaises(runtime.RuntimeSetupError):
                    runtime.bind_venv(root, executable, info)
            self.assertEqual((venv / "pyvenv.cfg").read_bytes(), original)
            self.assertEqual(os.readlink(venv / "bin/python"), "/Applications/Other.app/bin/python3.12")
            self.assertIn("Other.app", (venv / "bin/example").read_text())

    def test_offline_missing_archive_cannot_download_or_touch_venv(self) -> None:
        with tempfile.TemporaryDirectory() as directory, patch.object(runtime.subprocess, "run") as execute:
            root = Path(directory)
            manifest = {"directory": "python", "archive": "python.tar.gz"}
            with self.assertRaises(runtime.RuntimeSetupError):
                runtime.install_runtime(root, manifest, offline=True)
            execute.assert_not_called()
            self.assertFalse((root / "backend/.venv").exists())


class BackendBootstrapLauncherTests(unittest.TestCase):
    """Exercise shell decisions with a fake runtime helper and metadata-only doctor."""

    def _run(self, *, runtime_only: bool, doctor_ready: bool) -> subprocess.CompletedProcess:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            scripts = root / "scripts"
            scripts.mkdir()
            shutil.copy2(ROOT / "scripts/bootstrap_backend.sh", scripts / "bootstrap_backend.sh")
            local_python = root / "backend/.runtime/cpython-test/bin/python3.12"
            local_python.parent.mkdir(parents=True)
            local_python.write_text("#!/bin/sh\nprintf '%s\\n' '{\"event\":\"runtime.ready\"}'\n")
            local_python.chmod(0o755)
            venv_python = root / "backend/.venv/bin/python"
            venv_python.parent.mkdir(parents=True)
            venv_python.symlink_to(Path(sys.executable).resolve())
            package = root / "backend/src/multi_asr_backend"
            package.mkdir(parents=True)
            (package / "__init__.py").touch()
            (package / "diagnostics.py").write_text(f"def build_doctor_result():\n    return {{'event': 'doctor.result', 'ready': {doctor_ready!r}}}\n")
            commands = root / "commands"
            commands.mkdir()
            (commands / "dirname").symlink_to("/usr/bin/dirname")
            environment = {**os.environ, "PATH": str(commands)}
            arguments = ["/bin/bash", str(scripts / "bootstrap_backend.sh")]
            if runtime_only:
                arguments.append("--runtime-only")
            return subprocess.run(arguments, capture_output=True, text=True, env=environment, check=False)

    def test_missing_uv_reports_runtime_ready_and_dependency_sync_skipped(self) -> None:
        result = self._run(runtime_only=False, doctor_ready=True)
        self.assertEqual(result.returncode, 2)
        self.assertIn("Standalone Python is ready", result.stderr)
        self.assertIn("uv is unavailable", result.stderr)
        self.assertIn("--runtime-only", result.stderr)
        self.assertNotIn("checks passed", result.stdout)

    def test_runtime_only_cannot_announce_success_when_doctor_is_not_ready(self) -> None:
        result = self._run(runtime_only=True, doctor_ready=False)
        self.assertEqual(result.returncode, 2)
        self.assertIn("backend dependency checks did not pass", result.stderr)
        self.assertNotIn("checks passed", result.stdout)

    def test_runtime_only_checks_dependencies_without_uv_or_model_loading(self) -> None:
        result = self._run(runtime_only=True, doctor_ready=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("model availability was not verified", result.stdout)
        self.assertIn("dependency checks passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
