"""Long-lived local microphone transcription session over JSONL stdin/stdout."""

from __future__ import annotations

import base64
import binascii
import json
import math
import sys
import time
import uuid
from collections.abc import Callable
from pathlib import Path
from typing import Any, TextIO

import numpy as np

from . import EXPECTED_MLX_QWEN3_ASR_VERSION, PROTOCOL_VERSION
from .local_streaming_session import LocalStreamingSession
from .model_catalog import build_model_list_result
from .runtime_metrics import attach_runtime_resources

EventWriter = Callable[[dict[str, Any]], None]
SessionFactory = Callable[[str], Any]


class RealtimeError(RuntimeError):
    """A realtime failure representable on the JSONL protocol."""

    def __init__(self, code: str, message: str) -> None:
        super().__init__(message)
        self.code = code
        self.message = message

    def as_event(self, session_id: str | None = None) -> dict[str, Any]:
        event: dict[str, Any] = {
            "protocolVersion": PROTOCOL_VERSION,
            "event": "realtime.error",
            "error": {"code": self.code, "message": self.message},
        }
        if session_id is not None:
            event["sessionId"] = session_id
        return event


def _default_session_factory(model_path: str) -> Any:
    local_path = Path(model_path).expanduser().resolve()
    if not local_path.is_dir():
        raise RealtimeError("model_unavailable", "Streaming requires an existing local model directory.")
    from mlx_qwen3_asr import Session, __version__, streaming

    if __version__ != EXPECTED_MLX_QWEN3_ASR_VERSION:
        raise RealtimeError("runtime_version_mismatch", "The local streaming adapter requires the pinned mlx-qwen3-asr version.")
    return LocalStreamingSession(Session(str(local_path), tokenizer_model=str(local_path)), streaming)


def _resolve_streaming_model(model_id: str) -> dict[str, Any]:
    model = next(
        (item for item in build_model_list_result()["models"] if item["id"] == model_id),
        None,
    )
    if model is None or model["kind"] != "asr":
        raise RealtimeError("model_not_found", "ASR model ID is not present in the catalog.")
    if not model.get("supportsStreaming", False):
        raise RealtimeError("streaming_unsupported", "The selected model does not support streaming.")
    if model["downloadState"] != "available":
        raise RealtimeError("model_unavailable", "The selected ASR model is not fully downloaded.")
    return model


def _decode_pcm16(payload: Any, sample_rate: Any) -> np.ndarray:
    if int(sample_rate or 0) != 16_000:
        raise RealtimeError("invalid_sample_rate", "Realtime audio must be mono 16 kHz PCM.")
    if not isinstance(payload, str) or not payload:
        raise RealtimeError("invalid_audio", "audio.append requires non-empty base64 PCM data.")
    try:
        raw = base64.b64decode(payload, validate=True)
    except (binascii.Error, ValueError) as error:
        raise RealtimeError("invalid_audio", "PCM payload is not valid base64.") from error
    if len(raw) % 2 != 0:
        raise RealtimeError("invalid_audio", "PCM16 payload has an odd byte count.")
    return np.frombuffer(raw, dtype="<i2").astype(np.float32) / 32_768.0


