"""Score one-utterance file replays without saving text by default."""

import argparse
import hashlib
import json
import math
import os
import platform
import signal
import subprocess
import time
import unicodedata
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[1]
RATE = 16_000


def units(text: str, language: str) -> list[str]:
    normalized = unicodedata.normalize("NFKC", text).casefold()
    normalized = "".join(
        " " if unicodedata.category(char)[0] in "PZ" else char for char in normalized
    )
    return normalized.split() if language == "en" else list("".join(normalized.split()))


def errors(ref: list[str], hyp: list[str]) -> tuple[int, int, int]:
    """Return minimum edit distance, deletions and insertions with diagonal ties."""
    row = [(j, 0, j) for j in range(len(hyp) + 1)]
    for i, expected in enumerate(ref, 1):
        current = [(i, i, 0)]
        for j, actual in enumerate(hyp, 1):
            d, lost, added = row[j - 1]
            replace = (d + int(expected != actual), lost, added)
            d, lost, added = row[j]
            delete = (d + 1, lost + 1, added)
            d, lost, added = current[-1]
            insert = (d + 1, lost, added + 1)
            current.append(min(replace, delete, insert, key=lambda item: item[0]))
        row = current
    return row[-1]


def score(clip: dict, events: list[dict], *, speak: bool = False) -> dict[str, Any]:
    if not events or events[-1].get("mode") not in {"offline", "realtime"}:
        raise ValueError("missing replay summary")
    stats = events[-1]
    if not 0 <= clip["start"] <= clip["end"] <= stats["inputSamples"] / RATE + 1 / RATE:
        raise ValueError("reference interval is outside the decoded audio")
    previous: dict[int, str] = {}
    stable: dict[int, str] = {}
    finals: dict[int, tuple[float, str]] = {}
    translated: dict[int, float] = {}
    speakable: set[int] = set()
    rewrites = updates = 0
    first = committed = None
    last_at = 0.0
    for event in events[:-1]:
        at, item = event["at"], event["caption"]
        if not last_at <= at <= stats["seconds"]:
            raise ValueError("non-monotonic caption times")
        last_at = at
        block, source = item["block"], item["source"]
        before = previous.get(block, "")
        if not source.startswith(stable.get(block, "")):
            raise ValueError("committed prefix changed")
        if before != source:
            rewrites += len(before) - len(os.path.commonprefix([before, source]))
            updates += 1
            previous[block] = source
        if source.strip() and first is None:
            first = at
        if item.get("committedSource"):
            stable[block] = item["committedSource"]
            if not source.startswith(stable[block]):
                raise ValueError("invalid committed prefix")
        if item["stage"] == "final":
            if block in finals and finals[block][1] != source:
                raise ValueError("final changed")
            if source.strip():
                finals.setdefault(block, (at, source))
            text = item.get("translation") or ""
            if item.get("translationComplete") and text.strip():
                start_block = item.get("translationStartBlock", block)
                if not 1 <= start_block <= block or block - start_block >= 3:
                    raise ValueError("invalid translation block range")
                for covered in range(start_block, block + 1):
                    if covered not in finals:
                        raise ValueError("translation refers to a missing final")
                    translated.setdefault(covered, at)
                if any(c.isalnum() for c in text):
                    speakable.add(block)
        if (stable.get(block) or block in finals) and committed is None:
            committed = at
    language = clip["language"]
    ref = units(clip["reference"], language)
    separator = " " if language == "en" else ""
    hyp = units(separator.join(finals[b][1] for b in sorted(finals)), language)
    distance, deleted, inserted = errors(ref, hyp)
    result = {
        **stats,
        "id": clip["id"],
        "language": language,
        "sha256": clip["sha256"],
        "referenceUnits": len(ref),
        "errors": distance,
        "deleted": deleted,
        "inserted": inserted,
        "dropped": bool(ref and not hyp),
        "falseSpeech": bool(hyp and not ref),
        "finalBlocks": len(finals),
        "updates": updates,
        "rewrittenChars": rewrites,
        "rtf": stats["seconds"] * RATE / stats["inputSamples"],
    }
    if "submittedSamples" in stats:
        result["submittedRatio"] = stats["submittedSamples"] / stats["inputSamples"]
    speech = stats.get("synthesis", [])
    if speak or speech:
        if [item["block"] for item in speech] != sorted(speakable):
            raise ValueError("synthesis must match completed translations exactly once")
    if speech:
        for item in speech:
            if not (
                0
                <= item["queueMs"]
                <= item["firstChunkMs"]
                <= item["queueMs"] + item["synthesisMs"] + 0.001
                and item["audioSeconds"] > 0
            ):
                raise ValueError("invalid synthesis timing")
        result["ttsFirstMs"] = speech[0]["firstChunkMs"]
        result["ttsQueueMs"] = max(item["queueMs"] for item in speech)
        result["ttsRtf"] = sum(item["synthesisMs"] for item in speech) / (
            1000 * sum(item["audioSeconds"] for item in speech)
        )
    if ref and stats["mode"] == "realtime":
        if first is not None:
            result["firstMs"] = (first - clip["start"]) * 1000
        if committed is not None:
            result["stableMs"] = (committed - clip["start"]) * 1000
        if finals:
            result["finalMs"] = (
                max(t for t, _ in finals.values()) - clip["end"]
            ) * 1000
        if translated and translated.keys() == finals.keys():
            result["translationMs"] = (max(translated.values()) - clip["end"]) * 1000
            if speech:
                last = speech[-1]
                result["endToAudioMs"] = (
                    translated[last["block"]] - clip["end"]
                ) * 1000 + last["firstChunkMs"]
    return result


