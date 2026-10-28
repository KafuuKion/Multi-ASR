"""Model-free project editing, validation, import and export for the public CLI."""

from __future__ import annotations

import copy
import json
import math
import os
import re
import sys
import tempfile
import unicodedata
import uuid
from pathlib import Path
from typing import Any

from . import PROTOCOL_VERSION
from .output_transactions import publish_file

FORMAT = "multi-asr-project"
TIMING_STATES = {"aligned", "manual", "stale", "unresolved"}


class ProjectError(ValueError):
    def __init__(self, message: str, code: str = "invalid_project") -> None:
        super().__init__(message)
        self.code = code


def _reject_constant(value: str) -> None:
    raise ProjectError(f"Non-finite JSON number: {value}")


def read_json(path: str | Path) -> Any:
    content = sys.stdin.read() if str(path) == "-" else Path(path).expanduser().read_text(encoding="utf-8-sig")
    return json.loads(content, parse_constant=_reject_constant)


def _number(value: Any, label: str, *, optional: bool = True) -> float | None:
    if value is None and optional:
        return None
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        raise ProjectError(f"{label} must be a finite non-negative number.")
    try:
        number = float(value)
    except (OverflowError, ValueError) as error:
        raise ProjectError(f"{label} must be a finite non-negative number.") from error
    if not math.isfinite(number * 1000) or number < 0:
        raise ProjectError(f"{label} must be a finite non-negative number.")
    return number


def _boundary(item: dict[str, Any], label: str) -> tuple[float | None, float | None]:
    boundary = item.get("boundary")
    if not isinstance(boundary, dict) or not isinstance(boundary.get("state"), str) or boundary.get("state") not in TIMING_STATES:
        raise ProjectError(f"{label}.boundary must include a valid timing state.")
    start = _number(boundary.get("startSeconds"), f"{label}.startSeconds")
    end = _number(boundary.get("endSeconds"), f"{label}.endSeconds")
    if start is not None and end is not None and end < start:
        raise ProjectError(f"{label} times must be ordered.")
    if (start is None or end is None) and boundary["state"] != "unresolved":
        raise ProjectError(f"{label} with missing times must be unresolved.")
    return start, end


def _collection(value: Any, label: str, *, text: bool = True) -> dict[str, dict[str, Any]]:
    if not isinstance(value, list):
        raise ProjectError(f"{label} must be an array.")
    indexed: dict[str, dict[str, Any]] = {}
    for item in value:
        if not isinstance(item, dict) or not isinstance(item.get("id"), str) or not item["id"]:
            raise ProjectError(f"Every {label} item must have a non-empty string id.")
        if item["id"] in indexed:
            raise ProjectError(f"Duplicate id in {label}: {item['id']}")
        if text and not isinstance(item.get("text"), str):
            raise ProjectError(f"{label}/{item['id']}.text must be a string.")
        indexed[item["id"]] = item
    return indexed


def _ordered(items: list[dict[str, Any]], label: str, owner: str | None = None) -> None:
    previous: dict[Any, float] = {}
    for item in items:
        start, _ = _boundary(item, f"{label}/{item['id']}")
        if start is not None:
            key = item.get(owner) if owner else None
            if start < previous.get(key, -1):
                raise ProjectError(f"{label} must be ordered by start time within each owner.")
            previous[key] = start


def _contained(child: dict[str, Any], parent: dict[str, Any], label: str) -> None:
    start, end = _boundary(child, label)
    lower, upper = _boundary(parent, "parent")
    if (start is not None and lower is not None and start < lower - 1e-6) or (end is not None and upper is not None and end > upper + 1e-6):
        raise ProjectError(f"{label} time must stay within its parent.")


def _legacy_boundary(item: dict[str, Any], *, offset: float = 0.0) -> dict[str, Any]:
    start = _number(item.get("startSeconds"), "legacy.startSeconds")
    end = _number(item.get("endSeconds"), "legacy.endSeconds")
    start = _number(start + offset, "legacy restored startSeconds") if start is not None else None
    end = _number(end + offset, "legacy restored endSeconds") if end is not None else None
    return {"startSeconds": start, "endSeconds": end, "state": "aligned" if start is not None and end is not None else "unresolved"}


def _legacy_items(value: Any, name: str) -> list[dict[str, Any]]:
    if value is None:
        return []
    if not isinstance(value, list):
        raise ProjectError(f"Legacy {name} must be an array.")
    if any(not isinstance(item, dict) or not isinstance(item.get("text"), str) for item in value):
        raise ProjectError(f"Legacy {name} items must be objects with string text.")
    if any(item.get("id") is not None and not isinstance(item["id"], str) for item in value):
        raise ProjectError(f"Legacy {name} ids must be strings or null.")
    return value


