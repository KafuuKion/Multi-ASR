"""Progressive selected-range transcription with JSONL events."""

from __future__ import annotations

import math
import re
import shutil
import subprocess
import tempfile
import time
import uuid
from collections.abc import Callable
from contextlib import nullcontext
from pathlib import Path
from typing import Any

from . import PROTOCOL_VERSION
from .media_probe import MediaProbeError, audio_timeline_filter, build_file_probe_result, resolve_audio_stream
from .model_catalog import build_model_list_result
from .runtime_metrics import attach_runtime_resources

DEFAULT_APPLICATION_CHUNK_SECONDS = 120.0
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


class TranscriptionCancelled(Exception):
    """Raised by the CLI SIGTERM handler so temporary files unwind cleanly."""

    def __init__(self, task_id: str, path: str | Path) -> None:
        super().__init__("Transcription was canceled.")
        self.task_id = task_id
        self.path = Path(path).expanduser().resolve()

    def as_event(self) -> dict[str, Any]:
        return {
            "protocolVersion": PROTOCOL_VERSION,
            "event": "transcription.canceled",
            "taskId": self.task_id,
            "sourcePath": str(self.path),
            "reason": "user",
        }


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
    if not all(math.isfinite(value) for value in (start_seconds, effective_end, duration)):
        raise ValueError("Requested time range and media duration must be finite.")
    if start_seconds < 0 or effective_end <= start_seconds or start_seconds >= duration:
        raise ValueError("Requested time range is outside the media duration.")
    return min(effective_end, duration)


_SILENCE_START_PATTERN = re.compile(r"silence_start: (?P<seconds>\d+(?:\.\d+)?)")
_SILENCE_END_PATTERN = re.compile(r"silence_end: (?P<seconds>\d+(?:\.\d+)?)")


