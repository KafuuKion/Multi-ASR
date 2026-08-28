"""Synchronous file transcription prototype with JSONL events."""

from __future__ import annotations

import shutil
import subprocess
import tempfile
import time
import uuid
from collections.abc import Callable
from pathlib import Path
from typing import Any

from . import PROTOCOL_VERSION
from .media_probe import MediaProbeError, build_file_probe_result
from .model_catalog import build_model_list_result

EventWriter = Callable[[dict[str, Any]], None]
Transcriber = Callable[..., Any]


class TranscriptionError(RuntimeError):
    """A transcription failure representable on the JSONL protocol."""

    def __init__(self, code: str, message: str, path: Path) -> None:
        super().__init__(message)
        self.code = code
        self.message = message
        self.path = path

    def as_event(self, task_id: str | None = None) -> dict[str, Any]:
        event: dict[str, Any] = {
            "protocolVersion": PROTOCOL_VERSION,
            "event": "transcription.error",
            "error": {"code": self.code, "message": self.message, "path": str(self.path)},
        }
        if task_id is not None:
            event["taskId"] = task_id
        return event


def _default_transcriber(*args: Any, **kwargs: Any) -> Any:
    from mlx_qwen3_asr import transcribe

    return transcribe(*args, **kwargs)


def _resolve_model(model_id: str) -> dict[str, Any]:
    models = build_model_list_result()["models"]
    model = next((item for item in models if item["id"] == model_id), None)
    if model is None or model["kind"] != "asr":
        raise TranscriptionError(
            "model_not_found",
            "ASR model ID is not present in the versioned catalog.",
            Path(model_id),
        )
    if model["downloadState"] != "available":
        raise TranscriptionError(
            "model_unavailable",
            "ASR model is not fully downloaded.",
            Path(model["localPath"]),
        )
    return model


def _validate_range(start_seconds: float, end_seconds: float | None, duration: float) -> float:
    effective_end = duration if end_seconds is None else end_seconds
    if start_seconds < 0 or effective_end <= start_seconds or start_seconds >= duration:
        raise ValueError("Requested time range is outside the media duration.")
    return min(effective_end, duration)


def _extract_selection(
    source_path: Path,
    output_path: Path,
    start_seconds: float,
    end_seconds: float,
) -> None:
    ffmpeg_path = shutil.which("ffmpeg")
    if ffmpeg_path is None:
        raise TranscriptionError("ffmpeg_unavailable", "ffmpeg is not available on PATH.", source_path)
    completed = subprocess.run(
        [
            ffmpeg_path,
            "-v",
            "error",
            "-ss",
            str(start_seconds),
            "-i",
            str(source_path),
            "-t",
            str(end_seconds - start_seconds),
            "-vn",
            "-ac",
            "1",
            "-ar",
            "16000",
            "-c:a",
            "pcm_s16le",
            "-y",
            str(output_path),
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    if completed.returncode != 0:
        message = completed.stderr.strip() or "ffmpeg could not extract the selected audio."
        raise TranscriptionError("ffmpeg_failed", message, source_path)


def _progress_event(task_id: str, payload: dict[str, Any]) -> dict[str, Any]:
    return {
        "protocolVersion": PROTOCOL_VERSION,
        "event": "transcription.progress",
        "taskId": task_id,
        "stage": payload.get("event"),
        "progress": payload.get("progress"),
        "chunkIndex": payload.get("chunk_index"),
        "totalChunks": payload.get("total_chunks"),
        "processedAudioSeconds": payload.get("processed_audio_sec"),
        "audioDurationSeconds": payload.get("audio_duration_sec"),
    }


def run_transcription(
    input_path: str | Path,
    *,
    model_id: str = "qwen3-asr-0.6b-fp16",
    start_seconds: float = 0.0,
    end_seconds: float | None = None,
    language: str | None = None,
    task_id: str | None = None,
    emit: EventWriter,
    transcriber: Transcriber = _default_transcriber,
) -> dict[str, Any]:
    """Run one selected-range transcription and emit protocol events."""

    path = Path(input_path).expanduser().resolve()
    task_id = task_id or str(uuid.uuid4())
    if not path.is_file():
        raise TranscriptionError("file_not_found", "Input file does not exist.", path)

    try:
        probe = build_file_probe_result(path)
    except MediaProbeError as error:
        raise TranscriptionError(error.code, error.message, error.path) from error
    if probe["file"]["audioStreamCount"] < 1:
        raise TranscriptionError("no_audio_stream", "Input file has no audio stream.", path)
    duration = probe["file"]["durationSeconds"]
    if duration is None:
        raise TranscriptionError("invalid_range", "Media duration is unavailable.", path)
    try:
        effective_end = _validate_range(start_seconds, end_seconds, duration)
    except ValueError as error:
        raise TranscriptionError("invalid_range", str(error), path) from error

    model = _resolve_model(model_id)
    emit(
        {
            "protocolVersion": PROTOCOL_VERSION,
            "event": "transcription.started",
            "taskId": task_id,
            "sourcePath": str(path),
            "modelId": model_id,
            "startSeconds": start_seconds,
            "endSeconds": effective_end,
            "language": language,
        }
    )

    started_at = time.monotonic()
    try:
        with tempfile.TemporaryDirectory(prefix="multi-asr-") as directory:
            selection_path = Path(directory) / "selection.wav"
            _extract_selection(path, selection_path, start_seconds, effective_end)
            result = transcriber(
                str(selection_path),
                model=model["localPath"],
                language=language,
                return_chunks=True,
                on_progress=lambda payload: emit(_progress_event(task_id, payload)),
                verbose=False,
            )
    except TranscriptionError:
        raise
    except Exception as error:
        raise TranscriptionError("transcription_failed", str(error), path) from error

    chunks = result.chunks or [
        {
            "text": result.text,
            "start": 0.0,
            "end": effective_end - start_seconds,
            "chunk_index": 0,
            "language": result.language,
            "finish_reason": result.finish_reason,
            "truncated": result.truncated,
        }
    ]
    for chunk in chunks:
        emit(
            {
                "protocolVersion": PROTOCOL_VERSION,
                "event": "transcription.segment",
                "taskId": task_id,
                "segmentIndex": int(chunk.get("chunk_index", 0)),
                "startSeconds": start_seconds + float(chunk["start"]),
                "endSeconds": start_seconds + float(chunk["end"]),
                "text": chunk["text"],
                "language": chunk.get("language") or result.language,
                "finishReason": chunk.get("finish_reason"),
                "truncated": bool(chunk.get("truncated", False)),
            }
        )

    complete = {
        "protocolVersion": PROTOCOL_VERSION,
        "event": "transcription.complete",
        "taskId": task_id,
        "modelId": model_id,
        "text": result.text,
        "language": result.language,
        "segmentCount": len(chunks),
        "elapsedSeconds": time.monotonic() - started_at,
        "finishReason": result.finish_reason,
        "truncated": bool(result.truncated),
        "modelLoaded": True,
    }
    emit(complete)
    return complete