def normalize_project(value: Any) -> dict[str, Any]:
    if not isinstance(value, dict):
        raise ProjectError("Project JSON must be an object.")
    project = copy.deepcopy(value)
    if project.get("format") != FORMAT:
        if "format" in project or not isinstance(project.get("sourcePath"), str):
            raise ProjectError("Expected multi-asr-project v1/v2/v3 or a legacy sourcePath transcript.")
        source = project["sourcePath"]
        input_timeline = project.get("timeline")
        if input_timeline not in (None, "source", "selection"):
            raise ProjectError("Legacy transcript timeline must be source or selection.")
        offset = _number(project.get("selectionStartSeconds"), "selectionStartSeconds", optional=False) if input_timeline == "selection" else 0.0
        paragraphs = [dict(id=item.get("id") or str(uuid.uuid4()), text=item["text"], language=item.get("language", project.get("language", "und")), boundary=_legacy_boundary(item, offset=offset)) for item in _legacy_items(project.get("segments"), "segments")]
        words = [dict(id=item.get("id") or str(uuid.uuid4()), text=item["text"], boundary=_legacy_boundary(item, offset=offset)) for item in _legacy_items(project.get("words"), "words")]
        for word in words:
            start = word["boundary"]["startSeconds"]
            parent = next((p for p in paragraphs if start is not None and p["boundary"]["startSeconds"] is not None and p["boundary"]["endSeconds"] is not None and p["boundary"]["startSeconds"] <= start <= p["boundary"]["endSeconds"]), None)
            word["paragraphID"] = parent["id"] if parent else None
            word["sentenceID"] = None
        project = {"format": FORMAT, "version": 3, "id": str(uuid.uuid4()), "timeline": "original-file", "media": {"path": source, "displayName": Path(source).name, "audioStreamIndex": project.get("audioStreamIndex")}, "language": project.get("language", "und"), "selection": {"startSeconds": project.get("selectionStartSeconds"), "endSeconds": project.get("selectionEndSeconds")}, "paragraphs": paragraphs, "sentences": [], "words": words}
    if type(project.get("version")) is not int or project.get("version") not in (1, 2, 3):
        raise ProjectError("Only project versions 1, 2 and 3 are supported.")
    if project.get("timeline") != "original-file":
        raise ProjectError("Project timestamps must use the original-file timeline.")
    project["version"] = 3
    project.setdefault("sentences", [])
    project.setdefault("words", [])
    if project["words"] is None:
        project["words"] = []
    validate_project(project)
    return project


def validate_project(project: dict[str, Any]) -> None:
    if not isinstance(project.get("id"), str) or not project["id"]:
        raise ProjectError("Project id must be a non-empty string.")
    if not isinstance(project.get("language"), str):
        raise ProjectError("Project language must be a string.")
    media, selection = project.get("media"), project.get("selection")
    if not isinstance(media, dict) or not isinstance(media.get("path"), str) or not isinstance(media.get("displayName"), str):
        raise ProjectError("media must contain string path and displayName.")
    duration = _number(media.get("durationSeconds"), "media.durationSeconds")
    if media.get("fileIdentifier") is not None and not isinstance(media["fileIdentifier"], str):
        raise ProjectError("media.fileIdentifier must be a string or null.")
    audio_stream_index = media.get("audioStreamIndex")
    if audio_stream_index is not None and (type(audio_stream_index) is not int or not 0 <= audio_stream_index < 2 ** 63):
        raise ProjectError("media.audioStreamIndex must be a non-negative integer, not a boolean.")
    if not isinstance(selection, dict):
        raise ProjectError("selection must be an object.")
    start = _number(selection.get("startSeconds"), "selection.startSeconds")
    end = _number(selection.get("endSeconds"), "selection.endSeconds")
    if start is not None and end is not None and end < start:
        raise ProjectError("Selection end cannot precede its start.")
    if duration is not None and any(t is not None and t > duration + 1e-6 for t in (start, end)):
        raise ProjectError("Selection cannot exceed media duration.")
    paragraphs = _collection(project.get("paragraphs"), "paragraphs")
    sentences = _collection(project.get("sentences"), "sentences")
    words = _collection(project.get("words"), "words")
    _ordered(list(paragraphs.values()), "paragraphs")
    _ordered(list(sentences.values()), "sentences", "paragraphID")
    _ordered(list(words.values()), "words", "paragraphID")
    for sentence in sentences.values():
        if sentence.get("paragraphID") not in paragraphs:
            raise ProjectError(f"Unknown paragraph for sentence {sentence['id']}.")
        _contained(sentence, paragraphs[sentence["paragraphID"]], f"sentence/{sentence['id']}")
    for word in words.values():
        parent_id, sentence_id = word.get("paragraphID"), word.get("sentenceID")
        if parent_id is not None:
            if parent_id not in paragraphs:
                raise ProjectError(f"Unknown paragraph for word {word['id']}.")
            _contained(word, paragraphs[parent_id], f"word/{word['id']}")
        if sentence_id is not None:
            if sentence_id not in sentences or (parent_id is not None and sentences[sentence_id]["paragraphID"] != parent_id):
                raise ProjectError(f"Invalid sentence ownership for word {word['id']}.")
            _contained(word, sentences[sentence_id], f"word/{word['id']}")
    for label, items in (("paragraphs", paragraphs), ("sentences", sentences), ("words", words)):
        for item in items.values():
            if label != "words" and not isinstance(item.get("language"), str):
                raise ProjectError(f"{label}/{item['id']}.language must be a string.")
            _, item_end = _boundary(item, label)
            if duration is not None and item_end is not None and item_end > duration + 1e-6:
                raise ProjectError(f"{label}/{item['id']} exceeds media duration.")
    if project.get("karaoke") is not None:
        validate_karaoke(project["karaoke"], duration)
    try:
        json.dumps(project, allow_nan=False)
    except (ValueError, TypeError) as error:
        raise ProjectError(str(error)) from error


