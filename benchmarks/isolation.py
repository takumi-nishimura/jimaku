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
from runtime.separate import (
    FRAME,
    RATE,
    Separator,
    blocks,
    level,
    pcm16,
    read_pcm,
    samples,
)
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


def streaming(model, x, *, checks=None, refine=None, baseline=None, three_way=None):
    def process(current, tracks, views, tails, retry, *, overlaps):
        # The cursor still points at this utterance, including preceding
        # silence. Snapshot before refinement, with identical quantization.
        assert refine is not None
        if baseline is not None:
            start = processor.start
            end = start + len(current)
            baseline[:, start:end] = samples(pcm16(tracks).tobytes()).reshape(
                tracks.shape
            )
        if three_way is not None:
            return refine(current, tracks, views, tails, retry, overlaps=overlaps)
        return refine(current, tracks, views, tails, retry)

    if baseline is not None:
        if refine is None or baseline.shape != (2, len(x)):
            raise ValueError("baseline requires a refinement and two aligned tracks")
        baseline.fill(0)
    processor = Utterances(model.run, refine=process if refine is not None else None)
    raw = pcm16(x).tobytes()
    out = bytearray()

    def collect(event):
        out.extend(base64.b64decode(event["pcm"]))
        if checks is not None:
            checks.extend(event["checks"])
        if three_way is not None:
            three_way.extend(event.get("threeWayOverlap", []))

    try:
        for start in range(0, len(raw), 2 * PACKET):
            collect(processor.push(raw[start : start + 2 * PACKET]))
        collect(processor.push(b"", final=True))
    finally:
        processor.refine = None
    if len(out) != 2 * len(raw):
        raise ValueError("output timeline drift")
    return samples(out).reshape(-1, 2).T


def intrusion_metrics(primary, other, gap, out, side, exclusive, reference):
    """Keep simultaneous speech, isolated intrusion and silence separate."""
    import numpy as np

    return dict(
        absentAudio=bool(out[1 - side].any()),
        missing=bool(np.max(np.abs(out[side])) < 0.01),
        residualRatio=float(np.linalg.norm(out[:, exclusive]) / reference)
        if reference > 0
        else None,
        overlap=overlap_gains(primary, other, gap, out[side]),
    )


def intrusion_summary(records):
    ratios = [r["residualRatio"] for r in records if r["residualRatio"] is not None]
    overlaps = [r["overlap"] for r in records if r["overlap"] is not None]
    totals = {}
    for record in records:
        for name, metrics in record.get("asr", {}).items():
            total = totals.setdefault(
                name,
                dict(cases=0, mismatched=0, withInsertions=0, withDeletions=0, empty=0),
            )
            total["cases"] += 1
            total["mismatched"] += int(metrics["edits"] > 0)
            total["withInsertions"] += int(metrics["inserted"] > 0)
            total["withDeletions"] += int(metrics["deleted"] > 0)
            total["empty"] += int(metrics["empty"])
    return dict(
        cases=len(records),
        absentAudio=sum(r["absentAudio"] for r in records),
        missing=sum(r["missing"] for r in records),
        exclusiveCases=len(ratios),
        residualAbove10Percent=sum(r > 0.1 for r in ratios),
        overlapCases=len(overlaps),
        overlapOtherGainAbove10Percent=sum(abs(r["otherGain"]) > 0.1 for r in overlaps),
        **({"asr": totals} if totals else {}),
    )


def intrusion(run, source, cues, kind, sdk=None, *, paired=False):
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
    measured = []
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
            destinations = []
            for gap in gaps:
                audio, exclusive = interrupts(primary, other, gap)
                baseline = np.empty((2, len(audio)), np.float32) if paired else None
                overlaps = []
                out, checks = run(audio, baseline=baseline, three_way=overlaps)
                reference = np.linalg.norm(audio[exclusive])

                def measure(tracks):
                    row = intrusion_metrics(
                        primary, other, gap, tracks, i, exclusive, reference
                    )
                    if sdk is not None:
                        windows.append(tracks[i])
                        destinations.append(row)
                    return row

                record = measure(out)
                record.update(
                    speaker=key,
                    other=voice.split()[0],
                    gap=gap,
                    threeWayOverlap=overlaps,
                )
                if checks is not None:
                    record["isolationChecks"] = checks
                if baseline is not None:
                    record["withoutContext"] = measure(baseline)
                records.append(record)
            if sdk is not None:
                checked = scores(sdk, ("ja", "en")[i], cue["text"], windows)
                for record, result in zip(destinations, checked, strict=True):
                    record["asr"] = result
            measured.extend(records)
            for record in records:
                print(json.dumps(record, allow_nan=False), flush=True)
    total = intrusion_summary(measured)
    if paired:
        total["withoutContext"] = intrusion_summary(
            [r["withoutContext"] for r in measured]
        )
    print(json.dumps(total))


