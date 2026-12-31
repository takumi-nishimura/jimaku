"""Search the current local Android exports without indexing or rewriting them."""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import unicodedata

if __package__:
    from . import session_edits as edits, session_watch as watch
else:
    import session_edits as edits
    import session_watch as watch


MAX_BYTES = 32 * 1024**2


def _key(value: str) -> str:
    return unicodedata.normalize("NFKC", value).casefold()


def _number(row):
    number = row.get("speaker")
    return number if type(number) is int and 1 <= number <= 26 else 0


def _current(folder, phone, rows):
    """A sync interrupted after downloading edits may leave an obsolete export."""
    history = edits.read(folder)
    if (edits.digest(history) if history else "") != phone.get("edits", ""):
        return False
    events = edits.parse(history)
    if any(e["source"] == "mac" for e in events) and not phone.get("result"):
        return False
    latest = {
        change["row"]: change
        for event in events
        if event["source"] == "mac" and event["base"] == phone.get("result")
        for change in event["changes"]
    }
    return all(
        i < len(rows)
        and rows[i].get("text") == change["text"]
        and _number(rows[i]) == change["speaker"]
        for i, change in latest.items()
    )


def _load(folder):
    dest = folder / "sync-export"
    runs = folder / "reprocessed"
    if folder.is_symlink() or dest.is_symlink() or runs.is_symlink():
        return None
    if os.path.lexists(dest / ".confidential") or os.path.lexists(
        folder / ".sync-export.confidential"
    ):
        return None
    _, meta = watch.ordinary_session(folder)
    if (
        meta.get("recording") is not True
        or not isinstance(meta.get("id"), str)
        or not meta["id"]
        or meta.get("reprocessOf")
    ):
        return None
    phone = watch.read_session_object(folder / "android.json")
    if phone.get("id") != folder.name[8:]:
        return None
    if watch.read_session_object(folder / "end.json").get("status") not in (
        "stopped",
        "complete",
    ):
        return None
    with watch.open_session_file(dest / "transcript.json") as stream:
        data = stream.read(MAX_BYTES + 1)
    if len(data) > MAX_BYTES:
        return None
    doc = json.loads(data.decode("utf-8"))
    if not isinstance(doc, dict) or doc.get("recording") != folder.name:
        return None
    run = doc.get("run")
    if not isinstance(run, str) or not re.fullmatch(r"[a-zA-Z0-9_-]{1,128}", run):
        return None
    path = runs / run
    if path.is_symlink():
        return None
    _, info = watch.ordinary_session(path)
    if (
        info.get("reprocessOf") != meta["id"]
        or watch.read_session_object(path / "end.json").get("status") != "complete"
    ):
        return None
    rows = doc.get("utterances")
    names = phone.get("macSpeakers", {})
    if (
        not isinstance(rows, list)
        or not isinstance(names, dict)
        or not all(isinstance(r, dict) for r in rows)
    ):
        return None
    if _current(folder, phone, rows):
        return run, rows, names
    return None


def search(root: Path, query: str, speaker: str | None, limit: int):
    """Yield a whitelisted JSONL projection, newest recordings first."""
    if root.is_symlink() or limit <= 0:
        return
    term = _key(query)
    wanted = _key(speaker) if speaker else None
    folders = (p for p in root.iterdir() if re.fullmatch("android-[0-9]{13}", p.name))
    for folder in sorted(folders, reverse=True):
        try:
            result = _load(folder)
        except (OSError, ValueError, KeyError, RecursionError):
            continue
        if result is None:
            continue
        run, rows, names = result
        for row in rows:
            start, end, text = row.get("start"), row.get("end"), row.get("text")
            if (
                type(start) not in (int, float)
                or type(end) not in (int, float)
                or not 0 <= start <= end <= 86400
                or not isinstance(text, str)
                or re.search(r"[\ud800-\udfff]", text)
                or term not in _key(text)
            ):
                continue
            hit = dict(recording=folder.name, run=run, start=start, end=end, text=text)
            number = _number(row)
            name = row.get("name")
            if (
                number
                and isinstance(name, str)
                and name.strip()
                and names.get(str(number)) == name
                and not re.search(r"[\x00-\x1f\x7f\ud800-\udfff]", name)
            ):
                hit["name"] = name
            if wanted is None or _key(hit.get("name", "")) == wanted:
                yield hit
                limit -= 1
                if not limit:
                    return


def main():
    parser = argparse.ArgumentParser(prog="jimaku meeting")
    action = parser.add_subparsers(required=True).add_parser(
        "search", help="同期済みの高精度版を検索（JSONL）"
    )
    action.add_argument(
        "query", metavar="QUERY", help="本文の部分一致（幅・英字の大小を区別しない）"
    )
    action.add_argument(
        "--root",
        type=Path,
        default=Path(
            os.getenv("JIMAKU_SESSIONS_DIR") or Path.home() / "Jimaku/sessions"
        ),
    )
    action.add_argument("--speaker", help="確認済みの話者名と完全一致")
    action.add_argument(
        "--limit", type=int, default=20, help="最大件数（標準20，1〜1000）"
    )
    args = parser.parse_args()
    if not args.query.strip() or args.speaker is not None and not args.speaker.strip():
        action.error("検索語と話者名に空白のみは指定できません")
    if not 1 <= args.limit <= 1000:
        action.error("--limit は1〜1000を指定してください")
    if args.root.is_symlink() or not args.root.is_dir():
        action.error("録音の保存先ディレクトリを指定してください")
    for hit in search(args.root, args.query, args.speaker, args.limit):
        print(json.dumps(hit, ensure_ascii=False))


if __name__ == "__main__":
    main()
