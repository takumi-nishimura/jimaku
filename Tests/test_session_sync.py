import hashlib
import io
import json
import subprocess
import sys
from pathlib import Path

import pytest

from runtime import session_sync as sync


class Phone:
    pin = "a" * 64
    data = bytes(32000)
    downloads = 0

    def request(self, path, body=None, packet=None):
        if packet:
            self.downloads += 1
            packet.copy(io.BytesIO(self.data))

    def row(self):
        return dict(
            id="1798707587712",
            hash=hashlib.sha256(self.data).hexdigest(),
            size=len(self.data),
            log=0,
            title="meeting",
            marks=["1"],
            speakers={"1": "A"},
        )


def test_delta(tmp_path):
    phone = Phone()
    r = phone.row()
    assert sync.pull(phone, tmp_path, r, True) is None
    assert phone.downloads == 0
    folder = sync.pull(phone, tmp_path, r)
    assert folder is not None
    r.update(title="new title", marks=["0"])
    sync.pull(phone, tmp_path, r)
    assert phone.downloads == 1
    saved = json.loads((folder / "android.json").read_text())
    assert saved["title"] == "new title" and saved["marks"] == ["0"]
    with pytest.raises(ValueError):
        sync.pull(phone, tmp_path, dict(r, hash="b" * 64))
    (folder / ".confidential").touch()
    with pytest.raises(ValueError):
        sync.pull(phone, tmp_path, r)


@pytest.mark.parametrize("data", [b"cut", b"X" * 32000])
def test_incomplete(tmp_path, data):
    phone = Phone()
    row = phone.row()
    phone.data = data
    with pytest.raises((EOFError, ValueError)):
        sync.pull(phone, tmp_path, row)
    assert not list(tmp_path.iterdir())


def test_discovery(monkeypatch):
    def browse(*a, **kw):
        raise subprocess.TimeoutExpired(
            "dns-sd",
            4,
            output=b"Jimaku-deadbeef._jimaku._tcp SRV 0 0 12345 phone.local.\n" * 2,
        )

    monkeypatch.setattr(sync.subprocess, "run", browse)
    assert sync.discover() == "phone.local:12345"


@pytest.mark.parametrize("case", ["ok", "timeout", "other-device", "no-certificate"])
def test_connect_separates_address_timeout_from_pairing(monkeypatch, case):
    from unittest.mock import Mock

    connection = Mock()
    connection.sock.getpeercert.return_value = (
        b"" if case == "no-certificate" else b"test-device"
    )
    if case == "timeout":
        connection.connect.side_effect = TimeoutError()
    factory = Mock(return_value=connection)
    monkeypatch.setattr(sync.http.client, "HTTPSConnection", factory)
    client = sync.Client.__new__(sync.Client)
    client.host = "192.0.2.1:443"
    client.pin = "b" * 64 if case == "other-device" else ""
    original_pin = client.pin
    if case == "ok":
        assert client.connect() is connection
        assert client.pin == hashlib.sha256(b"test-device").hexdigest()
        connection.sock.settimeout.assert_called_once_with(100)
        connection.close.assert_not_called()
    else:
        error = TimeoutError if case == "timeout" else ValueError
        with pytest.raises(error, match="--host" if case == "timeout" else "証明書"):
            client.connect()
        connection.close.assert_called_once()
        assert client.pin == original_pin
    connection.request.assert_not_called()
    assert factory.call_count == 1
    assert factory.call_args.kwargs["timeout"] == 6


def test_resend(monkeypatch, tmp_path):
    data = b'{"text":"ok"}\n'
    calls = []
    phone = Phone()
    monkeypatch.setattr(phone, "request", lambda path, body: calls.append(body))
    r = phone.row()
    sync.send(phone, tmp_path, r, data)
    sync.send(phone, tmp_path, dict(r, result=hashlib.sha256(data).hexdigest()), data)
    assert calls == [data]


