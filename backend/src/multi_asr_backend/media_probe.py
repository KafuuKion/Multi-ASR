"""Media inspection through ffprobe without loading ASR models."""

from __future__ import annotations

import json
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
        return float(value)  # type: ignore[arg-type]
    except (TypeError, ValueError):
        return None


def _optional_int(value: object) -> int | None:
    if value in (None, "", "N/A"):
        return None
    try:
        return int(value)  # type: ignore[arg-type]
    except (TypeError, ValueError):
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
        "language": tags.get("language"),
        "sampleRateHz": _optional_int(stream.get("sample_rate")),
        "channels": _optional_int(stream.get("channels")),
        "channelLayout": stream.get("channel_layout"),
        "width": _optional_int(stream.get("width")),
        "height": _optional_int(stream.get("height")),
    }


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
            "format=format_name,format_long_name,duration,size,bit_rate:"
            "stream=index,codec_type,codec_name,codec_long_name,duration,"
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
            "sizeBytes": _optional_int(raw_format.get("size")),
            "bitRateBps": _optional_int(raw_format.get("bit_rate")),
            "audioStreamCount": audio_stream_count,
            "videoStreamCount": video_stream_count,
        },
        "streams": streams,
    }
