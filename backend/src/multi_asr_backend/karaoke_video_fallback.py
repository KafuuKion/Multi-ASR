"""macOS karaoke video fallback for FFmpeg builds without libass."""

from __future__ import annotations

import html
import math
import shutil
from pathlib import Path
from typing import Any, Callable

from .media_probe import build_file_probe_result


class SVGOverlayError(RuntimeError):
    def __init__(self, code: str, message: str) -> None:
        super().__init__(message)
        self.code = code
        self.message = message


def _number(value: object, fallback: float = 0) -> float:
    try:
        return float(value) if value is not None else fallback
    except (TypeError, ValueError):
        return fallback


def _boundary(item: dict[str, Any]) -> tuple[float | None, float | None]:
    value = item.get("boundary")
    if not isinstance(value, dict):
        return None, None
    start = value.get("startSeconds")
    end = value.get("endSeconds")
    return (
        _number(start) if start is not None else None,
        _number(end) if end is not None else None,
    )


def _paint_color(paint: object, fallback: str) -> str:
    if not isinstance(paint, dict):
        return fallback
    if paint.get("kind") == "linearGradient":
        stops = paint.get("gradientStops")
        if isinstance(stops, list):
            valid = [stop for stop in stops if isinstance(stop, dict)]
            if valid:
                first = min(valid, key=lambda stop: _number(stop.get("location")))
                return _hex_color(first.get("colorHex"), fallback)
    return _hex_color(paint.get("solidColorHex"), fallback)


def _hex_color(value: object, fallback: str) -> str:
    text = str(value or fallback).lstrip("#")
    if len(text) != 6 or any(character not in "0123456789abcdefABCDEF" for character in text):
        text = fallback.lstrip("#")
    return "#" + text.upper()


def _visual_state(singer: dict[str, Any], key: str) -> dict[str, Any]:
    value = singer.get(key)
    return value if isinstance(value, dict) else {}


def _style_for_singer(
    singer: dict[str, Any],
    state_key: str,
    global_style: dict[str, Any],
) -> tuple[str, str, float, str, float, float]:
    state = _visual_state(singer, state_key)
    fill_fallback = str(
        singer.get("baseColorHex" if state_key == "unsungStyle" else "wipeColorHex")
        or ("#E2E9E9" if state_key == "unsungStyle" else "#35C7C3")
    )
    fill = _paint_color(state.get("fill"), fill_fallback)
    outline = state.get("outline") if isinstance(state.get("outline"), dict) else {}
    shadow = state.get("shadow") if isinstance(state.get("shadow"), dict) else {}
    outline_color = _paint_color(outline.get("paint"), "#000000")
    outline_width = max(0, _number(outline.get("width"), _number(global_style.get("outlineWidth"), 3)))
    shadow_color = _paint_color(shadow.get("paint"), "#000000")
    shadow_distance = max(0, _number(shadow.get("distance"), _number(global_style.get("shadowDepth"), 1)))
    shadow_angle = math.radians(_number(shadow.get("angleDegrees"), 135))
    return (
        fill,
        outline_color,
        outline_width,
        shadow_color,
        math.cos(shadow_angle) * shadow_distance,
        math.sin(shadow_angle) * shadow_distance,
    )


def _svg_text(
    text: str,
    *,
    x: float,
    y: float,
    font: str,
    size: float,
    weight: str,
    fill: str,
    outline: str,
    outline_width: float,
    shadow: str,
    shadow_dx: float,
    shadow_dy: float,
) -> str:
    escaped = html.escape(text)
    common = (
        f'x="{x:g}" y="{y:g}" text-anchor="middle" '
        f'font-family="{html.escape(font, quote=True)}" font-size="{size:g}" '
        f'font-weight="{weight}" dominant-baseline="middle"'
    )
    shadow_node = ""
    if shadow_dx or shadow_dy:
        shadow_node = f'<text {common} dx="{shadow_dx:g}" dy="{shadow_dy:g}" fill="{shadow}">{escaped}</text>'
    return (
        shadow_node
        + f'<text {common} fill="{fill}" stroke="{outline}" stroke-width="{outline_width:g}" '
        f'paint-order="stroke fill" stroke-linejoin="round">{escaped}</text>'
    )


