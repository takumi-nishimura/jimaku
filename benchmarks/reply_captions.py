"""Replay a saved reply set through both shared-file duplex modes and score actual subtitles."""

from __future__ import annotations

import argparse
import hashlib
import json
import subprocess
import sys
import tempfile
import wave
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from benchmarks.asr import units
from benchmarks.isolation_asr import NANO
from benchmarks.replies import (
    NEW_LINES,
    RECOMBINED,
    SETS,
    fingerprint,
    recorded_clips,
    trial,
)
from benchmarks.reply_scores import count_pair
from runtime.separate import FRAME, RATE, pcm16

ROOT = Path(__file__).resolve().parents[1]
LANGUAGES = ("ja", "en")


def prepare(folder, pair, gaps, source):
    """Match study(all_offsets=True), keeping each trial on its original frame phase."""
    cases = []
    frames = 0
    for i, (voice, ref, *_) in enumerate(pair):
        with wave.open(str(folder / ("ref-a.wav", "ref-b.wav")[i]), "wb") as w:
            w.setparams((1, 2, RATE, 0, "NONE", ""))
            w.writeframes(pcm16(source(i, voice, ref)).tobytes())
    with wave.open(str(folder / "dialogue.wav"), "wb") as out:
        out.setparams((1, 2, RATE, 0, "NONE", ""))
        for side, (name, _, _, words, others) in enumerate(pair):
            partner, _, sentence, *_ = pair[1 - side]
            first = source(1 - side, partner, sentence)
            for word in words:
                for voice in (name, *others):
                    reply = source(side, voice, word)
                    for gap in (None, *gaps):
                        audio = trial(first, reply, gap)[0]
                        cases.append(
                            dict(
                                start=frames / RATE,
                                end=(frames + len(audio)) / RATE,
                                language=LANGUAGES[side],
                                word=word,
                                primary=sentence,
                                enrolled=voice == name,
                                voice=voice,
                                gap=gap,
                            )
                        )
                        out.writeframesraw(pcm16(audio).tobytes())
                        # Flush the previous activity window and the longest history.
                        pad = (-len(audio)) % FRAME + 6 * RATE
                        out.writeframesraw(bytes(2 * pad))
                        frames += len(audio) + pad
    return cases, frames


def validate_stream(report, frames, context):
    record = report["isolation"]
    mixture = record["mixture"]
    if (
        report["sampleRate"] != RATE
        or report["frames"] != frames
        or mixture["gapFrames"]
        or mixture["repeatedFrames"]
        or (record.get("speakerContext") is not None) != context
    ):
        raise ValueError("duplex input, coverage or speaker mode differs")


def assign(cases, events, *, unattributed=False):
    """Require a translation pair or an explicit, terminal source-only event."""
    grouped = [[] for _ in cases]
    pending = {}
    finished = set()
    for event in events:
        c = event["caption"]
        anonymous = event["side"] == "unknown"
        if c["stage"] != "final" or not c["source"].strip():
            raise ValueError("unexpected shared-input caption")
        if anonymous:
            if (
                not unattributed
                or event.get("sourceOnly") is not True
                or any(
                    field in event
                    for field in (
                        "to",
                        "synthesis",
                        "turnSpeech",
                        "estimated",
                        "recoveredFromSilence",
                    )
                )
                or event.get("from") not in (None, *LANGUAGES)
                or event.get("from") != c.get("sourceLanguage")
                or c["translationComplete"] is not False
                or c.get("translation") is not None
                or c["start"] < 0
                or c["end"] - c["start"] > 1.500001
            ):
                raise ValueError("unexpected source-only caption")
        elif (
            (event["side"], event.get("from"), event.get("to"))
            not in (("local", "ja", "en"), ("peer", "en", "ja"))
            or event.get("estimated") is not True
            or "sourceOnly" in event
        ):
            raise ValueError("unexpected direction")
        key = (event["side"], c["block"], c["revision"])
        identity = (
            c["start"],
            c["end"],
            c["source"],
            event.get("recoveredFromSilence", False),
        )
        if key in finished or (not c["translationComplete"] and key in pending):
            raise ValueError("duplicate caption")
        if not anonymous:
            if not c["translationComplete"]:
                pending[key] = identity
                continue
            if (
                pending.pop(key, None) != identity
                or not c.get("translation", "").strip()
            ):
                raise ValueError("translation does not match the original caption")
        finished.add(key)
        # Permit VAD padding, but never silently assign a caption in a long gap.
        matches = [
            i
            for i, x in enumerate(cases)
            if x["start"] - 0.5 <= c["start"] <= x["end"] + 0.5
            and c["start"] < c["end"] <= x["end"] + 2
        ]
        if len(matches) != 1:
            raise ValueError("caption outside a unique trial")
        grouped[matches[0]].append(event)
    if pending:
        raise ValueError("untranslated caption")
    return grouped


