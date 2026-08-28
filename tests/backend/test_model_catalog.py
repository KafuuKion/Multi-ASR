from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BACKEND_SRC = ROOT / "backend" / "src"
CATALOG_PATH = ROOT / "backend" / "model_catalog.json"
sys.path.insert(0, str(BACKEND_SRC))

from multi_asr_backend.model_catalog import build_model_list_result  # noqa: E402


def _backend_environment() -> dict[str, str]:
    environment = os.environ.copy()
    environment["PYTHONPATH"] = str(BACKEND_SRC)
    return environment


class ModelCatalogTests(unittest.TestCase):
    def test_catalog_reports_fixed_official_models_without_downloading(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            result = build_model_list_result(
                catalog_path=CATALOG_PATH,
                models_root=Path(directory) / "models",
            )

        self.assertEqual(result["protocolVersion"], 1)
        self.assertEqual(result["event"], "model.list.result")
        self.assertFalse(result["modelLoaded"])
        self.assertEqual(len(result["models"]), 3)
        prototype = result["models"][0]
        self.assertEqual(prototype["source"]["repoId"], "Qwen/Qwen3-ASR-0.6B")
        self.assertEqual(
            prototype["revision"],
            "5eb144179a02acc5e5ba31e748d22b0cf3e303b0",
        )
        self.assertEqual(prototype["downloadState"], "not_downloaded")
        self.assertEqual(prototype["downloadedBytes"], 0)
        self.assertIn("model.safetensors", prototype["missingFiles"])

    def test_catalog_distinguishes_incomplete_and_available_directories(self) -> None:
        catalog = json.loads(CATALOG_PATH.read_text(encoding="utf-8"))
        prototype = catalog["models"][0]
        with tempfile.TemporaryDirectory() as directory:
            models_root = Path(directory) / "models"
            model_path = models_root / prototype["localDirectory"]
            model_path.mkdir(parents=True)
            (model_path / "config.json").write_text("{}", encoding="utf-8")

            incomplete = build_model_list_result(
                catalog_path=CATALOG_PATH,
                models_root=models_root,
            )["models"][0]
            self.assertEqual(incomplete["downloadState"], "incomplete")

            for relative_path in prototype["requiredFiles"]:
                path = model_path / relative_path
                path.parent.mkdir(parents=True, exist_ok=True)
                path.touch(exist_ok=True)

            available = build_model_list_result(
                catalog_path=CATALOG_PATH,
                models_root=models_root,
            )["models"][0]
            self.assertEqual(available["downloadState"], "available")
            self.assertEqual(available["missingFiles"], [])

    def test_module_outputs_one_json_line(self) -> None:
        completed = subprocess.run(
            [sys.executable, "-m", "multi_asr_backend", "model.list"],
            cwd=ROOT,
            env=_backend_environment(),
            check=True,
            capture_output=True,
            text=True,
        )

        lines = completed.stdout.splitlines()
        self.assertEqual(len(lines), 1)
        payload = json.loads(lines[0])
        self.assertEqual(payload["event"], "model.list.result")
        self.assertFalse(payload["modelLoaded"])
        self.assertEqual(completed.stderr, "")


if __name__ == "__main__":
    unittest.main()
