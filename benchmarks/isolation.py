"""Measure retained speech, absent-side audio and intrusion in synthetic dialogue."""

from __future__ import annotations

import argparse
import base64
import json
import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from benchmarks.fixtures import render
from runtime.isolation_worker import PACKET, Utterances
from runtime.separate import RATE, Separator, pcm16, read_pcm, samples

INTRUDERS = [
    ("Daniel", "The meeting will take place at the station this afternoon"),
    ("Flo (日本語（日本）)", "ミーティングの時間を確認しましょう"),
    ("Shelley (日本語（日本）)", "明日は会議室で実験を行います"),
    (
        "Sandy (英語（アメリカ）)",
        "We can check the results of our experiment together.",
    ),
    ("Reed (日本語（日本）)", "はい"),
]
SHORT_REPLIES = [
    (f"{name} (日本語（日本）)", "はい")
    for name in ("Reed", "Eddy", "Grandma", "Rocko", "Flo", "Shelley", "Sandy")
] + [("Daniel", "Yes.")]


def interrupts(primary, unknown, gap):
    import numpy as np

    offset = RATE // 2
    end = offset + len(primary)
    start = end + round(gap * RATE)
    if start < 0:
        raise ValueError("negative onset")
    stop = start + len(unknown)
    mixed = np.zeros(max(end, stop) + 3 * RATE // 4, dtype=np.float32)
    mixed[offset:end] = primary / 2
    mixed[start:stop] += unknown / 2
    return mixed, slice(max(end, start), stop)


def streaming(model, x):
    processor = Utterances(model.run)
    raw = pcm16(x).tobytes()
    out = bytearray()
    for start in range(0, len(raw), 2 * PACKET):
        event = processor.push(raw[start : start + 2 * PACKET])
        out.extend(base64.b64decode(event["pcm"]))
    out.extend(base64.b64decode(processor.push(b"", final=True)["pcm"]))
    if len(out) != 2 * len(raw):
        raise ValueError("output timeline drift")
    return samples(out).reshape(-1, 2).T


def intrusion(run, source, cues, short):
    import numpy as np

    if short:
        voices = SHORT_REPLIES
        gaps = (-0.16, -0.08, -0.04, -0.02, 0, 0.02, 0.04, 0.06, 0.08, 0.12)
    else:
        voices = INTRUDERS
        gaps = (-1.2, -0.35, 0, 0.1, 0.65)
    n = false_side = intrusion_count = lost = evaluated = 0
    for voice, line in voices:
        other = samples(render(voice, line).tobytes())
        for i, key in enumerate(("a", "b")):
            cue = next(cue for cue in cues if cue["speaker"] == key)
            # Round both endpoints to 10 ms for reproducible offset sweeps.
            first, last = (round(round(cue[k], 2) * RATE) for k in ("start", "end"))
            primary = source[key][first:last]
            for gap in gaps:
                audio, exclusive = interrupts(primary, other, gap)
                out = run(audio)
                reference = np.linalg.norm(audio[exclusive])
                ratio = None
                if reference > 0:
                    ratio = float(np.linalg.norm(out[:, exclusive]) / reference)
                    evaluated += 1
                    intrusion_count += int(ratio > 0.1)
                missing = np.max(np.abs(out[i])) < 0.01
                absent = bool(out[1 - i].any())
                n += 1
                lost += int(missing)
                false_side += int(absent)
                print(
                    json.dumps(
                        dict(
                            speaker=key,
                            other=voice.split()[0],
                            gap=gap,
                            absentAudio=absent,
                            missing=bool(missing),
                            residualRatio=ratio,
                        )
                    ),
                    flush=True,
                )
    print(
        json.dumps(
            dict(
                cases=n,
                absentAudio=false_side,
                missing=lost,
                exclusiveCases=evaluated,
                residualAbove10Percent=intrusion_count,
            )
        )
    )


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--intruders", choices=("varied", "short"))
    parser.add_argument("--stream", action="store_true")
    args = parser.parse_args()
    directory = args.directory
    os.environ.update(HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1")
    state = Path(
        os.environ.get(
            "JIMAKU_STATE", Path.home() / "Library/Application Support/jimaku"
        )
    )
    refs = [samples(read_pcm(directory / f"ref-{s}.wav", 30)) for s in "ab"]
    model = Separator(state.resolve() / "models", refs)

    def run(x):
        return streaming(model, x) if args.stream else model.run(x)[0]

    cues = json.loads((directory / "turns.json").read_text())
    source = {
        key: samples(read_pcm(directory / f"{key}.wav", 60))
        for key in ("a", "b", "mix")
    }
    if (directory / "unknown.wav").is_file():
        source["unknown"] = samples(read_pcm(directory / "unknown.wav", 60))
    if args.intruders:
        if "unknown" not in source:
            parser.error("--intruders requires the bilingual fixture")
        intrusion(run, source, cues, args.intruders == "short")
        return

    for key, x in source.items():
        out = run(x)
        if out.shape != (2, len(x)):
            raise ValueError("output timeline drift")
        for i, speaker in enumerate("ab"):
            expected = [
                cue
                for cue in cues
                if cue["speaker"] == speaker and key in ("mix", speaker)
            ]
            energy = []
            for cue in expected:
                start, stop = (round(cue[k] * RATE) for k in ("start", "end"))
                y = out[i, start:stop]
                energy.append(float(y @ y))
            print(
                json.dumps(
                    dict(
                        track=key,
                        speaker=speaker,
                        expected=len(expected),
                        nonSilentCues=sum(v > 0 for v in energy),
                        absentAudio=not expected and bool(out[i].any()),
                    )
                ),
                flush=True,
            )


if __name__ == "__main__":
    main()
