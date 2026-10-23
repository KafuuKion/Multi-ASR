"""Prepare one selected audio stream for native playback without ASR models."""

from __future__ import annotations

import math
import shutil
import signal
import subprocess
import tempfile
from pathlib import Path
from typing import Any

from . import PROTOCOL_VERSION
from .media_probe import MediaProbeError, audio_timeline_filter, build_file_probe_result, resolve_audio_stream
from .recording import RecordingError, _publish, _stop_child

DEFAULT_MAX_OUTPUT_BYTES = 512 * 1024 * 1024
WAV_HEADER_ALLOWANCE_BYTES = 64 * 1024
DISK_RESERVE_BYTES = 64 * 1024 * 1024


class PlaybackError(RuntimeError):
    def __init__(self, code: str, message: str, path: Path) -> None:
        super().__init__(message)
        self.code = code
        self.message = message
        self.path = path

    def as_event(self) -> dict[str, Any]:
        return {
            "protocolVersion": PROTOCOL_VERSION,
            "event": "media.prepare-playback.error",
            "error": {"code": self.code, "message": self.message, "path": str(self.path)},
        }


class PlaybackCancelled(RuntimeError):
    def as_event(self) -> dict[str, Any]:
        return {
            "protocolVersion": PROTOCOL_VERSION,
            "event": "media.prepare-playback.canceled",
            "reason": "user",
        }


