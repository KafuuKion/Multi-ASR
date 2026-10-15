"""Fixed-size waveform extraction through FFmpeg without loading ASR models."""

from __future__ import annotations

import array
import math
import os
import shutil
import signal
import subprocess
import sys
import threading
from pathlib import Path
from typing import Any

from . import PROTOCOL_VERSION
from .media_probe import MediaProbeError, audio_timeline_filter, build_file_probe_result, resolve_audio_stream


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


def _stop_private_process_group(process: subprocess.Popen[bytes]) -> None:
    """Only signal the group created by this waveform invocation."""
    pid = getattr(process, "pid", None)
    if type(pid) is int and pid > 0:
        try:
            os.killpg(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        return
    # Small in-memory process doubles need not have a real process identity.
    kill = getattr(process, "kill", None)
    if callable(kill):
        kill()


def _drain_stdout(stream: Any) -> None:
    try:
        while stream.read(32_768):
            pass
    except BaseException:
        pass


def _close_pipe(stream: Any) -> None:
    if stream is not None:
        try:
            stream.close()
        except (OSError, ValueError):
            pass

def extract_waveform(
    input_path: str | Path,
    *,
    sample_count: int = 160,


    analysis_rate_hz: int | None = None,
    start_seconds: float = 0.0,
    end_seconds: float | None = None,
    audio_stream_index: int | None = None,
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
        audio_stream = resolve_audio_stream(probe, path, audio_stream_index)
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
    process: subprocess.Popen[bytes] | None = None
    previous_handlers: dict[signal.Signals, Any] = {}
    deferred_signals: list[tuple[int, Any]] = []
    cleaning_up = False
    stderr_thread: threading.Thread | None = None
    stdout_drain: threading.Thread | None = None
    diagnostic_bytes = bytearray()
    diagnostic_errors: list[BaseException] = []
    completed = False
    source_peaks: list[float] = []

    def forward_cancellation(signum: int, frame: Any) -> None:
        if cleaning_up:
            return
        previous = previous_handlers[signal.Signals(signum)]
        if previous == signal.SIG_IGN:
            return
        if process is None:
            deferred_signals.append((signum, frame))
            return
        if callable(previous):
            previous(signum, frame)
        else:
            raise KeyboardInterrupt("Waveform extraction was canceled.")

    def read_diagnostics() -> None:
        assert process is not None and process.stderr is not None
        try:
            while chunk := process.stderr.read(8_192):
                remaining = 65_536 - len(diagnostic_bytes)
                if remaining > 0:
                    diagnostic_bytes.extend(chunk[:remaining])
        except BaseException as error:
            diagnostic_errors.append(error)
            _stop_private_process_group(process)

    try:
        if threading.current_thread() is threading.main_thread():
            for sig in (signal.SIGTERM, signal.SIGINT):
                previous_handlers[sig] = signal.getsignal(sig)
                signal.signal(sig, forward_cancellation)
        process = subprocess.Popen(
            [
                ffmpeg,
                "-nostdin",
                "-v", "error",
                "-threads", "1", "-filter_threads", "1", "-copyts", "-start_at_zero",
                "-ss", str(start),
                "-i", str(path),
                "-map", f"0:{audio_stream['index']}",
                "-t", str(window_duration),
                "-vn",
                "-af", audio_timeline_filter(start, window_duration),
                "-ac", "1",
                "-ar", str(effective_analysis_rate_hz),
                "-f", "f32le",
                "pipe:1",
            ],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            start_new_session=True,
        )
        for signum, frame in deferred_signals:
            forward_cancellation(signum, frame)
        assert process.stdout is not None
        assert process.stderr is not None
        stderr_thread = threading.Thread(target=read_diagnostics, daemon=True)
        stderr_thread.start()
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
        status = process.wait()
        stderr_thread.join()
        if diagnostic_errors:
            raise diagnostic_errors[0]
        completed = True
    finally:
        cleaning_up = True
        try:
            if process is not None:
                if not completed:
                    _stop_private_process_group(process)
                    if process.stdout is not None:
                        stdout_drain = threading.Thread(target=_drain_stdout, args=(process.stdout,), daemon=True)
                        stdout_drain.start()
                    if process.stderr is not None and (stderr_thread is None or stderr_thread.ident is None):
                        stderr_thread = threading.Thread(target=read_diagnostics, daemon=True)
                        stderr_thread.start()
                    process.wait()
                if stdout_drain is not None:
                    stdout_drain.join()
                if stderr_thread is not None and stderr_thread.ident is not None:
                    stderr_thread.join()
                _close_pipe(process.stdout)
                _close_pipe(process.stderr)
        finally:
            for sig, previous in previous_handlers.items():
                signal.signal(sig, previous)
    diagnostic = diagnostic_bytes.decode("utf-8", errors="replace").strip()
    if status != 0:
        raise WaveformError("ffmpeg_failed", diagnostic or "ffmpeg could not read waveform audio.", path)

    peaks = _resample_peaks(source_peaks, sample_count)
    maximum = max(peaks, default=0.0)
    normalized = [round(value / maximum, 6) for value in peaks] if maximum > 0 else peaks
    return {
        "protocolVersion": PROTOCOL_VERSION,
        "event": "waveform.result",
        "sourcePath": str(path),
        "audioStreamIndex": audio_stream["index"],
        "durationSeconds": float(duration),
        "startSeconds": start,
        "endSeconds": end,
        "sampleCount": sample_count,
        "analysisRateHz": effective_analysis_rate_hz,
        "peakAmplitude": maximum,
        "samples": normalized,
    }
