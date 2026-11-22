"""Command-line entry point for the Multi-ASR subprocess backend."""

from __future__ import annotations

import argparse
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import uuid
from collections.abc import Sequence
from pathlib import Path

from . import PROTOCOL_VERSION
from .alignment import AlignmentError, run_alignment
from .diagnostics import build_doctor_result
from .exporters import ExportCancelled, ExportError, write_exports
from .karaoke import KaraokeCancelled, KaraokeError, render_karaoke_video, write_karaoke_export
from .media_probe import MediaProbeCancelled, MediaProbeError, build_file_probe_result, probe_file_with_cancellation
from .playback import DEFAULT_MAX_OUTPUT_BYTES, PlaybackCancelled, PlaybackError, prepare_playback
from .model_catalog import build_model_list_result
from .model_download import ModelDeleteError, ModelDownloadError, delete_model, download_model
from .recording import RecordingCancelled, RecordingError, convert_recording
from .transcription import TranscriptionCancelled, TranscriptionError, run_transcription
from .waveform import WaveformError, extract_waveform


def _add_audio_stream_argument(parser: argparse.ArgumentParser) -> None:
    parser.add_argument(
        "--audio-stream-index",
        type=int,
        help="Global ffprobe stream index; required for multiple audio tracks, optional for a single track",
    )


def _add_transcription_arguments(parser: argparse.ArgumentParser, *, worker: bool = False) -> None:
    parser.add_argument("path", help="Path to a local audio or video file")
    parser.add_argument(
        "--model-id",
        default="qwen3-asr-0.6b-fp16",
        help="Stable ASR model ID from model.list",
    )
    parser.add_argument("--start-seconds", type=float, default=0.0)
    parser.add_argument("--end-seconds", type=float)
    parser.add_argument("--language")
    _add_audio_stream_argument(parser)
    parser.add_argument(
        "--chunk-seconds",
        type=float,
        default=120.0,
        help="Application-level chunk duration used for progressive segment output",
    )
    parser.add_argument(
        "--max-chunk-seconds", type=float,
        help="Decode a full MP3 in bounded windows of 30 to 300 seconds",
    )
    if worker:
        parser.add_argument("--task-id", required=True)
        parser.add_argument("--working-directory", required=True)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="multi-asr-backend")
    subparsers = parser.add_subparsers(dest="command", required=True)
    subparsers.add_parser("doctor", help="Inspect the local runtime without loading a model")
    subparsers.add_parser("model.list", help="List catalog models and local download state")
    model_download_parser = subparsers.add_parser(
        "model.download",
        help="Download a model at its pinned revision without loading it",
    )
    model_download_parser.add_argument("model_id", help="Stable model ID from model.list")
    model_delete_parser = subparsers.add_parser(
        "model.delete",
        help="Delete a downloaded or incomplete catalog model directory",
    )
    model_delete_parser.add_argument("model_id", help="Stable model ID from model.list")
    transcription_parser = subparsers.add_parser(
        "transcription.start",
        help="Transcribe a selected range with a downloaded local ASR model",
    )
    _add_transcription_arguments(transcription_parser)
    worker_parser = subparsers.add_parser("_transcription.worker", help=argparse.SUPPRESS)
    _add_transcription_arguments(worker_parser, worker=True)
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
    _add_audio_stream_argument(alignment_parser)
    export_parser = subparsers.add_parser(
        "export.write",
        help="Export structured transcript data to text, subtitles, TSV, or JSON",
    )
    export_parser.add_argument("input", help="Path to structured transcript JSON")
    export_parser.add_argument(
        "--format",
        choices=("all", "txt", "txt_timed", "tsv", "json", "srt", "vtt"),
        default="txt_timed",
    )
    export_parser.add_argument("--output", required=True)
    export_parser.add_argument("--timeline", choices=("source", "selection"), default="source")
    export_parser.add_argument("--overwrite", action="store_true")
    karaoke_export_parser = subparsers.add_parser(
        "karaoke.export",
        help="Export a karaoke project to ASS, enhanced LRC, or JSON",
    )
    karaoke_export_parser.add_argument("input", help="Path to KaraokeProject JSON")
    karaoke_export_parser.add_argument("--format", choices=("ass", "lrc", "json"), required=True)
    karaoke_export_parser.add_argument("--output", required=True)
    karaoke_export_parser.add_argument("--overwrite", action="store_true")
    karaoke_render_parser = subparsers.add_parser(
        "karaoke.render",
        help="Burn karaoke subtitles into a local video with FFmpeg/libass",
    )
    karaoke_render_parser.add_argument("input", help="Path to KaraokeProject JSON")
    karaoke_render_parser.add_argument("--media", required=True)
    karaoke_render_parser.add_argument("--output", required=True)
    karaoke_render_parser.add_argument("--overwrite", action="store_true")
    recording_parser = subparsers.add_parser(
        "recording.convert",
        help="Convert an archived recording without loading a model",
    )
    recording_parser.add_argument("input", help="Path to a local recording master")
    recording_parser.add_argument("--format", choices=("wav", "m4a", "flac"), required=True)
    recording_parser.add_argument("--output", required=True)
    recording_parser.add_argument("--overwrite", action="store_true")
    file_probe_parser = subparsers.add_parser(
        "file.probe",
        help="Inspect a local audio or video file without loading a model",
    )
    file_probe_parser.add_argument("path", help="Path to a local audio or video file")
    playback_parser = subparsers.add_parser(
        "media.prepare-playback",
        help="Prepare a full-length PCM WAV of the selected audio stream for native playback",
    )
    playback_parser.add_argument("input", help="Path to a local audio or video file")
    _add_audio_stream_argument(playback_parser)
    playback_parser.add_argument("--output", required=True)
    playback_parser.add_argument("--overwrite", action="store_true")
    playback_parser.add_argument("--max-output-bytes", type=int, default=DEFAULT_MAX_OUTPUT_BYTES, help="Maximum prepared WAV bytes; default 512 MiB. Large limits require enough free disk space.")
    waveform_parser = subparsers.add_parser(
        "waveform.extract",
        help="Extract a fixed-size normalized waveform without loading an ASR model",
    )
    waveform_parser.add_argument("path", help="Path to a local audio or video file")
    waveform_parser.add_argument("--samples", type=int, default=160)
    waveform_parser.add_argument("--start-seconds", type=float, default=0.0)
    waveform_parser.add_argument("--end-seconds", type=float)
    _add_audio_stream_argument(waveform_parser)
    for command, hidden in (("realtime.start", False), ("_realtime.worker", True)):
        realtime_parser = subparsers.add_parser(
            command,
            help=argparse.SUPPRESS if hidden else "Start a supervised microphone streaming session",
        )
        realtime_parser.add_argument("--model-id", default="qwen3-asr-0.6b-fp16")
        realtime_parser.add_argument("--language")
        realtime_parser.add_argument("--chunk-seconds", type=float, default=2.0)
        realtime_parser.add_argument("--max-context-seconds", type=float, default=30.0)
        realtime_parser.add_argument("--silence-seconds", type=float, default=0.8)
        realtime_parser.add_argument("--energy-threshold", type=float, default=0.012)
    return parser