def validate_karaoke(karaoke: Any, duration: float | None = None) -> None:
    if not isinstance(karaoke, dict):
        raise ProjectError("karaoke must be an object.")
    lines = _collection(karaoke.get("lines"), "karaoke.lines")
    units = _collection(karaoke.get("units"), "karaoke.units")
    singers = _collection(karaoke.get("singers"), "karaoke.singers", text=False)
    _ordered(list(lines.values()), "karaoke.lines")
    _ordered(list(units.values()), "karaoke.units", "lineID")
    for line in lines.values():
        if not isinstance(line.get("language"), str):
            raise ProjectError("Karaoke line language must be a string.")
        if line.get("singerID") not in singers:
            raise ProjectError(f"Unknown singer for karaoke line {line['id']}.")
        _, end = _boundary(line, "karaoke.line")
        if duration is not None and end is not None and end > duration + 1e-6:
            raise ProjectError("Karaoke line exceeds media duration.")
    for unit in units.values():
        if unit.get("lineID") not in lines or not isinstance(unit.get("level"), str) or unit.get("level") not in {"word", "syllable"}:
            raise ProjectError(f"Invalid line ownership or level for unit {unit['id']}.")
        if not isinstance(unit.get("ruby"), str) or not isinstance(unit.get("romanization"), str):
            raise ProjectError("Karaoke unit ruby and romanization must be strings.")
        _contained(unit, lines[unit["lineID"]], f"unit/{unit['id']}")
    for singer in singers.values():
        if not isinstance(singer.get("name"), str):
            raise ProjectError("Singer name must be a string.")
        for field in ("baseColorHex", "wipeColorHex", "accentColorHex"):
            if singer.get(field) is not None:
                _style_string(singer[field], f"singer.{field}")
        if singer.get("automaticallyDerivesPalette") is not None and type(singer["automaticallyDerivesPalette"]) is not bool:
            raise ProjectError("Singer automaticallyDerivesPalette must be a boolean.")
        for field in ("unsungStyle", "sungStyle"):
            if singer.get(field) is not None:
                _validate_visual_state(singer[field], f"singer.{field}")
    if not isinstance(karaoke.get("style"), dict) or not isinstance(karaoke.get("preview"), dict):
        raise ProjectError("Karaoke style and preview must be objects.")
    style = karaoke["style"]
    _style_string(style.get("fontName"), "style.fontName")
    for field in ("fontSize", "outlineWidth", "shadowDepth"):
        _style_numeric(style.get(field), f"style.{field}")
    if type(style.get("isBold")) is not bool:
        raise ProjectError("style.isBold must be a boolean.")
    if not isinstance(style.get("verticalPosition"), str) or style.get("verticalPosition") not in {"top", "center", "bottom"}:
        raise ProjectError("style.verticalPosition must be top, center or bottom.")
    if type(style.get("marginVertical")) is not int or not -(2 ** 63) <= style["marginVertical"] < 2 ** 63:
        raise ProjectError("style.marginVertical must be a signed 64-bit integer.")
    for field in ("showsRuby", "showsRomanization", "showsSafeArea"):
        if type(karaoke["preview"].get(field)) is not bool:
            raise ProjectError(f"preview.{field} must be a boolean.")
    # Reject non-finite values anywhere, including advanced style and gradient data.
    try:
        json.dumps(karaoke, allow_nan=False)
    except (ValueError, TypeError) as error:
        raise ProjectError(str(error)) from error


def _style_string(value: Any, label: str) -> None:
    if not isinstance(value, str):
        raise ProjectError(f"{label} must be a string.")


def _style_numeric(value: Any, label: str) -> None:
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value):
        raise ProjectError(f"{label} must be a finite number.")


def _validate_paint(paint: Any, label: str) -> None:
    if not isinstance(paint, dict) or not isinstance(paint.get("kind"), str) or paint.get("kind") not in {"solid", "linearGradient"}:
        raise ProjectError(f"{label}.kind must be solid or linearGradient.")
    _style_string(paint.get("solidColorHex"), f"{label}.solidColorHex")
    _style_numeric(paint.get("angleDegrees"), f"{label}.angleDegrees")
    if not isinstance(paint.get("gradientStops"), list):
        raise ProjectError(f"{label}.gradientStops must be an array.")
    for stop in paint["gradientStops"]:
        if not isinstance(stop, dict):
            raise ProjectError(f"{label}.gradientStops items must be objects.")
        _style_string(stop.get("colorHex"), f"{label}.gradientStops.colorHex")
        _style_numeric(stop.get("location"), f"{label}.gradientStops.location")


