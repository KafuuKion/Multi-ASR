from __future__ import annotations

import subprocess
import sys
import tempfile
import unittest
import wave
from array import array
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
BACKEND_SRC = ROOT / "backend" / "src"
sys.path.insert(0, str(BACKEND_SRC))

from multi_asr_backend.transcription import (  # noqa: E402
    TranscriptionError,
    run_transcription,
)


class TranscriptionTests(unittest.TestCase):
    def test_bounded_mp3_decodes_the_whole_stream_once_and_reuses_one_wav(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            source, scratch = root / "continuous.mp3", root / "scratch"
            scratch.mkdir()
            subprocess.run([
                "ffmpeg", "-v", "error", "-filter_threads", "1", "-f", "lavfi", "-i",
                "sine=frequency=380:sample_rate=44100:duration=62.37", "-c:a", "libmp3lame",
                "-q:a", "5", "-threads", "1", str(source),
            ], check=True)
            reference = subprocess.check_output([
                "ffmpeg", "-v", "error", "-threads", "1", "-i", str(source), "-map", "0:0",
                "-vn", "-sn", "-dn", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", "-f", "s16le", "pipe:1",
            ])
            events: list[dict] = []
            samples = bytearray()
            frame_counts = []

            def transcribe(path, **_kwargs):
                self.assertEqual([Path(path)], list(scratch.iterdir()))
                with wave.open(path, "rb") as window:
                    frames = window.getnframes()
                    frame_counts.append(frames)
                    samples.extend(window.readframes(frames))
                return SimpleNamespace(text="part", language="English", chunks=[], finish_reason="stop", truncated=False)

            with patch("multi_asr_backend.transcription._resolve_model", return_value={"localPath": "/fake-model"}):
                completed = run_transcription(source, max_chunk_seconds=30, working_directory=scratch,
                                              emit=events.append, transcriber=transcribe)

            self.assertEqual(samples, reference)
            self.assertEqual(frame_counts[:2], [480_000, 480_000])
            self.assertEqual(len(frame_counts), 3)
            self.assertEqual(completed["decodedAudioSeconds"], len(reference) / 32_000)
            self.assertEqual(completed["text"], "part part part")
            segments = [event for event in events if event["event"] == "transcription.segment"]
            self.assertEqual([event["startSeconds"] for event in segments], [0, 30, 60])
            self.assertEqual(segments[-1]["endSeconds"], completed["decodedAudioSeconds"])

    def test_bounded_mp3_refuses_to_mark_truncated_model_output_complete(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "full.mp3"
            source.touch()
            events: list[dict] = []
            result = SimpleNamespace(text="incomplete", language="English", chunks=[], finish_reason="length", truncated=True)
            with (
                patch("multi_asr_backend.transcription.build_file_probe_result", return_value={
                    "file": {"audioStreamCount": 1, "durationSeconds": 40.0}, "streams": [{"index": 0, "type": "audio"}],
                }),
                patch("multi_asr_backend.transcription._resolve_model", return_value={"localPath": "/fake-model"}),
                patch("multi_asr_backend.transcription._bounded_audio_chunks", return_value=(
                    item for item in [(0, 30, memoryview(array("h", [25])))]
                )),
            ):
                with self.assertRaises(TranscriptionError) as raised:
                    run_transcription(source, max_chunk_seconds=30, emit=events.append, transcriber=lambda *_a, **_kw: result)
            self.assertEqual(raised.exception.code, "transcription_truncated")
            self.assertEqual([event["event"] for event in events], ["transcription.started"])

    def test_bounded_mp3_suppresses_only_near_zero_pcm_and_keeps_tail_timeline(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "full.mp3"
            source.touch()
            audible = memoryview(array("h", [100] * 16000 + [1] * 16000))
            silence = memoryview(array("h", [0] * 31700 + [150] * 300))  # brief MP3 boundary residue
            events: list[dict] = []
            result = SimpleNamespace(text="speech phantom", language="English", finish_reason="stop", truncated=False, chunks=[
                {"text": "speech", "start": 0, "end": 1}, {"text": "phantom", "start": 1, "end": 2},
            ])
            with (
                patch("multi_asr_backend.transcription.build_file_probe_result", return_value={
                    "file": {"audioStreamCount": 1, "durationSeconds": 6.0}, "streams": [{"index": 0, "type": "audio"}],
                }),
                patch("multi_asr_backend.transcription._resolve_model", return_value={"localPath": "/fake-model"}),
                patch("multi_asr_backend.transcription._bounded_audio_chunks", return_value=(
                    item for item in [(0, 2, audible), (2, 4, silence), (4, 6, audible)]
                )),
            ):
                completed = run_transcription(source, max_chunk_seconds=30, emit=events.append, transcriber=lambda *_a, **_kw: result)
            self.assertEqual(completed["text"], "speech speech")
            self.assertEqual(completed["decodedAudioSeconds"], 6)
            self.assertEqual([e["startSeconds"] for e in events if e["event"] == "transcription.segment"], [0, 4])

    def test_transcription_emits_original_timeline_segments(self) -> None:
        events: list[dict] = []
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "sample.wav"
            source.touch()
            probe = {
                "file": {"audioStreamCount": 1, "durationSeconds": 30.0},
                "streams": [{"index": 0, "type": "audio"}],
            }
            result = SimpleNamespace(
                text="hello world",
                language="English",
                chunks=[
                    {
                        "text": "hello world",
                        "start": 0.0,
                        "end": 5.0,
                        "chunk_index": 0,
                        "language": "English",
                        "finish_reason": "stop",
                        "truncated": False,
                    }
                ],
                finish_reason="stop",
                truncated=False,
            )

            def fake_transcriber(*_: object, **kwargs: object) -> object:
                callback = kwargs["on_progress"]
                callback(
                    {
                        "event": "chunk_completed",
                        "progress": 1.0,
                        "chunk_index": 1,
                        "total_chunks": 1,
                        "processed_audio_sec": 5.0,
                        "audio_duration_sec": 5.0,
                    }
                )
                return result

            with (
                patch("multi_asr_backend.transcription.build_file_probe_result", return_value=probe),
                patch(
                    "multi_asr_backend.transcription._resolve_model",
                    return_value={"localPath": "/model"},
                ),
                patch(
                    "multi_asr_backend.transcription._detect_pause_boundaries",
                    return_value=[],
                ),
                patch("multi_asr_backend.transcription._extract_selection"),
            ):
                complete = run_transcription(
                    source,
                    start_seconds=10.0,
                    end_seconds=15.0,
                    task_id="task-1",
                    emit=events.append,
                    transcriber=fake_transcriber,
                )

        self.assertEqual(
            [event["event"] for event in events],
            [
                "transcription.started",
                "transcription.progress",
                "transcription.segment",
                "transcription.complete",
            ],
        )
        self.assertEqual(events[2]["startSeconds"], 10.0)
        self.assertEqual(events[2]["endSeconds"], 15.0)
        self.assertEqual(complete["text"], "hello world")

    def test_invalid_range_fails_before_model_loading(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "sample.wav"
            source.touch()
            with patch(
                "multi_asr_backend.transcription.build_file_probe_result",
                return_value={"file": {"audioStreamCount": 1, "durationSeconds": 10.0}, "streams": [{"index": 0, "type": "audio"}]},
            ):
                with self.assertRaises(TranscriptionError) as raised:
                    run_transcription(
                        source,
                        start_seconds=8.0,
                        end_seconds=3.0,
                        emit=lambda _: None,
                    )

        self.assertEqual(raised.exception.code, "invalid_range")

    def test_pause_detection_preserves_original_timeline_and_speech_preroll(self) -> None:
        from multi_asr_backend.transcription import _detect_pause_boundaries

        completed = SimpleNamespace(
            returncode=0,
            stderr=(
                "[silencedetect] silence_start: 4.0\n"
                "[silencedetect] silence_end: 5.0 | silence_duration: 1.0\n"
            ),
        )
        with (
            patch("multi_asr_backend.transcription.shutil.which", return_value="/usr/bin/ffmpeg"),
            patch("multi_asr_backend.transcription.subprocess.run", return_value=completed),
        ):
            boundaries = _detect_pause_boundaries(Path("/tmp/source.wav"), 10.0, 22.0)

        self.assertEqual(boundaries, [14.92])

    def test_ffmpeg_extracts_selected_audio(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "source.wav"
            output = Path(directory) / "selection.wav"
            subprocess.run(
                [
                    "ffmpeg",
                    "-v",
                    "error",
                    "-f",
                    "lavfi",
                    "-i",
                    "anullsrc=r=16000:cl=mono",
                    "-t",
                    "1",
                    "-y",
                    str(source),
                ],
                check=True,
            )
            from multi_asr_backend.transcription import _extract_selection

            with patch(
                "multi_asr_backend.transcription.subprocess.run",
                wraps=subprocess.run,
            ) as run:
                _extract_selection(source, output, 0.2, 0.7)
            command = run.call_args.args[0]
            self.assertIn("-nostdin", command)
            self.assertIs(run.call_args.kwargs["stdin"], subprocess.DEVNULL)
            self.assertTrue(output.is_file())
            self.assertGreater(output.stat().st_size, 44)

    def test_no_boundary_preserves_the_complete_long_segment(self) -> None:
        events: list[dict] = []
        extracted_ranges: list[tuple[float, float]] = []
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "sample.wav"
            source.touch()

            def fake_extract(
                _source: Path,
                _output: Path,
                start: float,
                end: float,
                audio_stream_index: int = 0,
            ) -> None:
                extracted_ranges.append((start, end))

            result = SimpleNamespace(
                text="one uninterrupted long segment",
                language="English",
                chunks=[],
                finish_reason="stop",
                truncated=False,
            )
            with (
                patch(
                    "multi_asr_backend.transcription.build_file_probe_result",
                    return_value={"file": {"audioStreamCount": 1, "durationSeconds": 30.0}, "streams": [{"index": 0, "type": "audio"}]},
                ),
                patch(
                    "multi_asr_backend.transcription._detect_pause_boundaries",
                    return_value=[],
                ),
                patch(
                    "multi_asr_backend.transcription._resolve_model",
                    return_value={"localPath": "/model"},
                ),
                patch("multi_asr_backend.transcription._extract_selection", side_effect=fake_extract),
            ):
                complete = run_transcription(
                    source,
                    start_seconds=10.0,
                    end_seconds=22.0,
                    chunk_seconds=5.0,
                    task_id="task-no-boundary",
                    emit=events.append,
                    transcriber=lambda *_args, **_kwargs: result,
                )

        self.assertEqual(extracted_ranges, [(10.0, 22.0)])
        segments = [event for event in events if event["event"] == "transcription.segment"]
        self.assertEqual(
            [(segment["startSeconds"], segment["endSeconds"]) for segment in segments],
            [(10.0, 22.0)],
        )
        self.assertEqual(complete["applicationChunkCount"], 1)

    def test_pause_boundaries_are_preferred_near_target_length(self) -> None:
        events: list[dict] = []
        extracted_ranges: list[tuple[float, float]] = []
        transcriber_calls = 0
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "sample.wav"
            source.touch()

            def fake_extract(
                _source: Path,
                _output: Path,
                start: float,
                end: float,
                audio_stream_index: int = 0,
            ) -> None:
                extracted_ranges.append((start, end))

            def fake_transcriber(*_: object, **kwargs: object) -> object:
                nonlocal transcriber_calls
                index = transcriber_calls
                transcriber_calls += 1
                duration = extracted_ranges[index][1] - extracted_ranges[index][0]
                kwargs["on_progress"](
                    {
                        "event": "chunk_completed",
                        "progress": 1.0,
                        "processed_audio_sec": duration,
                    }
                )
                return SimpleNamespace(
                    text=f"part {index}",
                    language="English",
                    chunks=[
                        {
                            "text": f"part {index}",
                            "start": 0.0,
                            "end": duration,
                            "language": "English",
                            "finish_reason": "stop",
                            "truncated": False,
                        }
                    ],
                    finish_reason="stop",
                    truncated=False,
                )

            with (
                patch(
                    "multi_asr_backend.transcription.build_file_probe_result",
                    return_value={"file": {"audioStreamCount": 1, "durationSeconds": 30.0}, "streams": [{"index": 0, "type": "audio"}]},
                ),
                patch(
                    "multi_asr_backend.transcription._detect_pause_boundaries",
                    return_value=[16.0, 20.0],
                ),
                patch(
                    "multi_asr_backend.transcription._resolve_model",
                    return_value={"localPath": "/model"},
                ),
                patch("multi_asr_backend.transcription._extract_selection", side_effect=fake_extract),
            ):
                complete = run_transcription(
                    source,
                    start_seconds=10.0,
                    end_seconds=22.0,
                    chunk_seconds=5.0,
                    task_id="task-pauses",
                    emit=events.append,
                    transcriber=fake_transcriber,
                )

        self.assertEqual(extracted_ranges, [(10.0, 16.0), (16.0, 20.0), (20.0, 22.0)])
        segments = [event for event in events if event["event"] == "transcription.segment"]
        self.assertEqual(
            [(segment["startSeconds"], segment["endSeconds"]) for segment in segments],
            extracted_ranges,
        )
        progress = [event["progress"] for event in events if event["event"] == "transcription.progress"]
        self.assertEqual(progress, [0.5, 10.0 / 12.0, 1.0])
        self.assertEqual(complete["text"], "part 0 part 1 part 2")
        self.assertEqual(complete["applicationChunkCount"], 3)

    def test_model_chunks_supply_sentence_boundaries_when_no_pause_exists(self) -> None:
        events: list[dict] = []
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "sample.wav"
            source.touch()
            result = SimpleNamespace(
                text="First sentence. Second sentence.",
                language="English",
                chunks=[
                    {
                        "text": "First sentence.",
                        "start": 0.0,
                        "end": 4.0,
                        "language": "English",
                        "finish_reason": "stop",
                        "truncated": False,
                    },
                    {
                        "text": "Second sentence.",
                        "start": 4.0,
                        "end": 12.0,
                        "language": "English",
                        "finish_reason": "stop",
                        "truncated": False,
                    },
                ],
                finish_reason="stop",
                truncated=False,
            )
            with (
                patch(
                    "multi_asr_backend.transcription.build_file_probe_result",
                    return_value={"file": {"audioStreamCount": 1, "durationSeconds": 30.0}, "streams": [{"index": 0, "type": "audio"}]},
                ),
                patch(
                    "multi_asr_backend.transcription._detect_pause_boundaries",
                    return_value=[],
                ),
                patch(
                    "multi_asr_backend.transcription._resolve_model",
                    return_value={"localPath": "/model"},
                ),
                patch("multi_asr_backend.transcription._extract_selection"),
            ):
                complete = run_transcription(
                    source,
                    start_seconds=10.0,
                    end_seconds=22.0,
                    chunk_seconds=5.0,
                    task_id="task-sentences",
                    emit=events.append,
                    transcriber=lambda *_args, **_kwargs: result,
                )

        segments = [event for event in events if event["event"] == "transcription.segment"]
        self.assertEqual(
            [
                (segment["startSeconds"], segment["endSeconds"], segment["text"])
                for segment in segments
            ],
            [
                (10.0, 14.0, "First sentence."),
                (14.0, 22.0, "Second sentence."),
            ],
        )
        self.assertEqual(complete["applicationChunkCount"], 1)


if __name__ == "__main__":
    unittest.main()
