"""Explicit model downloads pinned by the versioned catalog."""

from __future__ import annotations

import json
from collections.abc import Callable
from pathlib import Path
from typing import Any

from . import PROTOCOL_VERSION
from .model_catalog import DEFAULT_CATALOG_PATH, DEFAULT_MODELS_ROOT

Downloader = Callable[..., str]


class ModelDownloadError(RuntimeError):
    """A model download failure representable on the JSONL protocol."""

    def __init__(self, code: str, message: str, model_id: str) -> None:
        super().__init__(message)
        self.code = code
        self.message = message
        self.model_id = model_id

    def as_event(self) -> dict[str, Any]:
        return {
            "protocolVersion": PROTOCOL_VERSION,
            "event": "model.download.error",
            "error": {
                "code": self.code,
                "message": self.message,
                "modelId": self.model_id,
            },
        }


def _directory_size(path: Path) -> int:
    return sum(item.stat().st_size for item in path.rglob("*") if item.is_file())


def _default_downloader(**kwargs: Any) -> str:
    from huggingface_hub import snapshot_download

    return snapshot_download(**kwargs)


def download_model(
    model_id: str,
    *,
    catalog_path: str | Path = DEFAULT_CATALOG_PATH,
    models_root: str | Path = DEFAULT_MODELS_ROOT,
    downloader: Downloader = _default_downloader,
) -> dict[str, Any]:
    """Download one catalog model without importing MLX or loading its weights."""

    catalog = json.loads(Path(catalog_path).expanduser().resolve().read_text(encoding="utf-8"))
    model = next((item for item in catalog["models"] if item["id"] == model_id), None)
    if model is None:
        raise ModelDownloadError(
            "model_not_found",
            "Model ID is not present in the versioned catalog.",
            model_id,
        )

    local_path = Path(models_root).expanduser().resolve() / model["localDirectory"]
    required_files = list(model["requiredFiles"])
    already_available = all((local_path / item).is_file() for item in required_files)
    if not already_available:
        local_path.mkdir(parents=True, exist_ok=True)
        try:
            downloader(
                repo_id=model["source"]["repoId"],
                revision=model["revision"],
                local_dir=str(local_path),
                allow_patterns=["*.json", "*.safetensors", "*.txt", "*.model"],
            )
        except Exception as error:
            raise ModelDownloadError("download_failed", str(error), model_id) from error

    missing_files = [item for item in required_files if not (local_path / item).is_file()]
    if missing_files:
        raise ModelDownloadError(
            "download_incomplete",
            f"Download completed but required files are missing: {', '.join(missing_files)}",
            model_id,
        )

    return {
        "protocolVersion": PROTOCOL_VERSION,
        "event": "model.download.result",
        "modelId": model_id,
        "revision": model["revision"],
        "localPath": str(local_path),
        "downloadState": "available",
        "downloadedBytes": _directory_size(local_path),
        "expectedDownloadBytes": model["expectedDownloadBytes"],
        "alreadyAvailable": already_available,
        "modelLoaded": False,
    }