def _validate_visual_state(state: Any, label: str) -> None:
    if not isinstance(state, dict):
        raise ProjectError(f"{label} must be an object.")
    _validate_paint(state.get("fill"), f"{label}.fill")
    outline, shadow = state.get("outline"), state.get("shadow")
    if not isinstance(outline, dict) or not isinstance(shadow, dict):
        raise ProjectError(f"{label}.outline and shadow must be objects.")
    _style_numeric(outline.get("width"), f"{label}.outline.width")
    _validate_paint(outline.get("paint"), f"{label}.outline.paint")
    for field in ("distance", "angleDegrees", "blurRadius", "gamma"):
        _style_numeric(shadow.get(field), f"{label}.shadow.{field}")
    _validate_paint(shadow.get("paint"), f"{label}.shadow.paint")


def atomic_write(path: str | Path, payload: bytes, *, overwrite: bool = False) -> Path:
    target = Path(path).expanduser().absolute()
    target.parent.mkdir(parents=True, exist_ok=True)
    if target.exists() and (not overwrite or target.is_dir()):
        raise ProjectError(f"Output already exists: {target}", "output_exists")
    descriptor, temporary = tempfile.mkstemp(prefix=".multi-asr-", suffix=".tmp", dir=target.parent)
    try:
        with os.fdopen(descriptor, "wb") as stream:
            stream.write(payload)
            stream.flush()
            os.fsync(stream.fileno())
        try:
            publish_file(temporary, target, overwrite=overwrite)
        except FileExistsError as error:
            raise ProjectError(f"Output already exists: {target}", "output_exists") from error
        return target
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def write_project(project: dict[str, Any], output: str | Path, *, overwrite: bool = False) -> dict[str, Any]:
    project = normalize_project(project)
    target = atomic_write(output, (json.dumps(project, ensure_ascii=False, indent=2, allow_nan=False) + "\n").encode("utf-8"), overwrite=overwrite)
    return {"protocolVersion": PROTOCOL_VERSION, "event": "project.result", "path": str(target), "projectID": project["id"], "version": project["version"]}


def create_project(*, media: str = "", language: str = "und", duration: float | None = None) -> dict[str, Any]:
    return normalize_project({"format": FORMAT, "version": 3, "id": str(uuid.uuid4()), "timeline": "original-file", "media": {"path": media, "displayName": Path(media).name if media else "未关联媒体", "durationSeconds": duration}, "language": language, "selection": {"startSeconds": 0, "endSeconds": duration}, "paragraphs": [], "sentences": [], "words": []})


def inspect_project(project: dict[str, Any], *, include_project: bool = False) -> dict[str, Any]:
    result = {"protocolVersion": PROTOCOL_VERSION, "event": "project.inspect.result", "projectID": project["id"], "version": project["version"], "timeline": project["timeline"], "media": project["media"], "selection": project["selection"], "counts": {name: len(project[name]) for name in ("paragraphs", "sentences", "words")}, "karaokeLines": len((project.get("karaoke") or {}).get("lines", []))}
    if include_project:
        result["project"] = project
    return result


def _pointer(path: str) -> list[str]:
    if not isinstance(path, str) or (path and not path.startswith("/")) or re.search(r"~(?![01])", path):
        raise ProjectError("Patch paths must be JSON Pointers; list items may use @id instead of an index.", "invalid_patch")
    return [part.replace("~1", "/").replace("~0", "~") for part in path.split("/")[1:]] if path else []


def _key(container: Any, token: str, *, inserting: bool = False) -> str | int:
    if isinstance(container, dict):
        return token
    if not isinstance(container, list):
        raise ProjectError("Patch path traverses a scalar.", "invalid_patch")
    if token.startswith("@"):
        matches = [i for i, item in enumerate(container) if isinstance(item, dict) and item.get("id") == token[1:]]
        if len(matches) != 1:
            raise ProjectError(f"Patch id not found or ambiguous: {token[1:]}", "invalid_patch")
        return matches[0]
    if inserting and token == "-":
        return len(container)
    if not token.isdigit() or (len(token) > 1 and token.startswith("0")):
        raise ProjectError(f"Invalid array index: {token}", "invalid_patch")
    index = int(token)
    if index >= len(container) + int(inserting):
        raise ProjectError("Patch array index is out of range.", "invalid_patch")
    return index


def _location(document: Any, path: str, *, inserting: bool = False) -> tuple[Any, str | int]:
    tokens = _pointer(path)
    if not tokens:
        raise ProjectError("Patch must target a project field, not replace the root.", "invalid_patch")
    container = document
    for token in tokens[:-1]:
        container = container[_key(container, token)]
    return container, _key(container, tokens[-1], inserting=inserting)


