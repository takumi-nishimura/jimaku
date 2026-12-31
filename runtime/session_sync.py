"""Pull Android recordings over pinned HTTPS and return closed Mac replays."""

import argparse
import fcntl
import hashlib
import html
import http.client
import json
import os
from pathlib import Path
import re
import resource
import secrets
import socket
import ssl
import subprocess
import sys
import tempfile

if __package__:
    from . import (
        session_edits as edits,
        session_receive as rx,
        session_export as export,
        session_watch as watch,
    )
else:
    import session_edits as edits
    import session_receive as rx
    import session_export as export
    import session_watch as watch


def discover():
    try:
        result = subprocess.run(
            ["/usr/bin/dns-sd", "-Z", "_jimaku._tcp", "local."],
            capture_output=True,
            timeout=4,
        )
        data = result.stdout
    except subprocess.TimeoutExpired as exc:
        data = exc.stdout or b""
    matches = set(
        re.findall(
            r"(?im)^Jimaku-[a-f0-9]+\S*\s+(?:IN\s+)?SRV\s+\d+\s+\d+\s+(\d+)\s+(\S+)",
            data.decode(errors="replace"),
        )
    )
    if len(matches) != 1:
        raise ValueError(
            "端末を1台に絞れません．Androidに表示された --host IP:PORT を指定してください"
        )
    port, host = matches.pop()
    return host.rstrip(".") + ":" + port


def atomic(path, data):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as f:
        tmp = Path(f.name)
        try:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
            tmp.replace(path)
        finally:
            tmp.unlink(missing_ok=True)


class Client:
    CONNECT_TIMEOUT = 6
    RESPONSE_TIMEOUT = 100

    def __init__(self, host, store, qr=False, pair=False):
        self.host = host
        self.token = ""
        self.pin = ""
        if self.request("/hello") != b"jimaku":
            raise ValueError("Jimakuが見つかりません")
        store.mkdir(mode=0o700, parents=True, exist_ok=True)
        key = store / self.pin
        if key.is_file() and not (qr or pair):
            self.token = key.read_text()
            return
        nonce = secrets.token_hex(32)
        ticket = ""
        if qr:
            print("AndroidのQRコードをMacのカメラに向けてください", flush=True)
            code = subprocess.check_output(
                ["swift", str(Path(__file__).with_name("sync_qr.swift"))],
                timeout=65,
                text=True,
            ).strip()
            if not re.fullmatch("jimaku:1:" + self.pin + ":[a-f0-9]{64}", code):
                raise ValueError("QRコードが接続先と一致しません")
            ticket = code.split(":")[-1]
        else:
            check = hashlib.sha256((self.pin + nonce).encode()).hexdigest()[:12]
            print(
                f"確認番号 {check}　Androidで一致を確認して許可してください", flush=True
            )
        body = json.dumps(
            dict(nonce=nonce, name=socket.gethostname()[:60], ticket=ticket)
        ).encode()
        token = self.request("/pair", body).decode()
        if not re.fullmatch("[a-f0-9]{64}", token):
            raise ValueError("登録失敗")
        atomic(key, token.encode())
        self.token = token

    def connect(self):
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        ctx.check_hostname = False
        # Authenticate the exact certificate before sending any request or token.
        ctx.verify_mode = ssl.CERT_NONE
        # Fail promptly on an unreachable address. Once connected, allow the
        # full pairing prompt and long pauses while the phone hashes recordings.
        conn = http.client.HTTPSConnection(
            self.host, context=ctx, timeout=self.CONNECT_TIMEOUT
        )
        try:
            conn.connect()
            cert = conn.sock.getpeercert(binary_form=True)
            if not cert:
                raise ValueError("端末証明書を取得できません")
            pin = hashlib.sha256(cert).hexdigest()
            if self.pin and pin != self.pin:
                raise ValueError("端末証明書が変更されました")
            conn.sock.settimeout(self.RESPONSE_TIMEOUT)
        except TimeoutError as exc:
            conn.close()
            raise TimeoutError(
                "端末への接続がタイムアウトしました．Androidで「Macと同期」を開き，"
                "同じWi-Fiで --host を省いて自動検出するか，表示中の接続先を確認してください"
            ) from exc
        except (OSError, ValueError, http.client.HTTPException):
            conn.close()
            raise
        self.pin = pin
        return conn

    def request(self, path, body=None, packet=None):
        conn = self.connect()
        try:
            headers = {"Authorization": "Bearer " + self.token} if self.token else {}
            conn.request("GET" if body is None else "POST", path, body, headers)
            res = conn.getresponse()
            if res.status != 200:
                raise ValueError(
                    f"同期エラー {res.status}．登録状態と許可を確認してください"
                )
            if packet is not None:
                if res.length != packet.size:
                    raise ValueError("転送サイズが不正です")
                packet.copy(res)
                return b""
            data = res.read(8 * 1024 * 1024 + 1)
            if len(data) > 8 * 1024 * 1024:
                raise ValueError("応答が大きすぎます")
            return data
        finally:
            conn.close()


