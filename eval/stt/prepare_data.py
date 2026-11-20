# /// script
# requires-python = ">=3.11"
# dependencies = ["numpy>=1.26", "soundfile>=0.12", "pyarrow>=15"]
# ///
"""Download and prepare the Finnish STT evaluation sets.

Everything is written under --data-dir (never into the repo). Selections are
deterministic (sha1 ordering), so re-running gives the same utterances.

Sets (one manifest jsonl each, rows: id, audio, duration, ref, ...):
  fleurs     google/fleurs fi_fi test, 200 utterances (one per sentence id)
  voxpopuli  facebook/voxpopuli fi test, 200 utterances <= 30 s
  skn        GAIK-project/skn-finnish-dialects-asr test, 200 spontaneous dialect-interview segments
  longform   LibriVox "Keisarin uudet vaatteet" (Andersen, transl. Talvio; public domain), ~10 min,
             reference text from Project Gutenberg #53484
  silence    digital silence, faint white noise, louder brown "room" noise (no speech)
  pauses     10 FLEURS utterances separated by 15-40 s of near-silent noise
  long60     60-minute concatenation of FLEURS test utterances (for the single-request test)

Usage: uv run prepare_data.py --data-dir /path/outside/repo
"""
from __future__ import annotations

import argparse
import csv
import hashlib
import io
import json
import re
import subprocess
import tarfile
import urllib.request
from pathlib import Path

import numpy as np
import pyarrow.parquet as pq
import soundfile as sf

SR = 16000
N_PER_SET = 200

URLS = {
    "fleurs_tsv": "https://huggingface.co/datasets/google/fleurs/resolve/main/data/fi_fi/test.tsv",
    "fleurs_tar": "https://huggingface.co/datasets/google/fleurs/resolve/main/data/fi_fi/audio/test.tar.gz",
    "voxpopuli": "https://huggingface.co/datasets/facebook/voxpopuli/resolve/main/fi/test-00000-of-00001.parquet",
    "skn": "https://huggingface.co/datasets/GAIK-project/skn-finnish-dialects-asr/resolve/main/data/test-00000-of-00001.parquet",
    "longform_mp3": "https://archive.org/download/satujajatarinoitai_2507_librivox/satujajatarinoitai_09_andersen_64kb.mp3",
    # gutenberg.org itself is sometimes in maintenance; pglaf.org is the official mirror.
    "longform_txt": "https://gutenberg.pglaf.org/5/3/4/8/53484/53484-0.txt",
}


def sha(s: str) -> str:
    return hashlib.sha1(s.encode()).hexdigest()


def fetch(url: str, dest: Path) -> Path:
    if dest.exists() and dest.stat().st_size > 0:
        return dest
    dest.parent.mkdir(parents=True, exist_ok=True)
    print(f"download {url}")
    tmp = dest.with_suffix(dest.suffix + ".part")
    with urllib.request.urlopen(url) as r, open(tmp, "wb") as f:
        while chunk := r.read(1 << 20):
            f.write(chunk)
    tmp.rename(dest)
    return dest


def decode_bytes(data: bytes) -> np.ndarray:
    """Decode any audio bytes to 16 kHz mono float32 with ffmpeg."""
    p = subprocess.run(
        ["ffmpeg", "-nostdin", "-loglevel", "error", "-i", "pipe:0", "-ac", "1", "-ar", str(SR), "-f", "f32le", "pipe:1"],
        input=data, capture_output=True, check=True)
    return np.frombuffer(p.stdout, dtype=np.float32)


def write_wav(path: Path, audio: np.ndarray) -> float:
    path.parent.mkdir(parents=True, exist_ok=True)
    sf.write(path, np.clip(audio, -1, 1), SR, subtype="PCM_16")
    return len(audio) / SR


def write_manifest(out: Path, rows: list[dict]) -> None:
    with open(out, "w") as f:
        for r in rows:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")
    print(f"{out.name}: {len(rows)} rows, {sum(r['duration'] for r in rows) / 60:.1f} min")


def prep_fleurs(raw: Path, out: Path) -> list[dict]:
    tsv = fetch(URLS["fleurs_tsv"], raw / "fleurs" / "test.tsv")
    tar = fetch(URLS["fleurs_tar"], raw / "fleurs" / "test.tar.gz")
    rows = list(csv.reader(open(tsv, encoding="utf-8"), delimiter="\t", quoting=csv.QUOTE_NONE))
    # all utterances, ordered by file name (used for pauses/long60)
    all_utts = sorted(({"sid": r[0], "file": r[1], "ref": r[2]} for r in rows), key=lambda r: r["file"])
    wanted = {u["file"] for u in all_utts}
    audio = {}
    with tarfile.open(tar) as t:
        for m in t:
            name = Path(m.name).name
            if m.isfile() and name in wanted:
                audio[name] = decode_bytes(t.extractfile(m).read())
    for u in all_utts:
        u["audio_data"] = audio[u["file"]]
    # one utterance per sentence id (smallest sha1 of file name), then 200 sentence ids by sha1
    by_sid: dict[str, dict] = {}
    for u in all_utts:
        if u["sid"] not in by_sid or sha(u["file"]) < sha(by_sid[u["sid"]]["file"]):
            by_sid[u["sid"]] = u
    chosen = sorted(by_sid.values(), key=lambda u: sha("fleurs:" + u["sid"]))[:N_PER_SET]
    man = []
    for u in chosen:
        p = out / "fleurs" / u["file"]
        d = write_wav(p, u["audio_data"])
        man.append({"id": u["file"].removesuffix(".wav"), "audio": str(p), "duration": d, "ref": u["ref"]})
    write_manifest(out / "fleurs.jsonl", man)
    return all_utts


