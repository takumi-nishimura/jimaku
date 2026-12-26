"""Count paired reply outcomes, preserving denominators and both directions of change."""

import argparse
import fileinput
import json
import math


def metrics(row, opening):
    """A speaking channel can carry an outsider even when the other channel is silent."""
    if "absentASR" not in row:
        raise ValueError("expected replies.py --paired --check-asr results")
    if bool(row["absentASR"]) != row["absentAudio"]:
        raise ValueError("absent-channel audio and ASR coverage disagree")
    paired = row["gap"] is not None
    if paired and not opening:
        yield "primaryMatch", row["primaryMatch"]
        yield "primarySameAsClean", row["primarySameAsClean"]
    if row["enrolled"]:
        if not paired:
            yield "wrongSideOnSolo", row["absentAudio"]
        yield "cleanMatch", row["cleanMatch"]
        yield "match", row["match"]
        yield "sameAsClean", row["sameAsClean"]
        if paired and row["gap"] < 0:
            yield "overlapMatch", row["match"]
            if not opening:
                first, second = row["primarySameAsClean"], row["sameAsClean"]
                if first is not None and second is not None:
                    yield "bothSameAsClean", first and second
        return

    names = ("openerGain", "openerOtherGain") if opening else ("replyGain", "otherGain")
    gains = [row[key] for key in names]
    residual = row["residualRatio"]
    if not all(math.isfinite(g) for g in gains) or (
        residual is not None and (not math.isfinite(residual) or residual < 0)
    ):
        raise ValueError("invalid waveform measurement")
    yield "absentAudio", row["absentAudio"]
    for outcome in row["absentASR"].values():
        if outcome["matchesOutsider"] and not outcome["nonempty"]:
            raise ValueError("an empty transcript cannot match the outsider")
    yield "absentText", any(x["nonempty"] for x in row["absentASR"].values())
    yield "outsiderText", any(x["matchesOutsider"] for x in row["absentASR"].values())
    yield "outsiderGainOver10pct", max(map(abs, gains)) > 0.1
    if paired:
        yield "outsiderOnPartnerOver10pct", abs(gains[1]) > 0.1
    if residual is not None:
        yield "exclusiveResidualOver10pct", residual > 0.1


def count_pair(counts, name, old, new):
    """Keep gains and losses even when the marginal counts are equal."""
    if not isinstance(old, bool) or not isinstance(new, bool):
        raise ValueError(f"invalid or unmatched {name} measurement")
    result = counts.setdefault(
        name,
        dict(total=0, withoutContext=0, withContext=0, withoutOnly=0, withOnly=0),
    )
    result["total"] += 1
    result["withoutContext"] += old
    result["withContext"] += new
    result["withoutOnly"] += old and not new
    result["withOnly"] += new and not old


def summarize(rows):
    """Compare only matched trials of one design, once per cast and stimulus."""
    counts = {}
    conditions = set()
    references = {}
    design = None
    for row in rows:
        first = row.get("withoutContext")
        if not isinstance(first, dict):
            raise ValueError("missing withoutContext, run replies.py with --paired")
        opening = "sentence" in row
        stimulus = "sentence" if opening else "word"
        key = (row["set"], row["language"], row["voice"], row[stimulus], row["gap"])
        if key in conditions:
            raise ValueError("duplicate trial")
        conditions.add(key)
        current = dict(
            mode="openings"
            if opening
            else "longOverlap"
            if row.get("longOverlap")
            else "replies",
            leadSamples=row.get("leadSamples", 0),
            replyWPM=row.get("replyWPM"),
            replyAmplitude=row.get("replyAmplitude"),
            allOffsets=row.get("allOffsets"),
        )
        if design is not None and design != current:
            raise ValueError("score different trial settings separately")
        design = current
        refs = row["referenceSHA256"]
        if (
            len(refs) != 2
            or refs[0] == refs[1]
            or references.setdefault(row["set"], refs) != refs
        ):
            raise ValueError("inconsistent references")
        if any(
            first[k] != row[k]
            for k in ("language", "voice", stimulus, "gap", "enrolled", "inputSHA256")
        ):
            raise ValueError("paired inputs differ")
        for field in ("cleanMatch", "cleanPrimaryMatch"):
            if first.get(field) != row.get(field):
                raise ValueError("clean ASR control differs")
        before = dict(metrics(first, opening))
        after = dict(metrics(row, opening))
        if before.keys() != after.keys():
            raise ValueError("different measurement coverage")
        for name, new in after.items():
            old = before[name]
            # A silent clean ASR control cannot establish transcript preservation.
            if (
                new is None
                and old is None
                and name in ("sameAsClean", "primarySameAsClean")
            ):
                continue
            count_pair(counts, name, old, new)
    if not conditions:
        raise ValueError("no trials to score")
    return dict(
        settings=design, sets=sorted(references), trials=len(conditions), counts=counts
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("inputs", nargs="*", help="paired JSONL files (default: stdin)")
    args = parser.parse_args()
    try:
        with fileinput.input(files=args.inputs or ["-"], encoding="utf-8") as lines:
            print(
                json.dumps(
                    summarize(json.loads(line) for line in lines if line.strip()),
                    allow_nan=False,
                )
            )
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as exc:
        parser.error(str(exc))


if __name__ == "__main__":
    main()
