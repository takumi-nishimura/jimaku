"""Measure target retention and non-target speech on the synthetic dialogue fixture."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from benchmarks.asr import errors, units


def score(target: str, text: str, *, absent: bool) -> dict:
    ref, hyp = units(target, "ja"), units(text, "ja")
    if absent:
        return dict(otherSpeakerText=bool(hyp), otherSpeakerUnits=len(hyp))
    distance, lost, added = errors(ref, hyp)
    return dict(cer=distance / len(ref), deleted=lost, inserted=added)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--device", choices=("auto", "cpu", "gpu"), default="auto")
    parser.add_argument("--right-context-ms", type=int, choices=range(0, 1041, 80))
    parser.add_argument("--show-text", action="store_true")
    args = parser.parse_args()
    directory = args.directory
    cues = json.loads((directory / "turns.json").read_text())
    state = Path(
        os.environ.get(
            "JIMAKU_STATE", Path.home() / "Library/Application Support/jimaku"
        )
    )
    sdk = state / "speech/0.20.1"
    model = sdk / "haas-ja-v1.5.gguf"
    if not model.is_file() or not (sdk / "speech").is_file():
        parser.error("run ./jimaku setup speech haas-ja-v1.5")
    command = [
        str(sdk / "speech"),
        "asr",
        str(model),
        "--language",
        "ja",
        "--format",
        "json",
        "--device",
        args.device,
    ]
    if args.device == "cpu":
        command += ["--threads", "2"]
    if args.right_context_ms is not None:
        command += [
            "--chunk-size-ms",
            "160",
            "--right-context-ms",
            str(args.right_context_ms),
        ]
    failures = 0
    for speaker, other in (("a", "b"), ("b", "a")):
        target = "".join(c["text"] for c in cues if c["speaker"] == speaker)
        if not units(target, "ja"):
            parser.error("missing reference transcript")
        ref = directory / f"ref-{speaker}.wav"
        for name in (speaker, "mix", other):
            # A fresh worker for each control rules out cross-utterance state.
            audio = directory / f"{name}.wav"
            result = subprocess.run(
                [
                    *command,
                    "--add-voice",
                    f"target={ref}",
                    "--voice",
                    "target",
                    str(audio),
                ],
                text=True,
                capture_output=True,
                check=True,
                timeout=120,
            )
            event = json.loads(result.stdout)
            if event["stop"] != "complete":
                raise ValueError("incomplete transcription")
            metrics = score(target, event["text"], absent=name == other)
            failures += int(metrics.get("otherSpeakerText", False))
            row = dict(
                target=speaker,
                track=name,
                device=args.device,
                rightContextMs=args.right_context_ms,
                sha256=hashlib.sha256(audio.read_bytes()).hexdigest(),
                **metrics,
            )
            if args.show_text:
                row["text"] = event["text"]
            print(json.dumps(row, ensure_ascii=False), flush=True)
    print(json.dumps(dict(summary=dict(absentCases=2, falseAttributions=failures))))


if __name__ == "__main__":
    main()
