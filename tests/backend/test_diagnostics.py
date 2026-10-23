from __future__ import annotations

import io
import json
import os
import signal
import subprocess
import sys
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
BACKEND_SRC = ROOT / "backend" / "src"
sys.path.insert(0, str(BACKEND_SRC))

from multi_asr_backend import EXPECTED_MLX_QWEN3_ASR_VERSION  # noqa: E402
from multi_asr_backend.diagnostics import build_doctor_result  # noqa: E402


class DoctorResultTests(unittest.TestCase):
    def test_result_has_stable_protocol_shape(self) -> None:
        result = build_doctor_result()

        self.assertEqual(result["protocolVersion"], 1)
        self.assertEqual(result["event"], "doctor.result")
        self.assertFalse(result["modelLoaded"])
        self.assertEqual(
            [check["id"] for check in result["checks"]],
            ["python", "architecture", "ffmpeg", "mlx-qwen3-asr"],
        )
        package_check = result["checks"][-1]
        self.assertEqual(package_check["expected"], EXPECTED_MLX_QWEN3_ASR_VERSION)

    def test_module_outputs_one_json_line(self) -> None:
        environment = os.environ.copy()
        environment["PYTHONPATH"] = str(BACKEND_SRC)
        completed = subprocess.run(
            [sys.executable, "-m", "multi_asr_backend", "doctor"],
            cwd=ROOT,
            env=environment,
            check=True,
            capture_output=True,
            text=True,
        )

        lines = completed.stdout.splitlines()
        self.assertEqual(len(lines), 1)
        self.assertEqual(json.loads(lines[0])["event"], "doctor.result")
        self.assertEqual(completed.stderr, "")


class DependencyIsolationTests(unittest.TestCase):
    def _without_site_packages(self, *arguments: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, "-S", "-m", "multi_asr_backend", *arguments],
            cwd=ROOT,
            env={**os.environ, "PYTHONPATH": str(BACKEND_SRC)},
            input="",
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )

    def test_doctor_and_model_list_work_without_numpy_or_mlx(self) -> None:
        for command, event in (("doctor", "doctor.result"), ("model.list", "model.list.result")):
            with self.subTest(command=command):
                result = self._without_site_packages(command)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stderr, "")
                self.assertEqual(len(result.stdout.splitlines()), 1)
                payload = json.loads(result.stdout)
                self.assertEqual(payload["event"], event)
                self.assertFalse(payload["modelLoaded"])
                if command == "doctor":
                    package = next(item for item in payload["checks"] if item["id"] == "mlx-qwen3-asr")
                    self.assertFalse(package["ok"])
                    self.assertIsNone(package["actual"])
                    self.assertFalse(payload["ready"])

    def test_media_only_error_path_still_dispatches_without_site_packages(self) -> None:
        result = self._without_site_packages("file.probe", str(ROOT / "__missing_dependency_isolation_media__.wav"))
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertEqual(result.stderr, "")
        self.assertEqual(json.loads(result.stdout)["event"], "file.probe.error")

    def test_realtime_dependency_import_failure_is_one_structured_error(self) -> None:
        result = self._without_site_packages("_realtime.worker")
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertEqual(result.stderr, "")
        self.assertEqual(len(result.stdout.splitlines()), 1)
        payload = json.loads(result.stdout)
        self.assertEqual(payload["event"], "realtime.error")
        self.assertEqual(payload["error"]["code"], "realtime_failed")
        self.assertIn("numpy", payload["error"]["message"])

    def test_realtime_supervisor_launch_failure_is_structured(self) -> None:
        from multi_asr_backend.__main__ import main

        previous_handler = signal.getsignal(signal.SIGTERM)
        output = io.StringIO()
        with patch("multi_asr_backend.__main__.subprocess.Popen", side_effect=OSError("fixture launch failure")):
            with redirect_stdout(output):
                result = main(["realtime.start"])
        self.assertEqual(result, 2)
        self.assertEqual(json.loads(output.getvalue())["event"], "realtime.error")
        self.assertEqual(signal.getsignal(signal.SIGTERM), previous_handler)

    def test_unexpected_realtime_worker_exit_is_structured_without_duplicate_errors(self) -> None:
        from multi_asr_backend.__main__ import main

        reported = {"protocolVersion": 1, "event": "realtime.error", "error": {"code": "realtime_failed", "message": "fixture"}}
        for status, forwarded in ((-9, ""), (1, ""), (2, json.dumps(reported) + "\n")):
            with self.subTest(status=status):
                worker = SimpleNamespace(pid=12345, stdin=io.StringIO(), stdout=io.StringIO(forwarded), wait=lambda: status)
                output = io.StringIO()
                with (
                    patch("multi_asr_backend.__main__.subprocess.Popen", return_value=worker),
                    patch("multi_asr_backend.__main__.threading.Thread"),
                    patch("multi_asr_backend.__main__._kill_worker_group"),
                    redirect_stdout(output),
                ):
                    result = main(["realtime.start"])
                self.assertEqual(result, 2)
                self.assertEqual(len(output.getvalue().splitlines()), 1)
                payload = json.loads(output.getvalue())
                self.assertEqual(payload["event"], "realtime.error")
                self.assertEqual(payload["error"]["code"], "realtime_failed" if forwarded else "worker_terminated")


if __name__ == "__main__":
    unittest.main()