def _canonical_utf16_map(text: str) -> tuple[str, list[tuple[int, int]]]:
    """Canonical characters mapped back to NSString-compatible UTF-16 ranges."""
    characters: list[tuple[str, int, int]] = []
    cluster: list[tuple[str, int, int]] = []
    offset = 0
    for scalar in text:
        end = offset + len(scalar.encode("utf-16-le")) // 2
        for decomposed in unicodedata.normalize("NFD", scalar):
            if unicodedata.combining(decomposed) == 0 and cluster:
                characters.extend(sorted(cluster, key=lambda item: unicodedata.combining(item[0])))
                cluster = []
            cluster.append((decomposed, offset, end))
        offset = end
    characters.extend(sorted(cluster, key=lambda item: unicodedata.combining(item[0])))
    return "".join(item[0] for item in characters), [(item[1], item[2]) for item in characters]


def _unique_utf16_range(source: str, needle: str) -> tuple[int, int]:
    comparable, positions = _canonical_utf16_map(source)
    query = unicodedata.normalize("NFD", needle)
    matches: set[tuple[int, int]] = set()
    cursor = 0
    while query and (index := comparable.find(query, cursor)) >= 0:
        end = index + len(query)
        selected = positions[index:end]
        lower, upper = min(item[0] for item in selected), max(item[1] for item in selected)
        # A match cannot consume only part of a composed Unicode scalar.
        included = {i for i, span in enumerate(positions) if lower <= span[0] and span[1] <= upper}
        if included == set(range(index, end)):
            matches.add((lower, upper))
            if len(matches) > 1:
                break
        cursor = index + 1
    if len(matches) != 1:
        raise ProjectError("Fine text cannot be located uniquely in its paragraph. Include an explicit paragraph text replacement in the same patch.", "ambiguous_text_range")
    return matches.pop()


def _synchronize_fine_text(before: dict[str, Any], edited: dict[str, Any]) -> None:
    old_paragraphs = {item["id"]: item for item in before["paragraphs"]}
    paragraphs = {item["id"]: item for item in edited["paragraphs"]}
    old_sentences = {item["id"]: item for item in before["sentences"]}
    replacements: dict[str, list[tuple[int, int, str]]] = {}
    for category in ("sentences", "words"):
        old_items = {item["id"]: item for item in before[category]}
        for item in edited[category]:
            previous = old_items.get(item["id"])
            if previous is None or item["text"] == previous["text"]:
                continue
            parent_id = item.get("paragraphID")
            if parent_id is None and item.get("sentenceID") in old_sentences:
                parent_id = old_sentences[item["sentenceID"]]["paragraphID"]
            if parent_id not in paragraphs or parent_id not in old_paragraphs:
                continue
            old_text = old_paragraphs[parent_id]["text"]
            if paragraphs[parent_id]["text"] != old_text:
                # The caller supplied the authoritative paragraph text explicitly.
                continue
            lower, upper = _unique_utf16_range(old_text, previous["text"])
            replacements.setdefault(parent_id, []).append((lower, upper, item["text"]))
    for parent_id, edits in replacements.items():
        edits = sorted(set(edits))
        if any(right[0] < left[1] for left, right in zip(edits, edits[1:])):
            raise ProjectError("Fine text replacements overlap. Include the complete paragraph text in the patch.", "ambiguous_text_range")
        encoded = old_paragraphs[parent_id]["text"].encode("utf-16-le")
        for lower, upper, replacement in reversed(edits):
            encoded = encoded[:lower * 2] + replacement.encode("utf-16-le") + encoded[upper * 2:]
        paragraphs[parent_id]["text"] = encoded.decode("utf-16-le")


def apply_patch(project: dict[str, Any], operations: Any) -> dict[str, Any]:
    if isinstance(operations, dict):
        operations = operations.get("patch")
    if not isinstance(operations, list):
        raise ProjectError("Patch must be an array of JSON Patch operations.", "invalid_patch")
    edited = copy.deepcopy(project)
    for operation in operations:
        if not isinstance(operation, dict) or operation.get("op") not in {"add", "remove", "replace", "test", "move", "copy"}:
            raise ProjectError("Supported patch operations: add/remove/replace/test/move/copy.", "invalid_patch")
        op, path = operation["op"], operation.get("path")
        _pointer(path)
        if op in {"move", "copy"}:
            source_path = operation.get("from")
            if not isinstance(source_path, str) or (op == "move" and path.startswith(source_path + "/")):
                raise ProjectError("Invalid patch source path.", "invalid_patch")
            source, source_key = _location(edited, source_path)
            value = copy.deepcopy(source[source_key])
            if op == "move" and source_path == path:
                continue
            if op == "move":
                del source[source_key]
        elif op in {"add", "replace", "test"}:
            if "value" not in operation:
                raise ProjectError("Patch operation requires value.", "invalid_patch")
            value = copy.deepcopy(operation["value"])
        container, key = _location(edited, path, inserting=op in {"add", "move", "copy"})
        if op == "test":
            if container[key] != value:
                raise ProjectError("Patch test failed; project was not changed.", "patch_test_failed")
        elif op == "remove":
            del container[key]
        elif op == "replace":
            _ = container[key]
            container[key] = value
        elif isinstance(container, list):
            container.insert(key, value)
        else:
            container[key] = value
    edited = normalize_project(edited)
    _synchronize_fine_text(project, edited)
    # Editing paragraph text invalidates the old fine timing only in that paragraph.
    media_changed = any(project["media"].get(key) != edited["media"].get(key) for key in ("path", "audioStreamIndex"))
    if media_changed:
        for item in edited["sentences"] + edited["words"]:
            if item["boundary"]["state"] in {"aligned", "manual"}:
                item["boundary"]["state"] = "stale"
        karaoke = edited.get("karaoke") or {}
        for item in karaoke.get("lines", []) + karaoke.get("units", []):
            if item["boundary"]["state"] in {"aligned", "manual"}:
                item["boundary"]["state"] = "stale"
    before = {item["id"]: item for item in project["paragraphs"]}
    for paragraph in edited.get("paragraphs", []):
        previous = before.get(paragraph.get("id"))
        if previous and previous["text"] != paragraph.get("text"):
            for item in edited.get("sentences", []) + edited.get("words", []):
                if item.get("paragraphID") == paragraph["id"] and item.get("boundary", {}).get("state") in {"aligned", "manual"}:
                    item["boundary"]["state"] = "stale"
    return normalize_project(edited)


