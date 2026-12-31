"""Export utterances, translations and speaker labels from a closed saved session."""

from __future__ import annotations

import argparse
import contextlib
import json
import math
import os
import sys
from bisect import bisect_right
from dataclasses import dataclass
from pathlib import Path

if __package__:
    from .session_watch import (
        open_session_file,
        ordinary_session,
        read_session_object,
        reprocessed_session,
    )
else:
    from session_watch import (
        open_session_file,
        ordinary_session,
        read_session_object,
        reprocessed_session,
    )


@dataclass(frozen=True)
class UtteranceRecord:
    block: int
    start: float
    end: float
    source: str


@dataclass(frozen=True)
class TranslationRecord:
    start_block: int
    end_block: int
    start: float
    end: float
    text: str


@dataclass(frozen=True)
class ExportCue:
    start: float
    end: float
    speaker: int | None
    source: str | None
    translation: str | None
    is_self: bool = False

    @property
    def label(self) -> str:
        if self.is_self:
            return "自分"
        return f"Speaker {self.speaker}" if self.speaker is not None else ""


def normalize_line(text: str) -> str:
    return " ".join(part.strip() for part in text.splitlines() if part.strip()).strip()


def join_sources(parts: list[str]) -> str:
    combined = ""
    for part in parts:
        if not part:
            continue
        if not combined:
            combined = part
            continue
        need_space = (
            combined[-1].isascii()
            and part[0].isascii()
            and not combined[-1].isspace()
            and not part[0].isspace()
        )
        combined = f"{combined} {part}" if need_space else f"{combined}{part}"
    return combined


class SpeakerIndex:
    """Locate intersecting turns without scanning the whole meeting for each cue."""

    def __init__(self, turns: list[tuple[float, float, int | None]]) -> None:
        self.turns = sorted(turns, key=lambda turn: turn[0])
        self.ends: list[float] = []
        latest = 0.0
        for _, end, _ in self.turns:
            latest = max(latest, end)
            self.ends.append(latest)

    def evidence(self, start: float, end: float) -> tuple[int | None, float]:
        # More than half the cue must be supported by one speaker. Do not
        # label a group spanning a hand-off or a simultaneous unknown voice.
        candidate = None
        coverage = 0.0
        cursor = start
        for i in range(bisect_right(self.ends, start), len(self.turns)):
            left, right, speaker = self.turns[i]
            # Converting sample offsets to seconds can shift a shared edge by one ULP.
            if left >= end - 1e-9:
                break
            if right <= start + 1e-9:
                continue
            if speaker is None or (candidate is not None and candidate != speaker):
                return None, 0.0
            candidate = speaker
            coverage += max(0.0, min(end, right) - max(cursor, left))
            cursor = max(cursor, right)
        return (
            (candidate, coverage)
            if coverage > (end - start) / 2 + 1e-9
            else (None, 0.0)
        )


def _require_span(event: dict) -> tuple[float, float]:
    if not isinstance(event, dict):
        raise ValueError("Invalid timed event")
    start, end = event.get("start"), event.get("end")
    if (
        not isinstance(start, (int, float))
        or isinstance(start, bool)
        or not isinstance(end, (int, float))
        or isinstance(end, bool)
        or not 0 <= start <= end <= sys.maxsize // 16_000
    ):
        raise ValueError("Invalid event timestamp")
    return float(start), float(end)


def _records(directory: Path, schema: int):
    try:
        terminal = read_session_object(directory / "end.json")
    except FileNotFoundError:
        raise ValueError(
            "Session is not closed. Stop it or run jimaku session recover first."
        ) from None

    ended = False
    with open_session_file(directory / "events.jsonl") as journal:
        for seq, raw in enumerate(iter(lambda: journal.readline(1 << 20), b""), 1):
            if not raw.endswith(b"\n"):
                raise ValueError("Incomplete or oversized journal event")
            event = json.loads(raw)
            if (
                not isinstance(event, dict)
                or not isinstance(event.get("kind"), str)
                or ended
            ):
                raise ValueError("Invalid journal event")
            if schema >= 2 or "seq" in event:
                if type(event.get("seq")) is not int or event["seq"] != seq:
                    raise ValueError("Invalid journal sequence")
            if event["kind"] == "end":
                if schema >= 2 and (
                    any(
                        terminal.get(key) != event.get(key)
                        for key in (
                            "seq",
                            "kind",
                            "end",
                            "endSample",
                            "status",
                            "reason",
                        )
                    )
                    or event.get("status") not in ("complete", "stopped", "failed")
                ):
                    raise ValueError("Journal and end marker disagree")
                ended = True
            else:
                yield event
    if schema >= 2 and not ended:
        raise ValueError("Missing terminal journal event")