def _write_line_svg(
    path: Path,
    *,
    width: int,
    height: int,
    line: dict[str, Any],
    units: list[dict[str, Any]],
    singer: dict[str, Any],
    global_style: dict[str, Any],
    state_key: str,
    scale: float,
) -> None:
    font = str(global_style.get("fontName") or "Hiragino Sans")
    size = max(12, _number(global_style.get("fontSize"), 42) * scale)
    weight = "700" if global_style.get("isBold", True) else "400"
    fill, outline, outline_width, shadow, shadow_dx, shadow_dy = _style_for_singer(
        singer, state_key, global_style
    )
    outline_width *= scale
    shadow_dx *= scale
    shadow_dy *= scale
    ruby = "　".join(str(unit.get("ruby") or "") for unit in units).strip()
    romanization = " ".join(str(unit.get("romanization") or "") for unit in units).strip()
    nodes: list[str] = []
    if ruby:
        nodes.append(
            _svg_text(
                ruby, x=width / 2, y=height * 0.18, font=font, size=max(10, size * 0.38),
                weight=weight, fill=fill, outline=outline, outline_width=max(0.5, outline_width * 0.45),
                shadow=shadow, shadow_dx=shadow_dx, shadow_dy=shadow_dy,
            )
        )
    nodes.append(
        _svg_text(
            str(line.get("text") or ""), x=width / 2, y=height * 0.55, font=font, size=size,
            weight=weight, fill=fill, outline=outline, outline_width=outline_width,
            shadow=shadow, shadow_dx=shadow_dx, shadow_dy=shadow_dy,
        )
    )
    if romanization:
        nodes.append(
            _svg_text(
                romanization, x=width / 2, y=height * 0.88, font=font, size=max(10, size * 0.32),
                weight=weight, fill=fill, outline=outline, outline_width=max(0.5, outline_width * 0.4),
                shadow=shadow, shadow_dx=shadow_dx, shadow_dy=shadow_dy,
            )
        )
    path.write_text(
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{width}" height="{height}" '
        f'viewBox="0 0 {width} {height}">' + "".join(nodes) + "</svg>\n",
        encoding="utf-8",
    )


def _decode_tga_alpha_bounds(path: Path) -> tuple[int, int]:
    payload = path.read_bytes()
    if len(payload) < 18:
        raise SVGOverlayError("invalid_tga", "sips produced a truncated TGA image.")
    id_length = payload[0]
    image_type = payload[2]
    width = int.from_bytes(payload[12:14], "little")
    height = int.from_bytes(payload[14:16], "little")
    depth = payload[16]
    if image_type not in {2, 10} or depth != 32 or width <= 0 or height <= 0:
        raise SVGOverlayError("invalid_tga", "sips produced an unsupported TGA layout.")
    cursor = 18 + id_length
    pixel_count = width * height
    alphas: list[int] = []
    if image_type == 2:
        end = cursor + pixel_count * 4
        if end > len(payload):
            raise SVGOverlayError("invalid_tga", "sips produced incomplete TGA pixels.")
        alphas = list(payload[cursor + 3 : end : 4])
    else:
        while len(alphas) < pixel_count and cursor < len(payload):
            packet = payload[cursor]
            cursor += 1
            count = (packet & 0x7F) + 1
            if packet & 0x80:
                if cursor + 4 > len(payload):
                    break
                alpha = payload[cursor + 3]
                cursor += 4
                alphas.extend([alpha] * count)
            else:
                end = cursor + count * 4
                if end > len(payload):
                    break
                alphas.extend(payload[cursor + 3 : end : 4])
                cursor = end
        if len(alphas) < pixel_count:
            raise SVGOverlayError("invalid_tga", "sips produced incomplete RLE TGA pixels.")
    visible_x = [index % width for index, alpha in enumerate(alphas[:pixel_count]) if alpha > 8]
    if not visible_x:
        raise SVGOverlayError("empty_text", "macOS could not render the selected karaoke font.")
    return min(visible_x), max(visible_x) + 1


