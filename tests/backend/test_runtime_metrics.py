from __future__ import annotations

import builtins
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "backend/src"))

from multi_asr_backend.runtime_metrics import (  # noqa: E402
    attach_runtime_resources,
    collect_runtime_resources,
)


def _runtime() -> SimpleNamespace:
    return SimpleNamespace(
        get_peak_memory=Mock(return_value=123456),
        get_active_memory=Mock(return_value=100000),
        get_cache_memory=Mock(return_value=20000),
        reset_peak_memory=Mock(side_effect=AssertionError("Do not reset allocator counters")),
    )


class RuntimeMetricsTests(unittest.TestCase):
    def test_absent_runtime_omits_metrics_and_does_not_import_mlx(self) -> None:
        original_import = builtins.__import__

        def guarded_import(name: str, *args: object, **kwargs: object) -> object:
            if name == "mlx" or name.startswith("mlx."):
                self.fail("Resource collection must not import or initialize MLX")
            return original_import(name, *args, **kwargs)

        event = {"event": "transcription.complete"}
        with patch.dict(sys.modules, {"mlx.core": None}), patch("builtins.__import__", side_effect=guarded_import):
            attach_runtime_resources(event)
        self.assertEqual(event, {"event": "transcription.complete"})

    def test_existing_runtime_counters_are_read_once_without_reset(self) -> None:
        runtime = _runtime()
        with patch.dict(sys.modules, {"mlx.core": runtime}):
            resources = collect_runtime_resources()
        self.assertEqual(resources, {
            "mlxPeakAllocatedBytes": 123456,
            "mlxActiveAllocatedBytes": 100000,
            "mlxCacheAllocatedBytes": 20000,
            "measurementScope": "currentProcessMLXAllocator",
            "peakWindow": "processStartOrLastReset",
        })
        runtime.get_peak_memory.assert_called_once_with()
        runtime.get_active_memory.assert_called_once_with()
        runtime.get_cache_memory.assert_called_once_with()
        runtime.reset_peak_memory.assert_not_called()

    def test_missing_or_failed_api_does_not_hide_valid_counters(self) -> None:
        runtime = SimpleNamespace(get_peak_memory=Mock(side_effect=RuntimeError("unavailable")), get_active_memory=lambda: 0)
        with patch.dict(sys.modules, {"mlx.core": runtime}):
            resources = collect_runtime_resources()
        self.assertEqual(resources, {"mlxActiveAllocatedBytes": 0, "measurementScope": "currentProcessMLXAllocator"})
        self.assertNotIn("peakWindow", resources)

    def test_invalid_or_failed_counters_do_not_change_a_completed_event(self) -> None:
        for runtime in (
            SimpleNamespace(get_peak_memory=lambda: -1, get_active_memory=lambda: True, get_cache_memory=lambda: 1.5),
            SimpleNamespace(get_peak_memory=Mock(side_effect=OSError("unavailable"))),
            SimpleNamespace(),
        ):
            with self.subTest(runtime=runtime), patch.dict(sys.modules, {"mlx.core": runtime}):
                event = {"event": "alignment.complete", "wordCount": 2}
                attach_runtime_resources(event)
                self.assertEqual(event, {"event": "alignment.complete", "wordCount": 2})


class CompletionResourceMetricsTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        super().setUpClass()
        # Import NumPy-backed fixtures before patch.dict snapshots sys.modules.
        # Removing a first NumPy import on context exit can make its C extension
        # fail on the next import even though production telemetry is correct.
        from multi_asr_backend.realtime import RealtimeSession

        cls.realtime_session_type = RealtimeSession

    def _transcription(self) -> dict:
        from multi_asr_backend.transcription import run_transcription

        result = SimpleNamespace(text="hello", language="English", chunks=None, finish_reason="stop", truncated=False)
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "fixture.wav"
            source.touch()
            with (
                patch("multi_asr_backend.transcription.build_file_probe_result", return_value={"file": {"audioStreamCount": 1, "durationSeconds": 1.0}, "streams": [{"index": 0, "type": "audio"}]}),
                patch("multi_asr_backend.transcription._resolve_model", return_value={"localPath": "/fake-model"}),
                patch("multi_asr_backend.transcription._detect_pause_boundaries", return_value=[]),
                patch("multi_asr_backend.transcription._extract_selection"),
            ):
                return run_transcription(source, emit=lambda _: None, transcriber=lambda *_args, **_kwargs: result)

    def _alignment(self) -> dict:
        from multi_asr_backend.alignment import run_alignment

        word = SimpleNamespace(text="hello", start_time=0.0, end_time=1.0)
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "fixture.wav"
            source.touch()
            with (
                patch("multi_asr_backend.alignment.build_file_probe_result", return_value={"file": {"audioStreamCount": 1, "durationSeconds": 1.0}, "streams": [{"index": 0, "type": "audio"}]}),
                patch("multi_asr_backend.alignment._resolve_aligner_model", return_value={"localPath": "/fake-aligner"}),
                patch("multi_asr_backend.alignment._extract_selection"),
            ):
                return run_alignment(source, text="hello", language="English", emit=lambda _: None, alignment_runner=lambda *_args: [word])

    def _realtime(self) -> dict:
        session = self.realtime_session_type(
            model_id="fake-model", model_path="/fake-model", language="English",
            chunk_seconds=2.0, max_context_seconds=30.0, silence_seconds=0.8,
            energy_threshold=0.012, emit=lambda _: None,
            session_factory=lambda _: SimpleNamespace(),
        )
        return session.finish()

    def test_all_three_complete_events_include_available_allocator_counters(self) -> None:
        for name, run in (("transcription", self._transcription), ("alignment", self._alignment), ("realtime", self._realtime)):
            with self.subTest(command=name), patch.dict(sys.modules, {"mlx.core": _runtime()}):
                complete = run()
                self.assertEqual(complete["event"], f"{name}.complete")
                self.assertEqual(complete["runtimeResources"]["mlxPeakAllocatedBytes"], 123456)
                self.assertEqual(complete["runtimeResources"]["measurementScope"], "currentProcessMLXAllocator")

    def test_fake_implementations_complete_without_importing_mlx_for_metrics(self) -> None:
        original_import = builtins.__import__

        def guarded_import(name: str, *args: object, **kwargs: object) -> object:
            if name == "mlx" or name.startswith("mlx."):
                self.fail("A fake implementation must not trigger an MLX import")
            return original_import(name, *args, **kwargs)

        for run in (self._transcription, self._alignment, self._realtime):
            with self.subTest(command=run.__name__), patch.dict(sys.modules, {"mlx.core": None}), patch("builtins.__import__", side_effect=guarded_import):
                complete = run()
                self.assertTrue(complete["event"].endswith(".complete"))
                self.assertNotIn("runtimeResources", complete)

    def test_unavailable_telemetry_does_not_fail_any_complete_event(self) -> None:
        runtime = SimpleNamespace(get_peak_memory=Mock(side_effect=RuntimeError("unsupported")))
        for run in (self._transcription, self._alignment, self._realtime):
            with self.subTest(command=run.__name__), patch.dict(sys.modules, {"mlx.core": runtime}):
                complete = run()
                self.assertTrue(complete["event"].endswith(".complete"))
                self.assertNotIn("runtimeResources", complete)


if __name__ == "__main__":
    unittest.main()
