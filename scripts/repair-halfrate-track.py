#!/usr/bin/env -S uv run --quiet --script
# /// script
# requires-python = ">=3.10"
# dependencies = ["numpy", "scipy"]
# ///
"""Repairs a track recorded while the source ran at half the assumed sample rate.

Before the capture measured the real rate, a system track recorded through
Bluetooth headphones in call mode (the output drops to 24 kHz while the tap
still reports 48 kHz) was stored wrong: every 0.42 s of the 16 kHz file holds
0.21 s of audio played at double speed followed by 0.21 s of padded zeros.
Nothing is lost except bandwidth: the audio blocks are consecutive, so the
track is the real signal sampled at 8 kHz with a block of zeros after every
block of audio.

This removes the padding and resamples the rest from 8 kHz to 16 kHz. The
result has the original length and timing and telephone bandwidth (4 kHz).

    scripts/repair-halfrate-track.py IN.wav OUT.wav

Exits with status 3, writing nothing, when the file does not show the pattern
(less than 20% of it is padding blocks).
"""
import sys
import wave

import numpy as np
from scipy.signal import resample_poly

PAD = 3360  # samples of zeros the capture wrote per gap (0.21 s at 16 kHz)
PERIOD = 2 * PAD


def zero_runs(samples: np.ndarray, minimum: int) -> list[tuple[int, int]]:
    """(start, length) of every run of exact zeros at least `minimum` long."""
    zero = np.concatenate(([0], (samples == 0).astype(np.int8), [0]))
    edges = np.diff(zero)
    starts = np.flatnonzero(edges == 1)
    ends = np.flatnonzero(edges == -1)
    return [(int(s), int(e - s)) for s, e in zip(starts, ends) if e - s >= minimum]


def padding_mask(samples: np.ndarray) -> np.ndarray:
    """True for the samples that are padding.

    A run of zeros that is one block long is one padding block. A longer run is
    padding and silent audio alternating; which block comes first follows from
    the rhythm of the padding before it, and at worst shifts the audio by 0.21 s.
    """
    mask = np.zeros(len(samples), dtype=bool)
    expected = None  # where the next padding block should start
    for start, length in zero_runs(samples, PAD):
        blocks = max(1, round(length / PAD))
        if blocks == 1:
            first = start
        else:
            # Offset of the first padding block inside the run: 0 or one block.
            first = start
            if expected is not None and (expected - start) % PERIOD >= PAD // 2 and (expected - start) % PERIOD < PAD + PAD // 2:
                first = start + PAD
        position = first
        while position + PAD <= start + length:
            mask[position : position + PAD] = True
            position += PERIOD
        expected = position
    return mask


def main() -> int:
    if len(sys.argv) != 3:
        print(__doc__, file=sys.stderr)
        return 2
    source, target = sys.argv[1], sys.argv[2]
    with wave.open(source, "rb") as reader:
        if (reader.getframerate(), reader.getnchannels(), reader.getsampwidth()) != (16000, 1, 2):
            print("expected 16 kHz mono 16-bit audio", file=sys.stderr)
            return 2
        samples = np.frombuffer(reader.readframes(reader.getnframes()), dtype=np.int16)
    mask = padding_mask(samples)
    share = float(mask.mean()) if len(samples) else 0.0
    print(f"{source}: {len(samples) / 16000:.1f} s, {share:.1%} padding in {int(mask.sum()) // PAD} block(s)")
    if share < 0.2:
        print("this file does not show the half-rate pattern; nothing written", file=sys.stderr)
        return 3
    audio = samples[~mask].astype(np.float64)
    repaired = resample_poly(audio, 2, 1)
    repaired = np.clip(np.round(repaired), -32768, 32767).astype(np.int16)
    if len(repaired) < len(samples):
        repaired = np.concatenate((repaired, np.zeros(len(samples) - len(repaired), dtype=np.int16)))
    drift = (len(repaired) - len(samples)) / 16000
    repaired = repaired[: len(samples)]
    with wave.open(target, "wb") as writer:
        writer.setnchannels(1)
        writer.setsampwidth(2)
        writer.setframerate(16000)
        writer.writeframes(repaired.tobytes())
    print(f"{target}: {len(repaired) / 16000:.1f} s written (length differed by {drift:+.2f} s before trimming)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