def prepare_playback(
    input_path: str | Path,
    *,
    output: str | Path,
    audio_stream_index: int | None = None,
    overwrite: bool = False,
    max_output_bytes: int = DEFAULT_MAX_OUTPUT_BYTES,
) -> dict[str, Any]:
    """Publish a full source-timeline WAV while preserving the original media.

    copyts/start_at_zero retain track offsets relative to the source timeline;
    first_pts pads positive initial offsets and trims negative encoder delay.
    Finite source duration also bounds trailing padding. Neither the sample
    rate nor the channel count is requested to change.
    """

    source = Path(input_path).expanduser().resolve()
    target = Path(output).expanduser().resolve()
    if not source.is_file():
        raise PlaybackError("input_not_found", "Playback input file does not exist.", source)
    if source == target or (target.exists() and source.samefile(target)):
        raise PlaybackError("invalid_output", "Playback output must differ from the source media.", target)
    if target.suffix.lower() != ".wav" or target.is_dir():
        raise PlaybackError("invalid_output", "Playback output must be a WAV file.", target)
    if target.exists() and not overwrite:
        raise PlaybackError("output_exists", "Playback output already exists.", target)
    if type(max_output_bytes) is not int or max_output_bytes < WAV_HEADER_ALLOWANCE_BYTES:
        raise PlaybackError("invalid_output_limit", f"Playback output limit must be an integer of at least {WAV_HEADER_ALLOWANCE_BYTES} bytes.", target)
    try:
        probe = build_file_probe_result(source)
        audio = resolve_audio_stream(probe, source, audio_stream_index)
    except MediaProbeError as error:
        raise PlaybackError(error.code, error.message, error.path) from error
    duration = probe["file"].get("durationSeconds")
    if duration is not None and (not math.isfinite(duration) or duration <= 0):
        raise PlaybackError("invalid_duration", "Source duration must be finite and positive when available.", source)
    rate, channels = audio.get("sampleRateHz"), audio.get("channels")
    if duration is None or type(rate) is not int or rate <= 0 or type(channels) is not int or channels <= 0:
        raise PlaybackError("output_size_unknown", "Playback size cannot be estimated without a finite source duration, sample rate and channel count. Use media that supports native playback instead.", source)
    frames = duration * rate
    if not math.isfinite(frames):
        raise PlaybackError("output_too_large", "Estimated playback size exceeds the configured limit.", target)
    estimated_bytes = math.ceil(frames) * channels * 4 + WAV_HEADER_ALLOWANCE_BYTES
    if estimated_bytes > max_output_bytes:
        raise PlaybackError("output_too_large", f"Estimated playback WAV needs {estimated_bytes} bytes; limit is {max_output_bytes} bytes. Select a shorter media file or explicitly raise --max-output-bytes in the CLI.", target)
    existing_parent = target.parent
    while not existing_parent.exists() and existing_parent != existing_parent.parent:
        existing_parent = existing_parent.parent
    try:
        free_bytes = shutil.disk_usage(existing_parent).free
    except OSError as error:
        raise PlaybackError("disk_space_unknown", f"Cannot check free space for playback output: {error}", target) from error
    if free_bytes < estimated_bytes + DISK_RESERVE_BYTES:
        raise PlaybackError("insufficient_disk_space", f"Playback preparation needs {estimated_bytes} bytes plus {DISK_RESERVE_BYTES} bytes of free-space reserve; only {free_bytes} bytes are available.", target)
    ffmpeg = shutil.which("ffmpeg")
    if ffmpeg is None:
        raise PlaybackError("ffmpeg_unavailable", "FFmpeg is not available on PATH.", source)
    try:
        target.parent.mkdir(parents=True, exist_ok=True)
        staging = tempfile.TemporaryDirectory(prefix=".multi-asr-playback-", dir=target.parent)
    except OSError as error:
        raise PlaybackError("output_failed", str(error), target) from error

    process: subprocess.Popen[str] | None = None
    canceled = False
    previous_handlers = {sig: signal.getsignal(sig) for sig in (signal.SIGTERM, signal.SIGINT)}

    def cancel_preparation(_signum: int, _frame: object) -> None:
        nonlocal canceled
        canceled = True
        if process is not None:
            _stop_child(process)

    for sig in previous_handlers:
        signal.signal(sig, cancel_preparation)
    try:
        with staging as directory:
            temporary_output = Path(directory) / "playback.wav"
            command = [
                ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error",
                "-threads", "1", "-filter_threads", "1", "-copyts", "-start_at_zero",
                "-i", str(source), "-map", f"0:{audio['index']}", "-vn", "-sn", "-dn",
                "-af", audio_timeline_filter(duration_seconds=duration), "-c:a", "pcm_f32le", "-threads", "1", "-rf64", "auto",
            ]
            if duration is not None:
                command.extend(["-t", f"{duration:.9f}"])
            command.extend(["-fs", str(max_output_bytes), "-y", str(temporary_output)])
            process = subprocess.Popen(
                command,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
                text=True,
                start_new_session=True,
            )
            if canceled:
                _stop_child(process)
            _, stderr = process.communicate()
            if canceled:
                raise PlaybackCancelled()
            if process.returncode != 0:
                raise PlaybackError("preparation_failed", stderr.strip() or "FFmpeg could not prepare playback audio.", source)
            if not temporary_output.is_file() or temporary_output.stat().st_size == 0:
                raise PlaybackError("preparation_failed", "Playback preparation did not create a non-empty WAV file.", target)
            if temporary_output.stat().st_size > max_output_bytes:
                raise PlaybackError("output_too_large", "Prepared playback WAV exceeds the configured byte limit; no cache file was published.", target)
            try:
                output_probe = build_file_probe_result(temporary_output)
                output_audio = resolve_audio_stream(output_probe, temporary_output)
            except MediaProbeError as error:
                raise PlaybackError(error.code, error.message, target) from error
            if "wav" not in output_probe["file"].get("formatNames", []) or output_probe["file"].get("audioStreamCount") != 1:
                raise PlaybackError("preparation_failed", "Prepared playback must contain exactly one WAV audio stream.", target)
            for field in ("sampleRateHz", "channels"):
                if audio.get(field) is not None and output_audio.get(field) != audio[field]:
                    raise PlaybackError("preparation_failed", "Playback preparation changed the sample rate or channel count.", target)
            output_duration = output_probe["file"].get("durationSeconds")
            if output_duration is None or not math.isfinite(output_duration) or output_duration <= 0:
                raise PlaybackError("preparation_failed", "Prepared playback has no finite positive audio duration.", target)
            if duration is not None and abs(output_duration - duration) > max(0.002, 1 / (output_audio.get("sampleRateHz") or 1)):
                raise PlaybackError("preparation_failed", "Prepared playback does not preserve the full source timeline.", target)
            if canceled:
                raise PlaybackCancelled()
            _publish(temporary_output, target, overwrite=overwrite)
    except RecordingError as error:
        raise PlaybackError(error.code, error.message, error.path) from error
    except OSError as error:
        raise PlaybackError("output_failed", str(error), target) from error
    finally:
        for sig, previous in previous_handlers.items():
            signal.signal(sig, previous)
        if process is not None:
            _stop_child(process)
            process.wait()
    return {
        "protocolVersion": PROTOCOL_VERSION,
        "event": "media.prepare-playback.result",
        "path": str(target),
        "sourcePath": str(source),
        "audioStreamIndex": audio["index"],
        "sampleRateHz": output_audio.get("sampleRateHz"),
        "channels": output_audio.get("channels"),
        "durationSeconds": output_duration,
        "timeline": "source",
        "estimatedOutputBytes": estimated_bytes,
        "maxOutputBytes": max_output_bytes,
    }
