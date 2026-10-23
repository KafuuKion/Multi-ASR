"""Local streaming finish regressions with fake loaded components only."""

from __future__ import annotations

import sys
import tempfile
from pathlib import Path
from types import ModuleType, SimpleNamespace
import unittest
from unittest.mock import Mock, patch

import numpy as np

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "backend/src"))

from multi_asr_backend.local_streaming_session import LocalStreamingSession
from multi_asr_backend.realtime import RealtimeError, RealtimeSession, _default_session_factory


def state(*, audio_samples: int = 10_000, pending_samples: int = 640, text: str = "hello", language: str = "English", refine: bool = True) -> SimpleNamespace:
    return SimpleNamespace(
        audio_accum=np.arange(audio_samples, dtype=np.float32), buffer=np.arange(pending_samples, dtype=np.float32),
        text=text, language=language, stable_text="", context="local context", max_new_tokens=96,
        chunk_size_samples=3_200, enable_tail_refine=refine, finalization_mode="accuracy",
        _pre_finalize_text="", _finalization_delta_chars=0, _tokenizer=None, _model_obj=None,
    )


def join_text(current: str, addition: str, language: str) -> str:
    if not addition or current.endswith(addition):
        return current
    if addition.startswith(current):
        return addition
    return current + ("" if language == "Japanese" else " ") + addition


class FakeLoadedSession:
    def __init__(self, local_path: str = "/local/model") -> None:
        self.model = object()
        self.tokenizer = SimpleNamespace(local_path=local_path)
        self.init_options: list[dict] = []
        self.refinements: list[dict] = []
        self.refined_result = SimpleNamespace(text="hello final", language="English")

    def init_streaming(self, **options: object) -> SimpleNamespace:
        self.init_options.append(options)
        result = state(audio_samples=0, pending_samples=0, text="", language="unknown")
        result.chunk_size_samples = int(float(options.get("chunk_size_sec", 2)) * 16_000)
        return result

    def feed_audio(self, pcm: np.ndarray, current: SimpleNamespace) -> SimpleNamespace:
        if current._model_obj is not self.model or current._tokenizer is not self.tokenizer:
            raise AssertionError("Streaming must use the Session-owned local components")
        current.audio_accum = np.concatenate((current.audio_accum, pcm))
        current.buffer = np.concatenate((current.buffer, pcm))
        current.text, current.language = "hello", "English"
        return current

    def finish_streaming(self, _state: object) -> None:
        raise AssertionError("The upstream finish path would use a default remote tokenizer")

    def transcribe(self, **options: object) -> SimpleNamespace:
        self.refinements.append({**options, "ownedModel": self.model, "ownedTokenizer": self.tokenizer})
        return self.refined_result