def load_session_records(
    directory: Path,
    *,
    raw_source: bool = False,
) -> tuple[
    list[UtteranceRecord],
    list[TranslationRecord],
    list[tuple[float, float, int | None]],
    list[tuple[float, float, int | None]],
]:
    directory, metadata = ordinary_session(directory)
    utterances: dict[int, UtteranceRecord] = {}
    translations: dict[int, TranslationRecord] = {}
    turns: list[tuple[float, float, int | None]] = []
    matches: list[tuple[float, float, int | None]] = []

    for event in _records(directory, metadata["schema"]):
        kind = event["kind"]
        if kind in ("utterance", "translation"):
            block = event.get("utterance")
            if type(block) is not int or block < 1:
                raise ValueError("Invalid utterance block")
            start, end = _require_span(event)
            raw = event.get("source" if kind == "utterance" else "translation")
            if not isinstance(raw, str):
                raise ValueError("Invalid caption text")
            text = normalize_line(raw)
            if not text:
                continue
            if kind == "utterance":
                if not raw_source and "cleanup" in event:
                    cleanup = event["cleanup"]
                    if not isinstance(cleanup, dict) or not isinstance(
                        cleanup.get("text"), str
                    ):
                        raise ValueError("Invalid caption cleanup")
                    # Keep empty sources indexed for translations spanning multiple blocks.
                    text = normalize_line(cleanup["text"])
                utterances[block] = UtteranceRecord(block, start, end, text)
            else:
                first = event.get("translationStartBlock")
                if first is None:
                    first = block
                if type(first) is not int or not 1 <= first <= block:
                    raise ValueError("Invalid translation block range")
                translations[block] = TranslationRecord(first, block, start, end, text)
        elif (kind == "speaker_window" and event.get("status") == "ready") or (
            kind == "speaker_match" and event.get("status") == "self"
        ):
            for turn in event.get("turns") or ():
                start, end = _require_span(turn)
                speaker = turn.get("speaker")
                if speaker is not None and (type(speaker) is not int or speaker < 1):
                    raise ValueError("Invalid speaker identifier")
                if end > start:
                    destination = matches if kind == "speaker_match" else turns
                    destination.append((start, end, speaker))
    return (
        [utterances[key] for key in sorted(utterances)],
        [translations[key] for key in sorted(translations)],
        turns,
        matches,
    )


def build_cues(
    utterances: list[UtteranceRecord],
    translations: list[TranslationRecord],
    speaker_turns: list[tuple[float, float, int | None]],
    content: str,
    matches: list[tuple[float, float, int | None]] | None = None,
) -> list[ExportCue]:
    if content not in ("source", "translation", "both"):
        raise ValueError("Unsupported content selection")
    speakers = SpeakerIndex(speaker_turns)
    identity = SpeakerIndex(matches or [])

    def cue(start, end, source, translation):
        speaker, covered = speakers.evidence(start, end)
        local, matched = identity.evidence(start, end)
        # An anonymous ID elsewhere never inherits the local label. Withhold
        # it even for a partial match inside a grouped translation.
        confirmed = (
            speaker is not None
            and speaker == local
            and abs(covered - matched) <= 1 / 16000
        )
        return ExportCue(start, end, speaker, source, translation, confirmed)

    positions = {u.block: i for i, u in enumerate(utterances)}
    groups: dict[int, tuple[int, TranslationRecord]] = {}
    if content != "source":
        # Each translated block is consumed exactly once. A later translation
        # can arrive after several unrelated source captions.
        previous = -1
        for t in translations:
            first, last = positions.get(t.start_block), positions.get(t.end_block)
            if first is None or last is None or first <= previous or first > last:
                raise ValueError("Missing or overlapping source for a translation")
            groups[first] = (last, t)
            previous = last

    cues: list[ExportCue] = []
    i = 0
    while i < len(utterances):
        u = utterances[i]
        group = groups.get(i)
        if group is not None:
            last, t = group
            members = utterances[i : last + 1]
            start = min(t.start, min(m.start for m in members))
            end = max(t.end, max(m.end for m in members))
            source = (
                (join_sources([m.source for m in members]) or None)
                if content == "both"
                else None
            )
            cues.append(cue(start, end, source, t.text))
            i = last + 1
        else:
            if content != "translation" and u.source:
                cues.append(cue(u.start, u.end, u.source, None))
            i += 1
    return sorted(cues, key=lambda cue: cue.start)


def to_milliseconds(seconds: float) -> int:
    return int(math.floor(max(0.0, seconds) * 1000.0 + 0.5))


def format_timestamp(total_ms: int, separator: str) -> str:
    hours, rem = divmod(max(0, total_ms), 3_600_000)
    minutes, rem = divmod(rem, 60_000)
    seconds, millis = divmod(rem, 1_000)
    return f"{hours:02d}:{minutes:02d}:{seconds:02d}{separator}{millis:03d}"