class Packet:
    def __init__(self, row, file):
        self.file = file
        self.size = row["size"] + row["log"]
        self.row = row

    def copy(self, response):
        r = self.row
        self.file.write(rx.HEADER.pack(b"JMK1", int(r["id"]), r["size"], r["log"]))
        digest = hashlib.sha256()
        left = self.size
        while left:
            block = response.read(min(65536, left))
            if not block:
                raise EOFError("転送中断")
            self.file.write(block)
            digest.update(block)
            left -= len(block)
        if digest.hexdigest() != r["hash"]:
            raise ValueError("転送ハッシュ不一致")
        self.file.seek(0)


def markdown(text):
    escaped = re.sub(r"([\\`*_{}\[\]~|])", r"\\\1", html.escape(text, quote=False))
    return escaped.replace("\n", "<br>")


def write_transcripts(folder, run, cues, names=None):
    """Keep generated files separate from the immutable session and phone payload."""
    dest = folder / "sync-export"
    if dest.is_symlink():
        raise ValueError("書き出し先にリンクは使用できません")
    dest.mkdir(mode=0o700, exist_ok=True)
    rows = []
    lines = [f"# {folder.name}", ""]
    for cue in cues:
        rows.append(
            dict(
                start=cue.start,
                end=cue.end,
                speaker=cue.speaker,
                is_self=cue.is_self,
                text=cue.source,
            )
        )
        stamp = export.format_timestamp(export.to_milliseconds(cue.start), ".")
        name = (names or {}).get(str(cue.speaker))
        if name:
            rows[-1]["name"] = name
        label = f" **{markdown(name or cue.label)}**" if name or cue.label else ""
        lines.extend([f"`{stamp}`{label} {markdown(cue.source)}", ""])
    document = dict(recording=folder.name, run=run.name, utterances=rows)
    for name, content in (
        ("transcript.md", "\n".join(lines)),
        ("transcript.json", json.dumps(document, ensure_ascii=False, indent=2) + "\n"),
    ):
        path = dest / name
        data = content.encode()
        try:
            with watch.open_session_file(path) as existing:
                if existing.read(len(data) + 1) == data:
                    continue
        except FileNotFoundError:
            pass
        atomic(path, data)
        print("書き出し", path, flush=True)


