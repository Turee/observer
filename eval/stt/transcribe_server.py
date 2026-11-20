# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Served runtime: send each manifest file to an OpenAI-compatible
POST /v1/audio/transcriptions endpoint (multipart: file, model, language,
temperature, response_format=verbose_json) and record text, segments and
wall-clock time per request.

Usage: uv run transcribe_server.py --base-url http://127.0.0.1:8178/v1 --name NAME \
         --manifest X.jsonl [...] --out-dir DIR [--field vad=false ...]
"""
from __future__ import annotations

import argparse
import json
import time
import urllib.request
import uuid
from pathlib import Path


def post(url: str, wav: Path, fields: dict[str, str], timeout: float) -> dict:
    boundary = uuid.uuid4().hex
    parts = []
    for k, v in fields.items():
        parts.append(f'--{boundary}\r\nContent-Disposition: form-data; name="{k}"\r\n\r\n{v}\r\n'.encode())
    parts.append(f'--{boundary}\r\nContent-Disposition: form-data; name="file"; filename="{wav.name}"\r\n'
                 f"Content-Type: audio/wav\r\n\r\n".encode() + wav.read_bytes() + b"\r\n")
    parts.append(f"--{boundary}--\r\n".encode())
    req = urllib.request.Request(url, data=b"".join(parts),
                                 headers={"Content-Type": f"multipart/form-data; boundary={boundary}"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read())


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--base-url", default="http://127.0.0.1:8178/v1")
    ap.add_argument("--endpoint", help="full URL instead of BASE/audio/transcriptions "
                    "(e.g. a raw whisper-server /inference, for the parity check)")
    ap.add_argument("--model", default="whisper-1")
    ap.add_argument("--name", required=True)
    ap.add_argument("--manifest", required=True, type=Path, nargs="+")
    ap.add_argument("--out-dir", required=True, type=Path)
    ap.add_argument("--field", action="append", default=[], help="extra multipart field k=v")
    ap.add_argument("--timeout", type=float, default=7200)
    a = ap.parse_args()
    fields = {"model": a.model, "language": "fi", "temperature": "0", "response_format": "verbose_json"}
    fields.update(dict(f.split("=", 1) for f in a.field))
    url = a.endpoint or a.base_url.rstrip("/") + "/audio/transcriptions"
    a.out_dir.mkdir(parents=True, exist_ok=True)
    for man in a.manifest:
        rows = [json.loads(l) for l in open(man)]
        out = a.out_dir / f"{a.name}__{man.stem}.jsonl"
        tot_a = tot_t = 0.0
        with open(out, "w") as f:
            for r in rows:
                t0 = time.perf_counter()
                res = post(url, Path(r["audio"]), fields, a.timeout)
                dt = time.perf_counter() - t0
                segs = [{"start": s["start"], "end": s["end"], "text": s["text"],
                         "no_speech_prob": s.get("no_speech_prob")} for s in res.get("segments", [])]
                hyp = res.get("text", "").strip()
                tot_a += r["duration"]; tot_t += dt
                f.write(json.dumps({"id": r["id"], "hyp": hyp, "seconds": dt, "duration": r["duration"],
                                    "segments": segs}, ensure_ascii=False) + "\n")
                f.flush()
        print(f"{a.name} {man.stem}: {len(rows)} files, {tot_a:.0f}s audio in {tot_t:.0f}s -> {tot_a / tot_t:.1f}x")


if __name__ == "__main__":
    main()