def _wipe_progress_expression(
    line: dict[str, Any],
    units: list[dict[str, Any]],
    start: float,
    end: float,
) -> str:
    timed: list[tuple[float, float, int]] = []
    for unit in units:
        boundary = unit.get("boundary") if isinstance(unit.get("boundary"), dict) else {}
        unit_start, unit_end = _boundary(unit)
        if (
            boundary.get("state") in {"aligned", "manual"}
            and unit_start is not None
            and unit_end is not None
            and unit_end >= unit_start
        ):
            timed.append((max(start, unit_start), min(end, unit_end), max(1, len(str(unit.get("text") or "")))))
    if not timed:
        duration = max(end - start, 1 / 30)
        return f"clip(T/{duration:.9f},0,1)"
    total = sum(length for _, _, length in timed)
    ranges: list[tuple[float, float, float, float]] = []
    completed = 0
    for unit_start, unit_end, length in timed:
        before = completed / total
        completed += length
        after = completed / total
        ranges.append((max(0, unit_start - start), max(0, unit_end - start), before, after))
    expression = "1"
    for unit_start, unit_end, before, after in reversed(ranges):
        if unit_end <= unit_start:
            interpolation = f"{after:.9f}"
        else:
            interpolation = (
                f"{before:.9f}+({after - before:.9f})*"
                f"clip((T-{unit_start:.9f})/{unit_end - unit_start:.9f},0,1)"
            )
        expression = (
            f"if(lt(T,{unit_start:.9f}),{before:.9f},"
            f"if(lt(T,{unit_end:.9f}),{interpolation},{expression}))"
        )
    return expression


def _concat_path(path: Path) -> str:
    return str(path).replace("'", "'\\''")


