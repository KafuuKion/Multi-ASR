"""Runtime diagnostics that never load ASR model weights."""

from __future__ import annotations

import platform
import shutil
import sys
from importlib.metadata import PackageNotFoundError, version
from typing import Any

from . import EXPECTED_MLX_QWEN3_ASR_VERSION, PROTOCOL_VERSION


def _package_version(distribution: str) -> str | None:
    try:
        return version(distribution)
    except PackageNotFoundError:
        return None


def build_doctor_result() -> dict[str, Any]:
    python_version = platform.python_version()
    architecture = platform.machine()
    ffmpeg_path = shutil.which("ffmpeg")
    installed_asr_version = _package_version("mlx-qwen3-asr")

    checks = [
        {
            "id": "python",
            "ok": sys.version_info[:2] == (3, 12),
            "actual": python_version,
            "expected": "3.12.x",
        },
        {
            "id": "architecture",
            "ok": architecture == "arm64",
            "actual": architecture,
            "expected": "arm64",
        },
        {
            "id": "ffmpeg",
            "ok": ffmpeg_path is not None,
            "actual": ffmpeg_path,
            "expected": "available on PATH",
        },
        {
            "id": "mlx-qwen3-asr",
            "ok": installed_asr_version == EXPECTED_MLX_QWEN3_ASR_VERSION,
            "actual": installed_asr_version,
            "expected": EXPECTED_MLX_QWEN3_ASR_VERSION,
        },
    ]

    return {
        "protocolVersion": PROTOCOL_VERSION,
        "event": "doctor.result",
        "ready": all(check["ok"] for check in checks),
        "modelLoaded": False,
        "checks": checks,
    }
