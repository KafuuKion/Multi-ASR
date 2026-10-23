"""Explicit model downloads pinned by the versioned catalog."""

from __future__ import annotations

import hashlib
import json
import os
import shutil
from collections.abc import Callable
from pathlib import Path
from typing import Any

from . import PROTOCOL_VERSION
from .model_catalog import (
    DEFAULT_CATALOG_PATH,
    DEFAULT_MODELS_ROOT,
    INTEGRITY_RECORD,
    inspect_model_files,
)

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


class ModelDeleteError(RuntimeError):
    """A model deletion failure representable on the JSONL protocol."""

    def __init__(self, code: str, message: str, model_id: str) -> None:
        super().__init__(message)
        self.code = code
        self.message = message
        self.model_id = model_id

    def as_event(self) -> dict[str, Any]:
        return {
            "protocolVersion": PROTOCOL_VERSION,
            "event": "model.delete.error",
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


def _additional_download_bytes(
    model: dict[str, Any], local_path: Path, pending_files: list[str]
) -> int:
    """Reserve staging only for pending files; completed weights cost no extra space."""

    metadata = model.get("fileMetadata", {})
    known = {
        name: item["size"]
        for name, item in metadata.items()
        if name in model["requiredFiles"]
        and isinstance(item.get("size"), int)
        and not isinstance(item["size"], bool)
        and item["size"] >= 0
    }
    required = sum(known[name] for name in pending_files if name in known)
    if any(name not in known for name in pending_files):
        # Legacy catalogs have only a total estimate. Credit their completed
        # required files instead of charging the complete model again.
        completed_unknown_bytes = sum(
            (local_path / name).stat().st_size
            for name in model["requiredFiles"]
            if name not in known and name not in pending_files and (local_path / name).is_file()
        )
        required += max(
            0, int(model.get("expectedDownloadBytes", 0))
            - sum(known.values()) - completed_unknown_bytes,
        )
    return required


def _write_integrity_record(local_path: Path, model: dict[str, Any], files: dict[str, Any]) -> None:
    record_path = local_path / INTEGRITY_RECORD
    temporary_path = record_path.with_name(f"{record_path.name}.{os.getpid()}.tmp")
    temporary_path.write_text(
        json.dumps({"version": 1, "modelId": model["id"], "revision": model["revision"], "files": files}, indent=2) + "\n",
        encoding="utf-8",
    )
    temporary_path.replace(record_path)


def _verify_known_hashes(local_path: Path, model: dict[str, Any]) -> list[str]:
    """Read each pinned weight once, in bounded chunks, after explicit download."""

    files: dict[str, Any] = {}
    for name in model["requiredFiles"]:
        expected = model.get("fileMetadata", {}).get(name, {}).get("sha256")
        if not expected:
            continue
        path = local_path / name
        before = path.stat()
        digest = hashlib.sha256()
        with path.open("rb") as handle:
            for chunk in iter(lambda: handle.read(4 * 1024 * 1024), b""):
                digest.update(chunk)
        after = path.stat()
        verified = (
            digest.hexdigest() == expected
            and before.st_size == after.st_size
            and before.st_mtime_ns == after.st_mtime_ns
        )
        files[name] = {
            "size": after.st_size, "mtimeNs": after.st_mtime_ns,
            "sha256": digest.hexdigest(), "verified": verified,
        }
        if not verified:
            _write_integrity_record(local_path, model, files)
            raise ModelDownloadError(
                "model_checksum_mismatch",
                f"Downloaded file failed its pinned SHA256 check: {name}",
                model["id"],
            )
    if files:
        _write_integrity_record(local_path, model, files)
    return list(files)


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

    resolved_models_root = Path(models_root).expanduser().resolve()
    local_path = (resolved_models_root / model["localDirectory"]).resolve()
    if not local_path.is_relative_to(resolved_models_root) or local_path == resolved_models_root:
        raise ModelDownloadError(
            "invalid_model_directory", "Catalog model directory must be contained by the models root.", model_id,
        )
    required_files = list(model["requiredFiles"])
    missing_files, invalid_files = inspect_model_files(local_path, model)
    already_available = not missing_files and not invalid_files
    pending_files = [item for item in required_files if item in missing_files or item in invalid_files]
    additional_bytes_required = _additional_download_bytes(model, local_path, pending_files)
    if not already_available:
        disk_path = local_path
        while not disk_path.exists():
            disk_path = disk_path.parent
        available_bytes = shutil.disk_usage(disk_path).free
        if available_bytes < additional_bytes_required:
            raise ModelDownloadError(
                "insufficient_disk_space",
                f"Pending model files need {additional_bytes_required} additional bytes; {available_bytes} bytes are available.",
                model_id,
            )
        local_path.mkdir(parents=True, exist_ok=True)
        try:
            downloader(
                repo_id=model["source"]["repoId"],
                revision=model["revision"],
                local_dir=str(local_path),
                # local_dir writes directly here with small metadata; do not
                # download a second Hub snapshot and then copy its weights.
                allow_patterns=pending_files,
                max_workers=1,
                force_download=bool(invalid_files),
            )
        except Exception as error:
            raise ModelDownloadError("download_failed", str(error), model_id) from error

    missing_files, invalid_files = inspect_model_files(local_path, model)
    if missing_files or invalid_files:
        invalid_details = [*missing_files, *invalid_files]
        raise ModelDownloadError(
            "download_incomplete",
            f"Download completed but required files are missing or invalid: {', '.join(invalid_details)}",
            model_id,
        )
    try:
        verified_files = _verify_known_hashes(local_path, model)
    except OSError as error:
        raise ModelDownloadError("model_verification_failed", str(error), model_id) from error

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
        "downloadedFiles": pending_files,
        "additionalBytesRequired": additional_bytes_required,
        "checksumVerifiedFiles": verified_files,
        "modelLoaded": False,
    }


