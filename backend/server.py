"""Local WebSocket server bridging macOS audio tap to Cohere Transcribe 2 (MLX)."""

from __future__ import annotations

import argparse
import asyncio
import json
import logging
import os
import signal
import sys
import time
from typing import Any

import numpy as np
import websockets
from websockets.asyncio.server import ServerConnection, serve

from transcriber import (
    MODEL_PRESETS,
    SUPPORTED_LANGUAGES,
    CohereStreamingTranscriber,
)

logging.basicConfig(
    level=logging.INFO,
    format="[%(asctime)s] %(levelname)s %(message)s",
    stream=sys.stderr,
)
logger = logging.getLogger("cohere-caption-server")


class CaptionServer:
    def __init__(self, model_key: str, language: str, transcript_mode: str) -> None:
        self.transcriber = CohereStreamingTranscriber(
            model_key=model_key,
            language=language,
            transcript_mode=transcript_mode,
        )
        self._lock = asyncio.Lock()
        self._clients: set[ServerConnection] = set()
        self._seq = 0
        self._last_level_sent = 0.0
        self._pending_pcm: list[np.ndarray] = []
        self._audio_event = asyncio.Event()
        self._infer_task: asyncio.Task[None] | None = None

    def start_worker(self) -> None:
        if self._infer_task is None or self._infer_task.done():
            self._infer_task = asyncio.create_task(self._inference_loop())

    async def stop_worker(self) -> None:
        if self._infer_task is not None:
            self._infer_task.cancel()
            try:
                await self._infer_task
            except asyncio.CancelledError:
                pass
            self._infer_task = None

    async def broadcast_json(self, payload: dict[str, Any]) -> None:
        for ws in list(self._clients):
            await self.send_json(ws, payload)

    async def _emit_caption(self, update: Any) -> None:
        if not update.changed:
            return
        self._seq += 1
        await self.broadcast_json(
            {
                "type": "caption",
                "seq": self._seq,
                "finalized_append": update.finalized_append,
                "stable": update.stable,
                "interim": update.interim,
                "latency_ms": round(update.latency_ms, 1),
                "audio_sec": round(update.audio_sec, 2),
            }
        )

    async def _inference_loop(self) -> None:
        """Drain buffered audio in batches so slow inference never builds a frame backlog."""
        while True:
            await self._audio_event.wait()
            self._audio_event.clear()

            if not self._pending_pcm or self.transcriber.model is None:
                self._pending_pcm.clear()
                continue

            chunks = self._pending_pcm
            self._pending_pcm = []
            batch = chunks[0] if len(chunks) == 1 else np.concatenate(chunks)

            try:
                async with self._lock:
                    if self.transcriber.model is None:
                        continue
                    update = await asyncio.to_thread(self.transcriber.push_audio, batch)
                    rms = self.transcriber.last_rms
                    in_speech = self.transcriber.is_in_speech
            except Exception:
                logger.exception("Audio inference failed")
                continue

            now = time.monotonic()
            if now - self._last_level_sent >= 0.12:
                self._last_level_sent = now
                await self.broadcast_json(
                    {
                        "type": "level",
                        "rms": round(rms, 5),
                        "speech": in_speech,
                    }
                )

            await self._emit_caption(update)

    async def broadcast_status(self, state: str, message: str = "") -> None:
        for ws in list(self._clients):
            await self.send_status(ws, state, message)

    async def send_json(self, ws: ServerConnection, payload: dict[str, Any]) -> None:
        try:
            await ws.send(json.dumps(payload, ensure_ascii=False))
        except Exception:
            pass

    async def send_status(
        self,
        ws: ServerConnection,
        state: str,
        message: str = "",
    ) -> None:
        await self.send_json(
            ws,
            {
                "type": "status",
                "state": state,
                "model": self.transcriber.model_key,
                "model_id": self.transcriber.model_id,
                "language": self.transcriber.language,
                "transcript_mode": self.transcriber.transcript_mode,
                "message": message,
            },
        )

    async def handle_client(self, ws: ServerConnection) -> None:
        logger.info("Client connected")
        self._clients.add(ws)
        await self.send_json(
            ws,
            {
                "type": "hello",
                "models": MODEL_PRESETS,
                "languages": SUPPORTED_LANGUAGES,
                "model": self.transcriber.model_key,
                "language": self.transcriber.language,
                "transcript_mode": self.transcriber.transcript_mode,
                "ready": self.transcriber.model is not None,
            },
        )
        if self.transcriber.model is not None:
            await self.send_status(ws, "ready", "Model ready")
        else:
            await self.send_status(ws, "loading", "Loading model...")

        try:
            async for message in ws:
                if isinstance(message, (bytes, bytearray)):
                    await self._handle_audio_frame(ws, bytes(message))
                elif isinstance(message, str):
                    await self._handle_control_message(ws, message)
        except websockets.ConnectionClosed:
            pass
        finally:
            self._clients.discard(ws)
            self._pending_pcm.clear()
            async with self._lock:
                self.transcriber.reset()
            logger.info("Client disconnected")

    async def _handle_audio_frame(self, ws: ServerConnection, raw: bytes) -> None:
        if len(raw) < 4 or self.transcriber.model is None:
            return
        usable = len(raw) - (len(raw) % 4)
        pcm = np.frombuffer(raw[:usable], dtype="<f4").copy()
        self._pending_pcm.append(pcm)
        # Cap buffered audio at ~5s to avoid unbounded growth if inference stalls
        if len(self._pending_pcm) > 50:
            self._pending_pcm = self._pending_pcm[-50:]
        self._audio_event.set()

    async def _handle_control_message(self, ws: ServerConnection, text: str) -> None:
        try:
            data = json.loads(text)
        except json.JSONDecodeError:
            return

        msg_type = data.get("type")
        if msg_type == "ping":
            await self.send_json(ws, {"type": "pong"})
            return

        if msg_type == "reset":
            self._pending_pcm.clear()
            async with self._lock:
                self.transcriber.reset()
            await self.send_json(
                ws,
                {
                    "type": "caption",
                    "seq": self._seq,
                    "finalized_append": "",
                    "stable": "",
                    "interim": "",
                    "latency_ms": 0.0,
                    "audio_sec": 0.0,
                },
            )
            return

        if msg_type == "flush":
            pending = self._pending_pcm
            self._pending_pcm = []
            async with self._lock:
                if pending and self.transcriber.model is not None:
                    batch = pending[0] if len(pending) == 1 else np.concatenate(pending)
                    await asyncio.to_thread(self.transcriber.ingest_audio, batch)
                update = await asyncio.to_thread(self.transcriber.flush)
            await self._emit_caption(update)
            return

        if msg_type == "configure":
            new_model = data.get("model")
            new_lang = data.get("language")
            new_mode = data.get("transcript_mode")

            needs_reload = (
                new_model in MODEL_PRESETS and new_model != self.transcriber.model_key
            )
            if needs_reload:
                label = MODEL_PRESETS[new_model]["label"]
                await self.send_status(ws, "loading", f"Loading {label}...")

            try:
                async with self._lock:
                    await asyncio.to_thread(
                        self.transcriber.configure,
                        model_key=new_model,
                        language=new_lang,
                        transcript_mode=new_mode,
                    )
                await self.send_status(ws, "ready", "Model ready")
            except Exception as exc:
                logger.exception("Failed to configure transcriber")
                await self.send_status(ws, "error", str(exc))