def summarize(rows: list[dict]) -> dict:
    result: dict[str, Any] = {"clips": len(rows)}
    for lang, name in (("ja", "cer"), ("en", "wer")):
        subset = [r for r in rows if r["language"] == lang and r["referenceUnits"]]
        denominator = sum(r["referenceUnits"] for r in subset)
        if denominator:
            result[name] = sum(r["errors"] for r in subset) / denominator
    for name in ("dropped", "falseSpeech", "rewrittenChars", "unprocessedSamples"):
        result[name] = sum(r[name] for r in rows)
    for field in (
        "firstMs",
        "stableMs",
        "finalMs",
        "translationMs",
        "ttsFirstMs",
        "ttsQueueMs",
        "ttsRtf",
        "endToAudioMs",
        "rtf",
        "submittedRatio",
        "sampledPeakBytes",
        "cpuSeconds",
        "energyJoules",
        "wallSeconds",
    ):
        values = sorted(r[field] for r in rows if field in r)
        if values:
            result[field] = {
                "n": len(values),
                "p50": values[math.ceil(len(values) * 0.50) - 1],
                "p95": values[math.ceil(len(values) * 0.95) - 1],
            }
    return result


def run(command: list[str], timeout: float) -> tuple[list[dict], float]:
    begin = time.monotonic()
    with subprocess.Popen(
        command, stdout=subprocess.PIPE, text=True, start_new_session=True
    ) as process:
        try:
            output, _ = process.communicate(timeout=timeout)
        except BaseException:
            if process.poll() is None:
                os.killpg(process.pid, signal.SIGKILL)
            raise
        if process.returncode:
            raise RuntimeError(f"jimaku failed with exit status {process.returncode}")
    elapsed = time.monotonic() - begin
    return [json.loads(line) for line in output.splitlines()], elapsed


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest", type=Path)
    parser.add_argument("--mode", choices=["offline", "realtime"], required=True)
    parser.add_argument("--engine", required=True)
    parser.add_argument("--draft-model")
    parser.add_argument("--speech-model")
    parser.add_argument("--speech-device", choices=["auto", "cpu", "gpu"])
    parser.add_argument("--speech-stream", action="store_true")
    parser.add_argument("--speech-keywords", type=Path)
    parser.add_argument("--low-power", action="store_true")
    parser.add_argument("--speak", action="store_true")
    parser.add_argument("--voice-reference", type=Path)
    parser.add_argument("--voice-transcript", type=Path)
    parser.add_argument("--auto-language", action="store_true")
    parser.add_argument("--target", choices=["off", "auto", "en", "ja"], default="off")
    parser.add_argument("--clips", nargs="+")
    parser.add_argument("--repeat", type=int, default=1)
    parser.add_argument("--timeout", type=float, default=180)
    parser.add_argument("--trace-dir", type=Path)
    args = parser.parse_args()
    clips = json.loads(args.manifest.read_text())
    if args.clips:
        clips = [c for c in clips if c["id"] in args.clips]
        if set(args.clips) != {c["id"] for c in clips}:
            parser.error("unknown clip")
    if not clips or args.repeat < 1 or args.timeout <= 0:
        parser.error("empty selection or invalid repeat/timeout")
    if args.voice_reference or args.voice_transcript:
        if not (
            args.voice_reference
            and args.voice_transcript
            and args.speak
            and not args.auto_language
            and args.target == "en"
            and all(c["language"] == "ja" for c in clips)
        ):
            parser.error(
                "reference synthesis requires both files, --speak, --target en and Japanese clips"
            )
    if args.trace_dir:
        args.trace_dir.mkdir(mode=0o700, parents=True, exist_ok=False)
    rows = []
    for trial in range(args.repeat):
        for clip in clips:
            path = args.manifest.parent / clip["file"]
            if clip["language"] not in ("ja", "en") or not path.is_file():
                parser.error("a clip requires an existing audio file and ja or en")
            if hashlib.sha256(path.read_bytes()).hexdigest() != clip["sha256"]:
                parser.error("audio hash mismatch")
            command = [
                str(ROOT / "jimaku"),
                "--file",
                str(path.resolve()),
                "--benchmark",
                args.mode,
                "--engine",
                args.engine,
                "--from",
                "auto" if args.auto_language else clip["language"],
                "--to",
                args.target,
                "--timing",
            ]
            if args.draft_model:
                command += ["--draft-model", args.draft_model]
            if args.speech_model:
                command += ["--speech-model", args.speech_model]
            if args.speech_device:
                command += ["--speech-device", args.speech_device]
            if args.speech_stream:
                command += ["--speech-stream"]
            if args.speech_keywords:
                command += ["--speech-keywords", str(args.speech_keywords)]
            if args.low_power:
                command += ["--low-power"]
            if args.speak:
                command += ["--speak"]
                if args.voice_reference:
                    command += [
                        "--voice-reference",
                        str(args.voice_reference),
                        "--voice-transcript",
                        str(args.voice_transcript),
                    ]
                if args.trace_dir:
                    command += [
                        "--speech-wav",
                        str(args.trace_dir / f"{len(rows):04}-audio"),
                    ]
            events, seconds = run(command, args.timeout)
            if args.trace_dir:
                (args.trace_dir / f"{len(rows):04}.json").write_text(
                    json.dumps(events, ensure_ascii=False) + "\n"
                )
            row = score(clip, events, speak=args.speak)
            if row["mode"] != args.mode:
                raise ValueError("wrong replay mode")
            row.update(
                wallSeconds=seconds,
                engine=args.engine,
                speechModel=args.speech_model,
                speechDevice=args.speech_device,
                speechStreaming=args.speech_stream,
                dictionary=args.speech_keywords is not None,
                lowPower=args.low_power,
                speak=args.speak,
                referenceVoice=args.voice_reference is not None,
                autoLanguage=args.auto_language,
                draft=args.draft_model,
                target=args.target,
                trial=trial,
            )
            rows.append(row)
            print(json.dumps(row, ensure_ascii=False), flush=True)
    print(json.dumps({"summary": summarize(rows), "system": platform.platform()}))


if __name__ == "__main__":
    main()
