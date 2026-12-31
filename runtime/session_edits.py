"""Read append-only Android corrections without changing the recording or ASR output."""

from __future__ import annotations

import difflib
import hashlib
import json
import re
from dataclasses import replace

if __package__:
    from .session_watch import open_session_file
else:
    from session_watch import open_session_file


LIMIT = 4 * 1024 * 1024


def digest(data):
    return hashlib.sha256(data).hexdigest()


def read(folder):
    try:
        with open_session_file(folder / "edits.json") as f:
            data = f.read(LIMIT + 1)
    except FileNotFoundError:
        return b""
    if not data or len(data) > LIMIT:
        raise ValueError("修正履歴のサイズが不正です")
    return data


def parse(data):
    """Validate all events, including superseded changes, before saving a snapshot."""
    if not data:
        return []
    if len(data) > LIMIT:
        raise ValueError("修正履歴のサイズが不正です")
    try:
        doc = json.loads(data.decode("utf-8"))
    except RecursionError:
        raise ValueError("修正履歴が複雑すぎます") from None
    if (
        not isinstance(doc, dict)
        or type(doc.get("version")) is not int
        or doc["version"] != 1
        or not isinstance(doc.get("events"), list)
    ):
        raise ValueError("未対応の修正履歴です")
    for event in doc["events"]:
        if (
            not isinstance(event, dict)
            or event.get("source") not in ("mac", "live")
            or not isinstance(event.get("base"), str)
            or not re.fullmatch("[0-9a-f]{64}", event["base"])
            or type(event.get("at")) is not int
            or event["at"] < 0
            or type(event.get("undo", False)) is not bool
            or not isinstance(event.get("changes"), list)
            or not event["changes"]
        ):
            raise ValueError("修正履歴の対象が不正です")
        seen = set()
        for change in event["changes"]:
            if (
                not isinstance(change, dict)
                or any(
                    type(change.get(k)) is not int or change[k] < 0
                    for k in ("row", "part")
                )
                or (event["source"] == "mac" and change["part"] != 0)
                or any(
                    type(change.get(k)) is not int or not 0 <= change[k] <= 26
                    for k in ("speaker", "originalSpeaker")
                )
                or any(
                    type(change.get(k)) not in (int, float) for k in ("start", "end")
                )
                or not 0 <= change["start"] <= change["end"] < float("inf")
                or not isinstance(change.get("original"), str)
                or not change["original"]
                or not isinstance(change.get("text"), str)
                or not change["text"].strip()
                or re.search(r"[\x00-\x08\x0b-\x1f\x7f\ud800-\udfff]", change["text"])
            ):
                raise ValueError("修正履歴の内容が不正です")
            key = (change["row"], change["part"])
            if key in seen:
                raise ValueError("同じ発話の変更が重複しています")
            seen.add(key)
    return doc["events"]


def download(client, row, previous):
    """Only accept a verified extension. A missing file is not an undo action."""
    expected = row.get("edits", "")
    if not expected:
        if previous:
            raise ValueError("端末に修正履歴がありません．Macの履歴を保護しました")
        return b""
    if not isinstance(expected, str) or not re.fullmatch("[a-f0-9]{64}", expected):
        raise ValueError("修正履歴のハッシュが不正です")
    if previous and digest(previous) == expected:
        return previous
    data = client.request(f"/edits/{row['id']}/{row['hash']}/{expected}")
    if not data or digest(data) != expected:
        raise ValueError("修正履歴のハッシュが一致しません")
    old = parse(previous)
    if parse(data)[: len(old)] != old:
        raise ValueError("修正履歴が分岐しました．Macの履歴を保護しました")
    return data


def active(events, source, base):
    """Undo and bulk actions carry the resulting values for every affected part."""
    current = {}
    for event in events:
        if event["source"] == source and event["base"] == base:
            for c in event["changes"]:
                key = (c["row"], c["part"])
                if c["original"] == c["text"] and c["originalSpeaker"] == c["speaker"]:
                    current.pop(key, None)
                else:
                    current[key] = c
    return current


def apply(cues, events, base):
    """Check every original, including restores, against this exact wire version."""
    result = list(cues)
    changes = (
        change
        for event in events
        if event["source"] == "mac" and event["base"] == base
        for change in event["changes"]
    )
    for change in changes:
        row = change["row"]
        if row >= len(cues):
            raise ValueError("修正対象の発話がありません")
        cue = cues[row]
        original = cue.speaker if cue.speaker and cue.speaker <= 26 else 0
        if (
            change["original"] != cue.source
            or change["originalSpeaker"] != original
            or abs(change["start"] - cue.start) > 1e-6
            or abs(change["end"] - cue.end) > 1e-6
        ):
            raise ValueError("修正対象の原文，話者または時刻が一致しません")
        changed = change["speaker"] != original
        result[row] = replace(
            cue,
            source=change["text"],
            speaker=(change["speaker"] or None) if changed else cue.speaker,
            is_self=cue.is_self and not changed,
        )
    return result


def term_pairs(folder, result):
    """Only the last non-reverted spelling change per displayed part is evidence."""
    events = parse(read(folder))
    if not events:
        return
    with open_session_file(folder / "transcript.jsonl") as f:
        h = hashlib.sha256()
        for block in iter(lambda: f.read(65536), b""):
            h.update(block)
    for source, base in (("live", h.hexdigest()), ("mac", result)):
        for change in active(events, source, base).values():
            a, b = change["original"], change["text"]
            if a == b or max(len(a), len(b)) > 1000:
                continue
            for op, i, j, x, y in difflib.SequenceMatcher(
                None, a, b, autojunk=False
            ).get_opcodes():
                if op != "replace":
                    continue
                old, new = a[i:j].strip(), b[x:y].strip()
                if re.fullmatch("[ァ-ヶーA-Za-z0-9]{2,24}", old) and re.fullmatch(
                    "[A-Za-z][A-Za-z0-9 -]{1,31}", new
                ):
                    yield old, new
