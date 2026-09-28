#!/usr/bin/env python3
"""Derive four-second MIDI 38/37 Normal and Dry tones by varispeed.

The existing MIDI 39 (Short3) master is untouched. Varying playback speed
lowers pitch and lengthens the envelope; the result is trimmed and faded to
the four-second phone-bank contract. Musical acceptance still needs audition.
"""
from __future__ import annotations

import hashlib
import json
import math
import shutil
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PHONE = ROOT / "Software/Singer-Client/available-sounds/primerTones"
MAC = ROOT / "Software/Conductor-MacOS/FlashlightsInTheDark_MacOS/Audio/primerTones"
BANK = ROOT / "Software/Singer-Client/assets/primer_banks.json"


def run(*command: str) -> None:
    subprocess.run(command, check=True, capture_output=True, text=True)


def derive(source: Path, output: Path, semitones: int) -> None:
    factor = 2 ** (-semitones / 12)
    with tempfile.TemporaryDirectory(prefix="flashlights-low-primer-") as temp:
        candidate = Path(temp) / output.name
        run("ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-i", str(source),
            "-af", f"asetrate=48000*{factor:.12f},aresample=48000,atrim=0:4,afade=t=out:st=3.5:d=0.5",
            "-ar", "48000", "-ac", "2", "-codec:a", "libmp3lame", "-b:a", "320k", str(candidate))
        probe = subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=duration",
                                "-of", "default=noprint_wrappers=1:nokey=1", str(candidate)],
                               check=True, capture_output=True, text=True)
        if not math.isclose(float(probe.stdout), 4, abs_tol=0.03):
            raise ValueError(f"Unexpected tone duration: {candidate}")
        run("ffmpeg", "-v", "error", "-xerror", "-i", str(candidate), "-f", "null", "-")
        output.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(candidate, output)


def main() -> None:
    bank = json.loads(BANK.read_text())
    for semitones, short in ((1, 2), (2, 1)):
        for suffix in ("", "_dry"):
            name = f"Short{short}{suffix}.mp3"
            derive(PHONE / f"Short3{suffix}.mp3", PHONE / name, semitones)
            shutil.copyfile(PHONE / name, MAC / name)
            key = f"available-sounds/primerTones/{name}"
            bank["assets"][key] = hashlib.sha256((PHONE / name).read_bytes()).hexdigest()
    bank["lowestMidiNote"] = 37
    BANK.write_text(json.dumps(bank, sort_keys=True, separators=(",", ":")) + "\n")
    print("Derived MIDI 38 and 37 Normal/Dry tones; updated phone bank and Mac copies")


if __name__ == "__main__":
    main()