def _timestamp(value: str) -> float:
    parts = value.strip().replace(",", ".").split(":")
    if len(parts) not in (2, 3):
        raise ProjectError("Expected mm:ss.xx or hh:mm:ss.xxx timestamp.", "invalid_text")
    numbers = [float(part) for part in parts]
    if any(not math.isfinite(n) or n < 0 for n in numbers) or numbers[-1] >= 60 or (len(parts) == 3 and numbers[-2] >= 60):
        raise ProjectError("Invalid timestamp.", "invalid_text")
    return sum(number * (60 ** index) for index, number in enumerate(reversed(numbers)))


def _text_item(text: str, start: float | None = None, end: float | None = None) -> dict[str, Any]:
    return {"id": str(uuid.uuid4()), "text": text, "language": "und", "boundary": {"startSeconds": start, "endSeconds": end, "state": "aligned" if start is not None and end is not None else "unresolved"}}


def parse_transcript(text: str, file_format: str) -> dict[str, Any]:
    if file_format == "json":
        raw = json.loads(text, parse_constant=_reject_constant)
        if isinstance(raw, dict) and (raw.get("format") == FORMAT or "sourcePath" in raw):
            return normalize_project(raw)
        if not isinstance(raw, dict) or not any(key in raw for key in ("paragraphs", "segments", "sentences", "words", "selection")):
            raise ProjectError("JSON must contain a project, transcript, or partial paragraphs/sentences/words/selection.", "invalid_text")
        payload = copy.deepcopy(raw)
        if "segments" in payload:
            payload["paragraphs"] = payload.pop("segments")
        for key in ("paragraphs", "sentences", "words"):
            if key not in payload:
                continue
            if not isinstance(payload[key], list):
                raise ProjectError(f"{key} must be an array.", "invalid_text")
            for item in payload[key]:
                if not isinstance(item, dict):
                    raise ProjectError(f"{key} items must be objects.", "invalid_text")
                item.setdefault("id", str(uuid.uuid4()))
                if "boundary" not in item:
                    item["boundary"] = _legacy_boundary(item)
                if key != "words":
                    item.setdefault("language", "und")
        if "paragraphs" in payload:
            payload.setdefault("sentences", [])
            payload.setdefault("words", [])
        return payload
    paragraphs, words = [], []
    if file_format == "tsv":
        for index, line in enumerate(text.splitlines()):
            if not line.strip() or (index == 0 and line.lower().startswith("start\tend\t")):
                continue
            fields = line.split("\t", 2)
            if len(fields) != 3:
                raise ProjectError("TSV rows require start, end and text fields.", "invalid_text")
            word = _text_item(fields[2], float(fields[0]), float(fields[1]))
            word.pop("language")
            word.update(paragraphID=None, sentenceID=None)
            words.append(word)
        if not words:
            raise ProjectError("No words found in TSV.", "invalid_text")
        return {"words": words}
    if file_format in {"srt", "vtt"}:
        for block in re.split(r"\n\s*\n", text.replace("\r\n", "\n")):
            lines = block.splitlines()
            timing = next((i for i, line in enumerate(lines) if "-->" in line), None)
            if timing is None:
                continue
            start, end = lines[timing].split("-->", 1)
            body = "\n".join(lines[timing + 1:])
            if body:
                paragraphs.append(_text_item(body, _timestamp(start), _timestamp(end.strip().split()[0])))
    elif file_format in {"txt", "txt_timed"}:
        for line in text.splitlines():
            if not line.strip():
                continue
            match = re.match(r"^\[([^\]]+?)\s*-->\s*([^\]]+?)\]\s*(.*)$", line)
            if match:
                paragraphs.append(_text_item(match[3], _timestamp(match[1]), _timestamp(match[2])))
            elif file_format == "txt_timed":
                raise ProjectError("Timed TXT requires [start --> end] text on each line.", "invalid_text")
            else:
                paragraphs.append(_text_item(line))
    else:
        raise ProjectError("Transcript import supports txt/txt_timed/tsv/json/srt/vtt.", "invalid_text")
    if not paragraphs:
        raise ProjectError("No transcript paragraphs found.", "invalid_text")
    return {"paragraphs": paragraphs, "sentences": [], "words": []}