def _write_event(event: dict[str, object]) -> None:
    print(json.dumps(event, ensure_ascii=False, separators=(",", ":")), flush=True)


def _worker_command(args: argparse.Namespace, task_id: str, working_directory: Path) -> list[str]:
    command = [
        sys.executable,
        "-m",
        "multi_asr_backend",
        "_transcription.worker",
        args.path,
        "--model-id",
        args.model_id,
        "--start-seconds",
        str(args.start_seconds),
        "--chunk-seconds",
        str(args.chunk_seconds),
        "--task-id",
        task_id,
        "--working-directory",
        str(working_directory),
    ]
    if args.end_seconds is not None:
        command.extend(["--end-seconds", str(args.end_seconds)])
    if getattr(args, "max_chunk_seconds", None) is not None:
        command.extend(["--max-chunk-seconds", str(args.max_chunk_seconds)])
    if args.language is not None:
        command.extend(["--language", args.language])
    if args.audio_stream_index is not None:
        command.extend(["--audio-stream-index", str(args.audio_stream_index)])
    return command


def _run_transcription_worker(args: argparse.Namespace) -> int:
    try:
        run_transcription(
            args.path,
            model_id=args.model_id,
            start_seconds=args.start_seconds,
            end_seconds=args.end_seconds,
            language=args.language,
            chunk_seconds=args.chunk_seconds,
            max_chunk_seconds=args.max_chunk_seconds,
            audio_stream_index=args.audio_stream_index,
            task_id=args.task_id,
            working_directory=args.working_directory,
            emit=_write_event,
        )
        return 0
    except TranscriptionError as error:
        _write_event(error.as_event(args.task_id))
        return 2