@pytest.mark.parametrize("mode", ["auto", "ja", "en", None])
def test_reprocess_uses_recording_language(mode, tmp_path, monkeypatch):
    import types

    phone = Phone()
    row = phone.row()
    if mode:
        row["language"] = mode
    request = phone.request

    def respond(path, body=None, packet=None):
        if path == "/list":
            return json.dumps([row]).encode()
        return request(path, body, packet)

    monkeypatch.setattr(phone, "request", respond)
    calls = []
    run = subprocess.run

    def record(argv, **kwargs):
        if argv[0] != "jimaku":
            return run(argv, **kwargs)
        calls.append((argv, kwargs["env"]["JIMAKU_ANDROID_BILINGUAL"]))
        complete(Path(argv[3]))
        return subprocess.CompletedProcess(argv, 0)

    monkeypatch.setattr(subprocess, "run", record)
    sync.sync(
        "jimaku",
        types.SimpleNamespace(
            root=tmp_path, preview=False, no_reprocess=False, wait=False
        ),
        phone,
    )
    argv, flag = calls[0]
    assert argv[argv.index("--from") + 1] == (mode or "ja")
    assert ("--whole-file" in argv) == (mode == "auto")
    assert flag == ("1" if mode == "auto" else "0")
    assert json.loads(
        (tmp_path / ("android-" + row["id"]) / "session.json").read_text()
    )["language"] == (mode or "ja")


def test_terms_three_way_merge():
    old = {"unchanged": "A", "deleted": "B", "edited": "C"}
    local = {"unchanged": "A", "edited": "C", "local": "D"}
    remote = {**old, "edited": "new", "phone": "E"}
    assert sync.merge_terms(old, local, remote) == {
        "unchanged": "A",
        "edited": "new",
        "local": "D",
        "phone": "E",
    }
    with pytest.raises(ValueError, match="競合"):
        sync.merge_terms(old, local, dict(remote, deleted="new"))


def test_terms_roundtrip_and_preview(tmp_path):
    class Client:
        pin = "a" * 64
        terms = {"phone": "B"}

        def request(self, path, body=None):
            assert path == "/terms"
            if body is None:
                return json.dumps(self.terms).encode()
            payload = json.loads(body)
            assert json.loads(payload["before"]) == self.terms
            self.terms = payload["after"]
            return b"ok"

    c = Client()
    path = tmp_path / "terms.json"
    path.write_text('{"local":"A"}')
    sync.sync_terms(c, tmp_path, path, True)
    assert c.terms == {"phone": "B"} and json.loads(path.read_text()) == {"local": "A"}
    sync.sync_terms(c, tmp_path, path, False)
    assert c.terms == json.loads(path.read_text()) == {"local": "A", "phone": "B"}
    del c.terms["local"]
    sync.sync_terms(c, tmp_path, path, False)
    assert json.loads(path.read_text()) == {"phone": "B"}
    path.write_text("{}")
    sync.sync_terms(c, tmp_path, path, False)
    assert c.terms == {}


@pytest.mark.parametrize(
    "invalid",
    [[], {"": "x"}, {"abc": 10}, {"bad": "\n"}, {"word": " "}, {"a": "x" * 97}],
)
def test_invalid_terms(invalid):
    with pytest.raises(ValueError):
        sync.terms_data(invalid)


def test_suggestions_are_review_only(monkeypatch, tmp_path, capsys):
    run = tmp_path / "reprocessed"
    monkeypatch.setattr(sync.watch, "reprocessed_session", lambda p: run)

    def records(path, raw_source):
        assert raw_source
        term = "エルエム" if path == tmp_path else "LLM"
        return ([sync.export.UtteranceRecord(1, 0, 1, term + "の使い方")], [], [], [])

    monkeypatch.setattr(sync.export, "load_session_records", records)
    sync.suggest_terms([tmp_path])
    assert json.loads(capsys.readouterr().out) == {
        "from": "エルエム",
        "to": "LLM",
        "count": 1,
    }
    assert not list(tmp_path.iterdir())


def complete(folder):
    parent = json.loads((folder / "session.json").read_text())
    run = folder / "reprocessed" / "run1"
    run.mkdir(parents=True)
    (run / "session.json").write_text(
        json.dumps(dict(schema=1, reprocessOf=parent["id"]))
    )
    (run / "end.json").write_text('{"status":"complete"}')
    turns = [dict(start=0, end=1, speaker=1)]
    events = [
        dict(kind="speaker_window", status="ready", turns=turns),
        dict(kind="speaker_match", status="self", turns=turns),
        dict(
            kind="utterance",
            start=0,
            end=1,
            utterance=1,
            source="えーtest",
            cleanup=dict(text="test <tag>"),
        ),
    ]
    (run / "events.jsonl").write_text("".join(json.dumps(e) + "\n" for e in events))