def import_text(project: dict[str, Any], text: str, file_format: str, *, target: str = "transcript") -> dict[str, Any]:
    updated = copy.deepcopy(project)
    if target == "karaoke":
        updated["karaoke"] = parse_karaoke(text, file_format, existing=updated.get("karaoke"))
    else:
        payload = parse_transcript(text, file_format)
        for name in ("paragraphs", "sentences", "words", "selection"):
            if name in payload:
                updated[name] = payload[name]
        if "paragraphs" not in payload and "words" in payload:
            for word in updated["words"]:
                start = word["boundary"]["startSeconds"]
                if word.get("paragraphID") is None:
                    parent = next((p for p in updated["paragraphs"] if start is not None and p["boundary"]["startSeconds"] is not None and p["boundary"]["endSeconds"] is not None and p["boundary"]["startSeconds"] <= start <= p["boundary"]["endSeconds"]), None)
                    word["paragraphID"] = parent["id"] if parent else None
                word.setdefault("sentenceID", None)
    return normalize_project(updated)


def _empty_karaoke() -> dict[str, Any]:
    return {"lines": [], "units": [], "singers": [{"id": "lead", "name": "主唱", "baseColorHex": "#E2E9E9", "wipeColorHex": "#35C7C3"}], "style": {"fontName": "Hiragino Sans", "fontSize": 42, "isBold": True, "outlineWidth": 3, "shadowDepth": 1, "verticalPosition": "bottom", "marginVertical": 60}, "preview": {"showsRuby": True, "showsRomanization": False, "showsSafeArea": False}}


def parse_karaoke(text: str, file_format: str, *, existing: dict[str, Any] | None = None) -> dict[str, Any]:
    if file_format in {"json", "karaoke-json"}:
        data = json.loads(text, parse_constant=_reject_constant)
        karaoke = data.get("karaoke") if isinstance(data, dict) and data.get("format") == FORMAT else data
        validate_karaoke(karaoke)
        return karaoke
    karaoke = copy.deepcopy(existing) if existing else _empty_karaoke()
    karaoke["lines"], karaoke["units"] = [], []
    if file_format in {"txt", "txt_timed", "srt", "vtt"}:
        for paragraph in parse_transcript(text, file_format)["paragraphs"]:
            paragraph["singerID"] = karaoke["singers"][0]["id"]
            karaoke["lines"].append(paragraph)
    elif file_format == "lrc":
        rows: list[tuple[float, str]] = []
        for line in text.splitlines():
            stamps = list(re.finditer(r"\[(\d+:\d+(?:\.\d+)?)\]", line))
            for stamp in stamps:
                rows.append((_timestamp(stamp[1]), line[stamps[-1].end():]))
        rows.sort(key=lambda item: item[0])
        for index, (start, body) in enumerate(rows):
            matches = list(re.finditer(r"<(\d+:\d+(?:\.\d+)?)>([^<]*)", body))
            end = rows[index + 1][0] if index + 1 < len(rows) else None
            line = _text_item(re.sub(r"<[^>]+>", "", body), start, end)
            line["singerID"] = karaoke["singers"][0]["id"]
            karaoke["lines"].append(line)
            for position, match in enumerate(matches):
                if not match[2]:
                    continue
                unit = _text_item(match[2], _timestamp(match[1]), _timestamp(matches[position + 1][1]) if position + 1 < len(matches) else end)
                unit.pop("language")
                unit.update(lineID=line["id"], ruby="", romanization="", level="word")
                karaoke["units"].append(unit)
    elif file_format in {"ass", "ssa"}:
        style_ids: dict[str, str] = {}
        first_style = True
        for row in text.splitlines():
            if row.startswith("Style:"):
                values = [value.strip() for value in row.split(":", 1)[1].strip().split(",")]
                if len(values) >= 22:
                    name = values[0]
                    singer_id = str(uuid.uuid4())
                    style_ids[name] = singer_id
                    def color(value: str) -> str:
                        value = value.upper().removeprefix("&H").rstrip("&")[-6:].rjust(6, "0")
                        return "#" + value[4:6] + value[2:4] + value[0:2]
                    karaoke["singers"].append({"id": singer_id, "name": name, "baseColorHex": color(values[4]), "wipeColorHex": color(values[3])})
                    if first_style:
                        defaults = _empty_karaoke()["style"]
                        def number(index: int, default: float, label: str) -> float:
                            try:
                                result = float(values[index])
                            except ValueError:
                                result = default
                            _style_numeric(result, label)
                            return result
                        def integer(index: int, default: int) -> int:
                            try:
                                return int(values[index])
                            except ValueError:
                                return default
                        alignment = integer(18, 2)
                        karaoke["style"] = {"fontName": values[1] or defaults["fontName"], "fontSize": number(2, defaults["fontSize"], "ASS fontSize"), "isBold": integer(7, 0) != 0, "outlineWidth": number(16, defaults["outlineWidth"], "ASS outlineWidth"), "shadowDepth": number(17, defaults["shadowDepth"], "ASS shadowDepth"), "verticalPosition": "top" if alignment >= 7 else "center" if alignment >= 4 else "bottom", "marginVertical": integer(21, defaults["marginVertical"])}
                        first_style = False
        for row in text.splitlines():
            if not row.startswith("Dialogue:"):
                continue
            fields = row.split(":", 1)[1].strip().split(",", 9)
            if len(fields) != 10:
                raise ProjectError("ASS Dialogue requires 10 fields.", "invalid_text")
            start, end = _timestamp(fields[1]), _timestamp(fields[2])
            body = fields[9]
            plain = re.sub(r"\{[^}]*\}", "", body).replace(r"\N", " ")
            line = _text_item(plain, start, end)
            line["singerID"] = style_ids.get(fields[3], karaoke["singers"][0]["id"])
            karaoke["lines"].append(line)
            cursor = start
            for match in re.finditer(r"\{[^}]*\\(?:kf|ko|k|K)(\d+)[^}]*\}([^{}]*)", body):
                next_cursor = min(end, cursor + int(match[1]) / 100)
                unit = _text_item(match[2].replace(r"\N", " "), cursor, next_cursor)
                unit.pop("language")
                unit.update(lineID=line["id"], ruby="", romanization="", level="syllable")
                karaoke["units"].append(unit)
                cursor = next_cursor
    else:
        raise ProjectError("Karaoke import supports txt/lrc/ass/json and timed transcript formats.", "invalid_text")
    if not karaoke["lines"]:
        raise ProjectError("No karaoke lines found.", "invalid_text")
    validate_karaoke(karaoke)
    return karaoke