def _kill_worker_group(pid: int) -> None:
    """Stop only the private process group created for one backend worker."""
    try:
        os.killpg(pid, signal.SIGKILL)
    except ProcessLookupError:
        # A worker with no surviving children may already have exited.
        pass


def _run_supervised_transcription(args: argparse.Namespace) -> int:
    task_id = str(uuid.uuid4())
    working_directory = Path(tempfile.mkdtemp(prefix="multi-asr-"))
    worker: subprocess.Popen[bytes] | None = None
    previous_handler = signal.getsignal(signal.SIGTERM)
    canceled = False

    def cancel_transcription(_signum: int, _frame: object) -> None:
        nonlocal canceled
        canceled = True
        if worker is not None:
            _kill_worker_group(worker.pid)

    signal.signal(signal.SIGTERM, cancel_transcription)
    try:
        worker = subprocess.Popen(
            _worker_command(args, task_id, working_directory),
            start_new_session=True,
        )
        # SIGTERM can arrive during Popen, before the worker is assigned.
        if canceled:
            _kill_worker_group(worker.pid)
        status = worker.wait()
        if canceled:
            _write_event(TranscriptionCancelled(task_id, args.path).as_event())
            return 130
        if status < 0:
            _write_event(
                TranscriptionError(
                    "worker_terminated",
                    "The transcription worker stopped unexpectedly.",
                    Path(args.path),
                ).as_event(task_id)
            )
            return 2
        return status
    finally:
        signal.signal(signal.SIGTERM, previous_handler)
        if worker is not None:
            # Also stop descendants left behind by an exited worker.
            _kill_worker_group(worker.pid)
            worker.wait()
        shutil.rmtree(working_directory, ignore_errors=True)


def _realtime_worker_command(args: argparse.Namespace) -> list[str]:
    command = [
        sys.executable,
        "-m",
        "multi_asr_backend",
        "_realtime.worker",
        "--model-id",
        args.model_id,
        "--chunk-seconds",
        str(args.chunk_seconds),
        "--max-context-seconds",
        str(args.max_context_seconds),
        "--silence-seconds",
        str(args.silence_seconds),
        "--energy-threshold",
        str(args.energy_threshold),
    ]
    if args.language is not None:
        command.extend(["--language", args.language])
    return command


def _run_realtime_worker(args: argparse.Namespace) -> int:
    # Keep diagnostics, model metadata and media-only commands usable before
    # NumPy/MLX dependencies are installed. Only this worker needs realtime.
    try:
        from .realtime import RealtimeError, run_realtime
    except Exception as error:
        _write_realtime_error("realtime_failed", f"Realtime runtime could not be imported: {error}")
        return 2
    try:
        run_realtime(
            model_id=args.model_id,
            language=args.language,
            chunk_seconds=args.chunk_seconds,
            max_context_seconds=args.max_context_seconds,
            silence_seconds=args.silence_seconds,
            energy_threshold=args.energy_threshold,
            input_stream=sys.stdin,
            emit=_write_event,
        )
        return 0
    except RealtimeError as error:
        _write_event(error.as_event())
        return 2
    except Exception as error:
        _write_realtime_error("realtime_failed", str(error))
        return 2


def _write_realtime_error(code: str, message: str) -> None:
    _write_event({
        "protocolVersion": PROTOCOL_VERSION,
        "event": "realtime.error",
        "error": {"code": code, "message": message},
    })


