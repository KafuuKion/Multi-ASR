"""Karaoke subtitle export and FFmpeg/libass video rendering."""

from __future__ import annotations

import json
import math
import os
import shutil
import signal
import subprocess
import tempfile
from pathlib import Path
from typing import Any, Callable

from . import PROTOCOL_VERSION
from .output_transactions import publish_file


class KaraokeCancelled(RuntimeError):
    def as_event(self) -> dict[str, Any]:
        return {
            "protocolVersion": PROTOCOL_VERSION,
            "event": "karaoke.canceled",
            "reason": "user",
        }


class KaraokeError(RuntimeError):
    def __init__(self, code: str, message: str, path: Path) -> None:
        super().__init__(message)
        self.code = code
        self.message = message
        self.path = path

    def as_event(self) -> dict[str, Any]:
        return {
            "protocolVersion": PROTOCOL_VERSION,
            "event": "karaoke.error",
            "error": {"code": self.code, "message": self.message, "path": str(self.path)},
        }


def _finite_float(value: str) -> float:
    result = float(value)
    if not math.isfinite(result):
        raise ValueError("Input contains a non-finite number.")
    return result


def _load_project(input_path: str | Path) -> tuple[Path, dict[str, Any]]:
    path = Path(input_path).expanduser().resolve()
    if not path.is_file():
        raise KaraokeError("input_not_found", "Karaoke input file does not exist.", path)
    try:
        data = json.loads(
            path.read_text(encoding="utf-8"),
            parse_float=_finite_float,
            parse_constant=_finite_float,
        )
    except (OSError, ValueError) as error:
        raise KaraokeError("invalid_input", str(error), path) from error
    if not isinstance(data, dict) or not isinstance(data.get("lines"), list):
        raise KaraokeError("invalid_input", "Karaoke input must contain lines.", path)
    return path, data


def _seconds(value: object, label: str, path: Path) -> float | None:
    if value is None:
        return None
    try:
        result = float(value)
    except (TypeError, ValueError, OverflowError) as error:
        raise KaraokeError("invalid_timeline", f"{label} must be numeric.", path) from error
    if not math.isfinite(result * 100):
        raise KaraokeError("invalid_timeline", f"{label} must be representable as finite centiseconds.", path)
    if result < 0:
        raise KaraokeError("invalid_timeline", f"{label} cannot be negative.", path)
    return result


def _boundary(item: dict[str, Any], path: Path) -> tuple[float | None, float | None]:
    boundary = item.get("boundary")
    if not isinstance(boundary, dict):
        return None, None
    start = _seconds(boundary.get("startSeconds"), "startSeconds", path)
    end = _seconds(boundary.get("endSeconds"), "endSeconds", path)
    if start is not None and end is not None and end < start:
        raise KaraokeError("invalid_timeline", "Karaoke boundary is reversed.", path)
    return start, end


def _ass_timestamp(seconds: float) -> str:
    centiseconds = round(seconds * 100)
    hours, remainder = divmod(centiseconds, 360_000)
    minutes, remainder = divmod(remainder, 6_000)
    secs, fraction = divmod(remainder, 100)
    return f"{hours}:{minutes:02d}:{secs:02d}.{fraction:02d}"


def _lrc_timestamp(seconds: float, *, angle: bool = False) -> str:
    centiseconds = round(seconds * 100)
    minutes, remainder = divmod(centiseconds, 6_000)
    secs, fraction = divmod(remainder, 100)
    value = f"{minutes:02d}:{secs:02d}.{fraction:02d}"
    return f"<{value}>" if angle else f"[{value}]"


def _ass_color(hex_value: object, fallback: str) -> str:
    value = str(hex_value or fallback).lstrip("#")
    if len(value) != 6 or any(char not in "0123456789abcdefABCDEF" for char in value):
        value = fallback.lstrip("#")
    red, green, blue = value[0:2], value[2:4], value[4:6]
    return f"&H00{blue}{green}{red}".upper()


def _style_number(value: object, default: float, label: str, path: Path) -> float:
    try:
        result = float(default if value is None else value)
    except (TypeError, ValueError, OverflowError) as error:
        raise KaraokeError("invalid_style", f"{label} must be numeric.", path) from error
    if not math.isfinite(result):
        raise KaraokeError("invalid_style", f"{label} must be finite.", path)
    return result