def prep_parquet(name: str, raw: Path, out: Path, id_col: str, text_col: str, keep=lambda r: True) -> None:
    src = fetch(URLS[name], raw / name / "test.parquet")
    t = pq.read_table(src)
    rows = [r for r in t.to_pylist() if keep(r) and (r[text_col] or "").strip()]
    rows.sort(key=lambda r: sha(f"{name}:{r[id_col]}"))
    man = []
    for r in rows:
        if len(man) >= N_PER_SET:
            break
        a = decode_bytes(r["audio"]["bytes"])
        if len(a) / SR > 30.0:
            continue
        fid = re.sub(r"[^A-Za-z0-9_.-]", "_", r[id_col])
        p = out / name / f"{fid}.wav"
        d = write_wav(p, a)
        man.append({"id": fid, "audio": str(p), "duration": d, "ref": r[text_col]})
    write_manifest(out / f"{name}.jsonl", man)


def prep_longform(raw: Path, out: Path) -> None:
    mp3 = fetch(URLS["longform_mp3"], raw / "longform" / "keisari.mp3")
    txt = fetch(URLS["longform_txt"], raw / "longform" / "andersen_53484.txt")
    text = txt.read_text(encoding="utf-8").replace("\r\n", "\n")
    start = text.index("KEISARIN UUDET VAATTEET.\n")
    end = text.index("ONNETTAREN KALOSSIT,", start)
    ref = " ".join(text[start:end].split())
    a = decode_bytes(mp3.read_bytes())
    p = out / "longform" / "keisari.wav"
    d = write_wav(p, a)
    write_manifest(out / "longform.jsonl", [{
        "id": "keisarin_uudet_vaatteet", "audio": str(p), "duration": d, "ref": ref,
        "note": "LibriVox reading; audio adds a LibriVox intro/outro and the 1914 spelling differs "
                "from modern Finnish, so WER here is a relative, not absolute, number."}])


def noise(n: int, rng: np.random.Generator, kind: str, dbfs: float) -> np.ndarray:
    x = rng.standard_normal(n).astype(np.float32)
    if kind == "brown":
        x = np.cumsum(x)
        x = x - np.convolve(x, np.ones(SR) / SR, mode="same")  # remove DC drift
    x = x / (np.sqrt(np.mean(x ** 2)) + 1e-9)
    return x * (10 ** (dbfs / 20))


def prep_synthetic(fleurs_all: list[dict], out: Path) -> None:
    rng = np.random.default_rng(1234)
    sil = []
    for name, audio in [
        ("digital_silence_60s", np.zeros(60 * SR, np.float32)),
        ("white_noise_-60dBFS_60s", noise(60 * SR, rng, "white", -60)),
        ("brown_room_noise_-45dBFS_120s", noise(120 * SR, rng, "brown", -45)),
    ]:
        p = out / "silence" / f"{name}.wav"
        sil.append({"id": name, "audio": str(p), "duration": write_wav(p, audio), "ref": ""})
    write_manifest(out / "silence.jsonl", sil)

    # speech with long pauses: 10 utterances not in the 200-utterance FLEURS set order
    pick = sorted(fleurs_all, key=lambda u: sha("pauses:" + u["file"]))[:10]
    parts, refs, spans, t = [], [], [], 0.0
    for i, u in enumerate(pick):
        gap = noise(int(rng.uniform(15, 40) * SR), rng, "white", -60)
        parts.append(gap); t += len(gap) / SR
        parts.append(u["audio_data"]); spans.append([round(t, 2), round(t + len(u["audio_data"]) / SR, 2)])
        t += len(u["audio_data"]) / SR
        refs.append(u["ref"])
    tail = noise(30 * SR, rng, "white", -60)
    parts.append(tail)
    p = out / "pauses" / "pauses.wav"
    d = write_wav(p, np.concatenate(parts))
    write_manifest(out / "pauses.jsonl", [{"id": "pauses", "audio": str(p), "duration": d,
                                           "ref": " ".join(refs), "speech_spans": spans}])

    # 60-minute file: FLEURS test utterances in file-name order with 0.3-1.5 s gaps
    parts, refs, t = [], [], 0.0
    for u in fleurs_all:
        if t >= 3600:
            break
        g = noise(int(rng.uniform(0.3, 1.5) * SR), rng, "white", -60)
        parts += [u["audio_data"], g]
        t += (len(u["audio_data"]) + len(g)) / SR
        refs.append(u["ref"])
    a = np.concatenate(parts)[: 3600 * SR]
    p = out / "long60" / "long60.wav"
    d = write_wav(p, a)
    write_manifest(out / "long60.jsonl", [{"id": "long60", "audio": str(p), "duration": d,
                                           "ref": " ".join(refs),
                                           "note": "last utterance may be cut at 3600 s"}])


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--data-dir", required=True, type=Path)
    a = ap.parse_args()
    raw, out = a.data_dir / "raw", a.data_dir / "prepared"
    out.mkdir(parents=True, exist_ok=True)
    fleurs_all = prep_fleurs(raw, out)
    prep_parquet("voxpopuli", raw, out, "audio_id", "raw_text")
    prep_parquet("skn", raw, out, "id", "text_normalized")
    prep_longform(raw, out)
    prep_synthetic(fleurs_all, out)


if __name__ == "__main__":
    main()
