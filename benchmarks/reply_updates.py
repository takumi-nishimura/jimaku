"""Audit saved duplex --json streams with unattributed replies and speaker updates."""

from __future__ import annotations

import argparse
import contextlib
import json
import sys
from collections.abc import Iterable
from dataclasses import dataclass
from pathlib import Path
from typing import Any

RATE = 16_000
ATTRIBUTED_SIDES = ("local", "peer")
REPLY_ORIGINS = ("mixture", "separated", "residual")
SPEAKER_UPDATE_KEYS = {
    "speakerUpdate",
    "estimatedSide",
    "estimated",
    "sourceOnly",
    "anchor",
}


class StreamValidationError(ValueError):
    """Line-numbered validation failure that never embeds stream text."""

    def __init__(self, line: int, reason: str) -> None:
        super().__init__(f"line {line}: {reason}")
        self.line = line
        self.reason = reason


@dataclass(frozen=True, slots=True)
class _ReplySlot:
    """Keep only the last reply key and sample bounds, never the transcript."""

    block: int
    revision: int
    start: int
    end: int


def _integer(value: Any, minimum: int = 0) -> bool:
    return type(value) is int and minimum <= value <= sys.maxsize


def _samples(value: Any, line: int) -> int:
    if type(value) not in (int, float) or not 0 <= value <= sys.maxsize // RATE:
        raise StreamValidationError(line, "invalid caption timing")
    # Match the integer anchor clock without losing a sample to binary64 drift.
    return round(value * RATE)


def _reject_constant(_token: str) -> Any:
    raise ValueError("non-finite JSON constant")