def outcomes(case, events, *, unattributed=False):
    replies = [e["caption"]["source"] for e in events if e["side"] == "unknown"]
    events = [e for e in events if e["side"] != "unknown"]

    def text(language):
        return " ".join(
            e["caption"]["source"]
            for e in sorted(events, key=lambda e: e["caption"]["start"])
            if e["from"] == language
        )

    def coverage(language, expected, joined):
        exact = sum(units(r, language) == expected for r in replies)
        # A reply split across blocks may match when joined. Joining two
        # identical replies, however, must not conceal a repeated caption.
        individual = sum(
            units(e["caption"]["source"], language) == expected
            for e in events
            if e["from"] == language
        )
        duplicates = max(int(joined), individual) + exact > 1
        return (joined or exact > 0) and not duplicates, duplicates, exact > 0

    language = case["language"]
    primary = "en" if language == "ja" else "ja"
    gap = case["gap"]
    expected = units(case["word"], language)
    match = units(text(language), language) == expected
    if unattributed:
        retained, duplicates, anonymous = coverage(language, expected, match)
        yield "retained", retained
        yield "duplicateReply", duplicates
        yield "unattributedMatch", anonymous
        yield "unattributedText", bool(replies)
        yield "extraUnattributed", len(replies) > 1
        yield "enrolledRetained" if case["enrolled"] else "outsiderRetained", retained
        if gap is not None and gap < 0:
            yield "overlapRetained", retained
    if gap is not None:
        sentence = units(case["primary"], primary)
        assigned = units(text(primary), primary) == sentence
        yield "primaryMatch", assigned
        if unattributed:
            yield "primaryRetained", coverage(primary, sentence, assigned)[0]
    if case["enrolled"]:
        yield "match", match
        yield (
            "recoveredMatch",
            match
            and any(
                e.get("recoveredFromSilence", False) and e["from"] == language
                for e in events
            ),
        )
        if gap is not None and gap < 0:
            yield "overlapMatch", match
        if gap is None:
            yield "wrongSideOnSolo", bool(text(primary))
    else:
        absent = [e for e in events if gap is None or e["from"] == language]
        yield "absentText", bool(absent)
        yield "outsiderText", match
        yield (
            "recoveredAbsent",
            any(e.get("recoveredFromSilence", False) for e in absent),
        )


def score(cases, before, after, *, by_voice=False, unattributed=False):
    """Preserve the trial denominator for each synthetic reply voice."""
    counts = {}
    voices = {}
    for c, a, b in zip(
        cases,
        assign(cases, before),
        assign(cases, after, unattributed=unattributed),
        strict=True,
    ):
        targets = [counts]
        if by_voice:
            group = (c["language"], c["voice"], c["enrolled"])
            targets.append(voices.setdefault(group, {}))
        original = dict(outcomes(c, a, unattributed=unattributed))
        for key, value in outcomes(c, b, unattributed=unattributed):
            for target in targets:
                if unattributed:
                    row = target.setdefault(
                        key, dict(total=0, beforeOnly=0, afterOnly=0, both=0, neither=0)
                    )
                    row["total"] += 1
                    label = (("neither", "afterOnly"), ("beforeOnly", "both"))[
                        original[key]
                    ][value]
                    row[label] += 1
                else:
                    count_pair(target, key, original[key], value)
    result = {"counts": counts}
    if by_voice:
        result["byVoice"] = [
            dict(language=language, voice=voice, enrolled=known, counts=metrics)
            for (language, voice, known), metrics in voices.items()
        ]
    return result


def replay(binary, folder, frames, context, *, unattributed=False):
    cmd = [
        str(binary),
        "duplex",
        "--shared-file",
        str(folder / "dialogue.wav"),
        "--local-reference",
        str(folder / "ref-a.wav"),
        "--peer-reference",
        str(folder / "ref-b.wav"),
        "--engine",
        "speechcpp",
        "--speech-model",
        NANO,
        "--json",
    ]
    if context:
        cmd.append("--speaker-context")
    if unattributed:
        cmd.extend(["--unattributed-replies", "auto"])
    run = subprocess.run(cmd, capture_output=True, text=True, timeout=3600)
    if run.returncode:
        print(run.stderr, file=sys.stderr)
        run.check_returncode()
    reports = [
        json.loads(line) for line in run.stderr.splitlines() if line.startswith("{")
    ]
    (report,) = (r for r in reports if "isolation" in r)
    validate_stream(report, frames, context)
    events = [json.loads(line) for line in run.stdout.splitlines()]
    stats = report["isolation"].get("unattributedReplies")
    if (stats is not None) != unattributed or (
        stats is not None
        and not sum(e["side"] == "unknown" for e in events)
        == stats["emitted"]
        <= stats["attempted"]
    ):
        raise ValueError("source-only mode or event count differs")
    return events


def main():
    sets = SETS | RECOMBINED | NEW_LINES
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cast", choices=sorted(sets))
    parser.add_argument("archive", type=Path)
    parser.add_argument("--jimaku", type=Path, default=ROOT / "jimaku")
    parser.add_argument(
        "--unattributed-replies",
        action="store_true",
        help="compare speaker context with and without source-only replies (auto)",
    )
    parser.add_argument(
        "--by-voice",
        action="store_true",
        help="also count trials by reply voice, language and enrollment",
    )
    args = parser.parse_args()
    pair, gaps = sets[args.cast]
    with tempfile.TemporaryDirectory() as work:
        folder = Path(work)
        source = recorded_clips(args.archive, pair)
        refs = [
            fingerprint(source(i, voice, ref))
            for i, (voice, ref, *_) in enumerate(pair)
        ]
        cases, n = prepare(folder, pair, gaps, source)
        with (folder / "dialogue.wav").open("rb") as f:
            digest = hashlib.file_digest(f, "sha256").hexdigest()
        binary = args.jimaku.resolve()
        compare = args.unattributed_replies
        before = replay(binary, folder, n, compare)
        after = replay(binary, folder, n, True, unattributed=compare)
        print(
            json.dumps(
                dict(
                    set=args.cast,
                    model=NANO,
                    trials=len(cases),
                    wavSHA256=digest,
                    referenceSHA256=refs,
                    **({"unattributedReplies": "auto"} if compare else {}),
                    **score(
                        cases,
                        before,
                        after,
                        by_voice=args.by_voice,
                        unattributed=compare,
                    ),
                )
            )
        )


if __name__ == "__main__":
    main()
