"""Compare enrolled and unregistered voices saying the same short replies."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import sys
from collections import deque
from functools import cache, partial
from pathlib import Path
from zipfile import ZipFile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from benchmarks.asr import units
from benchmarks.fixtures import render
from benchmarks.isolation import interrupts, streaming
from benchmarks.isolation_asr import NANO, recognize
from runtime.separate import FRAME, RATE, Separator, pcm16, samples
from runtime.speaker_context import load_context

# Change reply words, enrollment speakers, sentences and offsets together.
BASE = (
    (
        "Kyoko",
        "これは研究用に用意した日本語の読み上げ音声です",
        "午前中に実験結果を確認しましょう",
        ("はい", "いいえ", "うん", "そうです"),
        ("Flo", "Rocko", "Shelley", "Eddy"),
    ),
    (
        "Samantha",
        "This is an independent voice sample for a conversation test",
        "Please send me a copy of the notes",
        ("Yes.", "No.", "Okay.", "Right."),
        ("Daniel", "Rocko", "Flo", "Eddy"),
    ),
)
ALTERNATE = (
    (
        "Reed",
        "今日は別の話者の声で新しい文章を読み上げています",
        "駅前の図書館で待ち合わせましょう",
        ("了解", "ええ", "違います", "そうですね"),
        ("Grandma", "Grandpa", "Sandy", "Kyoko"),
    ),
    (
        "Karen",
        "Here is a different speaker reading a sentence to test the system.",
        "Will you be there in the morning",
        ("Sure.", "Thanks.", "Great.", "I see."),
        ("Grandma", "Grandpa", "Sandy", "Samantha"),
    ),
)
VALIDATION = (
    (
        "Shelley",
        "別の録音を使って会話の中の話者を確認しています",
        "来週の水曜日に会議室を予約してください",
        ("わかった", "ううん", "はいはい", "お願い"),
        ("Sandy", "Flo", "Rocko", "Kyoko"),
    ),
    (
        "Moira",
        "These two short recordings will help identify the participants.",
        "Could you check the time of the next train",
        ("All right.", "Sorry.", "Go ahead.", "Really?"),
        ("Karen", "Tessa", "Samantha", "Daniel"),
    ),
)
CHALLENGE = (
    (
        "Eddy",
        "参加者を区別するため少し長めの文章を読んでいます",
        "その書類は机の右側に置いてください",
        ("たしかに", "えっと", "なるほど", "大丈夫"),
        ("Rocko", "Reed", "Sandy", "Kyoko"),
    ),
    (
        "Rishi",
        "I am reading this paragraph out loud to provide a sample of my voice.",
        "We can finish the report before lunch",
        ("Right away.", "Probably.", "Of course.", "Sounds good."),
        ("Aman", "Daniel", "Moira", "Samantha"),
    ),
)
RESERVE = (
    (
        "Sandy",
        "この音声は話し手を登録するときだけ使用します",
        "駅の北口に十時半に集まってください",
        ("もちろん", "そうだね", "どうぞ", "待って"),
        ("Grandma", "Shelley", "Flo", "Kyoko"),
    ),
    (
        "Aman",
        "The sound of my voice may change slightly during a conversation.",
        "Can you bring the tickets tomorrow",
        ("Exactly.", "Maybe.", "No problem.", "I agree."),
        ("Rishi", "Daniel", "Karen", "Samantha"),
    ),
)
TRANSFER = (
    (
        "Grandma",
        "今から会話を始める前に声を確かめておきます",
        "帰る前に窓を閉めてください",
        ("了解です", "そうか", "うんうん", "まだです"),
        ("Kyoko", "Sandy", "Reed", "Flo"),
    ),
    (
        "Tessa",
        "This recording is a short introduction before we begin the discussion.",
        "Let us meet by the entrance after work",
        ("I know.", "Not yet.", "Fine.", "Why not?"),
        ("Karen", "Moira", "Daniel", "Samantha"),
    ),
)
CAFE = (
    (
        "Flo",
        "こんにちは，これから短い声の見本を録音します",
        "窓際に二人分の席を取ってあります",
        ("いいよ", "まだ", "もう一度", "そうなの"),
        ("Shelley", "Grandma", "Sandy", "Kyoko"),
    ),
    (
        "Daniel",
        "This is a separate sample to help you recognize me when I speak.",
        "Could we have some water with our coffee",
        ("Please.", "No thanks.", "Two.", "All set."),
        ("Aman", "Rishi", "Samantha", "Eddy"),
    ),
)
WORKSHOP = (
    (
        "Rocko",
        "声の記録を使って二人の話を聞き分けてください",
        "工具を元の場所に戻してください",
        ("わかる", "確認します", "はいどうぞ", "だめです"),
        ("Reed", "Eddy", "Sandy", "Kyoko"),
    ),
    (
        "Grandpa",
        "I am speaking normally so you can hear what my voice sounds like.",
        "I will put the box on the shelf",
        ("Got it.", "Wait.", "Me too.", "Is that so?"),
        ("Eddy", "Aman", "Daniel", "Grandma"),
    ),
)
SETS = {
    "base": (BASE, (-0.16, -0.04, 0.16, 0.5)),
    "alternate": (ALTERNATE, (-0.23, -0.07, 0.09, 0.58)),
    "validation": (VALIDATION, (-0.28, -0.11, 0.21, 0.63)),
    "challenge": (CHALLENGE, (-0.2, -0.09, 0.14, 0.53)),
    "reserve": (RESERVE, (-0.25, -0.06, 0.18, 0.56)),
    "transfer": (TRANSFER, (-0.19, -0.08, 0.11, 0.61)),
    "cafe": (CAFE, (-0.21, -0.05, 0.19, 0.55)),
    "workshop": (WORKSHOP, (-0.26, -0.10, 0.13, 0.59)),
}

# Reuse voice names in different pairings, languages and roles. Keep these
# separate from the eight casts with disjoint enrollment names.
PARK = (
    (
        "Grandpa",
        "私はふだん朝の散歩を楽しみにしています",
        "明日は午後から公園で散歩しましょう",
        ("行きます", "はいはいはい", "あとで", "そうなんだ"),
        ("Reed", "Eddy", "Sandy", "Kyoko"),
    ),
    (
        "Tara",
        "We will talk for a while and then take a break outside.",
        "I will wait for you by the front gate",
        ("Of course not.", "I can.", "Will do.", "Not now."),
        ("Karen", "Moira", "Samantha", "Tessa"),
    ),
)
TRAIN = (
    (
        "Reed",
        "私の声がどのように聞こえるか確かめましょう",
        "電車を降りたら出口で待っていてください",
        ("大丈夫です", "そうかも", "いいです", "はい了解"),
        ("Grandpa", "Eddy", "Sandy", "Kyoko"),
    ),
    (
        "Rocko",
        "I would like to check how this short recording sounds to you.",
        "Make sure you have your bags and your phone",
        ("I did.", "Right here.", "Sure thing.", "All done."),
        ("Grandpa", "Eddy", "Aman", "Daniel"),
    ),
)
RECOMBINED = {
    "park": (PARK, (-0.22, -0.12, 0.17, 0.57)),
    "train": (TRAIN, (-0.24, -0.03, 0.15, 0.52)),
}

# Additional phrases recorded after the speaker checks were fixed. These
# casts reuse voices and specifically include confusable outsiders.
NEW_LINES = {
    "studio": (
        (
            (
                "Kyoko",
                "日差しが強くなってきたので帽子をかぶって出かけます",
                "午後から装置の動作を確かめます",
                ("おや", "お願いします", "できた", "本当ですか"),
                ("Grandpa", "Shelley", "Flo", "Eddy"),
            ),
            (
                "Rocko",
                "There is a small green chair next to my window.",
                "Remember to close the door behind you",
                ("Oh.", "On it.", "Looks good.", "After you."),
                ("Sandy", "Daniel", "Rishi", "Karen"),
            ),
        ),
        (-0.18, -0.07, 0.12, 0.41),
    ),
    "lobby": (
        (
            (
                "Eddy",
                "今日届いた荷物の中身をゆっくり確かめています",
                "建物の入り口に地図があります",
                ("ですよね", "ちょっと", "いえ", "わかります"),
                ("Reed", "Sandy", "Grandma", "Kyoko"),
            ),
            (
                "Moira",
                "After a quiet morning we went to the coast for a walk.",
                "Would you like to take a seat by the stairs",
                ("I have.", "One more.", "Please wait.", "You can."),
                ("Samantha", "Tessa", "Karen", "Daniel"),
            ),
        ),
        (-0.23, -0.08, 0.21, 0.46),
    ),
}


@cache
def clip(side, name, text, *, wpm=None):
    if name not in (
        "Kyoko",
        "Samantha",
        "Daniel",
        "Karen",
        "Moira",
        "Tessa",
        "Rishi",
        "Aman",
        "Tara",
    ):
        name += (" (日本語（日本）)", " (英語（アメリカ）)")[side]
    return samples(render(name, text, wpm=wpm).tobytes())


def synthetic_source(pair, reply_wpm):
    """Use the same requested rate for every voice saying a reply."""
    if reply_wpm is None:
        return clip

    def get(side, name, text):
        if text in pair[side][3]:
            return clip(side, name, text, wpm=reply_wpm)
        return clip(side, name, text)

    return get


def long_overlap(pair):
    """Exercise sustained overlap using the same sentences and enrollment PCM."""
    speakers = tuple(
        (name, ref, sentence, (sentence,), others)
        for name, ref, sentence, _, others in pair
    )
    return speakers, (-0.5, -0.75, -1.0, -1.25)


def trial(first, reply, gap, *, lead_samples=0):
    """Return time-aligned clean components at the exact levels in the mix."""
    import numpy as np

    primary = np.empty(0, np.float32) if gap is None else first
    offset = RATE // 2 + lead_samples
    audio, exclusive = interrupts(primary, reply, gap or 0, offset=offset)
    main = np.zeros_like(audio)
    main[offset : offset + len(primary)] = primary / 2
    return audio, main, audio - main, exclusive


def fingerprint(audio):
    """Identify the exact synthetic PCM16 in a trial, independently of float layout."""
    return hashlib.sha256(pcm16(audio).tobytes()).hexdigest()


def recorded_clips(path, pair, *, save=False, reply_wpm=None):
    """Freeze one synthetic cast and its phrases. Never substitute a fresh rendering."""
    keys = []
    for i, (name, reference, sentence, words, others) in enumerate(pair):
        keys.append((i, name, reference))
        keys.extend(
            (i, voice, line) for voice in (name, *others) for line in (sentence, *words)
        )
    spec = dict(rate=RATE, format="s16le", clips=keys)
    if reply_wpm is not None:
        spec["replyWPM"] = reply_wpm
    manifest = json.dumps(spec, ensure_ascii=False).encode()
    names = [f"{i:03}.pcm" for i in range(len(keys))]
    if save:
        if path.exists():
            raise FileExistsError(path)
        source = synthetic_source(pair, reply_wpm)
        buffers = [pcm16(source(*key)).tobytes() for key in keys]
        with ZipFile(path, "x") as archive:
            archive.writestr("manifest.json", manifest)
            for name, data in zip(names, buffers, strict=True):
                archive.writestr(name, data)

    catalog = {}
    with ZipFile(path) as archive:
        if (
            archive.namelist() != ["manifest.json", *names]
            or archive.getinfo("manifest.json").file_size != len(manifest)
            or archive.read("manifest.json") != manifest
        ):
            raise ValueError("synthetic clip set differs")
        for key, name in zip(keys, names, strict=True):
            size = archive.getinfo(name).file_size
            if not 0 < size <= 2 * RATE * 30 or size % 2:
                raise ValueError("invalid synthetic PCM length")
            catalog[key] = samples(archive.read(name))

    def lookup(side, voice, text):
        return catalog[side, voice, text]

    return lookup


def absent_sides(side, known, paired):
    return [i for i in range(2) if not (known if i == side else paired)]


def measure(tracks, side, known, main, reply, exclusive):
    """Fit both clean waveforms jointly so overlap alone earns no reply credit."""
    import numpy as np

    if tracks.shape != (2, len(main)) or not np.isfinite(tracks).all():
        raise ValueError("invalid output tracks")
    paired = bool(main.any())
    sources = np.stack([reply, main] if paired else [reply], axis=1)
    gain, _, rank, _ = np.linalg.lstsq(sources, tracks.T, rcond=None)
    if rank != sources.shape[1]:
        raise ValueError("indistinguishable test signals")
    reference = np.linalg.norm(reply[exclusive])
    absent = absent_sides(side, known, paired)
    return dict(
        replyGain=float(gain[0, side]),
        otherGain=float(gain[0, 1 - side]),
        primaryGain=float(gain[1, 1 - side]) if paired else None,
        absentAudio=any(tracks[i].any() for i in absent),
        residualRatio=float(np.linalg.norm(tracks[:, exclusive]) / reference)
        if not known and reference > 0
        else None,
    )


def check_absent(sdk, side, rows, outputs):
    """Distinguish nonzero spill from words decoded for a silent participant."""
    batches = [[], []]
    for row, tracks in zip(rows, outputs, strict=True):
        row["absentASR"] = {}
        for i in absent_sides(side, row["enrolled"], row["gap"] is not None):
            if tracks[i].any():
                batches[i].append((row, tracks[i]))
    for i, batch in enumerate(batches):
        if not batch:
            continue
        language = ("ja", "en")[i]
        texts = recognize(sdk, NANO, language, [x for _, x in batch])
        for (row, _), text in zip(batch, texts, strict=True):
            observed = units(text, language)
            matches = None
            if i == side and not row["enrolled"]:
                script = row["word"] if "word" in row else row["sentence"]
                matches = observed == units(script, language)
            row["absentASR"][language] = dict(
                nonempty=bool(observed), matchesOutsider=matches
            )


def recognition(language, script, clean, observed, *, primary=False):
    """Measure preservation separately from agreement with the written script."""
    target = units(script, language)
    original = units(clean, language)
    separated = units(observed, language)
    preserved = separated == original if original else None
    if primary:
        return dict(
            cleanPrimaryMatch=original == target,
            primaryMatch=separated == target,
            primarySameAsClean=preserved,
        )
    return dict(
        cleanMatch=original == target, match=separated == target, sameAsClean=preserved
    )


def openings(run, pair, gaps, sdk=None, *, source=None, lead_samples=0):
    """Swap the opening voice, keeping the reply and its timing unchanged."""
    source = source or clip
    for side, (voice, _, sentence, _, outsiders) in enumerate(pair):
        language = ("ja", "en")[side]
        partner, _, _, words, _ = pair[1 - side]
        reply = source(1 - side, partner, words[0])
        rows, windows, separated = [], [], []
        for name in (voice, *outsiders):
            known = name == voice
            first = source(side, name, sentence)
            for gap in (None, gaps[0], gaps[2]):
                if gap is None:
                    audio, second, start, exclusive = trial(
                        None, first, None, lead_samples=lead_samples
                    )
                else:
                    audio, start, second, _ = trial(
                        first, reply, gap, lead_samples=lead_samples
                    )
                    offset = RATE // 2 + lead_samples
                    end = offset + len(first) + min(0, round(gap * RATE))
                    exclusive = slice(offset, end)
                tracks = run(audio)
                fit = measure(tracks, side, known, second, start, exclusive)
                rows.append(
                    dict(
                        language=language,
                        sentence=sentence,
                        voice=name,
                        enrolled=known,
                        gap=gap,
                        inputSHA256=fingerprint(audio),
                        outputSHA256=fingerprint(tracks),
                        openerGain=fit["replyGain"],
                        openerOtherGain=fit["otherGain"],
                        replyGain=fit["primaryGain"],
                        residualRatio=fit["residualRatio"],
                        absentAudio=fit["absentAudio"],
                    )
                )
                if sdk is not None:
                    separated.append(tracks)
                    if known:
                        windows.extend([start, tracks[side]])
        if sdk is not None:
            check_absent(sdk, side, rows, separated)
            results = iter(recognize(sdk, NANO, language, windows))
            for row in rows:
                if row["enrolled"]:
                    row.update(
                        recognition(language, sentence, next(results), next(results))
                    )
        yield from rows


def study(
    run,
    pair,
    gaps,
    sdk=None,
    *,
    all_offsets=False,
    quiet_replies=False,
    source=None,
    lead_samples=0,
):
    source = source or clip
    for side, (name, _, _, words, strangers) in enumerate(pair):
        language = ("ja", "en")[side]
        voice, _, sentence, _, _ = pair[1 - side]
        first = source(1 - side, voice, sentence)
        primary_language = ("ja", "en")[1 - side]
        for word in words:
            rows = []
            windows = []
            primary_windows = []
            separated = []
            for speaker in (name, *strangers):
                known = speaker == name
                reply = source(side, speaker, word)
                if quiet_replies:
                    reply = reply * 0.5
                # Keep the original fast sweep. Optionally test every
                # outsider at all four offsets as well as in isolation.
                interrupt = all_offsets or speaker in (name, strangers[0])
                for gap in (None, *gaps) if interrupt else (None,):
                    audio, main, last, exclusive = trial(
                        first, reply, gap, lead_samples=lead_samples
                    )
                    tracks = run(audio)
                    row = dict(
                        language=language,
                        word=word,
                        voice=speaker,
                        enrolled=known,
                        gap=gap,
                        inputSHA256=fingerprint(audio),
                        outputSHA256=fingerprint(tracks),
                        duration=len(reply) / RATE,
                        **measure(tracks, side, known, main, last, exclusive),
                    )
                    if sdk is not None:
                        separated.append(tracks)
                        if known:
                            windows.extend([last, tracks[side]])
                    if sdk is not None and gap is not None:
                        primary_windows.extend([main, tracks[1 - side]])
                    rows.append(row)
            if sdk is not None and windows:
                check_absent(sdk, side, rows, separated)
                results = iter(recognize(sdk, NANO, language, windows))
                for row in rows:
                    if row["enrolled"]:
                        row.update(
                            recognition(language, word, next(results), next(results))
                        )
            if sdk is not None and primary_windows:
                outputs = iter(recognize(sdk, NANO, primary_language, primary_windows))
                for row in rows:
                    if row["gap"] is not None:
                        row.update(
                            recognition(
                                primary_language,
                                sentence,
                                next(outputs),
                                next(outputs),
                                primary=True,
                            )
                        )
            yield from rows


def compare(evaluate, model, refine, pair, gaps, sdk=None):
    """Score both outputs from the same mixture and the same separator calls."""
    import numpy as np

    pending = deque()
    warnings = deque()

    def run(audio):
        original = np.empty((2, len(audio)), np.float32)
        overlaps = []
        result = streaming(
            model, audio, refine=refine, baseline=original, three_way=overlaps
        )
        pending.append((audio, original))
        warnings.append(overlaps)
        return result

    def replay(audio):
        source, tracks = pending.popleft()
        if not np.array_equal(source, audio):
            raise ValueError("paired inputs differ")
        return tracks

    # Keep one recognition batch in memory, never the full set of outputs.
    after = evaluate(run, pair, gaps, sdk)
    before = evaluate(replay, pair, gaps, sdk)
    for current, original in zip(after, before, strict=True):
        if current.keys() != original.keys():
            raise ValueError("paired measurements differ")
        for key in (
            "language",
            "voice",
            "gap",
            "word",
            "sentence",
            "enrolled",
            "inputSHA256",
        ):
            if current.get(key) != original.get(key):
                raise ValueError("paired trial order differs")
        yield dict(current, withoutContext=original, threeWayOverlap=warnings.popleft())
    if pending or warnings:
        raise ValueError("unconsumed baseline")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group()
    casts = SETS | RECOMBINED | NEW_LINES
    for name in sorted(casts.keys() - {"base"}):
        group.add_argument(f"--{name}", dest="pair", action="store_const", const=name)
    parser.set_defaults(pair="base")
    archive = parser.add_mutually_exclusive_group()
    archive.add_argument(
        "--save-clips",
        type=Path,
        help="write all synthetic clips to a new ZIP before the run",
    )
    archive.add_argument(
        "--load-clips",
        type=Path,
        help="reuse an existing synthetic ZIP without calling say",
    )
    parser.add_argument("--openings", action="store_true")
    parser.add_argument(
        "--long-overlap",
        action="store_true",
        help="use two complete sentences with 0.5 to 1.25 seconds of overlap",
    )
    parser.add_argument(
        "--reply-wpm",
        type=int,
        help="request a macOS say rate in words per minute for replies only",
    )
    parser.add_argument(
        "--lead-samples",
        type=int,
        default=0,
        help=f"delay the whole mixture by 0 to {FRAME - 1} samples within a frame",
    )
    parser.add_argument(
        "--all-offsets",
        action="store_true",
        help="test all outsiders at every reply offset",
    )
    parser.add_argument(
        "--quiet-replies", action="store_true", help="halve only the reply amplitude"
    )
    parser.add_argument(
        "--paired", action="store_true", help="also score the same pre-refinement PCM"
    )
    parser.add_argument("--speaker-context", action="store_true")
    parser.add_argument("--check-asr", action="store_true")
    args = parser.parse_args()
    if args.long_overlap and (args.openings or args.reply_wpm is not None):
        parser.error("--long-overlap cannot be combined with --openings or --reply-wpm")
    if args.reply_wpm is not None and args.reply_wpm <= 0:
        parser.error("--reply-wpm must be positive")
    if not 0 <= args.lead_samples < FRAME:
        parser.error(f"--lead-samples must be between 0 and {FRAME - 1}")
    if args.paired and not args.speaker_context:
        parser.error("--paired requires --speaker-context")
    if args.openings and (args.all_offsets or args.quiet_replies):
        parser.error("--all-offsets and --quiet-replies apply only to reply trials")
    os.environ.update(HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1")
    state = Path(
        os.environ.get(
            "JIMAKU_STATE", Path.home() / "Library/Application Support/jimaku"
        )
    )
    pair, gaps = casts[args.pair]
    source = synthetic_source(pair, args.reply_wpm)
    if path := args.save_clips or args.load_clips:
        source = recorded_clips(
            path, pair, save=args.save_clips is not None, reply_wpm=args.reply_wpm
        )
    if args.long_overlap:
        pair, gaps = long_overlap(pair)
    refs = [source(i, voice, text) for i, (voice, text, *_) in enumerate(pair)]
    reference_ids = [fingerprint(x) for x in refs]
    model = Separator(state.resolve() / "models", refs)
    refine = (
        load_context(state.resolve() / "models", model.matcher, refs).refine
        if args.speaker_context
        else None
    )
    sdk = state / "speech/0.20.1" if args.check_asr else None
    evaluate = (
        partial(openings, source=source, lead_samples=args.lead_samples)
        if args.openings
        else partial(
            study,
            all_offsets=args.all_offsets,
            quiet_replies=args.quiet_replies,
            source=source,
            lead_samples=args.lead_samples,
        )
    )
    if args.paired:
        rows = compare(evaluate, model, refine, pair, gaps, sdk)
    else:
        rows = evaluate(lambda x: streaming(model, x, refine=refine), pair, gaps, sdk)
    for row in rows:
        row["set"] = args.pair
        row["referenceSHA256"] = reference_ids
        if args.long_overlap:
            row["longOverlap"] = True
        if args.lead_samples:
            row["leadSamples"] = args.lead_samples
        if args.reply_wpm is not None:
            row["replyWPM"] = args.reply_wpm
        if not args.openings:
            row["allOffsets"] = args.all_offsets
            row["replyAmplitude"] = 0.5 if args.quiet_replies else 1.0
        print(json.dumps(row, ensure_ascii=False, allow_nan=False), flush=True)


if __name__ == "__main__":
    main()