def select_result(folder, phone_result="", *, keep_version=False, history=None):
    _, meta = watch.ordinary_session(folder)
    runs = folder / "reprocessed"
    if runs.is_symlink():
        raise ValueError("不正な再処理フォルダ")
    events = edits.parse(edits.read(folder) if history is None else history)
    keep_version = keep_version or bool(edits.active(events, "mac", phone_result))
    children = runs.iterdir() if runs.exists() else []
    deferred = False
    for run in sorted(children, key=lambda p: p.lstat().st_mtime, reverse=True):
        if run.is_symlink():
            raise ValueError("再処理結果のリンクは使用できません")
        if not run.is_dir() or not (run / "end.json").is_file():
            continue
        _, info = watch.ordinary_session(run)
        if info.get("reprocessOf") != meta["id"]:
            continue
        if watch.read_session_object(run / "end.json").get("status") != "complete":
            continue
        utterances, _, turns, matches = export.load_session_records(run)
        cues = export.build_cues(utterances, [], turns, "source", matches)
        lines = []
        for u in cues:
            speaker = u.speaker
            labels = (
                [dict(start=u.start, end=u.end, speaker=speaker)]
                if speaker and speaker <= 26
                else []
            )
            lines.append(
                json.dumps(
                    dict(start=u.start, end=u.end, text=u.source, turns=labels),
                    ensure_ascii=False,
                )
                + "\n"
            )
        # The phone overlays its own corrections on the original wire bytes.
        # Only the local, human-readable exports get the corrected content.
        data = "".join(lines).encode()
        base = edits.digest(data)
        if keep_version and base != phone_result:
            deferred = True
            continue
        if deferred and history is None:
            print(
                folder.name,
                "端末の高精度版を維持し，新しい版を保留しました",
                file=sys.stderr,
            )
        return run, edits.apply(cues, events, base), data
    if keep_version:
        raise ValueError("手修正した高精度版と一致する再処理結果が見つかりません")
    return None


def export_result(folder, row):
    names = row.get("macSpeakers", {})
    selected = select_result(folder, row.get("result", ""), keep_version=bool(names))
    if selected is None:
        return None
    run, cues, data = selected
    write_transcripts(folder, run, cues, names)
    return data, cues


def pull(client, root, r, preview=False):
    stamp = r["id"]
    if not re.fullmatch(r"[0-9]{13}", stamp) or not re.fullmatch(
        "[0-9a-f]{64}", r["hash"]
    ):
        raise ValueError("録音IDまたはハッシュが不正です")
    if (
        not 0 < r["size"] <= 32000 * 86400
        or r["size"] % 2
        or not 0 <= r["log"] <= 128 * 1024**2
    ):
        raise ValueError("不正なサイズ")
    folder = root / ("android-" + stamp)
    names = r.get("macSpeakers", {})
    base = r.get("result", "")
    if not isinstance(base, str) or (
        (base or names) and not re.fullmatch("[a-f0-9]{64}", base)
    ):
        raise ValueError("高精度版のハッシュが不正です")
    if not isinstance(names, dict) or any(
        not re.fullmatch("[1-9]|1[0-9]|2[0-6]", key)
        or not isinstance(name, str)
        or not name.strip()
        or len(name) > 64
        or re.search(r"[\x00-\x1f\x7f-\x9f\ud800-\udfff]", name)
        for key, name in names.items()
    ):
        raise ValueError("高精度版の話者名が不正です")
    side = folder / "android.json"
    if folder.is_symlink() or (root / ("." + folder.name + ".confidential")).exists():
        raise ValueError("予約済みの保存先")
    new = not folder.exists()
    if not new:
        watch.ordinary_session(folder)
        if not side.is_file():
            print(stamp, "既存録音を保護するためスキップ")
            return None
        saved = watch.read_session_object(side)
        if saved["hash"] != r["hash"] or saved["device"] != client.pin:
            raise ValueError("同じIDの別の録音を保護しました")
    print(
        stamp,
        "新規" if new else "取得済み",
        r["size"],
        "bytes",
        json.dumps(r.get("title", ""), ensure_ascii=False),
        flush=True,
    )
    if preview:
        return None
    data = json.dumps(dict(r, device=client.pin), ensure_ascii=False).encode()
    if len(data) > 1 << 20:
        raise ValueError("録音情報が大きすぎます")
    previous = b"" if new else edits.read(folder)
    history = edits.download(client, r, previous)
    if (
        not new
        and history != previous
        and base
        and any(
            event["source"] == "mac" and event["base"] == base
            for event in edits.parse(history)
        )
    ):
        # Check the extension before making it the new append-only prefix.
        select_result(folder, base, keep_version=True, history=history)
    if new:
        root.mkdir(mode=0o700, parents=True, exist_ok=True)
        with tempfile.TemporaryFile(dir=root) as f:
            client.request("/get/" + stamp, packet=Packet(r, f))
            rx.receive(f, root, android_metadata=data)
    if history != previous:
        atomic(folder / "edits.json", history)
        print(stamp, "修正履歴を取得", flush=True)
    if not new:
        atomic(side, data)
    client.request("/ack/" + stamp + "/" + r["hash"], b"")
    return folder