def _detect_pause_boundaries(
    source_path: Path,
    start_seconds: float,
    end_seconds: float,
    audio_stream_index: int = 0,
) -> list[float]:
    """Return source-timeline midpoints for sustained, clearly audible pauses."""

    ffmpeg_path = shutil.which("ffmpeg")
    if ffmpeg_path is None:
        raise TranscriptionError("ffmpeg_unavailable", "ffmpeg is not available on PATH.", source_path)
    completed = subprocess.run(
        [
            ffmpeg_path,
            "-nostdin",
            "-v",
            "info",
            "-threads", "1", "-filter_threads", "1", "-copyts", "-start_at_zero",
            "-ss",
            str(start_seconds),
            "-i",
            str(source_path),
            "-map",
            f"0:{audio_stream_index}",
            "-t",
            str(end_seconds - start_seconds),
            "-vn",
            "-af",
            audio_timeline_filter(start_seconds, end_seconds - start_seconds) + ",silencedetect=noise=-35dB:d=0.5",
            "-f",
            "null",
            "-",
        ],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    if completed.returncode != 0:
        message = completed.stderr.strip() or "ffmpeg could not inspect the selected audio."
        raise TranscriptionError("ffmpeg_failed", message, source_path)

    boundaries: list[float] = []
    silence_start: float | None = None
    for line in completed.stderr.splitlines():
        start_match = _SILENCE_START_PATTERN.search(line)
        if start_match is not None:
            silence_start = float(start_match.group("seconds"))
            continue
        end_match = _SILENCE_END_PATTERN.search(line)
        if end_match is None or silence_start is None:
            continue
        silence_end = float(end_match.group("seconds"))
        # Keep a small pre-roll before speech resumes instead of splitting at the
        # silence midpoint, which leaves an unnecessarily long silent lead-in.
        boundary = start_seconds + max(silence_start, silence_end - 0.08)
        if start_seconds < boundary < end_seconds:
            boundaries.append(boundary)
        silence_start = None
    return boundaries


def _application_chunks(
    start_seconds: float,
    end_seconds: float,
    chunk_seconds: float,
    pause_boundaries: list[float],
) -> list[tuple[float, float]]:
    """Choose pause boundaries near the target length and never hard-cut audio."""

    if chunk_seconds <= 0:
        raise ValueError("Application chunk duration must be greater than zero.")
    boundaries = sorted(
        {
            boundary
            for boundary in pause_boundaries
            if start_seconds < boundary < end_seconds
        }
    )
    chunks: list[tuple[float, float]] = []
    cursor = start_seconds
    while cursor < end_seconds:
        minimum_useful = cursor + chunk_seconds * 0.5
        eligible = [boundary for boundary in boundaries if boundary >= minimum_useful]
        if not eligible:
            chunks.append((cursor, end_seconds))
            break
        target = cursor + chunk_seconds
        nearby = [boundary for boundary in eligible if boundary <= target + chunk_seconds * 0.5]
        chunk_end = min(nearby, key=lambda boundary: abs(boundary - target)) if nearby else eligible[0]
        chunks.append((cursor, chunk_end))
        cursor = chunk_end
    return chunks


def _extract_selection(
    source_path: Path,
    output_path: Path,
    start_seconds: float,
    end_seconds: float,
    audio_stream_index: int = 0,
) -> None:
    ffmpeg_path = shutil.which("ffmpeg")
    if ffmpeg_path is None:
        raise TranscriptionError("ffmpeg_unavailable", "ffmpeg is not available on PATH.", source_path)
    completed = subprocess.run(
        [
            ffmpeg_path,
            "-nostdin",
            "-v",
            "error",
            "-threads", "1", "-filter_threads", "1", "-copyts", "-start_at_zero",
            "-ss",
            str(start_seconds),
            "-i",
            str(source_path),
            "-map",
            f"0:{audio_stream_index}",
            "-t",
            str(end_seconds - start_seconds),
            "-vn",
            "-af",
            audio_timeline_filter(start_seconds, end_seconds - start_seconds),
            "-ac",
            "1",
            "-ar",
            "16000",
            "-c:a",
            "pcm_s16le",
            "-threads", "1",
            "-y",
            str(output_path),
        ],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    if completed.returncode != 0:
        message = completed.stderr.strip() or "ffmpeg could not extract the selected audio."
        raise TranscriptionError("ffmpeg_failed", message, source_path)


def _progress_event(
    task_id: str,
    payload: dict[str, Any],
    *,
    application_chunk_index: int,
    total_application_chunks: int,
    chunk_start_seconds: float,
    selection_start_seconds: float,
    selection_duration_seconds: float,
    application_chunk_duration: float,
) -> dict[str, Any]:
    local_processed = payload.get("processed_audio_sec")
    if local_processed is None:
        local_progress = float(payload.get("progress") or 0.0)
        local_processed = application_chunk_duration * min(max(local_progress, 0.0), 1.0)
    processed = min(
        selection_duration_seconds,
        chunk_start_seconds - selection_start_seconds + float(local_processed),
    )
    return {
        "protocolVersion": PROTOCOL_VERSION,
        "event": "transcription.progress",
        "taskId": task_id,
        "stage": payload.get("event"),
        "progress": processed / selection_duration_seconds,
        "chunkIndex": application_chunk_index,
        "totalChunks": total_application_chunks,
        "processedAudioSeconds": processed,
        "audioDurationSeconds": selection_duration_seconds,
    }


def _join_transcripts(parts: list[str], language: str) -> str:
    cleaned = [part.strip() for part in parts if part.strip()]
    normalized = language.strip().lower()
    joiner = "" if normalized in {"chinese", "cantonese", "japanese", "korean", "zh", "yue", "ja", "ko"} else " "
    return joiner.join(cleaned)


def run_transcription(
    input_path: str | Path,
    *,
    model_id: str = "qwen3-asr-0.6b-fp16",
    start_seconds: float = 0.0,
    end_seconds: float | None = None,
    language: str | None = None,
    chunk_seconds: float = DEFAULT_APPLICATION_CHUNK_SECONDS,
    audio_stream_index: int | None = None,
    task_id: str | None = None,
    working_directory: str | Path | None = None,
    emit: EventWriter,
    transcriber: Transcriber = _default_transcriber,
) -> dict[str, Any]:
    """Transcribe application chunks serially and emit each result immediately."""

    path = Path(input_path).expanduser().resolve()
    task_id = task_id or str(uuid.uuid4())
    if not path.is_file():
        raise TranscriptionError("file_not_found", "Input file does not exist.", path)

    try:
        probe = build_file_probe_result(path)
        audio_stream = resolve_audio_stream(probe, path, audio_stream_index)
    except MediaProbeError as error:
        raise TranscriptionError(error.code, error.message, error.path) from error
    selected_audio_stream_index = audio_stream["index"]
    duration = probe["file"]["durationSeconds"]
    if duration is None:
        raise TranscriptionError("invalid_range", "Media duration is unavailable.", path)
    if not math.isfinite(chunk_seconds) or chunk_seconds <= 0:
        raise TranscriptionError("invalid_chunk_size", "Application chunk duration must be finite and greater than zero.", path)
    try:
        effective_end = _validate_range(start_seconds, end_seconds, duration)
    except ValueError as error:
        raise TranscriptionError("invalid_range", str(error), path) from error

    pause_boundaries = _detect_pause_boundaries(path, start_seconds, effective_end, selected_audio_stream_index)
    application_chunks = _application_chunks(
        start_seconds,
        effective_end,
        chunk_seconds,
        pause_boundaries,
    )
    model = _resolve_model(model_id)
    emit(
        {
            "protocolVersion": PROTOCOL_VERSION,
            "event": "transcription.started",
            "taskId": task_id,
            "sourcePath": str(path),
            "audioStreamIndex": selected_audio_stream_index,
            "modelId": model_id,
            "startSeconds": start_seconds,
            "endSeconds": effective_end,
            "language": language,
            "chunkSeconds": chunk_seconds,
            "totalChunks": len(application_chunks),
        }
    )

    started_at = time.monotonic()
    selection_duration = effective_end - start_seconds
    transcript_parts: list[str] = []
    detected_languages: list[str] = []
    finish_reason: str | None = None
    truncated = False
    segment_index = 0

    try:
        if working_directory is None:
            directory_context = tempfile.TemporaryDirectory(prefix="multi-asr-")
        else:
            supplied_directory = Path(working_directory).expanduser().resolve()
            supplied_directory.mkdir(parents=True, exist_ok=True)
            directory_context = nullcontext(str(supplied_directory))
        with directory_context as directory:
            for application_index, (chunk_start, chunk_end) in enumerate(application_chunks):
                chunk_path = Path(directory) / f"chunk-{application_index:05d}.wav"
                _extract_selection(path, chunk_path, chunk_start, chunk_end, selected_audio_stream_index)
                chunk_duration = chunk_end - chunk_start
                result = transcriber(
                    str(chunk_path),
                    model=model["localPath"],
                    language=language,
                    return_chunks=True,
                    on_progress=lambda payload, index=application_index, start=chunk_start, duration=chunk_duration: emit(
                        _progress_event(
                            task_id,
                            payload,
                            application_chunk_index=index,
                            total_application_chunks=len(application_chunks),
                            chunk_start_seconds=start,
                            selection_start_seconds=start_seconds,
                            selection_duration_seconds=selection_duration,
                            application_chunk_duration=duration,
                        )
                    ),
                    verbose=False,
                )
                transcript_parts.append(result.text)
                detected_languages.append(result.language)
                finish_reason = result.finish_reason or finish_reason
                truncated = truncated or bool(result.truncated)

                result_chunks = result.chunks or [
                    {
                        "text": result.text,
                        "start": 0.0,
                        "end": chunk_duration,
                        "language": result.language,
                        "finish_reason": result.finish_reason,
                        "truncated": result.truncated,
                    }
                ]
                for result_chunk in result_chunks:
                    emit(
                        {
                            "protocolVersion": PROTOCOL_VERSION,
                            "event": "transcription.segment",
                            "taskId": task_id,
                            "segmentIndex": segment_index,
                            "applicationChunkIndex": application_index,
                            "startSeconds": chunk_start + float(result_chunk["start"]),
                            "endSeconds": chunk_start + float(result_chunk["end"]),
                            "text": result_chunk["text"],
                            "language": result_chunk.get("language") or result.language,
                            "finishReason": result_chunk.get("finish_reason"),
                            "truncated": bool(result_chunk.get("truncated", False)),
                        }
                    )
                    segment_index += 1
    except (TranscriptionError, TranscriptionCancelled):
        raise
    except Exception as error:
        raise TranscriptionError("transcription_failed", str(error), path) from error

    final_language = detected_languages[-1] if detected_languages else (language or "")
    complete = {
        "protocolVersion": PROTOCOL_VERSION,
        "event": "transcription.complete",
        "taskId": task_id,
        "modelId": model_id,
        "audioStreamIndex": selected_audio_stream_index,
        "text": _join_transcripts(transcript_parts, final_language),
        "language": final_language,
        "segmentCount": segment_index,
        "applicationChunkCount": len(application_chunks),
        "elapsedSeconds": time.monotonic() - started_at,
        "finishReason": finish_reason,
        "truncated": truncated,
        "modelLoaded": True,
    }
    attach_runtime_resources(complete)
    emit(complete)
    return complete
