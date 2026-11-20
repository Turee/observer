# /// script
# requires-python = ">=3.11"
# dependencies = ["torch>=2.5", "transformers>=4.46,<5", "soundfile>=0.12", "numpy>=1.26", "accelerate>=1.0"]
# ///
"""Reference runtime: Hugging Face transformers, fp16 on Apple MPS, greedy decoding.

Every model is evaluated through this same code path, from its original
(unconverted) weights, so accuracy differences come from the models.

  <=30 s clips : short-form generate(language="fi", task="transcribe")
  > 30 s files : transformers sequential long-form generate with OpenAI-style
                 fallbacks (temperature 0..1, compression-ratio 1.35 (gzip), logprob -1,
                 no_speech 0.6, condition_on_prev_tokens=False)

Writes one jsonl row per utterance: id, hyp, seconds (wall clock), duration.
Usage: uv run transcribe_hf.py --model DIR_OR_HF_ID --manifest X.jsonl --out hyps.jsonl
"""
from __future__ import annotations

import argparse
import json
import time
from pathlib import Path

import numpy as np
import soundfile as sf
import torch
from transformers import GenerationConfig, WhisperForConditionalGeneration, WhisperProcessor

# Older checkpoints (large-v2-finnish, medium-finnish) ship no generation_config.json,
# which generate(language=...) needs. Borrow the matching OpenAI one (same tokenizer).
FALLBACK_GEN_CFG = {80: "openai/whisper-large-v2", 128: "openai/whisper-large-v3"}


def load(model_id: str, device: str):
    model = WhisperForConditionalGeneration.from_pretrained(model_id, dtype=torch.float16).to(device).eval()
    try:
        proc = WhisperProcessor.from_pretrained(model_id)
    except Exception as e:  # e.g. a repo saved by transformers 5 with only processor_config.json
        base = "openai/whisper-large-v3" if model.config.num_mel_bins == 128 else "openai/whisper-large-v2"
        print(f"processor load failed ({type(e).__name__}); using {base}'s processor (same tokenizer/features)")
        proc = WhisperProcessor.from_pretrained(base)
    if not Path(model_id, "generation_config.json").exists() or not getattr(model.generation_config, "lang_to_id", None):
        base = FALLBACK_GEN_CFG[model.config.num_mel_bins]
        if model.config.num_mel_bins == 80 and model.config.d_model == 1024:
            base = "openai/whisper-medium"
        model.generation_config = GenerationConfig.from_pretrained(base)
    return proc, model


def transcribe(proc, model, audio: np.ndarray, device: str) -> str:
    long = len(audio) > 30 * 16000
    if long:
        inp = proc(audio, sampling_rate=16000, return_tensors="pt", truncation=False,
                   padding="longest", return_attention_mask=True)
        kw = dict(return_timestamps=True, condition_on_prev_tokens=False,
                  temperature=(0.0, 0.2, 0.4, 0.6, 0.8, 1.0), compression_ratio_threshold=1.35,
                  logprob_threshold=-1.0, no_speech_threshold=0.6)
    else:
        inp = proc(audio, sampling_rate=16000, return_tensors="pt", return_attention_mask=True)
        kw = {}
    feats = inp.input_features.to(device, torch.float16)
    with torch.inference_mode():
        ids = model.generate(feats, attention_mask=inp.attention_mask.to(device), language="fi",
                             task="transcribe", num_beams=1, do_sample=False, **kw)
    return proc.batch_decode(ids, skip_special_tokens=True)[0].strip()


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", required=True)
    ap.add_argument("--manifest", required=True, type=Path, nargs="+")
    ap.add_argument("--out-dir", required=True, type=Path)
    ap.add_argument("--name", required=True, help="label used in output file names")
    ap.add_argument("--device", default="mps")
    a = ap.parse_args()
    proc, model = load(a.model, a.device)
    a.out_dir.mkdir(parents=True, exist_ok=True)
    warm = np.zeros(16000 * 2, np.float32)
    transcribe(proc, model, warm, a.device)
    for man in a.manifest:
        rows = [json.loads(l) for l in open(man)]
        out = a.out_dir / f"{a.name}__{man.stem}.jsonl"
        with open(out, "w") as f:
            tot_a = tot_t = 0.0
            for r in rows:
                audio, sr = sf.read(r["audio"], dtype="float32")
                assert sr == 16000
                t0 = time.perf_counter()
                hyp = transcribe(proc, model, audio, a.device)
                if a.device == "mps":
                    torch.mps.synchronize()
                dt = time.perf_counter() - t0
                tot_a += r["duration"]; tot_t += dt
                f.write(json.dumps({"id": r["id"], "hyp": hyp, "seconds": dt, "duration": r["duration"]},
                                   ensure_ascii=False) + "\n")
                f.flush()
        print(f"{a.name} {man.stem}: {len(rows)} utts, {tot_a:.0f}s audio in {tot_t:.0f}s -> {tot_a / tot_t:.1f}x")


if __name__ == "__main__":
    main()
