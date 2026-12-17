"""Real-time chunked streaming transcriber backed by Cohere Transcribe 2 (MLX)."""

from __future__ import annotations

import gc
import re
import time
from collections import deque
from dataclasses import dataclass
from os.path import commonprefix
from typing import Any, Optional

import mlx.core as mx
import numpy as np
from mlx_audio.stt import load as load_stt_model

SAMPLE_RATE = 16_000

MODEL_PRESETS: dict[str, dict[str, str]] = {
    "nano": {
        "id": "mlx-community/cohere-transcribe-2.0-nano-8bit",
        "label": "Transcribe 2 Nano (450M)",
    },
}

SUPPORTED_LANGUAGES: dict[str, str] = {
    "auto": "Auto Detect",
    "ko": "한국어 (Korean)",
    "en": "English",
    "ja": "日本語 (Japanese)",
    "zh": "中文 (Chinese)",
    "es": "Español",
    "fr": "Français",
    "de": "Deutsch",
    "it": "Italiano",
    "pt": "Português",
    "nl": "Nederlands",
    "pl": "Polski",
    "vi": "Tiếng Việt",
    "ar": "العربية",
    "el": "Ελληνικά",
}

TRAILING_PUNCTUATION = re.compile(r"""[.!?。？！…,;:，、"')\]」』]*""")
SENTENCE_END_RE = re.compile(r"""[.!?。？！…]+["')\]」』]*$""")
CLAUSE_END_RE = re.compile(r"[,;:，、]+$")


@dataclass
class CaptionUpdate:
    finalized_append: str = ""
    stable: str = ""
    interim: str = ""
    latency_ms: float = 0.0
    audio_sec: float = 0.0
    changed: bool = False



def _is_cjk_char(ch: str) -> bool:
    code = ord(ch)
    return (
        0x3040 <= code <= 0x30FF  # Hiragana & Katakana
        or 0x3400 <= code <= 0x4DBF  # CJK Extension A
        or 0x4E00 <= code <= 0x9FFF  # CJK Unified Ideographs
        or 0xF900 <= code <= 0xFAFF  # CJK Compatibility Ideographs
    )


def _stable_prefix(previous: str, text: str) -> str:
    prefix = commonprefix([previous, text])
    if not prefix or len(prefix) == len(previous) or len(prefix) == len(text):
        return prefix
    last_ch = prefix[-1]
    next_ch = text[len(prefix)]
    if last_ch.isalnum() and next_ch.isalnum() and not _is_cjk_char(last_ch) and not _is_cjk_char(next_ch):
        idx = len(prefix)
        while idx > 0 and prefix[idx - 1].isalnum():
            idx -= 1
        return prefix[:idx]
    return prefix


def _timed_cuts(text: str, words: list[dict[str, Any]]) -> list[tuple[int, float]]:
    tokens = [str(w.get("word") or w.get("text") or "").strip() for w in words]
    right = len(text)
    latest = []
    for token in reversed(tokens):
        right = text.rfind(token, 0, right)
        if not token or right < 0:
            return []
        latest.append(right)

    cuts = []
    cursor = 0
    for token, word, last in zip(tokens, words, reversed(latest)):
        start = text.index(token, cursor)
        cursor = start + len(token)
        if start == last:
            end = TRAILING_PUNCTUATION.match(text, cursor).end()
            if end < len(text):
                cuts.append((end, float(word.get("end", 0.0))))
    return cuts