def _paint_color(paint: object, fallback: str, path: Path) -> str:
    if not isinstance(paint, dict):
        return fallback
    if paint.get("kind") == "linearGradient":
        stops = paint.get("gradientStops")
        if isinstance(stops, list):
            valid = [stop for stop in stops if isinstance(stop, dict)]
            if valid:
                first = min(valid, key=lambda stop: _style_number(stop.get("location"), 0, "gradient location", path))
                return str(first.get("colorHex") or fallback)
    return str(paint.get("solidColorHex") or fallback)


def _visual_state(singer: dict[str, Any], key: str) -> dict[str, Any]:
    value = singer.get(key)
    return value if isinstance(value, dict) else {}


def _ass_escape(text: object) -> str:
    return str(text or "").replace("\\", r"\\").replace("{", r"\{").replace("}", r"\}").replace("\n", r"\N")


def _indexed_units(data: dict[str, Any]) -> dict[str, list[dict[str, Any]]]:
    indexed: dict[str, list[dict[str, Any]]] = {}
    for raw in data.get("units", []):
        if isinstance(raw, dict) and isinstance(raw.get("lineID"), str):
            indexed.setdefault(raw["lineID"], []).append(raw)
    for units in indexed.values():
        units.sort(
            key=lambda item: (
                float("inf")
                if _boundary(item, Path("units"))[0] is None
                else _boundary(item, Path("units"))[0]
            )
        )
    return indexed


