# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Thin OpenAI-compatible front for whisper.cpp's whisper-server.

Why it exists: Finnish-NLP/whisper-large-finnish-v3 was fine-tuned without
Whisper's timestamp tokens. Decoded in timestamp mode (whisper.cpp's default,
and what whisper-server needs to return segments) it emits junk first tokens
(" the story.", "'d", " poor") and wrong times. Decoded with no timestamps it is
accurate. So this adapter does the segmentation itself:

  upload -> ffmpeg (16 kHz mono) -> Silero VAD (whisper-vad-speech-segments)
  -> speech merged into chunks of at most --max-chunk seconds, cut at pauses
  -> each chunk sent to whisper-server with no_timestamps=true, vad=false
  -> one output segment per chunk, with the chunk's start/end in the file.

Audio with no detected speech returns empty text and no segments, so silence
cannot produce invented words.

Contract (unchanged from OpenAI):
  POST /v1/audio/transcriptions  multipart: file, model, language, temperature,
       response_format=json|verbose_json|text, prompt (optional)
  GET  /health, GET /v1/models
"""
from __future__ import annotations

import argparse
import io
import json
import os
import re
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
import uuid
import wave
from email.parser import BytesParser
from email.policy import HTTP
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SR = 16000
ARGS: argparse.Namespace
LOCK = threading.Lock()  # whisper-server runs one request at a time anyway


def log(msg: str) -> None:
    print(time.strftime("%Y-%m-%d %H:%M:%S"), msg, file=sys.stderr, flush=True)


def parse_multipart(ctype: str, body: bytes) -> dict[str, tuple[str | None, bytes]]:
    msg = BytesParser(policy=HTTP).parsebytes(b"Content-Type: " + ctype.encode() + b"\r\n\r\n" + body)
    out = {}
    for part in msg.iter_parts():
        name = part.get_param("name", header="content-disposition")
        if name:
            out[name] = (part.get_filename(), part.get_payload(decode=True) or b"")
    return out


def to_pcm16(data: bytes, tmpdir: str) -> bytes:
    src = os.path.join(tmpdir, "in.bin")
    with open(src, "wb") as f:
        f.write(data)
    p = subprocess.run(["ffmpeg", "-nostdin", "-loglevel", "error", "-i", src, "-ac", "1", "-ar", str(SR),
                        "-f", "s16le", "pipe:1"], capture_output=True)
    if p.returncode != 0:
        raise ValueError("could not decode audio: " + p.stderr.decode(errors="replace")[-300:])
    return p.stdout


def wav_bytes(pcm: bytes) -> bytes:
    buf = io.BytesIO()
    with wave.open(buf, "wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(SR); w.writeframes(pcm)
    return buf.getvalue()


def vad_spans(pcm: bytes, tmpdir: str) -> list[tuple[float, float]]:
    path = os.path.join(tmpdir, "vad.wav")
    with open(path, "wb") as f:
        f.write(wav_bytes(pcm))
    p = subprocess.run([ARGS.vad_bin, "-vm", ARGS.vad_model, "-f", path, "-np",
                        "-vt", str(ARGS.vad_threshold), "-vmsd", str(ARGS.max_chunk - 1),
                        "-vp", "200", "-vsd", "300", "-t", "4"], capture_output=True, text=True)
    if p.returncode != 0:
        raise RuntimeError("VAD failed: " + p.stderr[-300:])
    spans = [(float(a) / 100, float(b) / 100) for a, b in
             re.findall(r"start = ([\d.]+), end = ([\d.]+)", p.stdout)]
    return spans


def chunks_from(spans: list[tuple[float, float]], dur: float) -> list[tuple[float, float]]:
    """Merge VAD speech spans into chunks of at most max_chunk seconds, cutting only in pauses."""
    out: list[list[float]] = []
    for s, e in spans:
        s, e = max(0.0, s), min(dur, e)
        if out and e - out[-1][0] <= ARGS.max_chunk and s - out[-1][1] <= ARGS.max_gap:
            out[-1][1] = e
        else:
            out.append([s, e])
    return [(s, e) for s, e in out if e - s >= 0.2]


def backend(pcm: bytes, fields: dict[str, str]) -> str:
    boundary = uuid.uuid4().hex
    body = b""
    for k, v in fields.items():
        body += f'--{boundary}\r\nContent-Disposition: form-data; name="{k}"\r\n\r\n{v}\r\n'.encode()
    body += (f'--{boundary}\r\nContent-Disposition: form-data; name="file"; filename="chunk.wav"\r\n'
             f"Content-Type: audio/wav\r\n\r\n").encode() + wav_bytes(pcm) + b"\r\n" + f"--{boundary}--\r\n".encode()
    req = urllib.request.Request(ARGS.backend, data=body,
                                 headers={"Content-Type": f"multipart/form-data; boundary={boundary}"})
    with urllib.request.urlopen(req, timeout=600) as r:
        return json.loads(r.read()).get("text", "")


def transcribe(audio: bytes, form: dict[str, str]) -> dict:
    with tempfile.TemporaryDirectory(dir=ARGS.tmp_dir) as td:
        pcm = to_pcm16(audio, td)
        dur = len(pcm) / 2 / SR
        spans = vad_spans(pcm, td) if ARGS.vad else [(0.0, dur)]
    lang = (form.get("language") or ARGS.language).strip().lower()
    lang = {"finnish": "fi", "suomi": "fi"}.get(lang, lang)
    fields = {"language": lang, "temperature": form.get("temperature", "0") or "0",
              "response_format": "json", "no_timestamps": "true", "vad": "false"}
    if form.get("prompt"):
        fields["prompt"] = form["prompt"]
    segments = []
    for s, e in chunks_from(spans, dur):
        # without VAD a long file still has to be cut into <= max_chunk windows
        sub = [(s, e)] if e - s <= ARGS.max_chunk else \
            [(t, min(e, t + ARGS.max_chunk)) for t in frange(s, e, ARGS.max_chunk)]
        for a, b in sub:
            text = backend(pcm[int(a * SR) * 2:int(b * SR) * 2], fields).strip()
            if text:
                segments.append({"id": len(segments), "start": round(a, 2), "end": round(b, 2), "text": text})
    return {"task": "transcribe", "language": lang, "duration": round(dur, 3),
            "text": " ".join(s["text"] for s in segments), "segments": segments}


def frange(a: float, b: float, step: float):
    while a < b:
        yield a
        a += step


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *a):  # quieter default logging
        log(f"{self.address_string()} {fmt % a}")

    def reply(self, code: int, body: bytes | str, ctype="application/json") -> None:
        data = body.encode() if isinstance(body, str) else body
        self.send_response(code)
        self.send_header("Content-Type", ctype + "; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def err(self, code: int, msg: str) -> None:
        self.reply(code, json.dumps({"error": {"message": msg, "type": "invalid_request_error"}}))

    def do_GET(self):
        if self.path == "/health":
            try:
                with urllib.request.urlopen(ARGS.backend.rsplit("/", 1)[0] + "/health", timeout=2) as r:
                    ok = r.status == 200
            except Exception:
                ok = False
            return self.reply(200 if ok else 503, json.dumps({"status": "ok" if ok else "backend unavailable"}))
        if self.path == "/v1/models":
            return self.reply(200, json.dumps({"object": "list", "data": [
                {"id": ARGS.model_name, "object": "model", "owned_by": "local"}]}))
        self.err(404, "not found")

    def do_POST(self):
        if self.path.rstrip("/") != "/v1/audio/transcriptions":
            return self.err(404, "not found")
        n = int(self.headers.get("Content-Length") or 0)
        ctype = self.headers.get("Content-Type", "")
        if not n or "multipart/form-data" not in ctype:
            return self.err(400, "expected multipart/form-data with a 'file' field")
        parts = parse_multipart(ctype, self.rfile.read(n))
        if "file" not in parts:
            return self.err(400, "missing 'file' field")
        form = {k: v.decode(errors="replace") for k, (fn, v) in parts.items() if k != "file"}
        fmt = form.get("response_format", "json") or "json"
        if fmt not in ("json", "verbose_json", "text"):
            return self.err(400, f"unsupported response_format '{fmt}'")
        t0 = time.time()
        try:
            with LOCK:
                res = transcribe(parts["file"][1], form)
        except ValueError as e:
            return self.err(400, str(e))
        except Exception as e:  # backend down etc.
            log(f"error: {e!r}")
            return self.err(500, f"transcription failed: {e}")
        log(f"transcribed {res['duration']:.1f}s audio in {time.time() - t0:.1f}s, {len(res['segments'])} segments")
        if fmt == "text":
            return self.reply(200, res["text"] + "\n", "text/plain")
        if fmt == "json":
            return self.reply(200, json.dumps({"text": res["text"]}, ensure_ascii=False))
        return self.reply(200, json.dumps(res, ensure_ascii=False))


def main() -> None:
    global ARGS
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=8178)
    ap.add_argument("--backend", default="http://127.0.0.1:8179/inference")
    ap.add_argument("--vad-bin", default="whisper-vad-speech-segments")
    ap.add_argument("--vad-model", required=True)
    ap.add_argument("--vad-threshold", type=float, default=0.5)
    ap.add_argument("--no-vad", dest="vad", action="store_false")
    ap.add_argument("--max-chunk", type=float, default=28.0, help="seconds; Whisper's window is 30")
    ap.add_argument("--max-gap", type=float, default=2.0, help="merge speech across pauses up to this long")
    ap.add_argument("--language", default="fi")
    ap.add_argument("--model-name", default="whisper-large-finnish-v3")
    ap.add_argument("--tmp-dir", default=None)
    ARGS = ap.parse_args()
    if ARGS.host not in ("127.0.0.1", "localhost", "::1"):
        sys.exit("refusing to bind to a non-loopback address")
    srv = ThreadingHTTPServer((ARGS.host, ARGS.port), Handler)
    log(f"listening on http://{ARGS.host}:{ARGS.port}/v1/audio/transcriptions -> {ARGS.backend}")
    srv.serve_forever()


if __name__ == "__main__":
    main()
