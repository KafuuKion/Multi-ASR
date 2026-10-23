"""Versioned model catalog and local download-state inspection."""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any

from . import PROTOCOL_VERSION

PROJECT_ROOT = Path(__file__).resolve().parents[3]
DEFAULT_CATALOG_PATH = PROJECT_ROOT / "backend" / "model_catalog.json"
DEFAULT_MODELS_ROOT = PROJECT_ROOT / "models"
INTEGRITY_RECORD = ".multi-asr-integrity.json"


def _directory_size(path: Path) -> int:
    return sum(item.stat().st_size for item in path.rglob("*") if item.is_file())


def inspect_model_files(model_path: Path, model: dict[str, Any]) -> tuple[list[str], list[str]]:
    """Inspect existence, pinned sizes and remembered failures without hashing weights.

    Older catalogs without file metadata retain their existence-only behavior.
    Hashes are checked by the explicit download action, never by UI refreshes.
    """

    missing: list[str] = []
    invalid: list[str] = []
    metadata = model.get("fileMetadata", {})
    try:
        integrity = json.loads((model_path / INTEGRITY_RECORD).read_text(encoding="utf-8"))
        failures = integrity.get("files", {}) if (
            integrity.get("revision") == model.get("revision")
            and integrity.get("modelId") == model.get("id")
        ) else {}
        if not isinstance(failures, dict):
            failures = {}
    except (OSError, ValueError, AttributeError):
        failures = {}

    for relative_path in model["requiredFiles"]:
        path = model_path / relative_path
        try:
            stat = path.stat()
            if not path.is_file():
                missing.append(relative_path)
                continue
        except OSError:
            missing.append(relative_path)
            continue
        expected_size = metadata.get(relative_path, {}).get("size")
        failure = failures.get(relative_path, {})
        if not isinstance(failure, dict):
            failure = {}
        if (
            isinstance(expected_size, int)
            and not isinstance(expected_size, bool)
            and stat.st_size != expected_size
        ) or (
            failure.get("verified") is False
            and failure.get("size") == stat.st_size
            and failure.get("mtimeNs") == stat.st_mtime_ns
        ):
            invalid.append(relative_path)
    return missing, invalid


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
        local_path = resolved_models_root / model["localDirectory"]
        missing_files, invalid_files = inspect_model_files(local_path, model)
        model.pop("requiredFiles")
        download_state = (
            "not_downloaded" if not local_path.is_dir()
            else "incomplete" if missing_files or invalid_files
            else "available"
        )
        model.update(
            {
                "localPath": str(local_path),
                "downloadState": download_state,
                "downloadedBytes": _directory_size(local_path) if local_path.is_dir() else 0,
                "missingFiles": missing_files,
                "invalidFiles": invalid_files,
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
