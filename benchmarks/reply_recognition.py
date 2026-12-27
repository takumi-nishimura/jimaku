"""Compare speech.cpp models on the same isolated Japanese reply clips."""

import argparse
import hashlib
import json
import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from benchmarks.asr import units
from benchmarks.isolation_asr import COHERE, HAAS, NANO, recognize
from benchmarks.replies import NEW_LINES, RECOMBINED, SETS, recorded_clips
from runtime.separate import FRAME, RATE, blocks, level, pcm16, samples
from runtime.speech_runtime import VERSION

CASTS = SETS | RECOMBINED | NEW_LINES
ALTERNATIVES = (COHERE, HAAS, "kanaria-v1.0")


def window(clip):
    """Match the half-level mixture and quiet margins of an isolated reply."""
    import numpy as np

    lead, tail = RATE // 5, RATE * 35 // 100
    x = np.pad(samples(pcm16(clip / 2).tobytes()), (lead, tail + FRAME))
    levels = level(blocks(x))
    active = np.flatnonzero(levels > 0.002)
    if np.count_nonzero(levels >= 0.005) < 6 or active[-1] - active[0] >= 75:
        raise ValueError("expected one short, audible reply")
    return x[active[0] * FRAME - lead : (active[-1] + 1) * FRAME + tail]


def clips(directory, casts):
    for cast in casts:
        pair, _ = CASTS[cast]
        source = recorded_clips(directory / f"{cast}.zip", pair)
        speaker, _, _, words, others = pair[0]
        for name in (speaker, *others):
            for word in words:
                yield word, window(source(0, name, word))


def compare(sdk, records, models):
    """Use the first model as baseline and preserve gains as well as losses."""
    words, audio = zip(*records, strict=True)
    digest = hashlib.sha256()
    for clip in audio:
        digest.update(len(clip).to_bytes(4, "little"))
        digest.update(clip.astype("<f4").tobytes())
    expected = [units(text, "ja") for text in words]
    baseline = None
    for model in models:
        observed = []
        for i in range(0, len(audio), 48):
            texts = recognize(sdk, model, "ja", audio[i : i + 48])
            observed.extend(units(t, "ja") for t in texts)
        matches = [a == b for a, b in zip(expected, observed, strict=True)]
        if baseline is None:
            baseline = matches
        yield dict(
            model=model,
            baseline=models[0],
            language="ja",
            audioSHA256=digest.hexdigest(),
            total=len(matches),
            matched=sum(matches),
            empty=sum(not t for t in observed),
            gained=sum(b and not a for a, b in zip(baseline, matches, strict=True)),
            lost=sum(a and not b for a, b in zip(baseline, matches, strict=True)),
        )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "directory", type=Path, help="directory containing CAST.zip archives"
    )
    parser.add_argument("casts", choices=CASTS, nargs="+")
    parser.add_argument(
        "--compare", choices=ALTERNATIVES, nargs="+", default=ALTERNATIVES
    )
    args = parser.parse_args()
    if len(set(args.casts)) != len(args.casts) or len(set(args.compare)) != len(
        args.compare
    ):
        parser.error("specify each cast and comparison model only once")
    state = Path(
        os.environ.get(
            "JIMAKU_STATE", Path.home() / "Library/Application Support/jimaku"
        )
    )
    sdk = state / "speech" / VERSION
    for row in compare(sdk, clips(args.directory, args.casts), [NANO, *args.compare]):
        print(json.dumps(dict(casts=args.casts, **row)), flush=True)


if __name__ == "__main__":
    main()
