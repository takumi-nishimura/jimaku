"""Compare CPU transcription of the same short Japanese clips. No audio is saved on device."""

import argparse
import json
import math
import re
import statistics
import struct
import subprocess
import unicodedata
from pathlib import Path

REMOTE = "/data/local/tmp/jimaku-asr"


def normalize(text):
    return "".join(
        c for c in unicodedata.normalize("NFKC", text).casefold() if c.isalnum()
    )


def distance(ref, hyp):
    previous = list(range(len(hyp) + 1))
    for i, a in enumerate(ref, 1):
        current = [i]
        for j, b in enumerate(hyp, 1):
            current.append(
                min(previous[j] + 1, current[-1] + 1, previous[j - 1] + (a != b))
            )
        previous = current
    return previous[-1]


def read_clip(path):
    pcm = subprocess.check_output(
        [
            "ffmpeg",
            "-nostdin",
            "-v",
            "error",
            "-protocol_whitelist",
            "file",
            "-i",
            str(path.resolve(strict=True)),
            "-t",
            "31",
            "-ac",
            "1",
            "-ar",
            "16000",
            "-f",
            "f32le",
            "-",
        ]
    )
    if not 0 < len(pcm) <= 30 * 64000 or len(pcm) % 4:
        raise ValueError("Expected nonempty clips no longer than 30 s")
    return pcm


def parse(output, engine, count):
    first, *lines = output.decode("ascii").splitlines()
    if len(lines) != count:
        raise ValueError("Incomplete native output")
    rows = []
    for line in lines:
        elapsed, rss, stop, encoded = line.split("\t")
        text = bytes.fromhex(encoded).decode()
        if engine == "tiny":
            text = "".join(w["text"] for words in json.loads(text) for w in words)
        rows.append((float(elapsed), int(rss), text, int(stop)))
    return float(first), rows


def parse_live(output, audio):
    first, *lines = output.decode().splitlines()
    it = iter(lines)
    clips = []
    for pcm in audio:
        first_text = first_commit = None
        pushes = []
        for offset in range(0, len(pcm), 5120):
            due = min(offset + 5120, len(pcm)) / 64000
            row = next(it, "").split("\t")
            if len(row) != 3:
                raise ValueError("Missing live block")
            at, duration, events = row
            pushes.append({"push_s": float(duration), "lag_s": float(at) - due})
            for event in json.loads(events):
                if not any(
                    word["text"].strip()
                    for key in ("open", "tail", "words")
                    for word in event.get(key, [])
                ):
                    continue
                if first_text is None:
                    first_text = float(at)
                if event["type"] == "commit" and first_commit is None:
                    first_commit = float(at)
        end, finish = next(it, "").split("\t")
        if end != "end":
            raise ValueError("Expected end of live clip")
        clips.append(
            dict(
                first_text_s=first_text,
                first_commit_s=first_commit,
                finish_s=float(finish),
                pushes=pushes,
            )
        )
    if next(it, None) is not None:
        raise ValueError("Unexpected extra live data")
    return {"load_s": float(first), "clips": clips}


def battery(adb):
    result = subprocess.run(
        [*adb, "shell", "dumpsys", "battery"],
        check=False,
        capture_output=True,
        text=True,
        timeout=10,
    )
    if result.returncode:
        return None
    values = dict(
        re.findall(
            r"^\s*(level|scale|temperature|status|Charge counter):\s*(-?\d+)",
            result.stdout,
            re.MULTILINE,
        )
    )
    return {k: int(v) for k, v in values.items()} or None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    target = parser.add_mutually_exclusive_group(required=True)
    target.add_argument("--local", type=Path, help="Mac probe directory")
    target.add_argument(
        "--serial", help="Physical Android device receiving these clips via ADB"
    )
    parser.add_argument("--nano-first", action="store_true")
    parser.add_argument("--show-text", action="store_true")
    parser.add_argument(
        "--references",
        type=Path,
        help="UTF-8 JSON array of hand transcripts, one per clip",
    )
    parser.add_argument("clips", nargs="+", type=Path)
    parser.add_argument(
        "--tiny-live", action="store_true", help="Only measure paced TinyASR streaming"
    )
    args = parser.parse_args()
    if args.tiny_live and (args.references or args.show_text or args.nano_first):
        parser.error("--tiny-live only returns streaming timings")
    audio = [read_clip(path) for path in args.clips]
    refs = None
    if args.references:
        refs = json.loads(args.references.read_text(encoding="utf-8"))
        if (
            not isinstance(refs, list)
            or len(refs) != len(audio)
            or not all(isinstance(t, str) for t in refs)
        ):
            parser.error("Provide one reference string for each clip")
        refs = [normalize(t) for t in refs]
        if not any(refs):
            parser.error("No reference characters")
    payload = b"".join(struct.pack("<I", len(x) // 4) + x for x in audio) + bytes(4)
    seconds = sum(map(len, audio)) / 64000
    adb = ["adb", "-s", args.serial] if args.serial else []
    report = {"platform": "android" if adb else "mac", "audio_s": seconds, "threads": 2}
    engines = ["nano", "tiny"] if args.nano_first else ["tiny", "nano"]
    for engine in ["live"] if args.tiny_live else engines:
        if adb:
            command = [*adb, "shell", "-T", f"cd {REMOTE} && exec ./asr-probe {engine}"]
        else:
            command = ["./asr-probe", engine]
        before = battery(adb) if adb else None
        output = subprocess.run(
            command,
            cwd=args.local,
            input=payload,
            capture_output=True,
            check=True,
            timeout=120 + 10 * seconds,
        )
        after = battery(adb) if adb else None
        if engine == "live":
            live_stats = parse_live(output.stdout, audio)
            if adb:
                live_stats.update(battery_before=before, battery_after=after)
            report[engine] = live_stats
            continue
        load, rows = parse(output.stdout, engine, len(audio))
        elapsed = [r[0] for r in rows]
        clips = []
        stats = {
            "load_s": load,
            "first_clip_s": elapsed[0],
            "incomplete": sum(r[3] != 0 for r in rows),
            "median_s": statistics.median(elapsed),
            "p95_s": sorted(elapsed)[math.ceil(0.95 * len(rows)) - 1],
            "rtf": sum(elapsed) / seconds,
            "max_rss_kib": max(r[1] for r in rows),
            "clips": clips,
        }
        if adb:
            stats.update(battery_before=before, battery_after=after)
        for i, (latency, _, text, stop) in enumerate(rows):
            clip = {
                "audio_s": len(audio[i]) / 64000,
                "latency_s": latency,
                "stop_code": stop,
                "characters": len(normalize(text)),
            }
            if stop:
                clip["characters"] = 0
                text = ""
            if args.show_text:
                clip["text"] = text
            if refs:
                clip["edits"] = distance(refs[i], normalize(text))
            clips.append(clip)
        if refs:
            stats["cer"] = sum(c["edits"] for c in clips) / sum(map(len, refs))
        report[engine] = stats
    print(json.dumps(report, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
