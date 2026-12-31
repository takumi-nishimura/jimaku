"""Explicit speaker registration and read-only, cross-recording suggestions."""

from __future__ import annotations

import argparse
from contextlib import redirect_stdout
import json
import os
from pathlib import Path
import resource
import sys

if __package__:
    from . import session_sync as sync, session_watch as watch, speaker_profiles
else:
    import session_sync as sync
    import session_watch as watch
    import speaker_profiles


def recording(folder):
    """Use the phone's reviewed version, or the single unambiguous Mac run."""
    folder, meta = watch.ordinary_session(folder)
    if not meta.get("recording") or meta.get("reprocessOf"):
        raise ValueError("元の録音ディレクトリを指定してください")
    try:
        row = watch.read_session_object(folder / "android.json")
    except FileNotFoundError:
        row = {}
    base = row.get("result", "")
    if not base:
        watch.reprocessed_session(folder)
    result = sync.select_result(folder, base, keep_version=bool(base))
    if result is None:
        raise ValueError("完了した再処理結果が必要です")
    return result[1], row.get("macSpeakers", {})


def main():
    parser = argparse.ArgumentParser(
        prog="jimaku speaker",
        description="会議をまたいで話者名を提案します．名前の反映には確認が必要です．",
    )
    actions = parser.add_subparsers(dest="action", required=True)
    add = actions.add_parser(
        "register",
        help="確認した話者をこのMacに登録",
        description="本人の同意を得て，録音内の話者割り当てを確認してから登録してください．同名への追加も明示登録です．",
    )
    add.add_argument("directory", type=Path, help="元の録音フォルダ")
    add.add_argument(
        "speaker",
        type=str.upper,
        choices=list("ABCDEFGHIJKLMNOPQRSTUVWXYZ"),
        metavar="A〜Z",
        help="高精度版の話者記号（AはSpeaker 1）",
    )
    add.add_argument(
        "--name", help="登録名（省略時は同期済みの高精度版で確認した名前）"
    )
    actions.add_parser("list", help="登録名と登録数を一覧表示")
    remove = actions.add_parser(
        "forget", help="指定した名前の登録をこのMacからすべて削除"
    )
    remove.add_argument("name")
    suggest = actions.add_parser("suggest", help="対象の録音で候補だけをJSON表示")
    suggest.add_argument("directory", type=Path)
    args = parser.parse_args()
    state = Path(os.environ["JIMAKU_STATE"])
    with redirect_stdout(sys.stderr):
        if args.action == "list":
            output = speaker_profiles.profiles(state)
        elif args.action == "forget":
            speaker_profiles.forget(state, args.name)
            output = {"forgotten": args.name}
        else:
            cues, names = recording(args.directory)
            if args.action == "register":
                number = ord(args.speaker) - 64
                confirmed = names.get(str(number))
                if confirmed and args.name is not None and confirmed != args.name:
                    raise ValueError("確認済みの話者名と一致しません")
                name = args.name if args.name is not None else confirmed
                if not name:
                    raise ValueError(
                        "高精度版で名前を確認して同期するか --name を指定してください"
                    )
                speaker_profiles.register(state, args.directory, cues, number, name)
                output = {"registered": name}
            else:
                hints = speaker_profiles.suggest(state, args.directory, cues)
                output = {
                    chr(64 + i): name
                    for i, name in hints.items()
                    if 1 <= i <= 26 and str(i) not in names
                }
    print(json.dumps(output, ensure_ascii=False, sort_keys=True))


if __name__ == "__main__":
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    os.umask(0o077)
    try:
        main()
    except (OSError, ValueError, KeyError, RuntimeError, ImportError) as exc:
        raise SystemExit(str(exc)) from exc