async def _watch_parent(parent_pid: int, stop_event: asyncio.Event) -> None:
    """Exit cleanly if the parent macOS app exits or crashes."""
    while not stop_event.is_set():
        await asyncio.sleep(2.0)
        if os.getppid() != parent_pid:
            logger.info("Parent process %d exited; shutting down backend.", parent_pid)
            stop_event.set()
            return
        try:
            os.kill(parent_pid, 0)
        except OSError:
            logger.info("Parent process %d no longer alive; shutting down backend.", parent_pid)
            stop_event.set()
            return


async def run_server(
    host: str,
    port: int,
    model: str,
    language: str,
    mode: str,
    parent_pid: int = 0,
) -> None:
    app = CaptionServer(model_key=model, language=language, transcript_mode=mode)

    stop_event = asyncio.Event()
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGINT, signal.SIGTERM):
        try:
            loop.add_signal_handler(sig, stop_event.set)
        except NotImplementedError:
            pass

    watchdog_task = (
        asyncio.create_task(_watch_parent(parent_pid, stop_event))
        if parent_pid > 0
        else None
    )

    try:
        app.start_worker()
        async with serve(app.handle_client, host, port, max_size=2 * 1024 * 1024):
            logger.info("WebSocket listening on ws://%s:%d", host, port)
            print(
                json.dumps({"event": "listening", "host": host, "port": port}),
                flush=True,
            )

            # Load model in background thread after socket is open so Swift UI can show loading state immediately
            logger.info("Loading model %s (%s)...", model, app.transcriber.model_id)
            try:
                await asyncio.to_thread(app.transcriber.load_model, model)
                logger.info("Model %s ready.", app.transcriber.model_id)
                await app.broadcast_status("ready", "Model ready")
                print(
                    json.dumps(
                        {
                            "event": "ready",
                            "host": host,
                            "port": port,
                            "model": app.transcriber.model_key,
                            "model_id": app.transcriber.model_id,
                        }
                    ),
                    flush=True,
                )
            except Exception as exc:
                logger.exception("Initial model load failed")
                await app.broadcast_status("error", str(exc))
                raise

            await stop_event.wait()
    finally:
        await app.stop_worker()
        if watchdog_task is not None:
            watchdog_task.cancel()


def main() -> None:
    parser = argparse.ArgumentParser(description="Cohere Transcribe 2 MLX WebSocket Server")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--model", choices=list(MODEL_PRESETS.keys()), default="nano")
    parser.add_argument("--language", default="auto")
    parser.add_argument("--mode", choices=["clean", "verbatim"], default="clean")
    parser.add_argument("--parent-pid", type=int, default=0)
    args = parser.parse_args()

    asyncio.run(
        run_server(args.host, args.port, args.model, args.language, args.mode, args.parent_pid)
    )


if __name__ == "__main__":
    main()
