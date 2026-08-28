"""Versioned model catalog and local download-state inspection."""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any

from . import PROTOCOL_VERSION

PROJECT_ROOT = Path(__file__).resolve().parents[3]
DEFAULT_CATALOG_PATH = PROJECT_ROOT / "backend" / "model_catalog.json"
DEFAULT_MODELS_ROOT = PROJECT_ROOT / "models"


def _directory_size(path: Path) -> int:
    return sum(item.stat().st_size for item in path.rglob("*") if item.is_file())


def _download_state(model_path: Path, required_files: list[str]) -> str:
    if not model_path.is_dir():
        return "not_downloaded"
    if all((model_path / relative_path).is_file() for relative_path in required_files):
        return "available"
    return "incomplete"


def build_model_list_result(
    *,
    catalog_path: str | Path = DEFAULT_CATALOG_PATH,
    models_root: str | Path = DEFAULT_MODELS_ROOT,
) -> dict[str, Any]:
    """Return catalog entries enriched with local state without loading a model."""

    resolved_catalog_path = Path(catalog_path).expanduser().resolve()
    resolved_models_root = Path(models_root).expanduser().resolve()
    catalog = json.loads(resolved_catalog_path.read_text(encoding="utf-8"))

    models: list[dict[str, Any]] = []
    for catalog_model in catalog["models"]:
        model = dict(catalog_model)
        required_files = list(model.pop("requiredFiles"))
        local_path = resolved_models_root / model["localDirectory"]
        model.update(
            {
                "localPath": str(local_path),
                "downloadState": _download_state(local_path, required_files),
                "downloadedBytes": _directory_size(local_path) if local_path.is_dir() else 0,
                "missingFiles": [
                    relative_path
                    for relative_path in required_files
                    if not (local_path / relative_path).is_file()
                ],
            }
        )
        models.append(model)

    return {
        "protocolVersion": PROTOCOL_VERSION,
        "event": "model.list.result",
        "catalogVersion": catalog["catalogVersion"],
        "modelsRoot": str(resolved_models_root),
        "modelLoaded": False,
        "models": models,
    }
