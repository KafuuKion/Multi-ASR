from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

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
        self.assertEqual(len(result["models"]), len(json.loads(CATALOG_PATH.read_text())["models"]))
        prototype = result["models"][0]
        self.assertEqual(prototype["source"]["repoId"], "Qwen/Qwen3-ASR-0.6B")
        self.assertEqual(
            prototype["revision"],
            "5eb144179a02acc5e5ba31e748d22b0cf3e303b0",
        )
        self.assertEqual(prototype["downloadState"], "not_downloaded")
        self.assertEqual(prototype["downloadedBytes"], 0)
        self.assertIn("model.safetensors", prototype["missingFiles"])
        candidate = next(model for model in result["models"] if model["id"] == "qwen3-asr-0.6b-8bit")
        self.assertEqual(candidate["precision"], "8-bit decoder / BF16 encoder")
        self.assertFalse(candidate["enabled"])
        self.assertEqual(candidate["validationState"], "smoke_passed")
        self.assertEqual(candidate["revision"], "89e96d92ba34aca20b3e29fb10cc284097d1219f")
        self.assertIn("low-memory", candidate["roles"])

    def test_catalog_distinguishes_incomplete_and_available_directories(self) -> None:
        catalog = json.loads(CATALOG_PATH.read_text(encoding="utf-8"))
        prototype = catalog["models"][0]
        prototype.pop("fileMetadata", None)
        with tempfile.TemporaryDirectory() as directory:
            catalog_path = Path(directory) / "catalog.json"
            catalog_path.write_text(json.dumps(catalog), encoding="utf-8")
            models_root = Path(directory) / "models"
            model_path = models_root / prototype["localDirectory"]
            model_path.mkdir(parents=True)
            (model_path / "config.json").write_text("{}", encoding="utf-8")

            incomplete = build_model_list_result(
                catalog_path=catalog_path,
                models_root=models_root,
            )["models"][0]
            self.assertEqual(incomplete["downloadState"], "incomplete")

            for relative_path in prototype["requiredFiles"]:
                path = model_path / relative_path
                path.parent.mkdir(parents=True, exist_ok=True)
                path.touch(exist_ok=True)

            available = build_model_list_result(
                catalog_path=catalog_path,
                models_root=models_root,
            )["models"][0]
            self.assertEqual(available["downloadState"], "available")
            self.assertEqual(available["missingFiles"], [])

    def test_known_weight_size_rejects_empty_and_partial_files_without_hashing(self) -> None:
        catalog = json.loads(CATALOG_PATH.read_text(encoding="utf-8"))
        model = catalog["models"][0]
        model["fileMetadata"] = {"model.safetensors": {"size": 4, "sha256": "not-read-by-list"}}
        with tempfile.TemporaryDirectory() as directory:
            catalog_path = Path(directory) / "catalog.json"
            catalog_path.write_text(json.dumps(catalog), encoding="utf-8")
            models_root = Path(directory) / "models"
            model_path = models_root / model["localDirectory"]
            model_path.mkdir(parents=True)
            for name in model["requiredFiles"]:
                (model_path / name).touch()
            with patch("hashlib.sha256", side_effect=AssertionError("Model listing must not hash weights")):
                for content in (b"", b"ab"):
                    (model_path / "model.safetensors").write_bytes(content)
                    state = build_model_list_result(catalog_path=catalog_path, models_root=models_root)["models"][0]
                    self.assertEqual(state["downloadState"], "incomplete")
                    self.assertEqual(state["invalidFiles"], ["model.safetensors"])
                (model_path / "model.safetensors").write_bytes(b"abcd")
                state = build_model_list_result(catalog_path=catalog_path, models_root=models_root)["models"][0]
                self.assertEqual(state["downloadState"], "available")

    def test_pinned_metadata_totals_match_required_download_files(self) -> None:
        catalog = json.loads(CATALOG_PATH.read_text(encoding="utf-8"))
        for model in catalog["models"]:
            if "fileMetadata" not in model:
                continue
            with self.subTest(model=model["id"]):
                self.assertEqual(set(model["requiredFiles"]), set(model["fileMetadata"]))
                self.assertEqual(model["expectedDownloadBytes"], sum(item["size"] for item in model["fileMetadata"].values()))
                for name, item in model["fileMetadata"].items():
                    if name.endswith(".safetensors"):
                        self.assertEqual(len(item["sha256"]), 64)

    def test_quantized_models_have_pinned_metadata_and_smoke_only_presets_stay_disabled(self) -> None:
        catalog = json.loads(CATALOG_PATH.read_text(encoding="utf-8"))
        candidates = {
            "qwen3-asr-0.6b-8bit": (1_010_698_258, "low-memory"),
            "qwen3-asr-1.7b-8bit": (2_467_776_374, "high-accuracy"),
        }
        for model_id, (expected_bytes, role) in candidates.items():
            with self.subTest(model=model_id):
                model = next(item for item in catalog["models"] if item["id"] == model_id)
                self.assertFalse(model["enabled"])
                self.assertEqual(model["validationState"], "smoke_passed")
                self.assertEqual(model["precision"], "8-bit decoder / BF16 encoder")
                self.assertEqual(set(model["roles"]), {"file", role})
                self.assertEqual(len(model["requiredFiles"]), 7)
                self.assertEqual(model["expectedDownloadBytes"], expected_bytes)
                self.assertEqual(sum(item["size"] for item in model["fileMetadata"].values()), expected_bytes)
                self.assertEqual(len(model["fileMetadata"]["model.safetensors"]["sha256"]), 64)

    def test_high_accuracy_catalog_rejects_empty_and_truncated_weight_shards(self) -> None:
        catalog = json.loads(CATALOG_PATH.read_text(encoding="utf-8"))
        model = next(item for item in catalog["models"] if item["id"] == "qwen3-asr-1.7b-fp16")
        self.assertEqual(len(model["fileMetadata"]), 9)
        self.assertEqual(model["expectedDownloadBytes"], 4_703_054_172)
        shards = [name for name in model["requiredFiles"] if name.endswith(".safetensors")]
        self.assertEqual(len(shards), 2)
        with tempfile.TemporaryDirectory() as directory:
            models_root = Path(directory) / "models"
            model_path = models_root / model["localDirectory"]
            model_path.mkdir(parents=True)
            for name in model["requiredFiles"]:
                path = model_path / name
                if name in shards:
                    path.write_bytes(b"" if name == shards[0] else b"x")
                else:
                    # Small sparse metadata fixtures; no weight allocation.
                    with path.open("wb") as handle:
                        handle.truncate(model["fileMetadata"][name]["size"])
            result = build_model_list_result(catalog_path=CATALOG_PATH, models_root=models_root)
            actual = next(item for item in result["models"] if item["id"] == model["id"])
            self.assertEqual(actual["downloadState"], "incomplete")
            self.assertEqual(actual["missingFiles"], [])
            self.assertEqual(actual["invalidFiles"], shards)

    def test_module_outputs_one_json_line(self) -> None:
        completed = subprocess.run(
            [sys.executable, "-m", "multi_asr_backend", "model.list"],
            cwd=ROOT,
            env=_backend_environment(),
            check=True,
            capture_output=True,
            text=True,
            timeout=10,
        )

        lines = completed.stdout.splitlines()
        self.assertEqual(len(lines), 1)
        payload = json.loads(lines[0])
        self.assertEqual(payload["event"], "model.list.result")
        self.assertFalse(payload["modelLoaded"])
        self.assertEqual(completed.stderr, "")


if __name__ == "__main__":
    unittest.main()
