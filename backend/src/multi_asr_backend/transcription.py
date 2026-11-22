"""Progressive selected-range transcription with JSONL events."""

from __future__ import annotations

import math
import re
import shutil
import subprocess
import tempfile
import time
import uuid
import wave
from collections.abc import Callable, Iterator
from contextlib import closing, nullcontext
from pathlib import Path
from typing import Any

from . import PROTOCOL_VERSION
from .media_probe import MediaProbeError, audio_timeline_filter, build_file_probe_result, resolve_audio_stream
from .model_catalog import build_model_list_result
from .runtime_metrics import attach_runtime_resources

DEFAULT_APPLICATION_CHUNK_SECONDS = 120.0
PCM_SAMPLE_RATE = 16_000
PCM_SAMPLE_BYTES = 2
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
    """Return source-timeline boundaries with 80 ms before speech resumes."""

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


def _bounded_pause_cut(pcm: bytes) -> int:
    """Prefer a sustained pause near the window end, expressed in PCM bytes."""
    frame_samples = PCM_SAMPLE_RATE // 50  # 20 ms
    pause_frames = 25
    samples = memoryview(pcm).cast("h")  # supported Apple Silicon hosts are little-endian
    scan_start = max(len(samples) * 3 // 4, len(samples) - 20 * PCM_SAMPLE_RATE)
    quiet_frames = 0
    cut = len(pcm)
    for offset in range(scan_start, len(samples) - frame_samples + 1, frame_samples):
        window = samples[offset:offset + frame_samples]
        if all(-583 <= sample <= 583 for sample in window):  # -35 dBFS peak
            quiet_frames += 1
        else:
            if quiet_frames >= pause_frames:
                cut = (offset - 4 * frame_samples) * PCM_SAMPLE_BYTES
            quiet_frames = 0
    return cut


def _bounded_audio_chunks(
    source: Path, audio_stream_index: int, max_seconds: float,
) -> Iterator[tuple[float, float, memoryview]]:
    """Decode through EOF once and carry unread PCM forward."""
    ffmpeg = shutil.which("ffmpeg")
    if ffmpeg is None:
        raise TranscriptionError("ffmpeg_unavailable", "ffmpeg is not available on PATH.", source)
    limit = int(max_seconds * PCM_SAMPLE_RATE) * PCM_SAMPLE_BYTES
    pcm = b""
    processed = 0
    with tempfile.TemporaryFile() as diagnostics:
        with subprocess.Popen([
            ffmpeg, "-nostdin", "-v", "error", "-xerror", "-threads", "1", "-i", str(source),
            "-map", f"0:{audio_stream_index}", "-vn", "-sn", "-dn", "-ac", "1",
            "-ar", str(PCM_SAMPLE_RATE), "-c:a", "pcm_s16le", "-threads", "1", "-f", "s16le", "pipe:1",
        ], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=diagnostics) as decoder:
            try:
                assert decoder.stdout is not None
                while True:
                    pcm += decoder.stdout.read(limit - len(pcm))
                    at_end = len(pcm) < limit
                    if at_end and decoder.wait() != 0:
                        diagnostics.seek(0)
                        detail = diagnostics.read(8192).decode(errors="replace").strip()
                        raise TranscriptionError("ffmpeg_failed", detail or "MP3 decoding failed.", source)
                    if not pcm:
                        break
                    if len(pcm) % PCM_SAMPLE_BYTES:
                        raise TranscriptionError("ffmpeg_failed", "Decoder produced an incomplete PCM sample.", source)
                    cut = len(pcm) if at_end else _bounded_pause_cut(pcm)
                    samples = memoryview(pcm)[:cut].cast("h")
                    start = processed / PCM_SAMPLE_RATE
                    processed += cut // PCM_SAMPLE_BYTES
                    pcm = pcm[cut:]
                    yield start, processed / PCM_SAMPLE_RATE, samples
                    if at_end:
                        break
            finally:
                if decoder.poll() is None:
                    decoder.kill()
    if not processed:
        raise TranscriptionError("empty_audio", "No audio samples were decoded.", source)


def _selection_audio_chunks(
    source: Path, destination: Path, ranges: list[tuple[float, float]], audio_stream_index: int,
) -> Iterator[tuple[float, float, None]]:
    for start, end in ranges:
        _extract_selection(source, destination, start, end, audio_stream_index)
        yield start, end, None


def _is_digital_silence(samples: memoryview) -> bool:
    if not samples:
        return False
    # MP3 can spread faint codec residue across the boundary of a silent span.
    # For spans of at least one second, only their outer 40 ms permit it.
    if len(samples) < PCM_SAMPLE_RATE:
        return all(-4 <= sample <= 4 for sample in samples)
    edge = PCM_SAMPLE_RATE // 25
    return (
        all(-4 <= sample <= 4 for sample in samples[edge:-edge])
        and all(-256 <= sample <= 256 for sample in samples[:edge])
        and all(-256 <= sample <= 256 for sample in samples[-edge:])
    )


def _write_pcm_window(destination: Path, samples: memoryview) -> None:
    with wave.open(str(destination), "wb") as audio:
        audio.setparams((1, PCM_SAMPLE_BYTES, PCM_SAMPLE_RATE, 0, "NONE", "not compressed"))
        audio.writeframes(samples.cast("B"))


def _without_silent_segments(parts: list[dict[str, Any]], samples: memoryview) -> list[dict[str, Any]]:
    kept = []
    for part in parts:
        start = max(0, math.floor(float(part["start"]) * PCM_SAMPLE_RATE))
        end = math.ceil(float(part["end"]) * PCM_SAMPLE_RATE)
        if end <= start or not _is_digital_silence(samples[start:end]):
            kept.append(part)
    return kept


def _progress_event(
    task_id: str,
    payload: dict[str, Any],
    *,
    application_chunk_index: int,
    total_application_chunks: int | None,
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
    max_chunk_seconds: float | None = None,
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

    application_chunks: list[tuple[float, float]] | None = None
    if max_chunk_seconds is None:
        pause_boundaries = _detect_pause_boundaries(path, start_seconds, effective_end, selected_audio_stream_index)
        application_chunks = _application_chunks(start_seconds, effective_end, chunk_seconds, pause_boundaries)
    else:
        if not math.isfinite(max_chunk_seconds) or not 30 <= max_chunk_seconds <= 300:
            raise TranscriptionError("invalid_chunk_size", "Bounded MP3 chunks must be between 30 and 300 seconds.", path)
        if path.suffix.lower() != ".mp3" or start_seconds != 0 or end_seconds is not None:
            raise TranscriptionError("invalid_range", "Bounded decoding requires a full MP3 input.", path)
    model = _resolve_model(model_id)
    total_chunks = len(application_chunks) if application_chunks is not None else None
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
            "chunkSeconds": chunk_seconds if max_chunk_seconds is None else max_chunk_seconds,
            "totalChunks": total_chunks,
        }
    )

    started_at = time.monotonic()
    selection_duration = effective_end - start_seconds
    transcript_parts: list[str] = []
    detected_languages: list[str] = []
    finish_reason: str | None = None
    truncated = False
    segment_index = 0
    model_loaded = False
    application_chunk_count = 0
    decoded_audio_seconds = 0.0

    try:
        if working_directory is None:
            directory_context = tempfile.TemporaryDirectory(prefix="multi-asr-")
        else:
            supplied_directory = Path(working_directory).expanduser().resolve()
            supplied_directory.mkdir(parents=True, exist_ok=True)
            directory_context = nullcontext(str(supplied_directory))
        with directory_context as directory:
            chunk_path = Path(directory) / "chunk.wav"
            chunks = (
                _bounded_audio_chunks(path, selected_audio_stream_index, max_chunk_seconds)
                if max_chunk_seconds is not None
                else _selection_audio_chunks(path, chunk_path, application_chunks or [], selected_audio_stream_index)
            )
            with closing(chunks):
                for application_index, (chunk_start, chunk_end, samples) in enumerate(chunks):
                    application_chunk_count += 1
                    decoded_audio_seconds = chunk_end - start_seconds
                    chunk_duration = chunk_end - chunk_start
                    if samples is not None:
                        if _is_digital_silence(samples):
                            emit(_progress_event(
                                task_id, {"event": "digital_silence", "progress": 1.0},
                                application_chunk_index=application_index, total_application_chunks=total_chunks,
                                chunk_start_seconds=chunk_start, selection_start_seconds=start_seconds,
                                selection_duration_seconds=selection_duration, application_chunk_duration=chunk_duration,
                            ))
                            continue
                        _write_pcm_window(chunk_path, samples)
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
                                total_application_chunks=total_chunks,
                                chunk_start_seconds=start,
                                selection_start_seconds=start_seconds,
                                selection_duration_seconds=selection_duration,
                                application_chunk_duration=duration,
                            )
                        ),
                        verbose=False,
                    )
                    model_loaded = True
                    if max_chunk_seconds is not None and (
                        result.truncated or any(part.get("truncated") for part in (result.chunks or ()))
                    ):
                        raise TranscriptionError(
                            "transcription_truncated",
                            f"The model truncated output for {chunk_start:.3f}–{chunk_end:.3f} seconds. "
                            "Retry using a smaller chunk limit or a different model.", path,
                        )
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
                    if samples is not None:
                        kept = _without_silent_segments(result_chunks, samples)
                        if len(kept) != len(result_chunks):
                            transcript_parts.append(_join_transcripts([x["text"] for x in kept], result.language))
                            result_chunks = kept
                        else:
                            transcript_parts.append(result.text)
                    else:
                        transcript_parts.append(result.text)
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
        "applicationChunkCount": application_chunk_count,
        "elapsedSeconds": time.monotonic() - started_at,
        "finishReason": finish_reason,
        "truncated": truncated,
        "modelLoaded": model_loaded,
    }
    if max_chunk_seconds is not None:
        complete["decodedAudioSeconds"] = decoded_audio_seconds
    attach_runtime_resources(complete)
    emit(complete)
    return complete