def render_ass(data: dict[str, Any], path: Path) -> str:
    style = data.get("style") if isinstance(data.get("style"), dict) else {}
    singers = [item for item in data.get("singers", []) if isinstance(item, dict)]
    if not singers:
        singers = [{"id": "lead", "name": "主唱", "baseColorHex": "#E2E9E9", "wipeColorHex": "#35C7C3"}]
    singer_by_id = {str(item.get("id")): item for item in singers}
    font = str(style.get("fontName") or "Hiragino Sans").replace(",", " ")
    size = max(8, _style_number(style.get("fontSize"), 42, "fontSize", path))
    outline = max(0, _style_number(style.get("outlineWidth"), 3, "outlineWidth", path))
    shadow = max(0, _style_number(style.get("shadowDepth"), 1, "shadowDepth", path))
    margin = max(0, int(_style_number(style.get("marginVertical"), 60, "marginVertical", path)))
    alignment = {"top": 8, "center": 5, "bottom": 2}.get(style.get("verticalPosition"), 2)
    bold = -1 if style.get("isBold", True) else 0
    header = [
        "[Script Info]",
        "ScriptType: v4.00+",
        "WrapStyle: 0",
        "ScaledBorderAndShadow: yes",
        "; Multi-ASR: gradients and shadow gamma are flattened to ASS representative colours",
        "PlayResX: 1920",
        "PlayResY: 1080",
        "",
        "[V4+ Styles]",
        "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding",
    ]
    for singer in singers:
        name = "Singer_" + "".join(char if char.isalnum() else "_" for char in str(singer.get("id") or "lead"))
        unsung = _visual_state(singer, "unsungStyle")
        sung = _visual_state(singer, "sungStyle")
        base = _ass_color(
            _paint_color(unsung.get("fill"), str(singer.get("baseColorHex") or "#E2E9E9"), path),
            "#E2E9E9",
        )
        wipe = _ass_color(
            _paint_color(sung.get("fill"), str(singer.get("wipeColorHex") or "#35C7C3"), path),
            "#35C7C3",
        )
        outline_style = sung.get("outline") if isinstance(sung.get("outline"), dict) else {}
        shadow_style = sung.get("shadow") if isinstance(sung.get("shadow"), dict) else {}
        singer_outline = max(0, _style_number(outline_style.get("width"), outline, "singer outline width", path))
        singer_shadow = max(0, _style_number(shadow_style.get("distance"), shadow, "singer shadow distance", path))
        outline_color = _ass_color(_paint_color(outline_style.get("paint"), "#000000", path), "#000000")
        shadow_color = _ass_color(_paint_color(shadow_style.get("paint"), "#000000", path), "#000000")
        header.append(
            f"Style: {name},{font},{size:g},{wipe},{base},{outline_color},{shadow_color},{bold},0,0,0,100,100,0,0,1,{singer_outline:g},{singer_shadow:g},{alignment},40,40,{margin},1"
        )
    header.extend(["", "[Events]", "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text"])

    units_by_line = _indexed_units(data)
    dialogues: list[str] = []
    previous_start = -1.0
    for line in data.get("lines", []):
        if not isinstance(line, dict):
            continue
        start, end = _boundary(line, path)
        if start is None or end is None:
            continue
        if start < previous_start:
            raise KaraokeError("invalid_timeline", "Karaoke lines are not ordered.", path)
        previous_start = start
        singer = singer_by_id.get(str(line.get("singerID"))) or singers[0]
        style_name = "Singer_" + "".join(char if char.isalnum() else "_" for char in str(singer.get("id") or "lead"))
        units = units_by_line.get(str(line.get("id")), [])
        timed_units: list[tuple[dict[str, Any], float, float]] = []
        for unit in units:
            unit_start, unit_end = _boundary(unit, path)
            boundary = unit.get("boundary") if isinstance(unit.get("boundary"), dict) else {}
            if (
                boundary.get("state") in {"aligned", "manual"}
                and unit_start is not None
                and unit_end is not None
            ):
                timed_units.append((unit, max(start, unit_start), min(end, unit_end)))
        if timed_units:
            body_parts: list[str] = []
            target_cs = max(0, round((end - start) * 100))
            cursor_cs = 0
            for unit, unit_start, unit_end in timed_units:
                unit_start_cs = min(target_cs, max(cursor_cs, round((unit_start - start) * 100)))
                unit_end_cs = min(target_cs, max(unit_start_cs, round((unit_end - start) * 100)))
                if unit_start_cs > cursor_cs:
                    body_parts.append(f"{{\\k{unit_start_cs - cursor_cs}}}")
                body_parts.append(
                    f"{{\\kf{unit_end_cs - unit_start_cs}}}{_ass_escape(unit.get('text'))}"
                )
                cursor_cs = unit_end_cs
            if cursor_cs < target_cs:
                body_parts.append(f"{{\\k{target_cs - cursor_cs}}}")
            body = "".join(body_parts)
            ruby = " ".join(str(unit.get("ruby") or "") for unit, _, _ in timed_units).strip()
            if ruby:
                body = f"{{\\fs{max(8, size * 0.45):g}}}{_ass_escape(ruby)}\\N{{\\fs{size:g}}}" + body
        else:
            body = _ass_escape(line.get("text"))
        dialogues.append(
            f"Dialogue: 0,{_ass_timestamp(start)},{_ass_timestamp(end)},{style_name},,0,0,0,,{body}"
        )
    return "\n".join(header + dialogues) + "\n"


def render_lrc(data: dict[str, Any], path: Path) -> str:
    units_by_line = _indexed_units(data)
    rows: list[str] = []
    for line in data.get("lines", []):
        if not isinstance(line, dict):
            continue
        start, _ = _boundary(line, path)
        if start is None:
            continue
        units = units_by_line.get(str(line.get("id")), [])
        timed = []
        for unit in units:
            unit_start, _ = _boundary(unit, path)
            boundary = unit.get("boundary") if isinstance(unit.get("boundary"), dict) else {}
            if boundary.get("state") in {"aligned", "manual"} and unit_start is not None:
                timed.append(f"{_lrc_timestamp(unit_start, angle=True)}{unit.get('text', '')}")
        body = "".join(timed) if timed else str(line.get("text") or "")
        rows.append(f"{_lrc_timestamp(start)}{body}")
    return "\n".join(rows) + ("\n" if rows else "")