def send(client, folder, row, data):
    digest = hashlib.sha256(data).hexdigest()
    if data and row.get("result") != digest:
        client.request("/result/" + row["id"] + "/" + row["hash"] + "/" + digest, data)
        print("高精度版を返送", folder.name, flush=True)


def offer_names(client, folder, row, data, cues):
    if row.get("speakerSuggestions") != 1:
        raise ValueError("話者名の候補にはAndroid版の更新が必要です")
    if __package__:
        from . import speaker_profiles
    else:
        import speaker_profiles
    names = row.get("macSpeakers", {})
    suggestions = {}
    if any(u.speaker and str(u.speaker) not in names and not u.is_self for u in cues):
        suggestions = speaker_profiles.suggest(
            Path(os.environ["JIMAKU_STATE"]), folder, cues
        )
    pending = {
        str(i): name
        for i, name in suggestions.items()
        if 1 <= i <= 26 and str(i) not in names
    }
    body = json.dumps(
        dict(edits=row.get("edits", ""), names=pending), ensure_ascii=False
    ).encode()
    count = int(
        client.request(
            f"/candidates/{row['id']}/{row['hash']}/{edits.digest(data)}", body
        )
    )
    print(
        folder.name,
        f"話者名の候補 {count}件" + ("．Androidで確認してください" if count else ""),
        flush=True,
    )


def terms_data(terms):
    import unicodedata

    if not isinstance(terms, dict) or len(terms) > 500:
        raise ValueError("辞書は500件までです")
    for s in (*terms.keys(), *terms.values()):
        if (
            not isinstance(s, str)
            or not 1 <= len(s) <= 96
            or s != s.strip()
            or any(unicodedata.category(c) in ("Cc", "Cf", "Zl", "Zp") for c in s)
        ):
            raise ValueError("辞書の各表記は1〜96文字の単一行で指定してください")
    data = json.dumps(
        terms, ensure_ascii=False, sort_keys=True, separators=(",", ":")
    ).encode()
    if len(data) > 65536:
        raise ValueError("辞書は64 KBまでです")
    return data


def merge_terms(base, local, remote):
    merged = {}
    for key in set(base) | set(local) | set(remote):
        a, b = local.get(key), remote.get(key)
        if a != b and a != base.get(key) and b != base.get(key):
            raise ValueError(
                "辞書の競合．両方の表記を合わせてください "
                + json.dumps(key, ensure_ascii=False)
            )
        selected = b if a == base.get(key) else a
        if selected is not None:
            merged[key] = selected
    return merged


def sync_terms(client, store, path, preview):
    try:
        before = client.request("/terms").decode()
    except ValueError as exc:
        if "同期エラー 404" in str(exc):
            return None
        raise
    remote = json.loads(before)
    terms_data(remote)
    path = path or store / ("terms-" + client.pin + ".json")
    state = store / (
        "base-"
        + hashlib.sha256((client.pin + str(path.absolute())).encode()).hexdigest()
        + ".json"
    )
    if path.is_symlink() or state.is_symlink():
        raise ValueError("辞書のリンクは使用できません")
    original = path.read_bytes() if path.exists() else None
    local = json.loads(original) if original is not None else {}
    # A missing file is not an instruction to erase the phone dictionary.
    base = (
        json.loads(state.read_bytes())
        if original is not None and state.exists()
        else {}
    )
    terms_data(local)
    terms_data(base)
    merged = merge_terms(base, local, remote)
    data = terms_data(merged)
    print(f"個人辞書 {len(merged)}件 {path}")
    if preview:
        return None
    if remote != merged:
        client.request(
            "/terms",
            json.dumps(dict(before=before, after=merged), ensure_ascii=False).encode(),
        )
    if original != (path.read_bytes() if path.exists() else None):
        raise ValueError("同期中に辞書が更新されました．再試行してください")
    if merged != local or original is None:
        atomic(path, data)
    atomic(state, data)
    return path if merged else None