def _unique_object(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    result: dict[str, Any] = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate JSON key")
        result[key] = value
    return result


def _parse_record(line_number: int, raw: str | bytes) -> dict[str, Any]:
    if isinstance(raw, bytes):
        try:
            text = raw.decode("utf-8")
        except UnicodeDecodeError:
            raise StreamValidationError(line_number, "invalid UTF-8") from None
    elif isinstance(raw, str):
        text = raw
    else:
        raise StreamValidationError(line_number, "invalid line type")
    try:
        record = json.loads(
            text,
            parse_constant=_reject_constant,
            object_pairs_hook=_unique_object,
        )
    except (ValueError, RecursionError):
        raise StreamValidationError(line_number, "invalid JSON") from None
    if not isinstance(record, dict):
        raise StreamValidationError(line_number, "expected JSON object")
    return record


def _caption(record: dict[str, Any], line: int) -> _ReplySlot | None:
    caption = record.get("caption")
    side = record.get("side")
    if not isinstance(caption, dict) or side not in (*ATTRIBUTED_SIDES, "unknown"):
        raise StreamValidationError(line, "invalid caption record")
    block, revision = caption.get("block"), caption.get("revision")
    if not _integer(block, 1) or not _integer(revision, 1):
        raise StreamValidationError(line, "invalid caption key")
    start = _samples(caption.get("start"), line)
    end = _samples(caption.get("end"), line)
    source = caption.get("source")
    if (
        start > end
        or not isinstance(source, str)
        or caption.get("stage") != "final"
        or type(caption.get("translationComplete")) is not bool
    ):
        raise StreamValidationError(line, "invalid final caption")
    if side != "unknown":
        # Source and translation may have the same block and revision as a reply.
        if {"sourceOnly", "estimatedSide", "speakerUpdatePossible"}.intersection(
            record
        ):
            raise StreamValidationError(line, "conflicting channel metadata")
        return None

    if (
        record.get("sourceOnly") is not True
        or record.get("replyAudio") not in REPLY_ORIGINS
        or not set(record)
        <= {
            "side",
            "sourceOnly",
            "replyAudio",
            "speakerUpdatePossible",
            "threeWayOverlap",
            "from",
            "caption",
        }
        or record.get("from") not in (None, "ja", "en")
        or record.get("from") != caption.get("sourceLanguage")
        or not source.strip()
        or not 0 < end - start <= 3 * RATE // 2
        or caption["translationComplete"]
        or not set(caption)
        <= {
            "block",
            "revision",
            "start",
            "end",
            "source",
            "sourceLanguage",
            "stage",
            "translationComplete",
        }
    ):
        raise StreamValidationError(line, "invalid source-only caption")
    return _ReplySlot(block, revision, start, end)


def _classify_anchor(slot: _ReplySlot, anchor: Any, line: int) -> str:
    if not isinstance(anchor, dict) or set(anchor) != {"start", "end"}:
        raise StreamValidationError(line, "invalid anchor")
    start, end = anchor["start"], anchor["end"]
    if not (_integer(start) and _integer(end) and 24_000 < end - start <= 8 * RATE):
        raise StreamValidationError(line, "invalid anchor interval")
    # Before: at least 500 ms of the long turn must fit in the 2 s history.
    # After: the complete reply must fit and the next turn must start within 2 s.
    if 6_400 <= slot.start - end <= 24_000:
        return "before"
    if 6_400 <= start - slot.end <= 32_000:
        return "after"
    raise StreamValidationError(line, "overlapping or out-of-range anchor")


def _update(
    record: dict[str, Any], pending: _ReplySlot | None, line: int
) -> tuple[str, str]:
    if set(record) != SPEAKER_UPDATE_KEYS:
        raise StreamValidationError(line, "invalid speakerUpdate fields")
    target = record["speakerUpdate"]
    if (
        pending is None
        or not isinstance(target, dict)
        or set(target) != {"side", "block", "revision"}
        or target["side"] != "unknown"
        or not _integer(target["block"], 1)
        or not _integer(target["revision"], 1)
        or (target["block"], target["revision"]) != (pending.block, pending.revision)
    ):
        raise StreamValidationError(line, "no matching pending reply")
    side = record["estimatedSide"]
    if (
        side not in ATTRIBUTED_SIDES
        or record["estimated"] is not True
        or record["sourceOnly"] is not True
    ):
        raise StreamValidationError(line, "invalid speakerUpdate attributes")
    return _classify_anchor(pending, record["anchor"], line), side


def summarize(lines: Iterable[str | bytes]) -> dict[str, Any]:
    """Audit the reply stream in one pass without retaining source or translation text."""
    by_anchor = {"before": 0, "after": 0}
    by_side = {"local": 0, "peer": 0}
    by_anchor_side = {key: by_side.copy() for key in by_anchor}
    eligibility = {"possible": 0, "finalUnknown": 0, "unspecified": 0}
    pending = None
    last_block = unattributed = 0
    for line, raw in enumerate(lines, 1):
        record = _parse_record(line, raw)
        if "speakerUpdate" in record:
            direction, side = _update(record, pending, line)
            pending = None
            by_anchor[direction] += 1
            by_side[side] += 1
            by_anchor_side[direction][side] += 1
        elif slot := _caption(record, line):
            # Reply blocks increase on ASR attempts and can skip empty results.
            if slot.block <= last_block:
                raise StreamValidationError(line, "duplicate or reordered reply")
            last_block = slot.block
            unattributed += 1
            eligible = (
                record["replyAudio"] == "mixture"
                and not record.get("threeWayOverlap")
                and slot.end - slot.start >= RATE // 2
            )
            if "speakerUpdatePossible" in record:
                possible = record["speakerUpdatePossible"]
                if type(possible) is not bool or (possible and not eligible):
                    raise StreamValidationError(line, "invalid speakerUpdatePossible")
                eligible = possible
                eligibility["possible" if possible else "finalUnknown"] += 1
            else:
                # Older streams lack the worker's decision. Never guess it from duration.
                eligibility["unspecified"] += 1
            pending = slot if eligible else None
    resolved = sum(by_anchor.values())
    return {
        "unattributed": unattributed,
        "resolved": resolved,
        "unresolved": unattributed - resolved,
        "byAnchor": by_anchor,
        "bySide": by_side,
        "byAnchorSide": by_anchor_side,
        **(
            {"byEligibility": eligibility}
            if eligibility["unspecified"] < unattributed
            else {}
        ),
    }


def _open_lines(source: str):
    if source == "-":
        binary = getattr(sys.stdin, "buffer", None)
        return contextlib.nullcontext(binary if binary is not None else sys.stdin)
    return Path(source).open("rb")


def main(argv: list[str] | None = None) -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "input",
        nargs="?",
        default="-",
        help="saved duplex --json stdout JSONL path, or - for stdin (default: -)",
    )
    args = parser.parse_args(argv)
    try:
        with _open_lines(args.input) as lines:
            summary = summarize(lines)
    except StreamValidationError as exc:
        print(f"reply_updates.py: {exc}", file=sys.stderr)
        raise SystemExit(1) from None
    except OSError:
        print("reply_updates.py: cannot read input", file=sys.stderr)
        raise SystemExit(1) from None
    print(json.dumps(summary, allow_nan=False))


if __name__ == "__main__":
    main()
