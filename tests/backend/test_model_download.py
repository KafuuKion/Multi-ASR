from __future__ import annotations

import json
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[2]
BACKEND_SRC = ROOT / "backend" / "src"
CATALOG_PATH = ROOT / "backend" / "model_catalog.json"
sys.path.insert(0, str(BACKEND_SRC))

from multi_asr_backend.model_download import (  # noqa: E402
    ModelDownloadError,
    download_model,
)


class ModelDownloadTests(unittest.TestCase):
    def test_download_uses_catalog_source_revision_and_local_directory(self) -> None:
        calls: list[dict[str, Any]] = []
        catalog = json.loads(CATALOG_PATH.read_text(encoding="utf-8"))
        prototype = catalog["models"][0]

        def fake_downloader(**kwargs: Any) -> str:
            calls.append(kwargs)
            local_path = Path(kwargs["local_dir"])
            for relative_path in prototype["requiredFiles"]:
                path = local_path / relative_path
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text("fixture", encoding="utf-8")
            return str(local_path)

        with tempfile.TemporaryDirectory() as directory:
            result = download_model(
                prototype["id"],
                catalog_path=CATALOG_PATH,
                models_root=Path(directory) / "models",
                downloader=fake_downloader,
            )

        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0]["repo_id"], "Qwen/Qwen3-ASR-0.6B")
        self.assertEqual(calls[0]["revision"], prototype["revision"])
        self.assertEqual(result["event"], "model.download.result")
        self.assertEqual(result["downloadState"], "available")
        self.assertFalse(result["alreadyAvailable"])
        self.assertFalse(result["modelLoaded"])

    def test_available_model_skips_downloader(self) -> None:
        catalog = json.loads(CATALOG_PATH.read_text(encoding="utf-8"))
        prototype = catalog["models"][0]
        with tempfile.TemporaryDirectory() as directory:
            model_path = Path(directory) / "models" / prototype["localDirectory"]
            for relative_path in prototype["requiredFiles"]:
                path = model_path / relative_path
                path.parent.mkdir(parents=True, exist_ok=True)
                path.touch()

            result = download_model(
                prototype["id"],
                catalog_path=CATALOG_PATH,
                models_root=Path(directory) / "models",
                downloader=lambda **_: self.fail("downloader should not run"),
            )

        self.assertTrue(result["alreadyAvailable"])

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
