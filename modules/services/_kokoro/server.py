"""Kokoro-82M behind OpenAI's speech route, for T3 Code's spoken replies.

POST /v1/audio/speech {"input": str, "voice": str, "speed"?: float} -> audio/wav.
The model stays resident on the GPU; requests run one at a time, since a
second concurrent synthesis would only fight the first for the same card.
"""

import io
import json
import os
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import numpy as np
import soundfile as sf
import torch
from kokoro import KModel, KPipeline

MODEL_DIR = os.environ["KOKORO_MODEL_DIR"]
HOST = os.environ.get("KOKORO_HOST", "127.0.0.1")
PORT = int(os.environ["KOKORO_PORT"])
SAMPLE_RATE = 24000
MAX_INPUT_CHARS = 5000

device = "cuda" if torch.cuda.is_available() else "cpu"
started = time.monotonic()
model = (
    KModel(
        repo_id="hexgrad/Kokoro-82M",
        config=os.path.join(MODEL_DIR, "config.json"),
        model=os.path.join(MODEL_DIR, "kokoro-v1_0.pth"),
    )
    .to(device)
    .eval()
)
# Voice prefix: a = American, b = British. One G2P pipeline each, sharing the model.
pipelines = {
    lang: KPipeline(lang_code=lang, repo_id="hexgrad/Kokoro-82M", model=model)
    for lang in ("a", "b")
}
voices = {
    name.removesuffix(".pt"): os.path.join(MODEL_DIR, "voices", name)
    for name in os.listdir(os.path.join(MODEL_DIR, "voices"))
}
lock = threading.Lock()


def synthesize(text: str, voice: str, speed: float) -> bytes:
    pipeline = pipelines[voice[0]]
    with lock, torch.inference_mode():
        chunks = [r.audio.cpu().numpy() for r in pipeline(text, voice=voices[voice], speed=speed) if r.audio is not None]
    buf = io.BytesIO()
    sf.write(buf, np.concatenate(chunks) if chunks else np.zeros(0, np.float32), SAMPLE_RATE, format="WAV", subtype="PCM_16")
    return buf.getvalue()


class Handler(BaseHTTPRequestHandler):
    def _send(self, status: int, body: bytes, content_type: str) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _error(self, status: int, message: str) -> None:
        self._send(status, json.dumps({"error": {"message": message}}).encode(), "application/json")

    def do_GET(self) -> None:
        if self.path == "/health":
            self._send(200, json.dumps({"device": device, "voices": sorted(voices)}).encode(), "application/json")
        else:
            self._error(404, "not found")

    def do_POST(self) -> None:
        if self.path != "/v1/audio/speech":
            return self._error(404, "not found")
        try:
            req = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
            text, voice = req["input"], req["voice"]
            speed = float(req.get("speed", 1.0))
        except (ValueError, KeyError, TypeError):
            return self._error(400, "expected JSON {input, voice, speed?}")
        if not isinstance(text, str) or not text.strip() or len(text) > MAX_INPUT_CHARS:
            return self._error(400, f"input must be 1..{MAX_INPUT_CHARS} characters")
        if voice not in voices:
            return self._error(400, f"unknown voice {voice!r}")
        t = time.monotonic()
        wav = synthesize(text, voice, speed)
        seconds = (len(wav) - 44) / 2 / SAMPLE_RATE
        print(f"{voice}: {len(text)} chars -> {seconds:.1f}s audio in {time.monotonic() - t:.2f}s", flush=True)
        self._send(200, wav, "audio/wav")

    def log_message(self, *_args) -> None:
        pass


# Warm up so the first real reply doesn't pay for CUDA kernel selection.
synthesize("Ready.", "af_heart", 1.0)
print(f"kokoro on {device}, {len(voices)} voices, ready in {time.monotonic() - started:.1f}s", flush=True)
ThreadingHTTPServer((HOST, PORT), Handler).serve_forever()
