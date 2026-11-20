# /// script
# requires-python = ">=3.11"
# dependencies = ["jiwer>=3.0"]
# ///
"""Score hypothesis files against manifests and write results.json.

Normalisation (both reference and hypothesis), based on Whisper's
BasicTextNormalizer with remove_diacritics=False (re-implemented here so the
scorer has no torch dependency):
  lowercase; drop text in [] and <>; NFKC; every character whose Unicode
  category starts with M, S or P becomes a space; collapse whitespace.
  One deliberate difference from Whisper's normaliser: text in parentheses is
  KEPT (only the brackets become spaces), because FLEURS references put
  acronyms in parentheses, e.g. "punta (FKP)", which every model does speak.
Diacritics (ä, ö, å) are kept. Numbers are NOT spelled out, so "1914" vs
"tuhat yhdeksänsataa..." counts as an error for every model alike.

WER/CER are corpus-level (total edits / total reference words or chars).
Speed = total audio seconds / total wall-clock seconds (higher is faster).
Silence sets report the number of words produced (should be 0).

Usage: uv run score.py --data-dir D --hyps-dir H [--hyps-dir H2 ...] --out results.json
Hypothesis files are named <model>__<set>.jsonl; the runtime label is the hyps dir name.
"""
from __future__ import annotations

import argparse
import json
import re
import unicodedata
from pathlib import Path

import jiwer


def normalize(s: str) -> str:
    s = s.lower()
    s = re.sub(r"[<\[][^>\]]*[>\]]", "", s)
    s = "".join(" " if unicodedata.category(c)[0] in "MSP" else c for c in unicodedata.normalize("NFKC", s))
    return re.sub(r"\s+", " ", s).strip()


def score_file(hyp_path: Path, manifest: dict[str, dict]) -> dict:
    hyps = [json.loads(l) for l in open(hyp_path)]
    refs_n, hyps_n = [], []
    audio = wall = 0.0
    for h in hyps:
        r = manifest[h["id"]]
        refs_n.append(normalize(r["ref"]))
        hyps_n.append(normalize(h["hyp"]))
        audio += h.get("duration", r["duration"])
        wall += h["seconds"]
    res = {"utterances": len(hyps), "audio_seconds": round(audio, 1), "wall_seconds": round(wall, 1),
           "realTimeFactor": round(audio / wall, 1) if wall else None}
    if all(not r for r in refs_n):  # silence: count hallucinated words
        res["hallucinated_words"] = sum(len(h.split()) for h in hyps_n)
        res["hallucinations"] = {h["id"]: h["hyp"][:200] for h in hyps}
        return res
    keep = [(r, h) for r, h in zip(refs_n, hyps_n) if r]
    refs_k, hyps_k = [r for r, _ in keep], [h if h else "" for _, h in keep]
    w = jiwer.process_words(refs_k, hyps_k)
    c = jiwer.process_characters(refs_k, hyps_k)
    res.update({"wer": round(100 * w.wer, 2), "cer": round(100 * c.cer, 2),
                "insertions": w.insertions, "deletions": w.deletions, "substitutions": w.substitutions,
                "ref_words": sum(len(r.split()) for r in refs_k)})
    return res


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--data-dir", required=True, type=Path)
    ap.add_argument("--hyps-dir", required=True, type=Path, nargs="+")
    ap.add_argument("--out", type=Path)
    a = ap.parse_args()
    manifests = {}
    for m in (a.data_dir / "prepared").glob("*.jsonl"):
        manifests[m.stem] = {r["id"]: r for r in map(json.loads, open(m))}
    rows = []
    for hd in a.hyps_dir:
        for f in sorted(hd.glob("*__*.jsonl")):
            model, dset = f.stem.split("__", 1)
            if dset not in manifests:
                continue
            row = {"model": model, "runtime": hd.name, "dataset": dset, **score_file(f, manifests[dset])}
            rows.append(row)
            extra = (f"wer={row['wer']:6.2f} cer={row['cer']:5.2f} ins={row['insertions']}"
                     if "wer" in row else f"hallucinated_words={row['hallucinated_words']}")
            print(f"{hd.name:14s} {model:28s} {dset:10s} n={row['utterances']:3d} {extra} speed={row['realTimeFactor']}x")
    if a.out:
        a.out.write_text(json.dumps(rows, indent=1, ensure_ascii=False) + "\n")


if __name__ == "__main__":
    main()
