"""Receive one user-selected Android meeting over an authorized USB connection."""

import argparse
from datetime import datetime, timezone
import json
import math
import os
from pathlib import Path
import socket
import struct
import subprocess
import tempfile
import uuid

REMOTE = "localabstract:jimaku-receive-v1"
HEADER = struct.Struct(">4sQQQ")


def take(stream, size):
    data = stream.read(size)
    if len(data) != size:
        raise EOFError("転送が途中で切れました")
    return data


def write_json(file, value):
    file.write_text(json.dumps(value, ensure_ascii=False), encoding="utf-8")


def speaker_turns(row, start, end):
    """Keep invalid optional metadata from discarding a valid utterance."""
    turns = row.get("turns")
    if not isinstance(turns, list):
        return []
    previous = start
    result = []
    for turn in turns:
        if not isinstance(turn, dict):
            return []
        a, b, speaker = (turn.get(k) for k in ("start", "end", "speaker"))
        if (
            type(speaker) is not int
            or not 1 <= speaker <= 26
            or type(a) not in (int, float)
            or type(b) not in (int, float)
            or not previous <= a < b <= end
        ):
            return []
        previous = b
        result.append(dict(start=a, end=b, speaker=speaker))
    return result


def input_language(value):
    return value if value in ("ja", "en", "auto") else "ja"


def convert(folder, stamp, samples, language=None):
    start = datetime.fromtimestamp(stamp / 1000, timezone.utc)
    # Android commits do not provide the complete coverage journal required by v2.
    engine = "tinyasr"
    has_speakers = False
    utterance = 0
    seq = 0
    with (
        (folder / "events.jsonl").open("w", encoding="utf-8") as out,
        (folder / "transcript.jsonl").open("rb") as lines,
    ):
        for line in lines:
            try:
                row = json.loads(line)
                t0, t1 = float(row["start"]), float(row["end"])
                if not (
                    math.isfinite(t1)
                    and 0 <= t0 <= t1
                    and isinstance(row["source"], str)
                    and isinstance(row["text"], str)
                    and isinstance(row["rules"], list)
                    and all(isinstance(x, str) for x in row["rules"])
                    and type(row["version"]) is int
                ):
                    raise ValueError
            except (ValueError, KeyError, TypeError, OverflowError):
                print("不完全な発話は原文ファイルにのみ保存しました")
                continue
            if row.get("engine") == "cohere-2-nano-v24":
                engine = row["engine"]
            if language is None:
                language = input_language(row.get("inputLanguage"))
            turns = speaker_turns(row, t0, t1)
            if turns:
                has_speakers = True
                seq += 1
                window = dict(
                    kind="speaker_window",
                    seq=seq,
                    start=t0,
                    end=t1,
                    status="ready",
                    turns=turns,
                )
                print(json.dumps(window), file=out)
            seq += 1
            utterance += 1
            event: dict[str, object] = dict(
                kind="utterance",
                seq=seq,
                utterance=utterance,
                revision=1,
                start=t0,
                end=t1,
                language=input_language(row.get("language", language)),
                source=row["source"],
            )
            if row["source"] != row["text"]:
                event["cleanup"] = {k: row[k] for k in ("text", "rules", "version")}
            print(json.dumps(event, ensure_ascii=False), file=out)
        end = dict(seq=seq + 1, kind="end", end=samples / 16000, status="stopped")
        print(json.dumps(end), file=out)
        write_json(folder / "end.json", end)
    write_json(
        folder / "session.json",
        dict(
            schema=1,
            id=str(uuid.uuid4()),
            input="microphone",
            language=input_language(language),
            target="off",
            engine=engine,
            recording=True,
            speakers=has_speakers,
            startedAt=start.strftime("%Y-%m-%dT%H:%M:%SZ"),
        ),
    )


def receive(stream, root, *, android_metadata=None):
    magic, stamp, size, log_size = HEADER.unpack(take(stream, HEADER.size))
    if (
        magic != b"JMK1"
        or not 10**12 <= stamp < 10**13
        or not 0 < size <= 32_000 * 86400
        or size % 2
        or log_size > 128 * 1024**2
    ):
        raise ValueError("転送ヘッダーが不正です")
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    dest = root / f"android-{stamp}"
    if (
        dest.exists()
        or dest.is_symlink()
        or (root / f".{dest.name}.confidential").exists()
    ):
        raise FileExistsError(f"既存の保存先は変更しません．{dest}")
    with tempfile.TemporaryDirectory(dir=root, prefix=".receiving-") as tmp:
        folder = Path(tmp)
        for name, n in (("audio.pcm", size), ("transcript.jsonl", log_size)):
            with (folder / name).open("wb") as out:
                while n:
                    chunk = take(stream, min(n, 65536))
                    out.write(chunk)
                    n -= len(chunk)
        subprocess.run(
            [
                "ffmpeg",
                "-nostdin",
                "-v",
                "error",
                "-f",
                "s16le",
                "-ar",
                "16000",
                "-ac",
                "1",
                "-i",
                str(folder / "audio.pcm"),
                "-c:a",
                "pcm_f32le",
                str(folder / "audio.caf"),
            ],
            check=True,
        )
        (folder / "audio.pcm").unlink()
        mode = (
            json.loads(android_metadata).get("language") if android_metadata else None
        )
        convert(folder, stamp, size // 2, mode)
        if android_metadata is not None:
            (folder / "android.json").write_bytes(android_metadata)
        folder.rename(dest)
    return dest


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--serial")
    parser.add_argument(
        "--root",
        type=Path,
        default=Path(
            os.getenv("JIMAKU_SESSIONS_DIR") or Path.home() / "Jimaku/sessions"
        ),
    )
    args = parser.parse_args()
    adb = ["adb", "-s", args.serial] if args.serial else ["adb", "-d"]
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        listener.listen(1)
        listener.settimeout(180)
        port = listener.getsockname()[1]
        subprocess.run(
            [*adb, "reverse", "--no-rebind", REMOTE, f"tcp:{port}"], check=True
        )
        try:
            print(
                "受信待ち（3分）．端末の「履歴」から録音を選び「Macへ転送」を押してください．",
                flush=True,
            )
            with listener.accept()[0] as conn:
                conn.settimeout(60)
                with conn.makefile("rb") as stream:
                    path = receive(stream, args.root)
                print(f"保存しました．{path}", flush=True)
                conn.sendall(b"\x01")
        finally:
            subprocess.run([*adb, "reverse", "--remove", REMOTE], check=False)


if __name__ == "__main__":
    try:
        main()
    except (OSError, EOFError, ValueError, subprocess.CalledProcessError) as exc:
        raise SystemExit(str(exc)) from exc