class CohereStreamingTranscriber:
    """Manages MLX model lifecycle + VAD rolling window + LocalAgreement stabilization."""

    def __init__(
        self,
        model_key: str = "nano",
        language: str = "auto",
        transcript_mode: str = "clean",
    ) -> None:
        self.model_key = model_key if model_key in MODEL_PRESETS else "nano"
        self.language = language if language in SUPPORTED_LANGUAGES else "auto"
        self.transcript_mode = transcript_mode if transcript_mode in ("clean", "verbatim") else "clean"
        self.model: Any = None

        # VAD & rolling window parameters
        self.frame_samples = 320  # 20ms @ 16kHz
        self.min_speech_rms_threshold = 0.004
        self.max_speech_rms_threshold = 0.025
        self.noise_floor_multiplier = 2.8
        self._noise_floor: float = 0.003
        self.silence_flush_sec = 0.72
        self.min_speech_sec = 0.35
        self.min_infer_audio_sec = 0.50
        self.infer_step_sec = 0.45
        self.soft_commit_window_sec = 5.0
        self.hard_commit_window_sec = 14.0
        self.commit_tail_guard_sec = 2.2

        # State
        self._preroll: deque[np.ndarray] = deque(maxlen=15)  # 300ms pre-roll
        self._active_chunks: list[np.ndarray] = []
        self._active_samples: int = 0
        self._samples_since_infer: int = 0
        self._in_speech: bool = False
        self._speech_samples: int = 0
        self._silence_samples: int = 0

        self._previous = ("", 0)
        self._last_stable_text: str = ""
        self._last_interim_text: str = ""
        self._last_rms: float = 0.0

    @property
    def model_id(self) -> str:
        return MODEL_PRESETS[self.model_key]["id"]

    def load_model(self, model_key: Optional[str] = None) -> None:
        if model_key is not None and model_key in MODEL_PRESETS:
            if self.model is not None and model_key == self.model_key:
                return
            self.model_key = model_key

        if self.model is not None:
            self.model = None
            gc.collect()
            try:
                mx.clear_cache()
            except Exception:
                pass

        self.model = load_stt_model(self.model_id)
        # Warmup pass with 0.5s silence so Metal shaders compile before first live audio
        warmup = np.zeros(SAMPLE_RATE // 2, dtype=np.float32)
        try:
            self.model.generate(
                warmup,
                language="en" if self.language == "auto" else self.language,
                transcript_mode=self.transcript_mode,
                word_timestamps=True,
                max_tokens=32,
            )
        except Exception:
            pass

    def configure(
        self,
        *,
        model_key: Optional[str] = None,
        language: Optional[str] = None,
        transcript_mode: Optional[str] = None,
    ) -> bool:
        """Update config; returns True if model reload was required."""
        reloaded = False
        if language is not None and language in SUPPORTED_LANGUAGES:
            if language != self.language:
                self.language = language
                self._previous = ("", 0)
        if transcript_mode is not None and transcript_mode in ("clean", "verbatim"):
            if transcript_mode != self.transcript_mode:
                self.transcript_mode = transcript_mode
                self._previous = ("", 0)
        if model_key is not None and model_key in MODEL_PRESETS and model_key != self.model_key:
            self.load_model(model_key)
            self._previous = ("", 0)
            reloaded = True
        return reloaded

    def reset(self) -> None:
        self._preroll.clear()
        self._active_chunks.clear()
        self._active_samples = 0
        self._samples_since_infer = 0
        self._in_speech = False
        self._speech_samples = 0
        self._silence_samples = 0
        self._previous = ("", 0)
        self._last_stable_text = ""
        self._last_interim_text = ""

    @property
    def speech_rms_threshold(self) -> float:
        dynamic = self._noise_floor * self.noise_floor_multiplier
        return max(self.min_speech_rms_threshold, min(self.max_speech_rms_threshold, dynamic))

    @property
    def last_rms(self) -> float:
        return self._last_rms

    @property
    def is_in_speech(self) -> bool:
        return self._in_speech

    def _get_active_audio(self) -> np.ndarray:
        if not self._active_chunks:
            return np.zeros(0, dtype=np.float32)
        if len(self._active_chunks) == 1:
            return self._active_chunks[0]
        joined = np.concatenate(self._active_chunks)
        self._active_chunks = [joined]
        return joined

    def _run_model(self, audio: np.ndarray) -> tuple[str, list[dict[str, Any]], float]:
        if self.model is None:
            raise RuntimeError("Model is not loaded")
        t0 = time.perf_counter()
        result = self.model.generate(
            audio,
            language=self.language,
            transcript_mode=self.transcript_mode,
            word_timestamps=True,
            max_tokens=384,
        )
        latency_ms = (time.perf_counter() - t0) * 1000.0
        text = (result.text or "").strip()
        words: list[dict[str, Any]] = []
        if result.segments:
            for seg in result.segments:
                seg_words = seg.get("words") or []
                words.extend(seg_words)
        return text, words, latency_ms

    def _trim_trailing_silence(self, audio: np.ndarray) -> np.ndarray:
        """Keep at most 200ms of trailing silence so the model gets a clean ending."""
        keep_tail = int(0.20 * SAMPLE_RATE)
        trim_samples = max(0, self._silence_samples - keep_tail)
        if trim_samples > 0 and len(audio) > trim_samples + int(0.25 * SAMPLE_RATE):
            return audio[: len(audio) - trim_samples]
        return audio

    def _choose_cut(
        self,
        text: str,
        words: list[dict[str, Any]],
        audio_sec: float,
    ) -> tuple[int, float] | None:
        cutoff = audio_sec - self.commit_tail_guard_sec
        cuts = [(i, end) for i, end in _timed_cuts(text, words) if 0 < end <= cutoff]
        for i, end in reversed(cuts):
            if SENTENCE_END_RE.search(text, 0, i):
                return i, end
        if audio_sec >= self.hard_commit_window_sec and cuts:
            for i, end in reversed(cuts):
                if CLAUSE_END_RE.search(text, 0, i):
                    return i, end
            return cuts[-1]
        return None

    def _ingest_frames(self, audio: np.ndarray) -> tuple[bool, int]:
        """Process 20ms sub-frames; returns (should_flush, next_pos)."""
        n = len(audio)
        pos = 0
        while pos < n:
            end_pos = min(pos + self.frame_samples, n)
            frame = audio[pos:end_pos]
            pos = end_pos
            frame_rms = float(np.sqrt(np.mean(frame * frame)))
            threshold = self.speech_rms_threshold
            is_speech_frame = frame_rms >= threshold

            if not is_speech_frame:
                self._noise_floor = min(0.015, max(0.0005, 0.96 * self._noise_floor + 0.04 * frame_rms))
            elif frame_rms < self._noise_floor:
                self._noise_floor = max(0.0005, 0.98 * self._noise_floor + 0.02 * frame_rms)

            if not self._in_speech:
                self._preroll.append(frame)
                if is_speech_frame:
                    self._in_speech = True
                    self._speech_samples = len(frame)
                    self._silence_samples = 0
                    for pre in self._preroll:
                        self._active_chunks.append(pre)
                        self._active_samples += len(pre)
                    self._preroll.clear()
                    self._samples_since_infer = self._active_samples
            else:
                self._active_chunks.append(frame)
                self._active_samples += len(frame)
                self._samples_since_infer += len(frame)
                if is_speech_frame:
                    self._speech_samples += len(frame)
                    self._silence_samples = 0
                else:
                    self._silence_samples += len(frame)
                    if self._silence_samples >= int(self.silence_flush_sec * SAMPLE_RATE):
                        return True, pos
        return False, n

    def ingest_audio(self, pcm_f32: np.ndarray) -> tuple[bool, np.ndarray]:
        """Feed 16 kHz mono float32 audio into VAD/buffer without running model inference.

        Returns (should_flush, trailing_audio_after_flush).
        """
        if pcm_f32.size == 0:
            return False, np.zeros(0, dtype=np.float32)

        audio = np.asarray(pcm_f32, dtype=np.float32).reshape(-1)
        rms = float(np.sqrt(np.mean(audio * audio))) if audio.size else 0.0
        self._last_rms = rms

        should_flush, pos = self._ingest_frames(audio)
        if should_flush:
            remainder = audio[pos:].copy() if pos < len(audio) else np.zeros(0, dtype=np.float32)
            return True, remainder
        return False, np.zeros(0, dtype=np.float32)

    def should_transcribe(self) -> bool:
        if not self._in_speech:
            return False
        audio_sec = self._active_samples / SAMPLE_RATE
        speech_sec = self._speech_samples / SAMPLE_RATE
        step_sec = self._samples_since_infer / SAMPLE_RATE
        return (
            speech_sec >= self.min_speech_sec
            and audio_sec >= self.min_infer_audio_sec
            and step_sec >= self.infer_step_sec
        )

    def transcribe_if_ready(self) -> CaptionUpdate:
        if not self.should_transcribe():
            return CaptionUpdate()
        self._samples_since_infer = 0
        return self._transcribe_active()

    def push_audio(self, pcm_f32: np.ndarray) -> CaptionUpdate:
        """Feed 16 kHz mono float32 audio and return any caption update."""
        should_flush, remainder = self.ingest_audio(pcm_f32)
        if should_flush:
            update = self.flush()
            if remainder.size > 0:
                self._ingest_frames(remainder)
            return update

        return self.transcribe_if_ready()

    def _transcribe_active(self) -> CaptionUpdate:
        buf = self._get_active_audio()
        audio_sec = len(buf) / SAMPLE_RATE
        if audio_sec < self.min_infer_audio_sec:
            return CaptionUpdate()

        text, words, latency_ms = self._run_model(buf)
        previous, previous_samples = self._previous
        finalized_append = ""
        if audio_sec >= self.soft_commit_window_sec:
            cut = self._choose_cut(text, words, audio_sec)
            if cut:
                offset, end = cut
                finalized_append = text[:offset]
                text = text[offset:].lstrip()
                cut_sample = round(end * SAMPLE_RATE)
            elif audio_sec >= self.hard_commit_window_sec and not text:
                finalized_append = previous
                cut_sample = previous_samples or len(buf) - round(self.commit_tail_guard_sec * SAMPLE_RATE)
            elif audio_sec >= self.hard_commit_window_sec:
                self.reset()
                return CaptionUpdate(
                    finalized_append=text, latency_ms=latency_ms, audio_sec=audio_sec, changed=True
                )
            else:
                cut_sample = 0

            if cut_sample:
                remaining = buf[cut_sample:].copy()
                self._active_chunks = [remaining]
                self._active_samples = len(remaining)
                self._speech_samples = min(self._speech_samples, self._active_samples)
                previous = ""

        if not text and not finalized_append:
            return CaptionUpdate(latency_ms=latency_ms, audio_sec=audio_sec)

        stable = _stable_prefix(previous, text)
        interim = text[len(stable):]
        self._previous = (text, self._active_samples if text else 0)

        changed = (
            bool(finalized_append)
            or stable != self._last_stable_text
            or interim != self._last_interim_text
        )
        self._last_stable_text = stable
        self._last_interim_text = interim

        return CaptionUpdate(
            finalized_append=finalized_append,
            stable=stable,
            interim=interim,
            latency_ms=latency_ms,
            audio_sec=audio_sec,
            changed=changed,
        )

    def flush(self) -> CaptionUpdate:
        """Finalize any buffered speech immediately and reset utterance state."""
        if not self._in_speech or self._speech_samples < int(self.min_speech_sec * SAMPLE_RATE):
            had_text = bool(self._last_stable_text or self._last_interim_text)
            self.reset()
            return CaptionUpdate(changed=had_text)

        buf = self._trim_trailing_silence(self._get_active_audio())
        audio_sec = len(buf) / SAMPLE_RATE
        text = ""
        latency_ms = 0.0
        if audio_sec >= 0.25:
            text, _, latency_ms = self._run_model(buf)

        self.reset()
        return CaptionUpdate(
            finalized_append=text,
            stable="",
            interim="",
            latency_ms=latency_ms,
            audio_sec=audio_sec,
            changed=True,
        )
