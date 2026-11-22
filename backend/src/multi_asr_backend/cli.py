"""Public, scriptable Multi-ASR CLI. Importing or asking for help loads no models."""

from __future__ import annotations

import argparse
import json
import signal
import sys
from collections.abc import Callable, Sequence
from pathlib import Path
from typing import Any

from . import PROTOCOL_VERSION
from .project_commands import ProjectError, apply_patch, create_project, export_project, import_text, inspect_project, normalize_project, read_json, write_project

ALIASES = {
    ("doctor",): "doctor",
    ("transcribe",): "transcription.start",
    ("align",): "alignment.start",
    ("export",): "export.write",
    ("waveform",): "waveform.extract",
    ("models", "list"): "model.list",
    ("models", "download"): "model.download",
    ("models", "delete"): "model.delete",
    ("media", "probe"): "file.probe",
    ("media", "prepare-playback"): "media.prepare-playback",
    ("karaoke", "export"): "karaoke.export",
    ("karaoke", "render"): "karaoke.render",
    ("recording", "convert"): "recording.convert",
    ("realtime", "start"): "realtime.start",
}


class CLIArgumentError(ValueError):
    pass


class CLICancelled(BaseException):
    pass


class Parser(argparse.ArgumentParser):
    def error(self, message: str) -> None:
        raise CLIArgumentError(message)


def write_event(value: dict[str, Any]) -> None:
    print(json.dumps(value, ensure_ascii=False, separators=(",", ":"), allow_nan=False), flush=True)


def build_project_parser() -> argparse.ArgumentParser:
    parser = Parser(prog="multi-asr project", description="Inspect and edit original-file v1/v2/v3 projects without a model. JSON input '-' reads stdin; writes require --output and refuse existing files unless --overwrite.")
    subparsers = parser.add_subparsers(dest="project_command", required=True)
    inspect = subparsers.add_parser("inspect", help="Validate a project and print its summary")
    inspect.add_argument("input")
    inspect.add_argument("--full", action="store_true", help="Include normalized full project JSON")
    create = subparsers.add_parser("create", help="Create a v3 project, optionally from complete project or legacy transcript JSON")
    create.add_argument("--input", help="JSON file, or '-' for stdin")
    create.add_argument("--media", default="", help="Media reference only; does not decode, copy or probe the file")
    create.add_argument("--duration", type=float)
    create.add_argument("--language", default="und")
    edit = subparsers.add_parser("edit", help="Apply JSON Patch atomically; array paths support @id, e.g. /paragraphs/@p1/text")
    edit.add_argument("input")
    edit.add_argument("--patch", required=True, help="JSON Patch array file, or '-' for stdin; supports add/remove/replace/test/move/copy")
    importer = subparsers.add_parser("import-text", help="Import transcript or karaoke text into a project")
    importer.add_argument("input", help="Existing project file")
    importer.add_argument("text", help="Text/JSON file, or '-' for stdin")
    importer.add_argument("--format", default="auto", choices=("auto", "txt", "txt_timed", "tsv", "json", "srt", "vtt", "lrc", "ass", "ssa", "karaoke-json"))
    importer.add_argument("--target", choices=("transcript", "karaoke"), default="transcript")
    exporter = subparsers.add_parser("export", help="Export current project text, timestamps, subtitles or karaoke")
    exporter.add_argument("input")
    exporter.add_argument("--format", default="project", choices=("project", "all", "txt", "txt_timed", "tsv", "json", "srt", "vtt", "ass", "lrc", "karaoke-json"))
    exporter.add_argument("--timeline", choices=("source", "selection"), default="source")
    for command in (create, edit, importer, exporter):
        command.add_argument("--output", required=True)
        command.add_argument("--overwrite", action="store_true")
    return parser


def build_parser() -> argparse.ArgumentParser:
    parser = Parser(prog="multi-asr", description="Local Multi-ASR commands. Successful commands emit JSONL; exit codes: 0 success, 1 batch file failure, 2 input/runtime error, 130 cancellation. Model downloads only occur for an explicit models download command.", epilog="Use <command> --help for options, or backend <protocol-command> for the complete backend interface. --dry-run may appear before or after the command and never runs it.")
    parser.add_argument("--dry-run", action="store_true", help="Print a parsed plan without executing or writing")
    subparsers = parser.add_subparsers(dest="command")
    summaries = {"doctor": "Check runtime without loading a model", "transcribe": "Transcribe a media selection using a downloaded model", "batch": "Transcribe a directory of MP3 files with resumable outputs", "align": "Align confirmed text using the local aligner", "export": "Export backend transcript JSON", "waveform": "Extract media waveform", "models": "list / download / delete catalog models", "media": "probe / prepare-playback", "karaoke": "export / render subtitles and video", "recording": "convert archived recordings", "realtime": "start streaming session; audio.append and controls arrive as JSONL on stdin", "project": "inspect / create / import-text / export / edit original-file projects", "backend": "Forward a public backend protocol command unchanged"}
    for command, help_text in summaries.items():
        subparsers.add_parser(command, help=help_text, add_help=False)
    return parser