def write_karaoke_export(
    input_path: str | Path,
    *,
    output: str | Path,
    export_format: str,
    overwrite: bool = False,
) -> dict[str, Any]:
    source, data = _load_project(input_path)
    target = Path(output).expanduser().resolve()
    if target.exists() and not overwrite:
        raise KaraokeError("output_exists", "Output file already exists.", target)
    if target.exists() and target.is_dir():
        raise KaraokeError("invalid_output", "Karaoke output must be a file.", target)
    if export_format == "ass":
        rendered = render_ass(data, source)
    elif export_format == "lrc":
        rendered = render_lrc(data, source)
    elif export_format == "json":
        rendered = json.dumps(data, ensure_ascii=False, indent=2) + "\n"
    else:
        raise KaraokeError("invalid_format", "Unsupported karaoke export format.", target)
    try:
        target.parent.mkdir(parents=True, exist_ok=True)
        # Publish a complete file on the destination filesystem. A failed repeat
        # export must not truncate the last JSON copy used for safe app exit.
        with tempfile.TemporaryDirectory(prefix=".multi-asr-lyrics-", dir=target.parent) as directory:
            staged = Path(directory) / "lyrics"
            staged.touch(mode=0o600, exist_ok=False)
            with staged.open("w", encoding="utf-8") as stream:
                stream.write(rendered)
                stream.flush()
                os.fsync(stream.fileno())
            if target.exists() and not overwrite:
                raise KaraokeError("output_exists", "Output file already exists.", target)
            publish_file(staged, target, overwrite=overwrite)
    except FileExistsError as error:
        raise KaraokeError("output_exists", "Output file already exists.", target) from error
    except OSError as error:
        raise KaraokeError("output_failed", str(error), target) from error
    return {
        "protocolVersion": PROTOCOL_VERSION,
        "event": "karaoke.export.result",
        "format": export_format,
        "path": str(target),
    }


KARAOKE_PREFLIGHT_TIMEOUT_SECONDS = 10.0


def _ffmpeg_filter_names(ffmpeg: str, run_child: Callable[..., str]) -> set[str]:
    stdout = run_child(
        [ffmpeg, "-hide_banner", "-filters"], Path(ffmpeg),
        bounded_threads=False, timeout=KARAOKE_PREFLIGHT_TIMEOUT_SECONDS,
    )
    names: set[str] = set()
    for line in stdout.splitlines():
        columns = line.split()
        if len(columns) >= 2 and len(columns[0]) == 3:
            names.add(columns[1])
    return names