def _run_supervised_realtime(args: argparse.Namespace) -> int:
    worker: subprocess.Popen[str] | None = None
    previous_handler = signal.getsignal(signal.SIGTERM)
    canceled = False

    def cancel_realtime(_signum: int, _frame: object) -> None:
        nonlocal canceled
        canceled = True
        if worker is not None:
            _kill_worker_group(worker.pid)

    signal.signal(signal.SIGTERM, cancel_realtime)
    try:
        try:
            worker = subprocess.Popen(
                _realtime_worker_command(args),
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=sys.stderr,
                text=True,
                bufsize=1,
                start_new_session=True,
            )
        except OSError as error:
            _write_realtime_error("realtime_failed", f"The realtime worker could not start: {error}")
            return 2
        assert worker.stdin is not None
        assert worker.stdout is not None
        if canceled:
            _kill_worker_group(worker.pid)

        def forward_input() -> None:
            try:
                for line in sys.stdin:
                    if worker is None or worker.poll() is not None:
                        break
                    worker.stdin.write(line)
                    worker.stdin.flush()
            except (BrokenPipeError, OSError):
                pass
            finally:
                try:
                    worker.stdin.close()
                except (BrokenPipeError, OSError):
                    pass

        threading.Thread(target=forward_input, daemon=True).start()
        worker_reported_error = False
        for line in worker.stdout:
            sys.stdout.write(line)
            sys.stdout.flush()
            try:
                worker_reported_error = worker_reported_error or json.loads(line).get("event") == "realtime.error"
            except (ValueError, AttributeError):
                pass
        status = worker.wait()
        if canceled:
            _write_event(
                {
                    "protocolVersion": 1,
                    "event": "realtime.canceled",
                    "reason": "user",
                }
            )
            return 130
        if status != 0 and not worker_reported_error:
            _write_realtime_error("worker_terminated", "The realtime worker stopped unexpectedly.")
            return 2
        return status
    finally:
        signal.signal(signal.SIGTERM, previous_handler)
        if worker is not None:
            _kill_worker_group(worker.pid)
            worker.wait()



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

    if args.command == "model.delete":
        try:
            _write_event(delete_model(args.model_id))
            return 0
        except ModelDeleteError as error:
            _write_event(error.as_event())
            return 2

    if args.command == "transcription.start":
        return _run_supervised_transcription(args)

    if args.command == "realtime.start":
        return _run_supervised_realtime(args)

    if args.command == "_realtime.worker":
        return _run_realtime_worker(args)

    if args.command == "_transcription.worker":
        return _run_transcription_worker(args)

    if args.command == "alignment.start":
        try:
            run_alignment(
                args.path,
                text=args.text,
                language=args.language,
                model_id=args.model_id,
                start_seconds=args.start_seconds,
                end_seconds=args.end_seconds,
                audio_stream_index=args.audio_stream_index,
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
                    overwrite=args.overwrite,
                )
            )
            return 0
        except ExportCancelled as canceled:
            _write_event(canceled.as_event())
            return 130
        except ExportError as error:
            _write_event(error.as_event())
            return 2

    if args.command == "karaoke.export":
        try:
            _write_event(
                write_karaoke_export(
                    args.input,
                    output=args.output,
                    export_format=args.format,
                    overwrite=args.overwrite,
                )
            )
            return 0
        except KaraokeError as error:
            _write_event(error.as_event())
            return 2

    if args.command == "karaoke.render":
        try:
            _write_event(
                render_karaoke_video(
                    args.input,
                    media=args.media,
                    output=args.output,
                    overwrite=args.overwrite,
                )
            )
            return 0
        except KaraokeCancelled as canceled:
            _write_event(canceled.as_event())
            return 130
        except KaraokeError as error:
            _write_event(error.as_event())
            return 2

    if args.command == "recording.convert":
        try:
            _write_event(
                convert_recording(
                    args.input,
                    output=args.output,
                    recording_format=args.format,
                    overwrite=args.overwrite,
                )
            )
            return 0
        except RecordingCancelled as canceled:
            _write_event(canceled.as_event())
            return 130
        except RecordingError as error:
            _write_event(error.as_event())
            return 2

    if args.command == "file.probe":
        try:
            _write_event(probe_file_with_cancellation(args.path))
            return 0
        except MediaProbeCancelled as canceled:
            _write_event(canceled.as_event())
            return 130
        except MediaProbeError as error:
            _write_event(error.as_event())
            return 2

    if args.command == "media.prepare-playback":
        try:
            _write_event(
                prepare_playback(
                    args.input,
                    output=args.output,
                    audio_stream_index=args.audio_stream_index,
                    overwrite=args.overwrite,
                    max_output_bytes=args.max_output_bytes,
                )
            )
            return 0
        except PlaybackCancelled as canceled:
            _write_event(canceled.as_event())
            return 130
        except PlaybackError as error:
            _write_event(error.as_event())
            return 2

    if args.command == "waveform.extract":
        try:
            _write_event(
                extract_waveform(
                    args.path,
                    sample_count=args.samples,
                    start_seconds=args.start_seconds,
                    end_seconds=args.end_seconds,
                    audio_stream_index=args.audio_stream_index,
                )
            )
            return 0
        except WaveformError as error:
            _write_event(error.as_event())
            return 2

    raise AssertionError(f"Unhandled command: {args.command}")


if __name__ == "__main__":
    raise SystemExit(main())