def export_project(project: dict[str, Any], *, output: str, export_format: str, timeline: str = "source", overwrite: bool = False) -> dict[str, Any]:
    if export_format == "project":
        return write_project(project, output, overwrite=overwrite)
    target = Path(output).expanduser().absolute()
    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".multi-asr-export-", dir=target.parent) as temporary:
        working = Path(temporary)
        if export_format in {"ass", "lrc", "karaoke-json"}:
            from .karaoke import write_karaoke_export
            if project.get("karaoke") is None:
                raise ProjectError("Project contains no karaoke data.", "missing_karaoke")
            input_file = working / "karaoke.json"
            input_file.write_text(json.dumps(project["karaoke"], ensure_ascii=False, allow_nan=False), encoding="utf-8")
            event = write_karaoke_export(input_file, output=working / "output", export_format="json" if export_format == "karaoke-json" else export_format)
            atomic_write(target, (working / "output").read_bytes(), overwrite=overwrite)
            event["files"] = [{"format": export_format, "path": str(target)}]
            event["path"] = str(target)
            return event
        from .exporters import publish_export_payloads, write_exports
        def timed(item: dict[str, Any]) -> dict[str, Any]:
            start, end = _boundary(item, "export")
            if start is None or end is None or item["boundary"]["state"] not in {"aligned", "manual"}:
                raise ProjectError("Timed export requires confirmed paragraph times. Use txt or project to preserve untimed content.", "unresolved_timing")
            return {"text": item["text"], "startSeconds": start, "endSeconds": end}
        words = [timed(item) for item in project["words"] if item["boundary"]["state"] in {"aligned", "manual"}]
        payload = {"sourcePath": project["media"]["path"], "audioStreamIndex": project["media"].get("audioStreamIndex"), "language": project["language"], "text": "\n".join(item["text"] for item in project["paragraphs"]), "selectionStartSeconds": project["selection"].get("startSeconds") or 0, "selectionEndSeconds": project["selection"].get("endSeconds"), "segments": [] if export_format == "txt" else [timed(item) for item in project["paragraphs"]], "words": words}
        input_file = working / ((target.name if export_format == "all" else "transcript") + ".json")
        input_file.write_text(json.dumps(payload, ensure_ascii=False, allow_nan=False), encoding="utf-8")
        event = write_exports(input_file, output=working / "output", export_format=export_format, timeline=timeline)
        if export_format == "all":
            if target.exists() and (not target.is_dir() or not overwrite):
                raise ProjectError(f"Output already exists: {target}", "output_exists")
            target.mkdir(parents=True, exist_ok=True)
        files = []
        payloads = {}
        for item in event["files"]:
            source = Path(item["path"])
            destination = target / source.name if export_format == "all" else target
            payloads[destination] = source.read_bytes()
            files.append({"format": item["format"], "path": str(destination)})
        publish_export_payloads(payloads, overwrite=overwrite, failure_path=target)
        event["files"] = files
        event["excludedWordCount"] = len(project["words"]) - len(words)
        return event
