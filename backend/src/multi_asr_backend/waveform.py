"""Fixed-size waveform extraction through FFmpeg without loading ASR models."""

from __future__ import annotations

import array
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


def extract_waveform(
    input_path: str | Path,
    *,
    sample_count: int = 160,
    analysis_rate_hz: int = 1_000,
) -> dict[str, Any]:
    path = Path(input_path).expanduser().resolve()
    if sample_count < 2 or sample_count > 2_000:
        raise WaveformError("invalid_sample_count", "Waveform sample count must be between 2 and 2000.", path)
    try:
        probe = build_file_probe_result(path)
    except MediaProbeError as error:
        raise WaveformError(error.code, error.message, error.path) from error
    duration = probe["file"]["durationSeconds"]
    if probe["file"]["audioStreamCount"] < 1 or duration is None or duration <= 0:
        raise WaveformError("audio_unavailable", "Input media has no readable audio duration.", path)
    ffmpeg = shutil.which("ffmpeg")
    if ffmpeg is None:
        raise WaveformError("ffmpeg_unavailable", "ffmpeg is not available on PATH.", path)

    process = subprocess.Popen(
        [
            ffmpeg,
            "-nostdin",
            "-v", "error",
            "-i", str(path),
            "-vn",
            "-ac", "1",
            "-ar", str(analysis_rate_hz),
            "-f", "f32le",
            "pipe:1",
        ],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    assert process.stdout is not None
    assert process.stderr is not None
    peaks = [0.0] * sample_count
    expected_frames = max(1, int(float(duration) * analysis_rate_hz))
    frame_index = 0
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
        for value in values:
            bin_index = min(sample_count - 1, frame_index * sample_count // expected_frames)
            peaks[bin_index] = max(peaks[bin_index], abs(float(value)))
            frame_index += 1
    process.stdout.close()
    diagnostic = process.stderr.read().decode("utf-8", errors="replace").strip()
    process.stderr.close()
    status = process.wait()
    if status != 0:
        raise WaveformError("ffmpeg_failed", diagnostic or "ffmpeg could not read waveform audio.", path)

    maximum = max(peaks)
    normalized = [round(value / maximum, 6) for value in peaks] if maximum > 0 else peaks
    return {
        "protocolVersion": PROTOCOL_VERSION,
        "event": "waveform.result",
        "sourcePath": str(path),
        "durationSeconds": float(duration),
        "sampleCount": sample_count,
        "samples": normalized,
    }