def overlapping_pair(cues):
    pair = next(
        (
            (a, b)
            for a, b in zip(cues, cues[1:])
            if a["speaker"] == "a"
            and b["speaker"] == "b"
            and a["start"] <= b["start"] < a["end"]
        ),
        None,
    )
    if pair is None:
        raise ValueError("the bilingual fixture needs overlapping enrolled speech")
    return pair


def simultaneous_inputs(source, pair):
    """Keep the first overlapping pair fixed and add a third voice at five offsets."""
    import numpy as np

    origin = round(pair[0]["start"] * RATE) - RATE // 2
    onset = round(pair[1]["start"] * RATE) - origin
    stop = max(round(cue["end"] * RATE) for cue in pair) - origin
    other = source["unknown"]
    size = max(stop, onset + RATE + len(other)) + RATE
    enrolled = np.zeros((2, size), np.float32)
    for track, cue in zip(enrolled, pair, strict=True):
        a, b = (round(cue[key] * RATE) for key in ("start", "end"))
        track[a - origin : b - origin] = source[cue["speaker"]][a:b] / 3
    # The two-speaker control uses exactly the same levels and duration.
    settings = [(0, 0)] + [
        (shift, gain) for gain in (0.5, 1.0) for shift in (-0.6, -0.3, 0.0, 0.35, 0.7)
    ]
    for shift, gain in settings:
        start = onset + round(shift * RATE)
        if start < 0:
            raise ValueError("negative intrusion onset")
        tracks = np.vstack((enrolled, np.zeros(size, np.float32)))
        tracks[2, start : start + len(other)] = other * gain / 3
        yield tracks, slice(max(stop, start), start + len(other)), shift, gain


def simultaneous_metrics(tracks, out, exclusive):
    """Fit both outputs jointly on frames where every participating voice is active."""
    import numpy as np

    count = 3 if tracks[2].any() else 2
    active = np.logical_and.reduce([level(blocks(t)) > 0.002 for t in tracks[:count]])
    use = np.repeat(active, FRAME)[: tracks.shape[1]]
    coefficients = None
    if use.sum() >= FRAME:
        matrix, _, rank, _ = np.linalg.lstsq(
            tracks[:count, use].T, out[:, use].T, rcond=None
        )
        if rank == count:
            coefficients = dict(
                zip(("a", "b", "unknown")[:count], matrix.tolist(), strict=True)
            )
    reference = np.linalg.norm(tracks[2, exclusive])
    return dict(
        simultaneousSamples=int(use.sum()),
        coefficients=coefficients,
        residualRatio=float(np.linalg.norm(out[:, exclusive]) / reference)
        if reference
        else None,
    )


def simultaneous(run, source, cues, sdk=None, *, paired=False):
    """Do not count removal of all three voices as successful rejection."""
    import numpy as np

    rows, destinations, windows = [], [], []
    pair = overlapping_pair(cues)
    for tracks, exclusive, shift, gain in simultaneous_inputs(source, pair):
        audio = tracks.sum(axis=0)
        baseline = np.empty_like(tracks[:2]) if paired else None
        overlaps = []
        out, checks = run(audio, baseline=baseline, three_way=overlaps)
        row = simultaneous_metrics(tracks, out, exclusive)
        row.update(
            shift=shift,
            outsideAmplitude=gain,
            isolationChecks=checks,
            threeWayOverlap=overlaps,
        )
        rows.append(row)
        destinations.append(row)
        windows.append(out)
        if baseline is not None:
            before = simultaneous_metrics(tracks, baseline, exclusive)
            row["withoutContext"] = before
            destinations.append(before)
            windows.append(baseline)
    if sdk is not None:
        for i, (language, cue) in enumerate(zip(("ja", "en"), pair, strict=True)):
            checked = scores(sdk, language, cue["text"], [x[i] for x in windows])
            for row, result in zip(destinations, checked, strict=True):
                row.setdefault("asr", {})[cue["speaker"]] = result
    return rows


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument(
        "--intruders", choices=("varied", "short", "replies", "simultaneous")
    )
    parser.add_argument("--stream", action="store_true")
    parser.add_argument("--speaker-context", action="store_true")
    parser.add_argument(
        "--paired", action="store_true", help="also score the same pre-refinement PCM"
    )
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
    if args.paired and not (args.intruders and args.speaker_context):
        parser.error("--paired requires --intruders and --speaker-context")
    refs = [samples(read_pcm(directory / f"ref-{s}.wav", 30)) for s in "ab"]
    model = Separator(state.resolve() / "models", refs)
    refine = (
        load_context(state.resolve() / "models", model.matcher, refs).refine
        if args.speaker_context
        else None
    )

    def run(x, *, baseline=None, three_way=None):
        if args.stream:
            checks = []
            return streaming(
                model,
                x,
                checks=checks,
                refine=refine,
                baseline=baseline,
                three_way=three_way,
            ), checks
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
        if args.intruders == "simultaneous":
            for row in simultaneous(run, source, cues, sdk, paired=args.paired):
                print(json.dumps(row, allow_nan=False), flush=True)
            return
        intrusion(run, source, cues, args.intruders, sdk=sdk, paired=args.paired)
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