def render_svg_overlay(
    data: dict[str, Any],
    source: Path,
    media_path: Path,
    temporary_path: Path,
    temporary_output: Path,
    ffmpeg: str,
    run_child: Callable[[list[str], Path], None],
) -> dict[str, str]:
    sips = shutil.which("sips")
    if not sips:
        raise SVGOverlayError("sips_missing", "macOS sips is required for Unicode subtitle rendering.")
    probe = build_file_probe_result(media_path)
    video_stream = next((stream for stream in probe["streams"] if stream.get("type") == "video"), None)
    if not isinstance(video_stream, dict):
        raise SVGOverlayError("video_stream_missing", "The selected media has no video stream.")
    width = int(video_stream.get("width") or 0)
    video_height = int(video_stream.get("height") or 0)
    if width <= 0 or video_height <= 0:
        raise SVGOverlayError("video_geometry_missing", "The video dimensions are unavailable.")
    duration = _number(probe["file"].get("durationSeconds"))
    global_style = data.get("style") if isinstance(data.get("style"), dict) else {}
    canvas_height = min(video_height, max(120, int(video_height * 0.28)))
    scale = video_height / 1080
    vertical_position = global_style.get("verticalPosition")
    margin = max(0, int(_number(global_style.get("marginVertical"), 60) * scale))
    if vertical_position == "top":
        overlay_y = margin
    elif vertical_position == "center":
        overlay_y = max(0, (video_height - canvas_height) // 2)
    else:
        overlay_y = max(0, video_height - canvas_height - margin)

    singers = [item for item in data.get("singers", []) if isinstance(item, dict)]
    if not singers:
        singers = [{"id": "lead", "baseColorHex": "#E2E9E9", "wipeColorHex": "#35C7C3"}]
    singer_by_id = {str(singer.get("id")): singer for singer in singers}
    units_by_line: dict[str, list[dict[str, Any]]] = {}
    for unit in data.get("units", []):
        if isinstance(unit, dict) and isinstance(unit.get("lineID"), str):
            units_by_line.setdefault(unit["lineID"], []).append(unit)

    lines: list[tuple[dict[str, Any], float, float]] = []
    for line in data.get("lines", []):
        if not isinstance(line, dict):
            continue
        start, end = _boundary(line)
        if start is not None and end is not None and end > start:
            lines.append((line, start, end))
    lines.sort(key=lambda value: value[1])
    if not lines:
        raise SVGOverlayError("no_timed_lines", "At least one timed karaoke line is required for video rendering.")

    assets = temporary_path / "svg-overlay"
    assets.mkdir()
    transparent_svg = assets / "transparent.svg"
    transparent_tga = assets / "transparent.tga"
    transparent_svg.write_text(
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{width}" height="{canvas_height}" '
        f'viewBox="0 0 {width} {canvas_height}"></svg>',
        encoding="utf-8",
    )
    run_child([sips, "-s", "format", "tga", str(transparent_svg), "--out", str(transparent_tga)], source)

    clips: list[Path] = []
    cursor = 0.0
    fps = 30

    def encode_still(image: Path, clip_duration: float, output: Path) -> None:
        frames = max(1, math.ceil(clip_duration * fps - 1e-9))
        run_child(
            [
                ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error",
                "-loop", "1", "-framerate", str(fps), "-i", str(image),
                "-frames:v", str(frames), "-an", "-c:v", "qtrle", "-pix_fmt", "argb",
                "-video_track_timescale", str(fps), "-y", str(output),
            ],
            source,
        )

    for index, (line, raw_start, raw_end) in enumerate(lines):
        start = max(cursor, raw_start)
        end = max(start, raw_end)
        if start > cursor + 1 / fps:
            gap = assets / f"gap-{index:04d}.mov"
            encode_still(transparent_tga, start - cursor, gap)
            clips.append(gap)
        if end <= start:
            continue
        units = units_by_line.get(str(line.get("id")), [])
        singer = singer_by_id.get(str(line.get("singerID"))) or singers[0]
        unsung_svg = assets / f"line-{index:04d}-unsung.svg"
        sung_svg = assets / f"line-{index:04d}-sung.svg"
        unsung_tga = assets / f"line-{index:04d}-unsung.tga"
        sung_tga = assets / f"line-{index:04d}-sung.tga"
        _write_line_svg(
            unsung_svg, width=width, height=canvas_height, line=line, units=units,
            singer=singer, global_style=global_style, state_key="unsungStyle", scale=scale,
        )
        _write_line_svg(
            sung_svg, width=width, height=canvas_height, line=line, units=units,
            singer=singer, global_style=global_style, state_key="sungStyle", scale=scale,
        )
        run_child([sips, "-s", "format", "tga", str(unsung_svg), "--out", str(unsung_tga)], source)
        run_child([sips, "-s", "format", "tga", str(sung_svg), "--out", str(sung_tga)], source)
        left_a, right_a = _decode_tga_alpha_bounds(unsung_tga)
        left_b, right_b = _decode_tga_alpha_bounds(sung_tga)
        left = min(left_a, left_b)
        right = max(right_a, right_b)
        progress = _wipe_progress_expression(line, units, raw_start, raw_end)
        wipe_x = f"{left}+{max(1, right - left)}*({progress})"
        blend = f"if(lte(X,{wipe_x}),B,A)"
        frames = max(1, math.ceil((end - start) * fps - 1e-9))
        clip = assets / f"line-{index:04d}.mov"
        run_child(
            [
                ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error",
                "-loop", "1", "-framerate", str(fps), "-i", str(unsung_tga),
                "-loop", "1", "-framerate", str(fps), "-i", str(sung_tga),
                "-filter_complex", f"[0:v][1:v]blend=all_expr='{blend}',format=argb[v]",
                "-map", "[v]", "-frames:v", str(frames), "-an", "-c:v", "qtrle",
                "-pix_fmt", "argb", "-video_track_timescale", str(fps), "-y", str(clip),
            ],
            source,
        )
        clips.append(clip)
        cursor = end

    if not clips:
        raise SVGOverlayError("no_renderable_lines", "No karaoke line could be rendered.")
    concat_file = assets / "segments.ffconcat"
    concat_file.write_text(
        "ffconcat version 1.0\n" + "".join(f"file '{_concat_path(clip)}'\n" for clip in clips),
        encoding="utf-8",
    )
    overlay_video = assets / "overlay.mov"
    run_child(
        [
            ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error",
            "-f", "concat", "-safe", "0", "-i", str(concat_file),
            "-map", "0:v:0", "-c", "copy", "-y", str(overlay_video),
        ],
        source,
    )
    run_child(
        [
            ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error",
            "-i", str(media_path), "-i", str(overlay_video),
            "-filter_complex",
            f"[0:v:0][1:v:0]overlay=x=0:y={overlay_y}:eof_action=pass:repeatlast=0:format=auto[v]",
            "-map", "[v]", "-map", "0:a?", "-map_metadata", "0", "-map_chapters", "0",
            "-c:v", "libx264", "-preset", "medium", "-crf", "18", "-pix_fmt", "yuv420p",
            "-c:a", "aac", "-b:a", "192k", "-movflags", "+faststart", "-y",
            str(temporary_output),
        ],
        source,
    )
    return {"renderer": "svg-overlay", "audioMode": "transcoded", "duration": f"{duration:g}"}
