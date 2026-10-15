"""Media inspection through ffprobe without loading ASR models."""

from __future__ import annotations

import json
import math
import shutil
import subprocess
from pathlib import Path
from typing import Any

from . import PROTOCOL_VERSION


class MediaProbeError(RuntimeError):
    """A media probe failure that can be represented on the JSONL protocol."""

    def __init__(self, code: str, message: str, path: Path) -> None:
        super().__init__(message)
        self.code = code
        self.message = message
        self.path = path

    def as_event(self) -> dict[str, Any]:
        return {
            "protocolVersion": PROTOCOL_VERSION,
            "event": "file.probe.error",
            "error": {
                "code": self.code,
                "message": self.message,
                "path": str(self.path),
            },
        }


def _optional_float(value: object) -> float | None:
    if value in (None, "", "N/A"):
        return None
    try:
        result = float(value)  # type: ignore[arg-type]
        return result if math.isfinite(result) else None
    except (TypeError, ValueError, OverflowError):
        return None


def _optional_int(value: object) -> int | None:
    if value in (None, "", "N/A"):
        return None
    try:
        return int(value)  # type: ignore[arg-type]
    except (TypeError, ValueError, OverflowError):
        return None


def _stream_result(stream: dict[str, Any]) -> dict[str, Any]:
    tags = stream.get("tags")
    if not isinstance(tags, dict):
        tags = {}

    return {
        "index": _optional_int(stream.get("index")),
        "type": stream.get("codec_type"),
        "codecName": stream.get("codec_name"),
        "codecLongName": stream.get("codec_long_name"),
        "durationSeconds": _optional_float(stream.get("duration")),
        "startSeconds": _optional_float(stream.get("start_time")),
        "language": tags.get("language"),
        "sampleRateHz": _optional_int(stream.get("sample_rate")),
        "channels": _optional_int(stream.get("channels")),
        "channelLayout": stream.get("channel_layout"),
        "width": _optional_int(stream.get("width")),
        "height": _optional_int(stream.get("height")),
    }


def resolve_audio_stream(
    probe: dict[str, Any],
    input_path: str | Path,
    audio_stream_index: int | None = None,
) -> dict[str, Any]:
    """Resolve a global ffprobe stream index, never an audio-only ordinal.

    None selects the only audio stream; multiple tracks require selection. Explicit
    requests are rejected if they name another stream type or do not exist.
    """

    path = Path(input_path).expanduser().resolve()
    if audio_stream_index is not None and (type(audio_stream_index) is not int or audio_stream_index < 0):
        raise MediaProbeError("invalid_audio_stream", "Audio stream index must be a non-negative global stream index.", path)
    streams = probe.get("streams")
    if not isinstance(streams, list):
        raise MediaProbeError("ffprobe_invalid_output", "Media inspection did not include stream information.", path)
    audio_streams = [stream for stream in streams if isinstance(stream, dict) and stream.get("type") == "audio"]
    if not audio_streams:
        raise MediaProbeError("no_audio_stream", "Input file has no audio stream.", path)
    if audio_stream_index is None and len(audio_streams) > 1:
        raise MediaProbeError("audio_stream_required", "Multiple audio streams are available; select a global audio stream index explicitly.", path)
    selected = audio_streams[0] if audio_stream_index is None else next(
        (stream for stream in audio_streams if type(stream.get("index")) is int and stream["index"] == audio_stream_index),
        None,
    )
    if selected is None:
        raise MediaProbeError("invalid_audio_stream", "The requested global stream index does not identify an audio stream.", path)
    if type(selected.get("index")) is not int or selected["index"] < 0:
        raise MediaProbeError("ffprobe_invalid_output", "The selected audio stream has no valid global stream index.", path)
    return selected


def audio_timeline_filter(start_seconds: float = 0.0, duration_seconds: float | None = None) -> str:
    """Keep a copyts/start_at_zero input aligned after an input-side seek.

    FFmpeg preserves source-relative PTS when seeking with copyts. Translate
    the selected window to zero, fill missing timestamped samples, then pad a
    finite window's tail. Callers also bound output using -t when available.
    """

    filters = [f"asetpts=PTS-{start_seconds:.9f}/TB", "aresample=async=1:first_pts=0"]
    if duration_seconds is not None:
        filters.append(f"apad=whole_dur={duration_seconds:.9f}")
    return ",".join(filters)


def build_file_probe_result(input_path: str | Path) -> dict[str, Any]:
    """Inspect one local media file and return a stable protocol event."""

    path = Path(input_path).expanduser().resolve()
    if not path.is_file():
        raise MediaProbeError("file_not_found", "Input file does not exist.", path)

    ffprobe_path = shutil.which("ffprobe")
    if ffprobe_path is None:
        raise MediaProbeError(
            "ffprobe_unavailable",
            "ffprobe is not available on PATH.",
            path,
        )

    command = [
        ffprobe_path,
        "-v",
        "error",
        "-show_entries",
        (
            "format=format_name,format_long_name,start_time,duration,size,bit_rate:"
            "stream=index,codec_type,codec_name,codec_long_name,start_time,duration,"
            "sample_rate,channels,channel_layout,width,height:stream_tags=language"
        ),
        "-of",
        "json",
        str(path),
    ]

    try:
        completed = subprocess.run(command, capture_output=True, text=True, check=False)
    except OSError as error:
        raise MediaProbeError("ffprobe_failed", str(error), path) from error

    if completed.returncode != 0:
        message = completed.stderr.strip() or "ffprobe could not inspect the input file."
        raise MediaProbeError("ffprobe_failed", message, path)

    try:
        payload = json.loads(completed.stdout)
    except json.JSONDecodeError as error:
        raise MediaProbeError(
            "ffprobe_invalid_output",
            "ffprobe returned invalid JSON.",
            path,
        ) from error
    if not isinstance(payload, dict):
        raise MediaProbeError("ffprobe_invalid_output", "ffprobe returned a non-object JSON value.", path)

    raw_format = payload.get("format")
    if not isinstance(raw_format, dict):
        raw_format = {}
    raw_streams = payload.get("streams")
    if not isinstance(raw_streams, list):
        raw_streams = []

    streams = [
        _stream_result(stream)
        for stream in raw_streams
        if isinstance(stream, dict)
    ]
    audio_stream_count = sum(stream["type"] == "audio" for stream in streams)
    video_stream_count = sum(stream["type"] == "video" for stream in streams)
    if video_stream_count:
        media_type = "video"
    elif audio_stream_count:
        media_type = "audio"
    else:
        media_type = "unknown"

    format_name = raw_format.get("format_name")
    format_names = format_name.split(",") if isinstance(format_name, str) else []

    return {
        "protocolVersion": PROTOCOL_VERSION,
        "event": "file.probe.result",
        "file": {
            "path": str(path),
            "name": path.name,
            "mediaType": media_type,
            "formatNames": format_names,
            "formatLongName": raw_format.get("format_long_name"),
            "durationSeconds": _optional_float(raw_format.get("duration")),
            "startSeconds": _optional_float(raw_format.get("start_time")),
            "sizeBytes": _optional_int(raw_format.get("size")),
            "bitRateBps": _optional_int(raw_format.get("bit_rate")),
            "audioStreamCount": audio_stream_count,
            "videoStreamCount": video_stream_count,
        },
        "streams": streams,
    }