def render_karaoke_video(
    input_path: str | Path,
    *,
    media: str | Path,
    output: str | Path,
    overwrite: bool = False,
) -> dict[str, Any]:
    source, data = _load_project(input_path)
    media_path = Path(media).expanduser().resolve()
    target = Path(output).expanduser().resolve()
    if not media_path.is_file():
        raise KaraokeError("media_not_found", "Media file does not exist.", media_path)
    if target.suffix.lower() not in {".mp4", ".mov"}:
        raise KaraokeError("invalid_output", "Video output must use .mp4 or .mov.", target)
    if target.exists() and not overwrite:
        raise KaraokeError("output_exists", "Output video already exists.", target)
    if target.is_dir():
        raise KaraokeError("invalid_output", "Video output must be a file.", target)
    ffmpeg = shutil.which("ffmpeg")
    if not ffmpeg:
        raise KaraokeError("ffmpeg_missing", "FFmpeg is not installed.", media_path)
    try:
        target.parent.mkdir(parents=True, exist_ok=True)
        # Stage beside the final output so os.replace stays on one filesystem.
        output_directory = tempfile.TemporaryDirectory(
            prefix=".multi-asr-karaoke-",
            dir=target.parent,
        )
    except OSError as error:
        raise KaraokeError("output_failed", str(error), target) from error
    renderer = "ass"
    audio_mode = "transcoded"

    with output_directory as temporary:
        temporary_path = Path(temporary)
        temporary_output = temporary_path / f"rendered{target.suffix.lower()}"
        process: subprocess.Popen[str] | None = None
        canceled = False
        previous_handlers = {sig: signal.getsignal(sig) for sig in (signal.SIGTERM, signal.SIGINT)}

        def kill_owned_child(child: subprocess.Popen[str]) -> None:
            try:
                child.kill()
            except ProcessLookupError:
                pass

        def cancel_render(_signum: int, _frame: object) -> None:
            nonlocal canceled
            # Do not raise while Popen may have created a child but not returned
            # its handle. run_child records the handle before checking this flag.
            canceled = True
            if process is not None and process.poll() is None:
                kill_owned_child(process)

        def run_child(
            command: list[str], error_path: Path, *,
            bounded_threads: bool = True, timeout: float | None = None,
        ) -> str:
            nonlocal process
            if canceled:
                raise KaraokeCancelled()
            if bounded_threads and command[0] == ffmpeg:
                bounded = [command[0], "-filter_threads", "1", "-filter_complex_threads", "1"]
                for argument in command[1:-1]:
                    if argument == "-i":
                        bounded.extend(["-threads", "1"])
                    bounded.append(argument)
                command = [*bounded, "-threads", "1", command[-1]]
            child: subprocess.Popen[str] | None = None
            drained = False
            try:
                child = subprocess.Popen(
                    command,
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                    cwd=temporary_path,
                )
                process = child
                if canceled:
                    kill_owned_child(child)
                stdout, stderr = child.communicate() if timeout is None else child.communicate(timeout=timeout)
                drained = True
                if canceled:
                    raise KaraokeCancelled()
                if child.returncode != 0:
                    detail = stderr.strip() or "A local video rendering process failed."
                    raise KaraokeError("render_failed", detail, error_path)
                return stdout
            except subprocess.TimeoutExpired as error:
                if canceled:
                    raise KaraokeCancelled() from error
                raise KaraokeError("render_failed", "Video environment inspection timed out.", error_path) from error
            except OSError as error:
                if canceled:
                    raise KaraokeCancelled() from error
                raise KaraokeError("render_failed", str(error), error_path) from error
            finally:
                if child is not None:
                    try:
                        if not drained:
                            if child.poll() is None:
                                kill_owned_child(child)
                            child.communicate()
                    finally:
                        if process is child:
                            process = None

        for sig in previous_handlers:
            signal.signal(sig, cancel_render)
        try:
            filters = _ffmpeg_filter_names(ffmpeg, run_child)
            if "ass" in filters:
                ass_path = temporary_path / "subtitles.ass"
                ass_path.write_text(render_ass(data, source), encoding="utf-8")
                run_child(
                    [
                        ffmpeg,
                        "-nostdin",
                        "-hide_banner",
                        "-loglevel",
                        "error",
                        "-i",
                        str(media_path),
                        "-map",
                        "0:v:0",
                        "-map",
                        "0:a?",
                        "-vf",
                        # The filter parser must not parse user directory names.
                        "ass=filename=subtitles.ass",
                        "-c:v",
                        "libx264",
                        "-preset",
                        "medium",
                        "-crf",
                        "18",
                        "-pix_fmt",
                        "yuv420p",
                        "-c:a",
                        "aac",
                        "-b:a",
                        "192k",
                        "-map_metadata",
                        "0",
                        "-map_chapters",
                        "0",
                        "-movflags",
                        "+faststart",
                        "-y",
                        str(temporary_output),
                    ],
                    media_path,
                )
            else:
                from .karaoke_video_fallback import SVGOverlayError, render_svg_overlay

                try:
                    details = render_svg_overlay(
                        data,
                        source,
                        media_path,
                        temporary_path,
                        temporary_output,
                        ffmpeg,
                        run_child,
                    )
                except SVGOverlayError as error:
                    raise KaraokeError(error.code, error.message, media_path) from error
                renderer = details["renderer"]
                audio_mode = details["audioMode"]
            if not temporary_output.is_file():
                raise KaraokeError(
                    "render_failed",
                    "Video rendering completed without creating an output file.",
                    media_path,
                )
            if canceled:
                raise KaraokeCancelled()
            try:
                publish_file(temporary_output, target, overwrite=overwrite)
            except FileExistsError as error:
                raise KaraokeError("output_exists", "Output video already exists.", target) from error
            except OSError as error:
                raise KaraokeError("output_failed", str(error), target) from error
        finally:
            for sig, handler in previous_handlers.items():
                signal.signal(sig, handler)
    return {
        "protocolVersion": PROTOCOL_VERSION,
        "event": "karaoke.render.result",
        "path": str(target),
        "renderer": renderer,
        "audioMode": audio_mode,
    }