def suggest_terms(directories, *, manual=False):
    from collections import Counter
    import difflib

    candidates = Counter()
    for directory in directories:
        if manual:
            directory, _ = watch.ordinary_session(directory)
            row = watch.read_session_object(directory / "android.json")
            candidates.update(edits.term_pairs(directory, row.get("result", "")))
            continue
        raw = export.load_session_records(directory, raw_source=True)[0]
        reviewed = export.load_session_records(
            watch.reprocessed_session(directory), raw_source=True
        )[0]
        # Align only overlapping speech and require a shared Japanese context.
        j = 0
        for u in raw:
            while j < len(reviewed) and reviewed[j].end <= u.start:
                j += 1
            i = j
            while i < len(reviewed) and reviewed[i].start < u.end:
                i += 1
            a = u.source
            b = "".join(v.source for v in reviewed[j:i])
            if not b or max(len(a), len(b)) > 1000:
                continue
            ops = difflib.SequenceMatcher(None, a, b, autojunk=False).get_opcodes()
            for k, (op, start, end, x, y) in enumerate(ops):
                if op != "replace":
                    continue
                left = ops[k - 1][2] - ops[k - 1][1] if k else 0
                right = ops[k + 1][2] - ops[k + 1][1] if k + 1 < len(ops) else 0
                if max(left, right) < 3:
                    continue
                old, new = a[start:end].strip(), b[x:y].strip()
                if re.fullmatch("[ァ-ヶーA-Za-z0-9]{2,24}", old) and re.fullmatch(
                    "[A-Za-z][A-Za-z0-9 -]{1,31}", new
                ):
                    candidates[old, new] += 1
    for (old, new), n in candidates.most_common():
        print(json.dumps({"from": old, "to": new, "count": n}, ensure_ascii=False))
    if not candidates:
        print("候補はありません", file=sys.stderr)