def render_text(cues: list[ExportCue]) -> str:
    if not cues:
        return ""
    lines: list[str] = []
    for cue in cues:
        start_ms = to_milliseconds(cue.start)
        end_ms = max(start_ms, to_milliseconds(cue.end))
        stamp = f"[{format_timestamp(start_ms, '.')} - {format_timestamp(end_ms, '.')}]"
        prefix = f"{cue.label}: " if cue.label else ""
        if cue.source and cue.translation:
            lines.append(f"{stamp} {prefix}{cue.source}")
            lines.append(f"  {cue.translation}")
        else:
            body = cue.source if cue.source is not None else (cue.translation or "")
            lines.append(f"{stamp} {prefix}{body}")
    return "\n".join(lines) + "\n"


def render_srt(cues: list[ExportCue]) -> str:
    if not cues:
        return ""
    blocks: list[str] = []
    for index, cue in enumerate(cues, start=1):
        start_ms = to_milliseconds(cue.start)
        end_ms = max(start_ms + 1, to_milliseconds(cue.end))
        payload = [
            line.replace("-->", "->") for line in (cue.source, cue.translation) if line
        ]
        if cue.label and payload:
            payload[0] = f"[{cue.label}] {payload[0]}"
        header = (
            f"{index}\n"
            f"{format_timestamp(start_ms, ',')} --> {format_timestamp(end_ms, ',')}"
        )
        blocks.append("\n".join((header, *payload)))
    return "\n\n".join(blocks) + "\n"


def escape_vtt(text: str) -> str:
    return text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def render_vtt(cues: list[ExportCue]) -> str:
    if not cues:
        return "WEBVTT\n"
    blocks: list[str] = []
    for cue in cues:
        start_ms = to_milliseconds(cue.start)
        end_ms = max(start_ms + 1, to_milliseconds(cue.end))
        payload = [escape_vtt(line) for line in (cue.source, cue.translation) if line]
        if cue.label and payload:
            payload[0] = f"[{cue.label}] {payload[0]}"
        header = (
            f"{format_timestamp(start_ms, '.')} --> {format_timestamp(end_ms, '.')}"
        )
        blocks.append("\n".join((header, *payload)))
    return "WEBVTT\n\n" + "\n\n".join(blocks) + "\n"


def export_session(
    directory: Path,
    fmt: str = "text",
    content: str = "both",
    *,
    raw_source: bool = False,
) -> str:
    utterances, translations, speaker_turns, matches = load_session_records(
        directory, raw_source=raw_source
    )
    cues = build_cues(utterances, translations, speaker_turns, content, matches)
    if fmt == "text":
        return render_text(cues)
    if fmt == "srt":
        return render_srt(cues)
    if fmt == "vtt":
        return render_vtt(cues)
    raise ValueError(f"Unsupported export format: {fmt}")


def write_new_file(destination: Path, rendered: str) -> None:
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(destination, flags, 0o600)
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(rendered.encode("utf-8"))
    except Exception:
        with contextlib.suppress(OSError):
            destination.unlink()
        raise


def main() -> None:
    parser = argparse.ArgumentParser(prog="jimaku session export", description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument(
        "--reprocessed",
        action="store_true",
        help="Export the sole completed replay of this recording.",
    )
    parser.add_argument(
        "--format",
        dest="fmt",
        choices=("text", "srt", "vtt"),
        default="text",
    )
    parser.add_argument(
        "--content",
        choices=("both", "source", "translation"),
        default="both",
    )
    parser.add_argument(
        "--raw-source",
        action="store_true",
        help="Use the original ASR text before cleanup",
    )
    parser.add_argument("--output", type=Path)
    options = parser.parse_args()
    try:
        directory = (
            reprocessed_session(options.directory)
            if options.reprocessed
            else options.directory
        )
        rendered = export_session(
            directory,
            fmt=options.fmt,
            content=options.content,
            raw_source=options.raw_source,
        )
        if options.output is not None:
            write_new_file(options.output, rendered)
        else:
            sys.stdout.write(rendered)
    except FileExistsError:
        parser.exit(2, "jimaku: Output file already exists. Choose a new file.\n")
    except ValueError as error:
        if not isinstance(error, (json.JSONDecodeError, UnicodeError)):
            parser.exit(2, f"jimaku: {error}\n")
        parser.exit(2, "jimaku: Invalid session encoding.\n")
    except (OSError, KeyError, TypeError, RecursionError, OverflowError):
        parser.exit(2, "jimaku: Cannot read the session or write the output.\n")


if __name__ == "__main__":
    main()
