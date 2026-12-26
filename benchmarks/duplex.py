"""Replay synthetic close-mic tracks with isolated, overlapping and duplicated speech."""

from __future__ import annotations

import argparse
import array
import hashlib
import json
import random
import subprocess
import sys
import tempfile
import wave
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from benchmarks.asr import RATE, units

ROOT = Path(__file__).resolve().parents[1]
CONDITIONS = {
    "clean": (0, 0),
    "mild": (0.18, 0.12),
    "strong": (0.44, 0.30),
    "duplicate": (1, 1),
}


def tracks(directory: Path) -> tuple[list[int], list[int], dict[str, str]]:
    rows = {
        row["id"]: row for row in json.loads((directory / "clips.json").read_text())
    }

    def load(language, starts):
        path = directory / f"{language}.wav"
        if hashlib.sha256(path.read_bytes()).hexdigest() != rows[language]["sha256"]:
            raise ValueError("fixture hash mismatch")
        with wave.open(str(path)) as wav:
            if (
                wav.getparams()[:3] != (1, 2, RATE)
                or not 0 < wav.getnframes() <= 4.6 * RATE
            ):
                raise ValueError("expected a short mono 16 kHz PCM16 clip")
            samples = array.array("h", wav.readframes(wav.getnframes()))
        result = [0] * (16 * RATE)
        for start in starts:
            position = round(start * RATE)
            result[position : position + len(samples)] = samples
        return result

    return (
        load("ja", [0.3, 10]),
        load("en", [5.25, 10.6]),
        {language: rows[language]["reference"] for language in ("ja", "en")},
    )


def write_pair(root: Path, a: list[int], b: list[int], condition: str) -> None:
    # Include a secondary reflection and deterministic independent noise.
    randomizer = random.Random(23)
    x, y = CONDITIONS[condition]
    for side, direct, other, gain, delay in (
        ("local", a, b, x, 39),
        ("peer", b, a, y, 57),
    ):
        pcm = array.array("h")
        for i, value in enumerate(direct):
            if gain == 1:
                value += other[i]
            elif gain:
                leak = other[i - delay] if i >= delay else 0
                reflection = other[i - delay - 130] if i >= delay + 130 else 0
                value += round(
                    gain * (leak + 0.25 * reflection) + randomizer.gauss(0, 9)
                )
            pcm.append(max(-32768, min(32767, value)))
        with wave.open(str(root / f"{side}.wav"), "wb") as wav:
            wav.setparams((1, 2, RATE, 0, "NONE", ""))
            wav.writeframes(pcm.tobytes())


def score(events: list[dict], reference: dict[str, str], *, duplicate: bool) -> dict:
    expected = (
        set() if duplicate else {("local", 0), ("peer", 1), ("local", 2), ("peer", 2)}
    )
    wrong = extra = translated = 0
    for event in events:
        c = event["caption"]
        if not c["translationComplete"] or c["stage"] != "final":
            continue
        translated += 1
        side = event["side"]
        slot = int((c["start"] + c["end"]) / 10)
        if (side, slot) not in expected:
            extra += 1
            continue
        expected.remove((side, slot))
        source, target = ("ja", "en") if side == "local" else ("en", "ja")
        wrong += int(
            (event["from"], event["to"]) != (source, target)
            or units(c["source"], source) != units(reference[source], source)
            or not c["translation"].strip()
        )
    return {
        "translations": translated,
        "unexpected": extra,
        "missing": len(expected),
        "mismatched": wrong,
    }


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument(
        "--conditions", nargs="+", choices=list(CONDITIONS), default=list(CONDITIONS)
    )
    parser.add_argument("--suppress-bleed", action="store_true")
    parser.add_argument("--model", default="cohere-transcribe-2.0-nano")
    args = parser.parse_args()
    a, b, reference = tracks(args.directory)
    with tempfile.TemporaryDirectory() as base:
        directory = Path(base)
        command = [
            str(ROOT / "jimaku"),
            "duplex",
            "--local-file",
            str(directory / "local.wav"),
            "--peer-file",
            str(directory / "peer.wav"),
            "--json",
            "--engine",
            "speechcpp",
            "--speech-model",
            args.model,
        ]
        if args.suppress_bleed:
            command.append("--suppress-bleed")
        for condition in args.conditions:
            write_pair(directory, a, b, condition)
            proc = subprocess.run(
                command, check=True, stdout=subprocess.PIPE, text=True, timeout=180
            )
            events = [json.loads(line) for line in proc.stdout.splitlines()]
            result = score(events, reference, duplicate=condition == "duplicate")
            print(
                json.dumps(
                    dict(
                        condition=condition,
                        filtered=args.suppress_bleed,
                        model=args.model,
                        **result,
                    )
                ),
                flush=True,
            )


if __name__ == "__main__":
    main()
