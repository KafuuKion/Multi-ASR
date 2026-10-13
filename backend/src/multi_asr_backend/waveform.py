"""Fixed-size waveform extraction through FFmpeg without loading ASR models."""

from __future__ import annotations

import array
import math
import shutil
import subprocess
import sys
from pathlib import Path
from typing import Any

from . import PROTOCOL_VERSION
from .media_probe import MediaProbeError, build_file_probe_result


class WaveformError(RuntimeError):
    def __init__(self, code: str, message: str, path: Path) -> None:
        super().__init__(message)
        self.code = code
        self.message = message
        self.path = path

    def as_event(self) -> dict[str, Any]:
        return {
            "protocolVersion": PROTOCOL_VERSION,
            "event": "waveform.error",
            "error": {"code": self.code, "message": self.message, "path": str(self.path)},
        }



def waveform_analysis_rate(sample_count: int, window_duration: float) -> int:
    """Keep bounded short windows in one analysis domain; adapt only for long media."""
    if window_duration * 1_000 <= 1_000_000:
        return 1_000
    return min(1_000, max(20, math.ceil(sample_count * 4 / window_duration)))

def _resample_peaks(values: list[float], sample_count: int) -> list[float]:
    """Return a dense fixed-size peak envelope without synthetic empty bins."""
    if not values:
        return [0.0] * sample_count
    if len(values) == 1:
        return [values[0]] * sample_count
    if len(values) >= sample_count:
        peaks: list[float] = []
        for index in range(sample_count):
            lower = index * len(values) // sample_count
            upper = max(lower + 1, (index + 1) * len(values) // sample_count)
            peaks.append(max(values[lower:upper]))
        return peaks

    scale = (len(values) - 1) / max(sample_count - 1, 1)
    peaks = []
    for index in range(sample_count):
        position = index * scale
        lower = int(math.floor(position))
        upper = min(lower + 1, len(values) - 1)
        fraction = position - lower
        peaks.append(values[lower] * (1 - fraction) + values[upper] * fraction)
    return peaks

def extract_waveform(
    input_path: str | Path,
    *,
    sample_count: int = 160,


    analysis_rate_hz: int | None = None,
    start_seconds: float = 0.0,
    end_seconds: float | None = None,
) -> dict[str, Any]:
    path = Path(input_path).expanduser().resolve()
    if sample_count < 2 or sample_count > 32_768:
        raise WaveformError(
            "invalid_sample_count",
            "Waveform sample count must be between 2 and 32768.",
            path,
        )
    try:
        probe = build_file_probe_result(path)
    except MediaProbeError as error:
        raise WaveformError(error.code, error.message, error.path) from error
    duration = probe["file"]["durationSeconds"]
    if probe["file"]["audioStreamCount"] < 1 or duration is None or not math.isfinite(duration) or duration <= 0:
        raise WaveformError("audio_unavailable", "Input media has no readable audio duration.", path)
    start = float(start_seconds)
    if not math.isfinite(start) or (end_seconds is not None and not math.isfinite(end_seconds)):
        raise WaveformError("invalid_time_range", "Waveform time range must be finite.", path)
    end = float(duration) if end_seconds is None else min(float(end_seconds), float(duration))
    if start < 0 or start >= float(duration) or end <= start:
        raise WaveformError(
            "invalid_time_range",
            "Waveform time range must be inside the media duration and end after start.",
            path,
        )
    ffmpeg = shutil.which("ffmpeg")
    if ffmpeg is None:
        raise WaveformError("ffmpeg_unavailable", "ffmpeg is not available on PATH.", path)

    window_duration = end - start
    effective_analysis_rate_hz = analysis_rate_hz or waveform_analysis_rate(
        sample_count,
        window_duration,
    )
    process = subprocess.Popen(
        [
            ffmpeg,
            "-nostdin",
            "-v", "error",
            "-ss", str(start),
            "-i", str(path),
            "-t", str(window_duration),
            "-vn",
            "-ac", "1",
            "-ar", str(effective_analysis_rate_hz),
            "-f", "f32le",
            "pipe:1",
        ],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    assert process.stdout is not None
    assert process.stderr is not None
    source_peaks: list[float] = []
    pending = b""
    while True:
        chunk = process.stdout.read(32_768)
        if not chunk:
            break
        pending += chunk
        usable_length = len(pending) - (len(pending) % 4)
        if usable_length == 0:
            continue
        values = array.array("f")
        values.frombytes(pending[:usable_length])
        if sys.byteorder != "little":
            values.byteswap()
        pending = pending[usable_length:]
        source_peaks.extend(abs(float(value)) for value in values)
    process.stdout.close()
    diagnostic = process.stderr.read().decode("utf-8", errors="replace").strip()
    process.stderr.close()
    status = process.wait()
    if status != 0:
        raise WaveformError("ffmpeg_failed", diagnostic or "ffmpeg could not read waveform audio.", path)

    peaks = _resample_peaks(source_peaks, sample_count)
    maximum = max(peaks, default=0.0)
    normalized = [round(value / maximum, 6) for value in peaks] if maximum > 0 else peaks
    return {
        "protocolVersion": PROTOCOL_VERSION,
        "event": "waveform.result",
        "sourcePath": str(path),
        "durationSeconds": float(duration),
        "startSeconds": start,
        "endSeconds": end,
        "sampleCount": sample_count,
        "analysisRateHz": effective_analysis_rate_hz,
        "peakAmplitude": maximum,
        "samples": normalized,
    }
