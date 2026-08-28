"""Command-line entry point for the Multi-ASR subprocess backend."""

from __future__ import annotations

import argparse
import json
import signal
import uuid
from collections.abc import Sequence

from .alignment import AlignmentError, run_alignment
from .diagnostics import build_doctor_result
from .exporters import ExportError, write_exports
from .media_probe import MediaProbeError, build_file_probe_result
from .model_catalog import build_model_list_result
from .model_download import ModelDownloadError, download_model
from .transcription import TranscriptionCancelled, TranscriptionError, run_transcription


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="multi-asr-backend")
    subparsers = parser.add_subparsers(dest="command", required=True)
    subparsers.add_parser("doctor", help="Inspect the local runtime without loading a model")
    subparsers.add_parser("model.list", help="List catalog models and local download state")
    model_download_parser = subparsers.add_parser(
        "model.download",
        help="Download a catalog model at its pinned revision without loading it",
    )
    model_download_parser.add_argument("model_id", help="Stable model ID from model.list")
    transcription_parser = subparsers.add_parser(
        "transcription.start",
        help="Transcribe a selected range with a downloaded local ASR model",
    )
    transcription_parser.add_argument("path", help="Path to a local audio or video file")
    transcription_parser.add_argument(
        "--model-id",
        default="qwen3-asr-0.6b-fp16",
        help="Stable ASR model ID from model.list",
    )
    transcription_parser.add_argument("--start-seconds", type=float, default=0.0)
    transcription_parser.add_argument("--end-seconds", type=float)
    transcription_parser.add_argument("--language")
    transcription_parser.add_argument(
        "--chunk-seconds",
        type=float,
        default=120.0,
        help="Application-level chunk duration used for progressive segment output",
    )
    alignment_parser = subparsers.add_parser(
        "alignment.start",
        help="Align confirmed text to a selected range with the downloaded aligner",
    )
    alignment_parser.add_argument("path", help="Path to a local audio or video file")
    alignment_parser.add_argument("--text", required=True, help="Confirmed transcript text")
    alignment_parser.add_argument("--language", required=True)
    alignment_parser.add_argument(
        "--model-id",
        default="qwen3-forced-aligner-0.6b-fp16",
        help="Stable aligner model ID from model.list",
    )
    alignment_parser.add_argument("--start-seconds", type=float, default=0.0)
    alignment_parser.add_argument("--end-seconds", type=float)
    export_parser = subparsers.add_parser(
        "export.write",
        help="Export structured transcript data to text, subtitles, TSV, or JSON",
    )
    export_parser.add_argument("input", help="Path to structured transcript JSON")
    export_parser.add_argument(
        "--format",
        choices=("all", "txt", "tsv", "json", "srt", "vtt"),
        default="all",
    )
    export_parser.add_argument("--output", required=True)
    export_parser.add_argument("--timeline", choices=("source", "selection"), default="source")
    file_probe_parser = subparsers.add_parser(
        "file.probe",
        help="Inspect a local audio or video file without loading a model",
    )
    file_probe_parser.add_argument("path", help="Path to a local audio or video file")
    return parser


def _write_event(event: dict[str, object]) -> None:
    print(json.dumps(event, ensure_ascii=False, separators=(",", ":")), flush=True)


def main(argv: Sequence[str] | None = None) -> int:
    args = build_parser().parse_args(argv)

    if args.command == "doctor":
        _write_event(build_doctor_result())
        return 0

    if args.command == "model.list":
        _write_event(build_model_list_result())
        return 0

    if args.command == "model.download":
        try:
            _write_event(download_model(args.model_id))
            return 0
        except ModelDownloadError as error:
            _write_event(error.as_event())
            return 2

    if args.command == "transcription.start":
        task_id = str(uuid.uuid4())
        previous_handler = signal.getsignal(signal.SIGTERM)

        def cancel_transcription(_signum: int, _frame: object) -> None:
            raise TranscriptionCancelled(task_id, args.path)

        signal.signal(signal.SIGTERM, cancel_transcription)
        try:
            run_transcription(
                args.path,
                model_id=args.model_id,
                start_seconds=args.start_seconds,
                end_seconds=args.end_seconds,
                language=args.language,
                chunk_seconds=args.chunk_seconds,
                task_id=task_id,
                emit=_write_event,
            )
            return 0
        except TranscriptionCancelled as canceled:
            _write_event(canceled.as_event())
            return 130
        except TranscriptionError as error:
            _write_event(error.as_event(task_id))
            return 2
        finally:
            signal.signal(signal.SIGTERM, previous_handler)

    if args.command == "alignment.start":
        try:
            run_alignment(
                args.path,
                text=args.text,
                language=args.language,
                model_id=args.model_id,
                start_seconds=args.start_seconds,
                end_seconds=args.end_seconds,
                emit=_write_event,
            )
            return 0
        except AlignmentError as error:
            _write_event(error.as_event())
            return 2

    if args.command == "export.write":
        try:
            _write_event(
                write_exports(
                    args.input,
                    output=args.output,
                    export_format=args.format,
                    timeline=args.timeline,
                )
            )
            return 0
        except ExportError as error:
            _write_event(error.as_event())
            return 2

    if args.command == "file.probe":
        try:
            _write_event(build_file_probe_result(args.path))
            return 0
        except MediaProbeError as error:
            _write_event(error.as_event())
            return 2

    raise AssertionError(f"Unhandled command: {args.command}")


if __name__ == "__main__":
    raise SystemExit(main())
