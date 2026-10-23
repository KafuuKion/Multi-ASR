from __future__ import annotations

import hashlib
import json
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any
from types import SimpleNamespace
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
BACKEND_SRC = ROOT / "backend" / "src"
CATALOG_PATH = ROOT / "backend" / "model_catalog.json"
sys.path.insert(0, str(BACKEND_SRC))

from multi_asr_backend.model_download import (  # noqa: E402
    ModelDownloadError,
    download_model,
)
from multi_asr_backend.model_catalog import build_model_list_result  # noqa: E402


def _fixture_catalog(directory: str, *, pinned: bool = False) -> tuple[Path, dict[str, Any]]:
    catalog = json.loads(CATALOG_PATH.read_text(encoding="utf-8"))
    model = catalog["models"][0]
    model.pop("fileMetadata", None)
    if pinned:
        model["fileMetadata"] = {
            name: {"size": len(_payload(name)), **(
                {"sha256": hashlib.sha256(_payload(name)).hexdigest()}
                if name.endswith(".safetensors") else {}
            )}
            for name in model["requiredFiles"]
        }
        model["expectedDownloadBytes"] = sum(item["size"] for item in model["fileMetadata"].values())
    path = Path(directory) / "catalog.json"
    path.write_text(json.dumps(catalog), encoding="utf-8")
    return path, model


def _payload(name: str) -> bytes:
    return f"fixture:{name}".encode()


def _fill_model(model_path: Path, model: dict[str, Any], *, skip: str | None = None) -> None:
    for name in model["requiredFiles"]:
        if name == skip:
            continue
        path = model_path / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(_payload(name))