class RealtimeSession:
    """Own one loaded ASR model and split a stream at sustained silence."""

    sample_rate = 16_000
    frame_samples = 320

    def __init__(
        self,
        *,
        model_id: str,
        model_path: str,
        language: str | None,
        chunk_seconds: float,
        max_context_seconds: float,
        silence_seconds: float,
        energy_threshold: float,
        emit: EventWriter,
        session_factory: SessionFactory,
    ) -> None:
        if chunk_seconds <= 0 or max_context_seconds < chunk_seconds:
            raise RealtimeError("invalid_stream_config", "Streaming chunk and context durations are invalid.")
        if silence_seconds <= 0 or energy_threshold <= 0:
            raise RealtimeError("invalid_stream_config", "Silence duration and energy threshold must be positive.")

        self.session_id = str(uuid.uuid4())
        self.model_id = model_id
        self.language = language
        self.chunk_seconds = chunk_seconds
        self.max_context_seconds = max_context_seconds
        self.silence_samples = int(silence_seconds * self.sample_rate)
        self.energy_threshold = energy_threshold
        self.emit = emit
        self.started_at = time.monotonic()

        emit(
            {
                "protocolVersion": PROTOCOL_VERSION,
                "event": "realtime.loading",
                "sessionId": self.session_id,
                "modelId": model_id,
            }
        )
        self.model_session = session_factory(model_path)
        self.streaming_state: Any | None = None
        self.pending = np.array([], dtype=np.float32)
        self.total_samples = 0
        self.utterance_start_sample = 0
        self.last_voice_sample = 0
        self.trailing_silence_samples = 0
        self.segment_index = 0
        self.segments: list[dict[str, Any]] = []
        self.last_partial_text = ""
        self.paused = False

        emit(
            {
                "protocolVersion": PROTOCOL_VERSION,
                "event": "realtime.started",
                "sessionId": self.session_id,
                "modelId": model_id,
                "sampleRate": self.sample_rate,
                "chunkSeconds": chunk_seconds,
                "language": language,
            }
        )

    @property
    def audio_seconds(self) -> float:
        return self.total_samples / self.sample_rate

    def append(self, pcm: np.ndarray) -> None:
        if self.paused or pcm.size == 0:
            return
        self.pending = np.concatenate((self.pending, pcm))
        while len(self.pending) >= self.frame_samples:
            frame = self.pending[: self.frame_samples]
            self.pending = self.pending[self.frame_samples :]
            self._consume_frame(frame)

    def pause(self) -> None:
        if self.paused:
            return
        self._flush_pending_frame()
        self._finalize_utterance("pause")
        self.paused = True
        self.emit(
            {
                "protocolVersion": PROTOCOL_VERSION,
                "event": "realtime.paused",
                "sessionId": self.session_id,
                "audioSeconds": self.audio_seconds,
            }
        )

    def resume(self) -> None:
        if not self.paused:
            return
        self.paused = False
        self.emit(
            {
                "protocolVersion": PROTOCOL_VERSION,
                "event": "realtime.resumed",
                "sessionId": self.session_id,
                "audioSeconds": self.audio_seconds,
            }
        )

    def finish(self) -> dict[str, Any]:
        self._flush_pending_frame()
        self._finalize_utterance("stop")
        complete = {
            "protocolVersion": PROTOCOL_VERSION,
            "event": "realtime.complete",
            "sessionId": self.session_id,
            "modelId": self.model_id,
            "segmentCount": len(self.segments),
            "audioSeconds": self.audio_seconds,
            "elapsedSeconds": time.monotonic() - self.started_at,
            "text": "\n".join(segment["text"] for segment in self.segments),
        }
        attach_runtime_resources(complete)
        self.emit(complete)
        return complete

    def _new_streaming_state(self) -> Any:
        return self.model_session.init_streaming(
            language=self.language,
            chunk_size_sec=self.chunk_seconds,
            max_context_sec=self.max_context_seconds,
            endpointing_mode="energy",
            finalization_mode="accuracy",
        )

    def _consume_frame(self, frame: np.ndarray) -> None:
        frame_start = self.total_samples
        self.total_samples += len(frame)
        rms = math.sqrt(float(np.mean(np.square(frame), dtype=np.float64)))
        voiced = rms >= self.energy_threshold

        if self.streaming_state is None:
            if not voiced:
                return
            self.streaming_state = self._new_streaming_state()
            self.utterance_start_sample = frame_start
            self.last_voice_sample = self.total_samples
            self.trailing_silence_samples = 0
            self.last_partial_text = ""

        self.streaming_state = self.model_session.feed_audio(frame, self.streaming_state)
        if voiced:
            self.last_voice_sample = self.total_samples
            self.trailing_silence_samples = 0
        else:
            self.trailing_silence_samples += len(frame)

        self._emit_partial_if_changed()
        utterance_samples = self.total_samples - self.utterance_start_sample
        max_utterance_samples = int(self.max_context_seconds * self.sample_rate)
        if self.trailing_silence_samples >= self.silence_samples:
            self._finalize_utterance("silence")
        elif utterance_samples >= max_utterance_samples:
            self._finalize_utterance("context_limit")

    def _flush_pending_frame(self) -> None:
        if self.pending.size == 0 or self.paused:
            self.pending = np.array([], dtype=np.float32)
            return
        frame = self.pending
        self.pending = np.array([], dtype=np.float32)
        self._consume_frame(frame)

    def _emit_partial_if_changed(self) -> None:
        state = self.streaming_state
        if state is None or state.text == self.last_partial_text:
            return
        stable = state.stable_text or ""
        unstable = state.text[len(stable) :] if state.text.startswith(stable) else state.text
        self.last_partial_text = state.text
        self.emit(
            {
                "protocolVersion": PROTOCOL_VERSION,
                "event": "realtime.partial",
                "sessionId": self.session_id,
                "segmentIndex": self.segment_index,
                "stableText": stable,
                "unstableText": unstable,
                "text": state.text,
                "language": state.language,
                "audioSeconds": self.audio_seconds,
            }
        )

    def _finalize_utterance(self, reason: str) -> None:
        state = self.streaming_state
        if state is None:
            return
        state = self.model_session.finish_streaming(state)
        text = str(state.text or "").strip()
        if text:
            segment = {
                "protocolVersion": PROTOCOL_VERSION,
                "event": "realtime.segment",
                "sessionId": self.session_id,
                "segmentIndex": self.segment_index,
                "startSeconds": self.utterance_start_sample / self.sample_rate,
                "endSeconds": max(self.utterance_start_sample, self.last_voice_sample) / self.sample_rate,
                "text": text,
                "language": state.language,
                "reason": reason,
                "audioSeconds": self.audio_seconds,
            }
            self.segments.append(segment)
            self.emit(segment)
            self.segment_index += 1
        self.streaming_state = None
        self.trailing_silence_samples = 0
        self.last_partial_text = ""


