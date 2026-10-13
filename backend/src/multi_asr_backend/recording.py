"""Audio-only recording conversion without loading an ASR model."""

from __future__ import annotations

import os
import shutil
import signal
import subprocess
import tempfile
from pathlib import Path
from typing import Any

from . import PROTOCOL_VERSION
from .media_probe import MediaProbeError, build_file_probe_result

RECORDING_FORMATS = ("wav", "m4a", "flac")


class RecordingError(RuntimeError):
    """A recording conversion failure representable on the JSONL protocol."""

    def __init__(self, code: str, message: str, path: Path) -> None:
        super().__init__(message)
        self.code = code
        self.message = message
        self.path = path

    def as_event(self) -> dict[str, Any]:
        return {
            "protocolVersion": PROTOCOL_VERSION,
            "event": "recording.convert.error",
            "error": {"code": self.code, "message": self.message, "path": str(self.path)},
        }


class RecordingCancelled(RuntimeError):
    def as_event(self) -> dict[str, Any]:
        return {
            "protocolVersion": PROTOCOL_VERSION,
            "event": "recording.convert.canceled",
            "reason": "user",
        }


def _probe_audio(path: Path) -> tuple[dict[str, Any], dict[str, Any]]:
    try:
        probe = build_file_probe_result(path)
    except MediaProbeError as error:
        raise RecordingError(error.code, error.message, error.path) from error
    audio = next((stream for stream in probe["streams"] if stream["type"] == "audio"), None)
    if audio is None:
        raise RecordingError("no_audio_stream", "Input file has no audio stream.", path)
    return probe, audio


def _stop_child(process: subprocess.Popen[str]) -> None:
    """Stop only the private process group created for this conversion."""
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass


def _publish(temporary: Path, target: Path, *, overwrite: bool) -> None:
    if overwrite:
        os.replace(temporary, target)
    else:
        # A second existence check alone would leave a race with another writer.
        # Staging on the destination filesystem allows atomic no-overwrite linking.
        try:
            os.link(temporary, target)
        except FileExistsError as error:
            raise RecordingError("output_exists", "Output file already exists.", target) from error


def convert_recording(
    input_path: str | Path,
    *,
    output: str | Path,
    recording_format: str,
    overwrite: bool = False,
) -> dict[str, Any]:
    """Stage, validate, then atomically publish one audio conversion.

    Source files are never deleted or modified. A verified PCM WAV can be copied
    unchanged; other inputs are decoded once and encoded without a requested
    sample-rate or channel-count change. FLAC stores integer samples, so a float
    source may be quantized; the original WAV remains the authoritative master.
    """

    source = Path(input_path).expanduser().resolve()
    target = Path(output).expanduser().resolve()
    if not source.is_file():
        raise RecordingError("input_not_found", "Recording input file does not exist.", source)
    if source == target or (target.exists() and source.samefile(target)):
        raise RecordingError("invalid_output", "Recording output must differ from its source.", target)
    if recording_format not in RECORDING_FORMATS:
        raise RecordingError("invalid_format", "Unsupported recording format.", target)
    if target.suffix.lower() != f".{recording_format}":
        raise RecordingError("invalid_output", "Output extension must match the recording format.", target)
    if target.is_dir():
        raise RecordingError("invalid_output", "Recording output must be a file.", target)
    if target.exists() and not overwrite:
        raise RecordingError("output_exists", "Output file already exists.", target)

    probe, source_audio = _probe_audio(source)
    copy_wav = (
        recording_format == "wav"
        and "wav" in probe["file"]["formatNames"]
        and probe["file"]["audioStreamCount"] == 1
        and probe["file"]["videoStreamCount"] == 0
        and str(source_audio.get("codecName") or "").startswith("pcm_")
    )
    ffmpeg = None if copy_wav else shutil.which("ffmpeg")
    if not copy_wav and ffmpeg is None:
        raise RecordingError("ffmpeg_unavailable", "FFmpeg is not available on PATH.", source)
    try:
        target.parent.mkdir(parents=True, exist_ok=True)
        output_directory = tempfile.TemporaryDirectory(prefix=".multi-asr-recording-", dir=target.parent)
    except OSError as error:
        raise RecordingError("output_failed", str(error), target) from error

    process: subprocess.Popen[str] | None = None
    canceled = False
    previous_handlers = {sig: signal.getsignal(sig) for sig in (signal.SIGTERM, signal.SIGINT)}

    def cancel_conversion(_signum: int, _frame: object) -> None:
        nonlocal canceled
        canceled = True
        if process is not None:
            _stop_child(process)

    for sig in previous_handlers:
        signal.signal(sig, cancel_conversion)
    try:
        with output_directory as directory:
            temporary_output = Path(directory) / f"converted.{recording_format}"
            if copy_wav:
                shutil.copy2(source, temporary_output)
                output_audio = source_audio
            else:
                codec = {"wav": "pcm_f32le", "m4a": "aac", "flac": "flac"}[recording_format]
                command = [
                    str(ffmpeg), "-nostdin", "-hide_banner", "-loglevel", "error",
                    "-threads", "1", "-filter_threads", "1", "-i", str(source),
                    "-map", "0:a:0", "-vn", "-sn", "-dn", "-c:a", codec,
                    "-threads", "1",
                ]
                if recording_format == "m4a":
                    command.extend(["-b:a", "192k", "-movflags", "+faststart"])
                command.extend(["-map_metadata", "0", "-y", str(temporary_output)])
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
                returncode = process.returncode
                if canceled:
                    raise RecordingCancelled()
                if returncode != 0:
                    raise RecordingError(
                        "conversion_failed", stderr.strip() or "FFmpeg could not convert the recording.", source,
                    )
                if not temporary_output.is_file() or temporary_output.stat().st_size == 0:
                    raise RecordingError("conversion_failed", "Conversion did not create a non-empty output file.", target)
                _, output_audio = _probe_audio(temporary_output)
            if canceled:
                raise RecordingCancelled()
            _publish(temporary_output, target, overwrite=overwrite)
    except OSError as error:
        raise RecordingError("output_failed", str(error), target) from error
    finally:
        for sig, previous in previous_handlers.items():
            signal.signal(sig, previous)
        if process is not None:
            _stop_child(process)
            process.wait()
    return {
        "protocolVersion": PROTOCOL_VERSION,
        "event": "recording.convert.result",
        "path": str(target),
        "format": recording_format,
        "sourcePath": str(source),
        "sampleRateHz": output_audio.get("sampleRateHz"),
        "channels": output_audio.get("channels"),
        "masterPreserved": True,
    }