class LocalStreamingFinishTests(unittest.TestCase):
    def setUp(self) -> None:
        self.session = FakeLoadedSession()
        self.runtime = SimpleNamespace(_decode_chunk_incremental=Mock(return_value=("hello", "English")), _append_chunk_text=Mock(side_effect=join_text))
        self.adapter = LocalStreamingSession(self.session, self.runtime)

    def test_no_progress_refinement_reuses_owned_session_and_bounded_tail_window(self) -> None:
        current = state()
        before_audio = current.audio_accum.copy()
        with patch("socket.create_connection", side_effect=AssertionError("network forbidden")):
            finished = self.adapter.finish_streaming(current)
        self.assertIs(finished, current)
        self.assertEqual(len(self.session.refinements), 1)
        refinement = self.session.refinements[0]
        np.testing.assert_array_equal(refinement["audio"], before_audio[-3_840:])
        self.assertIs(refinement["ownedModel"], self.session.model)
        self.assertIs(refinement["ownedTokenizer"], self.session.tokenizer)
        self.assertEqual(refinement["context"], "local context")
        self.assertEqual(refinement["max_new_tokens"], 96)
        self.assertIs(refinement["verbose"], False)
        self.assertNotIn("model", refinement)
        self.assertEqual(finished.text, "hello final")
        self.assertEqual(finished.stable_text, "hello final")
        self.assertEqual(finished.language, "English")
        self.assertEqual(finished._pre_finalize_text, "hello")
        self.assertEqual(finished._finalization_delta_chars, len(" final"))
        self.assertEqual(finished.buffer.dtype, np.float32)
        self.assertEqual(len(finished.buffer), 0)

    def test_tail_progress_preserves_upstream_language_and_skips_refinement(self) -> None:
        self.runtime._decode_chunk_incremental.return_value = ("の声", "Japanese")
        current = state(text="君", language="unknown")
        self.adapter.finish_streaming(current)
        self.assertEqual(current.text, "君の声")
        self.assertEqual(current.language, "Japanese")
        self.assertEqual(current.stable_text, "君の声")
        self.assertEqual(self.session.refinements, [])
        self.runtime._append_chunk_text.assert_called_once_with("君", "の声", "Japanese")

    def test_refinement_detected_language_is_joined_using_original_rules(self) -> None:
        self.runtime._decode_chunk_incremental.return_value = ("君", "unknown")
        self.session.refined_result = SimpleNamespace(text="君の声", language="Japanese")
        current = state(text="君", language="unknown", audio_samples=80, pending_samples=17)
        self.adapter.finish_streaming(current)
        self.assertEqual(current.language, "Japanese")
        self.assertEqual(current.text, "君の声")
        self.assertEqual(len(self.session.refinements[0]["audio"]), 80)

    def test_empty_audio_and_empty_tail_keep_upstream_fast_paths(self) -> None:
        empty_audio = state(audio_samples=0, pending_samples=0)
        self.adapter.finish_streaming(empty_audio)
        self.assertEqual(empty_audio._pre_finalize_text, "hello")
        self.assertEqual(empty_audio._finalization_delta_chars, 0)
        empty_tail = state(pending_samples=0)
        self.adapter.finish_streaming(empty_tail)
        self.assertEqual(empty_tail.stable_text, "hello")
        self.assertEqual(empty_tail._finalization_delta_chars, 0)
        self.runtime._decode_chunk_incremental.assert_not_called()
        self.assertEqual(self.session.refinements, [])

    def test_each_streaming_state_uses_same_loaded_components_without_disabling_accuracy(self) -> None:
        first = self.adapter.init_streaming(finalization_mode="accuracy", chunk_size_sec=2)
        second = self.adapter.init_streaming(finalization_mode="accuracy", chunk_size_sec=2)
        self.assertIsNot(first, second)
        for current in (first, second):
            self.assertIs(current._model_obj, self.session.model)
            self.assertIs(current._tokenizer, self.session.tokenizer)
            self.assertTrue(current.enable_tail_refine)
        self.assertEqual([options["finalization_mode"] for options in self.session.init_options], ["accuracy", "accuracy"])

    def test_refinement_failure_propagates_without_pretending_completion(self) -> None:
        self.session.transcribe = Mock(side_effect=RuntimeError("local refinement failed"))
        current = state()
        with self.assertRaisesRegex(RuntimeError, "local refinement failed"):
            self.adapter.finish_streaming(current)
        self.assertEqual(len(current.buffer), 640)
        self.assertEqual(current.text, "hello")

    def test_pause_resume_and_stop_keep_short_tail_frames_and_one_loaded_session(self) -> None:
        events = []
        factory = Mock(return_value=self.adapter)
        realtime = RealtimeSession(model_id="local", model_path="/local/model", language=None, chunk_seconds=2, max_context_seconds=30, silence_seconds=0.8, energy_threshold=0.012, emit=events.append, session_factory=factory)
        realtime.append(np.full(320, 0.1, dtype=np.float32))
        realtime.pause()
        realtime.resume()
        realtime.append(np.full(17, 0.2, dtype=np.float32))
        complete = realtime.finish()
        factory.assert_called_once_with("/local/model")
        self.assertEqual(complete["segmentCount"], 2)
        self.assertAlmostEqual(complete["audioSeconds"], 337 / 16_000)
        self.assertEqual(len(self.session.refinements), 2)
        self.assertEqual([len(item["audio"]) for item in self.session.refinements], [320, 17])
        self.assertEqual([item["reason"] for item in events if item["event"] == "realtime.segment"], ["pause", "stop"])
        self.assertTrue(any(item["event"] == "realtime.partial" for item in events))
        self.assertEqual(events[-1]["event"], "realtime.complete")


class LocalStreamingFactoryTests(unittest.TestCase):
    def test_factory_pins_local_tokenizer_and_loads_one_session_for_all_utterances(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = str(Path(directory).resolve())
            owned = FakeLoadedSession(path)
            runtime = SimpleNamespace(_decode_chunk_incremental=Mock(return_value=("hello", "English")), _append_chunk_text=Mock(side_effect=join_text))
            package = ModuleType("mlx_qwen3_asr")
            package.__version__ = "0.3.5"
            package.Session = Mock(return_value=owned)
            package.streaming = runtime
            package.transcribe = Mock(side_effect=AssertionError("Top-level tokenizer fallback forbidden"))
            package.load_model = Mock(side_effect=AssertionError("Second model load forbidden"))
            with patch.dict(sys.modules, {"mlx_qwen3_asr": package}), patch("socket.create_connection", side_effect=AssertionError("network forbidden")):
                adapter = _default_session_factory(path)
                for _ in range(2):
                    current = adapter.init_streaming(finalization_mode="accuracy")
                    adapter.feed_audio(np.full(17, 0.1, dtype=np.float32), current)
                    adapter.finish_streaming(current)
            package.Session.assert_called_once_with(path, tokenizer_model=path)
            package.transcribe.assert_not_called()
            package.load_model.assert_not_called()
            self.assertEqual(len(owned.refinements), 2)
            self.assertTrue(all(item["ownedTokenizer"].local_path == path for item in owned.refinements))

    def test_missing_local_directory_never_imports_or_downloads_runtime(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaises(RealtimeError) as raised:
                _default_session_factory(str(Path(directory) / "missing"))
            self.assertEqual(raised.exception.code, "model_unavailable")

    def test_different_runtime_version_is_rejected_before_loading_weights(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            package = ModuleType("mlx_qwen3_asr")
            package.__version__ = "different-version"
            package.Session = Mock(side_effect=AssertionError("Model load forbidden"))
            package.streaming = SimpleNamespace()
            with patch.dict(sys.modules, {"mlx_qwen3_asr": package}), self.assertRaises(RealtimeError) as raised:
                _default_session_factory(directory)
            self.assertEqual(raised.exception.code, "runtime_version_mismatch")
            package.Session.assert_not_called()


if __name__ == "__main__":
    unittest.main()
