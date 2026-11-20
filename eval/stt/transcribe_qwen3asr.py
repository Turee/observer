# /// script
# requires-python = ">=3.11,<3.13"
# dependencies = ["qwen-asr", "soundfile>=0.12", "numpy>=1.26"]
# ///
"""Optional extra: Qwen3-ASR (qwen-asr package, transformers backend) on MPS, bf16,
language forced to Finnish, batch size 1. Same output format as transcribe_hf.py.
Only short (<=30 s) sets are meaningful here; no VAD, no timestamps.

Usage: uv run transcribe_qwen3asr.py --model DIR --manifest X.jsonl --out-dir H --name qwen3-asr-1.7b
"""
from __future__ import annotations

import argparse
import json
import time
from pathlib import Path

import soundfile as sf
import torch
from qwen_asr import Qwen3ASRModel


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", required=True)
    ap.add_argument("--manifest", required=True, type=Path, nargs="+")
    ap.add_argument("--out-dir", required=True, type=Path)
    ap.add_argument("--name", required=True)
    ap.add_argument("--device", default="mps")
    a = ap.parse_args()
    model = Qwen3ASRModel.from_pretrained(a.model, dtype=torch.bfloat16, device_map=a.device,
                                          max_inference_batch_size=1, max_new_tokens=512)
    a.out_dir.mkdir(parents=True, exist_ok=True)
    for man in a.manifest:
        rows = [json.loads(l) for l in open(man)]
        out = a.out_dir / f"{a.name}__{man.stem}.jsonl"
        tot_a = tot_t = 0.0
        with open(out, "w") as f:
            for r in rows:
                audio, sr = sf.read(r["audio"], dtype="float32")
                t0 = time.perf_counter()
                res = model.transcribe(audio=(audio, sr), language="Finnish")
                if a.device == "mps":
                    torch.mps.synchronize()
                dt = time.perf_counter() - t0
                tot_a += r["duration"]; tot_t += dt
                f.write(json.dumps({"id": r["id"], "hyp": res[0].text, "seconds": dt, "duration": r["duration"]},
                                   ensure_ascii=False) + "\n")
                f.flush()
        print(f"{a.name} {man.stem}: {len(rows)} utts, {tot_a:.0f}s audio in {tot_t:.0f}s -> {tot_a / tot_t:.1f}x", flush=True)


if __name__ == "__main__":
    main()
