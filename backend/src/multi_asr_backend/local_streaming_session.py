"""Local model/tokenizer ownership for mlx-qwen3-asr 0.3.5 streaming.

The finish policy follows mlx_qwen3_asr.streaming.finish_streaming 0.3.5,
Copyright 2025 dmoon, Apache-2.0 (see backend/licenses/mlx-qwen3-asr.txt).
Modification: accuracy refinement uses the existing Session.transcribe instead
of top-level transcribe, which otherwise resolves a default remote tokenizer.
Upstream: https://github.com/moona3k/mlx-qwen3-asr
"""

from __future__ import annotations

from typing import Any

import numpy as np


class LocalStreamingSession:
    """Keep upstream streaming behavior without process-global monkey patches."""

    def __init__(self, session: Any, streaming_runtime: Any) -> None:
        if not callable(getattr(streaming_runtime, "_decode_chunk_incremental", None)) or not callable(getattr(streaming_runtime, "_append_chunk_text", None)):
            raise RuntimeError("The pinned streaming runtime no longer provides the expected finish helpers.")
        self.session = session
        self.streaming_runtime = streaming_runtime

    def init_streaming(self, **options: Any) -> Any:
        state = self.session.init_streaming(**options)
        # Reuse exactly the components loaded for this explicit local Session.
        # The upstream feed path otherwise asks its global tokenizer holder.
        state._model_obj = self.session.model
        state._tokenizer = self.session.tokenizer
        return state

    def feed_audio(self, pcm: np.ndarray, state: Any) -> Any:
        return self.session.feed_audio(pcm, state)

    def finish_streaming(self, state: Any) -> Any:
        if len(state.audio_accum) == 0:
            state._pre_finalize_text = state.text
            state._finalization_delta_chars = 0
            return state
        if len(state.buffer) == 0:
            state._pre_finalize_text = state.text
            state._finalization_delta_chars = 0
            state.stable_text = state.text
            return state

        state._pre_finalize_text = state.text
        tail_text, tail_language = self.streaming_runtime._decode_chunk_incremental(state.buffer, state, model=self.session.model)
        previous_text = state.text
        if tail_language and tail_language != "unknown" and state.language == "unknown":
            state.language = tail_language
        join_language = state.language if state.language != "unknown" else tail_language
        append = self.streaming_runtime._append_chunk_text
        merged = append(state.text, tail_text, join_language)

        if merged == previous_text and state.enable_tail_refine:
            pending_tail = int(len(state.buffer))
            refine_window = min(int(len(state.audio_accum)), int(state.chunk_size_samples + pending_tail))
            refine_audio = state.audio_accum[-refine_window:] if refine_window > 0 else state.audio_accum
            # Session.transcribe passes its owned model and tokenizer directly
            # to the loaded-components decoder, with no second model load or
            # default repository/tokenizer resolution. Keep the upstream kwargs.
            refined = self.session.transcribe(audio=refine_audio, context=state.context, max_new_tokens=state.max_new_tokens, verbose=False)
            refine_language = state.language if state.language != "unknown" else refined.language
            state.text = append(previous_text, refined.text, refine_language)
            if state.language == "unknown" and refined.language:
                state.language = refined.language
        else:
            state.text = merged

        state.buffer = np.array([], dtype=np.float32)
        state.stable_text = state.text
        state._finalization_delta_chars = len(state.text) - len(state._pre_finalize_text)
        return state