def run_realtime(
    *,
    model_id: str = "qwen3-asr-0.6b-fp16",
    language: str | None = None,
    chunk_seconds: float = 2.0,
    max_context_seconds: float = 30.0,
    silence_seconds: float = 0.8,
    energy_threshold: float = 0.012,
    input_stream: TextIO = sys.stdin,
    emit: EventWriter,
    session_factory: SessionFactory = _default_session_factory,
) -> dict[str, Any]:
    """Read interactive JSONL commands until realtime.stop or stdin EOF."""

    model = _resolve_streaming_model(model_id)
    session: RealtimeSession | None = None
    try:
        session = RealtimeSession(
            model_id=model_id,
            model_path=model["localPath"],
            language=language,
            chunk_seconds=chunk_seconds,
            max_context_seconds=max_context_seconds,
            silence_seconds=silence_seconds,
            energy_threshold=energy_threshold,
            emit=emit,
            session_factory=session_factory,
        )
        for raw_line in input_stream:
            if not raw_line.strip():
                continue
            try:
                message = json.loads(raw_line)
            except json.JSONDecodeError as error:
                raise RealtimeError("invalid_command", "Realtime stdin must contain one JSON object per line.") from error
            command = message.get("command")
            if command == "audio.append":
                session.append(_decode_pcm16(message.get("pcm16"), message.get("sampleRate")))
            elif command == "realtime.pause":
                session.pause()
            elif command == "realtime.resume":
                session.resume()
            elif command == "realtime.stop":
                return session.finish()
            else:
                raise RealtimeError("invalid_command", f"Unknown realtime command: {command!r}.")
        return session.finish()
    except RealtimeError:
        raise
    except Exception as error:
        raise RealtimeError("realtime_failed", str(error)) from error
