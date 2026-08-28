from __future__ import annotations

import json
import os
import subprocess
import sys
import unittest
from pathlib import Path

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


if __name__ == "__main__":
    unittest.main()
