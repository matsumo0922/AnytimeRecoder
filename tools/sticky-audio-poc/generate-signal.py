#!/usr/bin/env python3
"""Generate the frozen mono 16 kHz PCM16 known-signal WAV."""
import argparse
import hashlib
import math
import struct
import wave

EXPECTED_SHA256 = "f78463d4837a8fff066c05398a344e1897b5a62e3cb7e8780730d5488790dd82"


def generate(path: str) -> None:
    samples: list[int] = []
    for frequency in (660, 880, 660):
        samples.extend(int(12000 * math.sin(2 * math.pi * frequency * index / 16000)) for index in range(3200))
        samples.extend([0] * 1600)
    with wave.open(path, "wb") as output:
        output.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
        output.writeframes(struct.pack(f"<{len(samples)}h", *samples))
    with open(path, "rb") as generated:
        actual = hashlib.sha256(generated.read()).hexdigest()
    if actual != EXPECTED_SHA256:
        raise SystemExit(f"known-signal hash mismatch: {actual}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("output")
    generate(parser.parse_args().output)
