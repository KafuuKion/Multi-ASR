from __future__ import annotations

import json
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path
from typing import Any
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
BACKEND_SRC = ROOT / "backend" / "src"
CATALOG_PATH = ROOT / "backend" / "model_catalog.json"
sys.path.insert(0, str(BACKEND_SRC))

from multi_asr_backend.__main__ import main  # noqa: E402
from multi_asr_backend.model_download import (  # noqa: E402
    ModelDeleteError,
    delete_model,
    download_model,
)


class ModelDeleteTests(unittest.TestCase):
    def test_delete_completed_model_reports_freed_bytes(self) -> None:
        catalog = json.loads(CATALOG_PATH.read_text(encoding="utf-8"))
        prototype = catalog["models"][0]
        with tempfile.TemporaryDirectory() as directory:
            models_root = Path(directory) / "models"
            model_path = models_root / prototype["localDirectory"]
            for relative_path in prototype["requiredFiles"]:
                path = model_path / relative_path
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(b"x")

            result = delete_model(
                prototype["id"],
                catalog_path=CATALOG_PATH,
                models_root=models_root,
            )

            self.assertFalse(model_path.exists())
            self.assertEqual(result["event"], "model.delete.result")
            self.assertEqual(result["freedBytes"], len(prototype["requiredFiles"]))
            self.assertFalse(result["alreadyAbsent"])
            self.assertEqual(result["downloadState"], "not_downloaded")

    def test_delete_incomplete_model_and_report_already_absent(self) -> None:
        catalog = json.loads(CATALOG_PATH.read_text(encoding="utf-8"))
        prototype = catalog["models"][0]
        with tempfile.TemporaryDirectory() as directory:
            models_root = Path(directory) / "models"
            model_path = models_root / prototype["localDirectory"]
            partial_path = model_path / ".cache" / "partial"
            partial_path.mkdir(parents=True)
            (partial_path / "chunk").write_bytes(b"partial")

            first = delete_model(
                prototype["id"],
                catalog_path=CATALOG_PATH,
                models_root=models_root,
            )
            second = delete_model(
                prototype["id"],
                catalog_path=CATALOG_PATH,
                models_root=models_root,
            )

            self.assertEqual(first["freedBytes"], 7)
            self.assertFalse(first["alreadyAbsent"])
            self.assertEqual(second["freedBytes"], 0)
            self.assertTrue(second["alreadyAbsent"])

    def test_unknown_model_and_escaping_catalog_directory_are_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            models_root = Path(directory) / "models"
            with self.assertRaises(ModelDeleteError) as unknown:
                delete_model(
                    "missing-model",
                    catalog_path=CATALOG_PATH,
                    models_root=models_root,
                )
            self.assertEqual(unknown.exception.as_event()["error"]["code"], "model_not_found")

            outside = Path(directory) / "outside"
            outside.mkdir()
            marker = outside / "keep.txt"
            marker.write_text("keep", encoding="utf-8")
            catalog_path = Path(directory) / "catalog.json"
            catalog_path.write_text(
                json.dumps(
                    {
                        "catalogVersion": 1,
                        "models": [{"id": "unsafe", "localDirectory": "../outside"}],
                    }
                ),
                encoding="utf-8",
            )

            with self.assertRaises(ModelDeleteError) as unsafe:
                delete_model(
                    "unsafe",
                    catalog_path=catalog_path,
                    models_root=models_root,
                )

            self.assertEqual(
                unsafe.exception.as_event()["error"]["code"],
                "invalid_model_directory",
            )
            self.assertTrue(marker.exists())

    def test_forced_aligner_can_be_downloaded_again_after_deletion(self) -> None:
        catalog = json.loads(CATALOG_PATH.read_text(encoding="utf-8"))
        aligner = next(model for model in catalog["models"] if model["kind"] == "aligner")
        # This lifecycle fixture intentionally exercises the legacy catalog path;
        # pinned size/hash verification has dedicated small-file regressions.
        aligner.pop("fileMetadata", None)
        calls: list[dict[str, Any]] = []

        def fake_downloader(**kwargs: Any) -> str:
            calls.append(kwargs)
            local_path = Path(kwargs["local_dir"])
            for relative_path in aligner["requiredFiles"]:
                path = local_path / relative_path
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text("fixture", encoding="utf-8")
            return str(local_path)

        with tempfile.TemporaryDirectory() as directory:
            catalog_path = Path(directory) / "catalog.json"
            catalog_path.write_text(json.dumps(catalog), encoding="utf-8")
            models_root = Path(directory) / "models"
            model_path = models_root / aligner["localDirectory"]
            for relative_path in aligner["requiredFiles"]:
                path = model_path / relative_path
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text("old", encoding="utf-8")

            delete_model(
                aligner["id"],
                catalog_path=catalog_path,
                models_root=models_root,
            )
            result = download_model(
                aligner["id"],
                catalog_path=catalog_path,
                models_root=models_root,
                downloader=fake_downloader,
            )

            self.assertEqual(len(calls), 1)
            self.assertEqual(calls[0]["repo_id"], "Qwen/Qwen3-ForcedAligner-0.6B")
            self.assertEqual(result["downloadState"], "available")
            self.assertFalse(result["alreadyAvailable"])

    def test_model_delete_cli_writes_one_json_line(self) -> None:
        expected = {
            "protocolVersion": 1,
            "event": "model.delete.result",
            "modelId": "qwen3-asr-0.6b-fp16",
            "freedBytes": 123,
            "alreadyAbsent": False,
        }
        output = StringIO()
        with patch("multi_asr_backend.__main__.delete_model", return_value=expected):
            with redirect_stdout(output):
                status = main(["model.delete", expected["modelId"]])

        self.assertEqual(status, 0)
        self.assertEqual(
            output.getvalue().splitlines(),
            [json.dumps(expected, separators=(",", ":"))],
        )


if __name__ == "__main__":
    unittest.main()