def backend_arguments(arguments: list[str]) -> list[str]:
    if arguments and arguments[0] == "backend":
        if len(arguments) < 2:
            raise CLIArgumentError("backend requires a public protocol command.")
        if arguments[1].startswith("_"):
            raise CLIArgumentError("Private worker commands are not part of the public CLI.")
        return arguments[1:]
    for count in (2, 1):
        prefix = tuple(arguments[:count])
        if prefix in ALIASES:
            return [ALIASES[prefix], *arguments[count:]]
    raise CLIArgumentError("Unknown command. Use multi-asr --help for the command menu.")


def _project_command(args: argparse.Namespace) -> dict[str, Any]:
    if args.project_command == "create":
        project = normalize_project(read_json(args.input)) if args.input else create_project(media=args.media, language=args.language, duration=args.duration)
        return write_project(project, args.output, overwrite=args.overwrite)
    if args.input == "-" and ((args.project_command == "edit" and args.patch == "-") or (args.project_command == "import-text" and args.text == "-")):
        raise CLIArgumentError("Project and patch/text cannot both read stdin.")
    project = normalize_project(read_json(args.input))
    if args.project_command == "inspect":
        return inspect_project(project, include_project=args.full)
    if args.project_command == "edit":
        if args.input == "-" and args.patch == "-":
            raise CLIArgumentError("Project and patch cannot both read stdin.")
        project = apply_patch(project, read_json(args.patch))
    elif args.project_command == "import-text":
        if args.input == "-" and args.text == "-":
            raise CLIArgumentError("Project and text cannot both read stdin.")
        text = sys.stdin.read() if args.text == "-" else Path(args.text).expanduser().read_text(encoding="utf-8-sig")
        file_format = Path(args.text).suffix.lower().lstrip(".") if args.format == "auto" else args.format
        if not file_format:
            raise CLIArgumentError("Use --format when importing text from stdin.")
        project = import_text(project, text, file_format, target=args.target)
    elif args.project_command == "export":
        return export_project(project, output=args.output, export_format=args.format, timeline=args.timeline, overwrite=args.overwrite)
    return write_project(project, args.output, overwrite=args.overwrite)


def main(argv: Sequence[str] | None = None, *, dispatcher: Callable[[Sequence[str]], int] | None = None) -> int:
    arguments = list(sys.argv[1:] if argv is None else argv)
    dry_run = "--dry-run" in arguments
    arguments = [argument for argument in arguments if argument != "--dry-run"]
    previous_handler = signal.getsignal(signal.SIGTERM)
    installed_handler = False

    def cancel(_signum: int, _frame: Any) -> None:
        raise CLICancelled()

    try:
        if not arguments or arguments[0] in {"--help", "-h"}:
            build_parser().print_help()
            return 0
        if arguments[0] == "batch":
            from . import batch

            parser = Parser(
                prog="multi-asr batch",
                description="Transcribe complete MP3 files using a downloaded local model.",
                epilog="JSONL reports each file and the batch summary. Exit 1 if any file failed, 2 for a batch setup error, or 130 after cancellation.",
            )
            batch.add_arguments(parser)
            return batch.run(parser.parse_args(arguments[1:]), dry_run=dry_run, emit=write_event)
        if arguments[0] == "project":
            args = build_project_parser().parse_args(arguments[1:])
            if dry_run:
                write_event({"protocolVersion": PROTOCOL_VERSION, "event": "cli.plan", "dryRun": True, "command": "project", "arguments": vars(args), "executesModel": False, "writes": False})
                return 0
            signal.signal(signal.SIGTERM, cancel)
            installed_handler = True
            write_event(_project_command(args))
            return 0
        if ((len(arguments) == 1) or (len(arguments) == 2 and arguments[1] in {"--help", "-h"})) and arguments[0] in {"models", "media", "karaoke", "recording", "realtime"}:
            group = arguments[0]
            print("Usage: multi-asr " + group + " <subcommand> [options]\n\nSubcommands:\n" + "\n".join("  " + alias[1] for alias in ALIASES if len(alias) == 2 and alias[0] == group))
            return 0
        translated = backend_arguments(arguments)
        from . import __main__ as backend
        # The authoritative parser validates dry-run plans without calling a command.
        backend.build_parser().parse_args(translated)
        if dry_run:
            write_event({"protocolVersion": PROTOCOL_VERSION, "event": "cli.plan", "dryRun": True, "command": translated[0], "arguments": translated[1:], "executesModel": False, "writes": False})
            return 0
        signal.signal(signal.SIGTERM, cancel)
        installed_handler = True
        return (dispatcher or backend.main)(translated)
    except SystemExit as exit_status:
        code = int(exit_status.code or 0)
        if code:
            write_event({"protocolVersion": PROTOCOL_VERSION, "event": "cli.error", "error": {"code": "invalid_arguments", "message": "Invalid command arguments; use --help for options."}})
        return code
    except (CLICancelled, KeyboardInterrupt):
        write_event({"protocolVersion": PROTOCOL_VERSION, "event": "cli.canceled", "reason": "user"})
        return 130
    except (ProjectError, CLIArgumentError, OSError, ValueError, KeyError, TypeError, IndexError, OverflowError, RuntimeError) as error:
        write_event({"protocolVersion": PROTOCOL_VERSION, "event": "cli.error", "error": {"code": getattr(error, "code", "invalid_input"), "message": str(error)}})
        return 2
    finally:
        if installed_handler:
            signal.signal(signal.SIGTERM, previous_handler)


if __name__ == "__main__":
    raise SystemExit(main())