def delete_model(
    model_id: str,
    *,
    catalog_path: str | Path = DEFAULT_CATALOG_PATH,
    models_root: str | Path = DEFAULT_MODELS_ROOT,
) -> dict[str, Any]:
    """Delete one catalog model directory without accepting a caller-supplied path."""

    catalog = json.loads(Path(catalog_path).expanduser().resolve().read_text(encoding="utf-8"))
    model = next((item for item in catalog["models"] if item["id"] == model_id), None)
    if model is None:
        raise ModelDeleteError(
            "model_not_found",
            "Model ID is not present in the versioned catalog.",
            model_id,
        )

    resolved_models_root = Path(models_root).expanduser().resolve()
    try:
        local_path = (resolved_models_root / model["localDirectory"]).resolve()
        local_path.relative_to(resolved_models_root)
    except (OSError, RuntimeError, ValueError) as error:
        raise ModelDeleteError(
            "invalid_model_directory",
            "Catalog model directory must be contained by the models root.",
            model_id,
        ) from error
    if local_path == resolved_models_root:
        raise ModelDeleteError(
            "invalid_model_directory",
            "Catalog model directory must not be the models root.",
            model_id,
        )

    already_absent = not local_path.exists()
    freed_bytes = 0
    if not already_absent:
        if not local_path.is_dir():
            raise ModelDeleteError(
                "invalid_model_directory",
                "Catalog model path exists but is not a directory.",
                model_id,
            )
        freed_bytes = _directory_size(local_path)
        try:
            shutil.rmtree(local_path)
        except OSError as error:
            raise ModelDeleteError("delete_failed", str(error), model_id) from error

    return {
        "protocolVersion": PROTOCOL_VERSION,
        "event": "model.delete.result",
        "modelId": model_id,
        "localPath": str(local_path),
        "downloadState": "not_downloaded",
        "freedBytes": freed_bytes,
        "alreadyAbsent": already_absent,
        "modelLoaded": False,
    }