def main():
    cli = sys.argv.pop(1)
    parser = argparse.ArgumentParser(
        prog="jimaku sync",
        description="Androidの「Macと同期」を開いて実行",
        allow_abbrev=False,
    )
    parser.add_argument("--host", help="IP:PORT（省略時はBonjour）")
    parser.add_argument(
        "--qr", action="store_true", help="初回登録時にカメラでQRを読む"
    )
    parser.add_argument(
        "--list", "--dry-run", dest="preview", action="store_true", help="差分確認のみ"
    )
    parser.add_argument(
        "--no-reprocess", action="store_true", help="新しい再処理を開始しない"
    )
    parser.add_argument(
        "--suggest-speakers",
        action="store_true",
        help="登録した声と照合し，確認用の話者名候補をAndroidに送る",
    )
    delivery = parser.add_mutually_exclusive_group()
    delivery.add_argument(
        "--wait",
        action="store_true",
        default=True,
        help="再処理後にそのまま返送（標準）",
    )
    delivery.add_argument(
        "--defer-return",
        dest="wait",
        action="store_false",
        help="今回再処理する録音は次回の同期で返送",
    )
    parser.add_argument(
        "--root",
        type=Path,
        default=Path(
            os.getenv("JIMAKU_SESSIONS_DIR") or Path.home() / "Jimaku/sessions"
        ),
    )
    parser.add_argument(
        "--pair", action="store_true", help="Androidで登録解除後に再登録"
    )
    parser.add_argument(
        "--dictionary", type=Path, help="指定した専用JSONを端末と双方向同期"
    )
    terms_mode = parser.add_mutually_exclusive_group()
    terms_mode.add_argument(
        "--suggest-terms",
        nargs="+",
        type=Path,
        help="収録時と再処理後の表記を比較する（同期・変更なし）",
    )
    terms_mode.add_argument(
        "--suggest-edits",
        nargs="+",
        type=Path,
        help="同期済みの手修正から辞書候補を表示する（同期・変更なし）",
    )
    args = parser.parse_args()
    if args.suggest_terms or args.suggest_edits:
        suggest_terms(
            args.suggest_terms or args.suggest_edits, manual=bool(args.suggest_edits)
        )
        return
    os.umask(0o077)
    store = Path(
        os.getenv("JIMAKU_SYNC_STATE") or Path(os.environ["JIMAKU_STATE"]) / "sync"
    )
    store.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (store / ".lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise ValueError("別の同期を実行中です") from None
        client = Client(args.host or discover(), store, args.qr, args.pair)
        terms = sync_terms(client, store, args.dictionary, args.preview)
        sync(cli, args, client, terms)


def sync(cli, args, client, terms=None):
    jobs = []
    failed = []
    pending = []
    errors = (
        OSError,
        http.client.HTTPException,
        ValueError,
        EOFError,
        subprocess.SubprocessError,
    )

    def deliver(folder, row, result):
        data, cues = result
        try:
            send(client, folder, row, data)
        except errors as exc:
            pending.append(folder.name)
            print(folder.name, "返送保留．次回の同期で再送します", exc, file=sys.stderr)
            return
        if data and row.get("result") != edits.digest(data):
            updated = dict(row, device=client.pin, result=edits.digest(data))
            atomic(
                folder / "android.json",
                json.dumps(updated, ensure_ascii=False).encode(),
            )
        if data and getattr(args, "suggest_speakers", False):
            try:
                offer_names(client, folder, row, data, cues)
            except (*errors, ImportError, RuntimeError, KeyError) as exc:
                failed.append(folder.name)
                print(
                    folder.name,
                    "話者候補の処理に失敗しました．本文は同期済みです",
                    exc,
                    file=sys.stderr,
                )

    def finish():
        if failed:
            return
        try:
            client.request("/finish", b"")
        except errors as exc:
            print("端末への完了通知に失敗しました", exc, file=sys.stderr)

    for row in json.loads(client.request("/list")):
        try:
            folder = pull(client, args.root, row, args.preview)
            if not folder:
                continue
            result = export_result(folder, row)
            if result is not None:
                deliver(folder, row, result)
            elif not args.no_reprocess:
                jobs.append((folder, row))
        except errors as exc:
            failed.append(row["id"])
            print(row["id"], "取得・書き出し失敗", exc, file=sys.stderr)
    if args.preview:
        if failed:
            raise ValueError("確認失敗 " + ", ".join(failed))
        return

    wait = args.wait and bool(jobs)
    if not wait:
        finish()
    print(
        "取得処理終了．"
        + (
            "返送までAndroidの同期画面を開いたままにしてください"
            if wait
            else "Androidは閉じて構いません"
        ),
        flush=True,
    )
    for i, (folder, row) in enumerate(jobs, 1):
        print(f"再文字起こし中 [{i}/{len(jobs)}]", folder, flush=True)
        try:
            reprocess(cli, folder, row, terms)
            result = export_result(folder, row)
            if result is None:
                raise ValueError("完了した再処理結果がありません")
            if args.wait:
                deliver(folder, row, result)
            elif result[0]:
                pending.append(folder.name)
        except errors as exc:
            failed.append(folder.name)
            print(folder.name, "再処理・書き出し失敗", exc, file=sys.stderr)
    if wait:
        finish()
    if pending:
        print(
            f"次回返送予定 {len(pending)}件．Androidの同期画面を開いて再度 jimaku sync を実行してください"
        )
    if failed:
        raise ValueError("同期失敗 " + ", ".join(failed))
    print("Macでの同期処理が終了しました")


def reprocess(cli, folder, row, terms):
    language = rx.input_language(row.get("language"))
    subprocess.run(
        [
            cli,
            "session",
            "reprocess",
            str(folder),
            "--engine",
            "cohere",
            "--from",
            language,
            "--to",
            "off",
            *(["--whole-file"] if language == "auto" else ["--segmentation", "fixed"]),
            "--speakers",
            *(["--dictionary", str(terms)] if terms and language != "en" else []),
        ],
        check=True,
        stdout=subprocess.DEVNULL,
        env={
            **os.environ,
            "JIMAKU_ANDROID_BILINGUAL": "1" if language == "auto" else "0",
        },
    )


if __name__ == "__main__":
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    try:
        main()
    except (
        OSError,
        ValueError,
        KeyError,
        EOFError,
        http.client.HTTPException,
        subprocess.SubprocessError,
    ) as error:
        raise SystemExit(str(error)) from error
