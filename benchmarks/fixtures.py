"""Generate a local smoke corpus. No recording or network access is needed."""

import argparse
import array
import hashlib
import json
import subprocess
import tempfile
import wave
from pathlib import Path

RATE = 16_000
CASES = [
    ("ja", "ja", "今日は会議の内容を確認します", 1.0),
    ("en", "en", "We will review the results of the experiment today", 1.0),
    ("negation", "ja", "この方法が優れているとは言えません", 1.0),
    ("short", "ja", "はい", 1.0),
    ("soft", "ja", "少し待ってください", 0.035),
    ("mixed", "ja", "次はロボットのfeedbackとセンサーのテストです", 1.0),
    ("terms", "en", "The robot uses shared control and haptic feedback", 1.0),
    (
        "long",
        "ja",
        "今から実験の手順を説明します最初に机の上にある青い箱を持ち上げて"
        "ゆっくりと右の棚に移動してから元の位置に戻してください"
        "次に赤い箱を隣の机へ移動させてください",
        1.0,
    ),
    ("silence", "ja", "", 0.0),
]


def generate(directory: Path) -> None:
    directory.mkdir(parents=True, exist_ok=False)
    manifest = []
    for key, lang, reference, volume in CASES:
        path = directory / f"{key}.wav"
        samples = array.array("h")
        if reference:
            with tempfile.TemporaryDirectory() as scratch:
                speech = Path(scratch) / "speech.aiff"
                voice = "Kyoko" if lang == "ja" else "Samantha"
                subprocess.run(
                    ["say", "-v", voice, "-o", str(speech), reference], check=True
                )
                pcm = subprocess.check_output(
                    [
                        "ffmpeg",
                        "-v",
                        "error",
                        "-i",
                        str(speech),
                        "-ac",
                        "1",
                        "-ar",
                        str(RATE),
                        "-f",
                        "s16le",
                        "-",
                    ]
                )
                samples.frombytes(pcm)
            # Retain all samples between the first and last audible sample.
            active = [i for i, x in enumerate(samples) if abs(x) >= 100]
            if not active:
                raise RuntimeError(f"No audio from macOS voice {voice}")
            samples = samples[active[0] : active[-1] + 1]
            samples = array.array("h", (round(volume * x) for x in samples))
        lead = RATE // 4
        tail = RATE if reference else RATE * 2
        with wave.open(str(path), "wb") as output:
            output.setparams((1, 2, RATE, 0, "NONE", "not compressed"))
            output.writeframes(bytes(lead * 2) + samples.tobytes() + bytes(tail * 2))
        manifest.append(
            {
                "id": key,
                "file": path.name,
                "sha256": hashlib.sha256(path.read_bytes()).hexdigest(),
                "language": lang,
                "reference": reference,
                "start": lead / RATE,
                "end": (lead + len(samples)) / RATE,
            }
        )
    (directory / "clips.json").write_text(
        json.dumps(manifest, ensure_ascii=False, indent=2) + "\n"
    )
    meeting(directory)


def meeting(directory: Path) -> None:
    """Place a forced cut inside a long sentence, with quiet speech and speaker changes."""
    manifest = {
        row["id"]: row for row in json.loads((directory / "clips.json").read_text())
    }
    cues = []
    with wave.open(str(directory / "meeting.wav"), "wb") as output:
        output.setparams((1, 2, RATE, 0, "NONE", "not compressed"))
        for name in (
            "ja",
            "short",
            "negation",
            "silence",
            "long",
            "soft",
            "en",
            "terms",
            "short",
            "mixed",
            "silence",
            "negation",
            "soft",
            "ja",
        ):
            clip = manifest[name]
            offset = output.tell() / RATE
            with wave.open(str(directory / clip["file"]), "rb") as source:
                output.writeframes(source.readframes(source.getnframes()))
            cues.append(
                {
                    "id": name,
                    "start": offset + clip["start"],
                    "end": offset + clip["end"],
                    "language": clip["language"],
                    "reference": clip["reference"],
                }
            )
    (directory / "meeting.json").write_text(
        json.dumps(cues, ensure_ascii=False, indent=2) + "\n"
    )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    generate(parser.parse_args().directory)