class ModelDownloadTests(unittest.TestCase):
    def test_download_uses_catalog_source_revision_and_local_directory(self) -> None:
        calls: list[dict[str, Any]] = []

        def fake_downloader(**kwargs: Any) -> str:
            calls.append(kwargs)
            local_path = Path(kwargs["local_dir"])
            for relative_path in kwargs["allow_patterns"]:
                path = local_path / relative_path
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(_payload(relative_path))
            return str(local_path)

        with tempfile.TemporaryDirectory() as directory:
            catalog_path, prototype = _fixture_catalog(directory, pinned=True)
            result = download_model(
                prototype["id"],
                catalog_path=catalog_path,
                models_root=Path(directory) / "models",
                downloader=fake_downloader,
            )

        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0]["repo_id"], "Qwen/Qwen3-ASR-0.6B")
        self.assertEqual(calls[0]["revision"], prototype["revision"])
        self.assertEqual(calls[0]["allow_patterns"], prototype["requiredFiles"])
        self.assertEqual(calls[0]["max_workers"], 1)
        self.assertFalse(calls[0]["force_download"])
        self.assertNotIn("cache_dir", calls[0])
        self.assertEqual(result["event"], "model.download.result")
        self.assertEqual(result["downloadState"], "available")
        self.assertFalse(result["alreadyAvailable"])
        self.assertFalse(result["modelLoaded"])
        self.assertEqual(result["checksumVerifiedFiles"], ["model.safetensors"])

    def test_available_model_skips_downloader(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            catalog_path, prototype = _fixture_catalog(directory)
            model_path = Path(directory) / "models" / prototype["localDirectory"]
            for relative_path in prototype["requiredFiles"]:
                path = model_path / relative_path
                path.parent.mkdir(parents=True, exist_ok=True)
                path.touch()

            result = download_model(
                prototype["id"],
                catalog_path=catalog_path,
                models_root=Path(directory) / "models",
                downloader=lambda **_: self.fail("downloader should not run"),
            )

        self.assertTrue(result["alreadyAvailable"])

    def test_only_missing_files_need_additional_disk_space(self) -> None:
        calls: list[dict[str, Any]] = []
        with tempfile.TemporaryDirectory() as directory:
            catalog_path, model = _fixture_catalog(directory, pinned=True)
            models_root = Path(directory) / "models"
            local_path = models_root / model["localDirectory"]
            _fill_model(local_path, model, skip="config.json")
            needed = model["fileMetadata"]["config.json"]["size"]

            def fake_downloader(**kwargs: Any) -> str:
                calls.append(kwargs)
                (Path(kwargs["local_dir"]) / "config.json").write_bytes(_payload("config.json"))
                return kwargs["local_dir"]

            with patch("multi_asr_backend.model_download.shutil.disk_usage", return_value=SimpleNamespace(free=needed)):
                result = download_model(model["id"], catalog_path=catalog_path, models_root=models_root, downloader=fake_downloader)
            self.assertEqual(calls[0]["allow_patterns"], ["config.json"])
            self.assertEqual(result["additionalBytesRequired"], needed)
            self.assertLess(needed, model["expectedDownloadBytes"])

    def test_insufficient_space_fails_before_downloader_or_model_directory(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            catalog_path, model = _fixture_catalog(directory, pinned=True)
            models_root = Path(directory) / "models"
            with patch("multi_asr_backend.model_download.shutil.disk_usage", return_value=SimpleNamespace(free=model["expectedDownloadBytes"] - 1)):
                with self.assertRaises(ModelDownloadError) as raised:
                    download_model(model["id"], catalog_path=catalog_path, models_root=models_root, downloader=lambda **_: self.fail("No download should start"))
            self.assertEqual(raised.exception.code, "insufficient_disk_space")
            self.assertFalse(models_root.exists())

    def test_truncated_weight_is_repaired_without_redownloading_completed_files(self) -> None:
        calls: list[dict[str, Any]] = []
        with tempfile.TemporaryDirectory() as directory:
            catalog_path, model = _fixture_catalog(directory, pinned=True)
            models_root = Path(directory) / "models"
            local_path = models_root / model["localDirectory"]
            _fill_model(local_path, model)
            (local_path / "model.safetensors").write_bytes(b"partial")

            def fake_downloader(**kwargs: Any) -> str:
                calls.append(kwargs)
                (Path(kwargs["local_dir"]) / "model.safetensors").write_bytes(_payload("model.safetensors"))
                return kwargs["local_dir"]

            result = download_model(model["id"], catalog_path=catalog_path, models_root=models_root, downloader=fake_downloader)
            self.assertEqual(calls[0]["allow_patterns"], ["model.safetensors"])
            self.assertTrue(calls[0]["force_download"])
            self.assertEqual(result["additionalBytesRequired"], len(_payload("model.safetensors")))

    def test_same_size_hash_failure_remains_incomplete_until_repaired(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            catalog_path, model = _fixture_catalog(directory, pinned=True)
            models_root = Path(directory) / "models"

            def corrupt_downloader(**kwargs: Any) -> str:
                path = Path(kwargs["local_dir"])
                _fill_model(path, model)
                (path / "model.safetensors").write_bytes(b"x" * len(_payload("model.safetensors")))
                return str(path)

            with self.assertRaises(ModelDownloadError) as raised:
                download_model(model["id"], catalog_path=catalog_path, models_root=models_root, downloader=corrupt_downloader)
            self.assertEqual(raised.exception.code, "model_checksum_mismatch")
            state = build_model_list_result(catalog_path=catalog_path, models_root=models_root)["models"][0]
            self.assertEqual(state["downloadState"], "incomplete")
            self.assertEqual(state["invalidFiles"], ["model.safetensors"])

            def repair_downloader(**kwargs: Any) -> str:
                self.assertEqual(kwargs["allow_patterns"], ["model.safetensors"])
                (Path(kwargs["local_dir"]) / "model.safetensors").write_bytes(_payload("model.safetensors"))
                return kwargs["local_dir"]

            download_model(model["id"], catalog_path=catalog_path, models_root=models_root, downloader=repair_downloader)
            repaired = build_model_list_result(catalog_path=catalog_path, models_root=models_root)["models"][0]
            self.assertEqual(repaired["downloadState"], "available")

    def test_wrong_size_returned_by_downloader_does_not_become_available(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            catalog_path, model = _fixture_catalog(directory, pinned=True)

            def fake_downloader(**kwargs: Any) -> str:
                path = Path(kwargs["local_dir"])
                _fill_model(path, model)
                (path / "model.safetensors").write_bytes(b"")
                return str(path)

            with self.assertRaises(ModelDownloadError) as raised:
                download_model(model["id"], catalog_path=catalog_path, models_root=Path(directory) / "models", downloader=fake_downloader)
            self.assertEqual(raised.exception.code, "download_incomplete")

    def test_unknown_model_returns_structured_error(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaises(ModelDownloadError) as raised:
                download_model(
                    "missing-model",
                    catalog_path=CATALOG_PATH,
                    models_root=Path(directory) / "models",
                    downloader=lambda **_: "",
                )

        self.assertEqual(raised.exception.as_event()["error"]["code"], "model_not_found")


if __name__ == "__main__":
    unittest.main()
