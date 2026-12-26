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
from benchmarks.isolation_asr import scores
from runtime.isolation_worker import PACKET, Utterances
from runtime.separate import RATE, Separator, pcm16, read_pcm, samples
from runtime.speaker_context import load_context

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
OTHER_REPLIES = [
    ("Flo (日本語（日本）)", "そうです"),
    ("Grandma (日本語（日本）)", "いいえ"),
    ("Rocko (英語（アメリカ）)", "Okay."),
    ("Daniel", "No."),
]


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


def overlap_gains(primary, other, gap, output):
    """Measure both components inside the overlap, independently of its tail."""
    import numpy as np

    start = len(primary) + round(gap * RATE)
    begin = max(0, start)
    end = min(len(primary), start + len(other))
    if end - begin < RATE // 50:
        return None
    # Use the same gain and the same lead-in as interrupts().
    sources = (
        np.stack((primary[begin:end], other[begin - start : end - start]), axis=1) / 2
    )
    if (np.mean(sources**2, axis=0) <= 0.002**2).any():
        return None
    section = output[RATE // 2 + begin : RATE // 2 + end]
    gain, _, rank, _ = np.linalg.lstsq(sources, section, rcond=None)
    if rank != 2:
        return None
    return dict(
        samples=len(section), primaryGain=float(gain[0]), otherGain=float(gain[1])
    )


def streaming(model, x, *, checks=None, refine=None, baseline=None):
    def compare(current, tracks, views, tails, retry):
        # The cursor still points at this utterance, including preceding
        # silence. Snapshot before refinement, with identical quantization.
        assert baseline is not None and refine is not None
        start = processor.start
        end = start + len(current)
        baseline[:, start:end] = samples(pcm16(tracks).tobytes()).reshape(tracks.shape)
        return refine(current, tracks, views, tails, retry)

    if baseline is not None:
        if refine is None or baseline.shape != (2, len(x)):
            raise ValueError("baseline requires a refinement and two aligned tracks")
        baseline.fill(0)
    processor = Utterances(
        model.run, refine=compare if baseline is not None else refine
    )
    raw = pcm16(x).tobytes()
    out = bytearray()

    def collect(event):
        out.extend(base64.b64decode(event["pcm"]))
        if checks is not None:
            checks.extend(event["checks"])

    try:
        for start in range(0, len(raw), 2 * PACKET):
            collect(processor.push(raw[start : start + 2 * PACKET]))
        collect(processor.push(b"", final=True))
    finally:
        processor.refine = None
    if len(out) != 2 * len(raw):
        raise ValueError("output timeline drift")
    return samples(out).reshape(-1, 2).T


def intrusion(run, source, cues, kind, sdk=None):
    import numpy as np

    if kind == "short":
        voices = SHORT_REPLIES
        gaps = (-0.16, -0.08, -0.04, -0.02, 0, 0.02, 0.04, 0.06, 0.08, 0.12)
    elif kind == "replies":
        voices = OTHER_REPLIES
        gaps = (-0.22, -0.07, 0.03, 0.12, 0.28, 0.50)
    else:
        voices = INTRUDERS
        gaps = (-1.2, -0.35, 0, 0.1, 0.65)
    n = false_side = intrusion_count = lost = evaluated = 0
    overlaps = mixed_voice = 0
    totals = {}
    for voice, line in voices:
        other = samples(render(voice, line).tobytes())
        for i, key in enumerate(("a", "b")):
            targets = [cue for cue in cues if cue["speaker"] == key]
            cue = targets[1 if kind == "replies" else 0]
            # Round both endpoints to 10 ms for reproducible offset sweeps.
            first, last = (round(round(cue[k], 2) * RATE) for k in ("start", "end"))
            primary = source[key][first:last]
            records = []
            windows = []
            for gap in gaps:
                audio, exclusive = interrupts(primary, other, gap)
                out, checks = run(audio)
                overlap = overlap_gains(primary, other, gap, out[i])
                if overlap is not None:
                    overlaps += 1
                    mixed_voice += int(abs(overlap["otherGain"]) > 0.1)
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
                records.append(
                    dict(
                        speaker=key,
                        other=voice.split()[0],
                        gap=gap,
                        absentAudio=absent,
                        missing=bool(missing),
                        residualRatio=ratio,
                        overlap=overlap,
                        **({"isolationChecks": checks} if checks is not None else {}),
                    )
                )
                if sdk is not None:
                    windows.append(out[i])
            if sdk is not None:
                checked = scores(sdk, ("ja", "en")[i], cue["text"], windows)
                for record, result in zip(records, checked, strict=True):
                    record["asr"] = result
                    for name, metrics in result.items():
                        total = totals.setdefault(
                            name,
                            dict(
                                cases=0,
                                mismatched=0,
                                withInsertions=0,
                                withDeletions=0,
                                empty=0,
                            ),
                        )
                        total["cases"] += 1
                        total["mismatched"] += int(metrics["edits"] > 0)
                        total["withInsertions"] += int(metrics["inserted"] > 0)
                        total["withDeletions"] += int(metrics["deleted"] > 0)
                        total["empty"] += int(metrics["empty"])
            for record in records:
                print(json.dumps(record), flush=True)
    print(
        json.dumps(
            dict(
                cases=n,
                absentAudio=false_side,
                missing=lost,
                exclusiveCases=evaluated,
                residualAbove10Percent=intrusion_count,
                overlapCases=overlaps,
                overlapOtherGainAbove10Percent=mixed_voice,
                **({"asr": totals} if totals else {}),
            )
        )
    )


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--intruders", choices=("varied", "short", "replies"))
    parser.add_argument("--stream", action="store_true")
    parser.add_argument("--speaker-context", action="store_true")
    parser.add_argument(
        "--check-asr",
        action="store_true",
        help="check inserted and missing text with Nano and with Haas on Japanese",
    )
    args = parser.parse_args()
    directory = args.directory
    os.environ.update(HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1")
    state = Path(
        os.environ.get(
            "JIMAKU_STATE", Path.home() / "Library/Application Support/jimaku"
        )
    )
    if args.check_asr and not args.intruders:
        parser.error("--check-asr requires --intruders")
    if args.speaker_context and not args.stream:
        parser.error("--speaker-context requires --stream")
    refs = [samples(read_pcm(directory / f"ref-{s}.wav", 30)) for s in "ab"]
    model = Separator(state.resolve() / "models", refs)
    refine = (
        load_context(state.resolve() / "models", model.matcher, refs).refine
        if args.speaker_context
        else None
    )

    def run(x):
        if args.stream:
            checks = []
            return streaming(model, x, checks=checks, refine=refine), checks
        return model.run(x)[0], None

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
        sdk = state / "speech/0.20.1" if args.check_asr else None
        intrusion(run, source, cues, args.intruders, sdk=sdk)
        return

    for key, x in source.items():
        out, _ = run(x)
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