@pytest.mark.parametrize("mode", ["default", "defer", "disconnect"])
def test_sync_delivery(tmp_path, monkeypatch, mode):
    phone = Phone()
    row = phone.row()
    calls = []
    request = phone.request

    def respond(path, body=None, packet=None):
        calls.append(path.split("/")[1])
        if path == "/terms":
            return b"{}"
        if path == "/list":
            return json.dumps([row]).encode()
        if path.startswith("/result/"):
            if mode == "disconnect" and calls.count("result") == 1:
                raise ConnectionError()
            assert body is not None
            assert json.loads(body) == dict(
                start=0,
                end=1,
                text="test <tag>",
                turns=[dict(start=0, end=1, speaker=1)],
            )
            row["result"] = hashlib.sha256(body).hexdigest()
        return request(path, body, packet)

    monkeypatch.setattr(phone, "request", respond)
    monkeypatch.setattr(sync, "Client", lambda *args: phone)
    monkeypatch.setenv("JIMAKU_SYNC_STATE", str(tmp_path / "state"))

    def process(cli, folder, row, terms):
        calls.append("process")
        complete(folder)

    monkeypatch.setattr(sync, "reprocess", process)

    def go(*flags):
        monkeypatch.setattr(
            sys,
            "argv",
            ["sync", "jimaku", "--host", "phone", "--root", str(tmp_path), *flags],
        )
        sync.main()

    go("--list")
    assert calls == ["terms", "list"]
    go(*(["--defer-return"] if mode == "defer" else []))
    dest = tmp_path / ("android-" + row["id"]) / "sync-export"
    md = dest / "transcript.md"
    assert "**自分** test &lt;tag&gt;" in md.read_text()
    document = json.loads((dest / "transcript.json").read_text())
    assert document["utterances"] == [
        dict(start=0, end=1, speaker=1, is_self=True, text="test <tag>")
    ]
    if mode == "defer":
        assert calls[-2:] == ["finish", "process"]
    else:
        assert calls[-3:] == ["process", "result", "finish"]
    assert ("result" in row) == (mode == "default")
    stamp = md.stat().st_mtime_ns
    go("--no-reprocess")
    go()
    assert row["result"]
    assert calls.count("result") == (2 if mode == "disconnect" else 1)
    assert calls.count("process") == phone.downloads == 1
    assert md.stat().st_mtime_ns == stamp


def test_retry_only_failed_recording(tmp_path, monkeypatch):
    from types import SimpleNamespace

    phone = Phone()
    rows = [phone.row(), dict(phone.row(), id="1798707587713")]
    request = phone.request
    processed = []
    sent = []

    def respond(path, body=None, packet=None):
        if path == "/list":
            return json.dumps(rows).encode()
        if path.startswith("/result/"):
            _, _, stamp, _, digest = path.split("/")
            sent.append(stamp)
            next(r for r in rows if r["id"] == stamp)["result"] = digest
        return request(path, body, packet)

    def process(cli, folder, row, terms):
        processed.append(row["id"])
        if len(processed) == 1:
            raise subprocess.CalledProcessError(1, "jimaku")
        complete(folder)

    monkeypatch.setattr(phone, "request", respond)
    monkeypatch.setattr(sync, "reprocess", process)
    args = SimpleNamespace(root=tmp_path, preview=False, no_reprocess=False, wait=True)
    first, second = [r["id"] for r in rows]
    with pytest.raises(ValueError, match=first):
        sync.sync("jimaku", args, phone)
    assert sent == [second]
    sync.sync("jimaku", args, phone)
    assert processed == [first, second, first]
    assert sent == [second, first]
    assert phone.downloads == 2


def test_export_rejects_link(tmp_path):
    (tmp_path / "sync-export").symlink_to(tmp_path)
    with pytest.raises(ValueError, match="リンク"):
        sync.write_transcripts(tmp_path, tmp_path, [])
    assert not (tmp_path / "transcript.md").exists()
