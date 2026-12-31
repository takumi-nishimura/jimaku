"""Verify transcript and subtitle export from saved session journals."""

from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from runtime.session_export import SpeakerIndex, export_session  # noqa: E402
from runtime.session_watch import reprocessed_session  # noqa: E402

SCRIPT_PATH = Path(__file__).resolve().parents[1] / "runtime" / "session_export.py"


class SessionExportTests(unittest.TestCase):
    def write_session(
        self,
        directory: Path,
        events: list[dict],
        *,
        metadata: dict | None = None,
        closed: bool = True,
    ) -> Path:
        directory.mkdir(parents=True, exist_ok=True)
        session = (
            {
                "schema": 2,
                "id": "session-1",
                "provider": "jimaku",
                "input": "microphone",
                "language": "auto",
                "target": "auto",
                "engine": "whispercpp",
                "startedAt": "2026-01-01T00:00:00Z",
                "recording": True,
                "speakers": True,
            }
            if metadata is None
            else metadata
        )
        (directory / "session.json").write_text(
            json.dumps(session, ensure_ascii=False), encoding="utf-8"
        )
        journal_lines = []
        for index, event in enumerate(events, start=1):
            record = {"seq": index, **event}
            journal_lines.append(json.dumps(record, ensure_ascii=False) + "\n")
        if closed:
            end_event = {
                "seq": len(events) + 1,
                "kind": "end",
                "status": "complete",
                "reason": "input_processed",
                "end": 62.0,
                "endSample": 992_000,
            }
            (directory / "end.json").write_text(
                json.dumps(end_event, ensure_ascii=False), encoding="utf-8"
            )
            journal_lines.append(json.dumps(end_event) + "\n")
        (directory / "events.jsonl").write_text(
            "".join(journal_lines), encoding="utf-8"
        )
        return directory

    def test_cleaned_sources_preserve_grouped_translations_and_raw_export(self):
        with tempfile.TemporaryDirectory() as tmp:
            events = self.sample_events()[:4]
            events[1]["cleanup"] = {"text": ""}
            events[2]["cleanup"] = {"text": "補正後"}
            session = self.write_session(Path(tmp), events)
            for fmt in ("text", "srt", "vtt"):
                result = export_session(session, fmt)
                self.assertIn("補正後", result)
                self.assertIn("Slowly", result)
                self.assertIn("ゆっくり", export_session(session, fmt, raw_source=True))
            events[2]["cleanup"] = {"text": ""}
            self.write_session(session, events)
            self.assertIn("Slowly", export_session(session))
            self.assertEqual(export_session(session, content="source"), "")

    def test_review_rejects_reserved_sessions_before_starting_swift(self):
        with tempfile.TemporaryDirectory() as tmp:
            session = self.write_session(Path(tmp), self.sample_events())
            (session / ".confidential").touch()
            result = subprocess.run(
                [sys.executable, SCRIPT_PATH.with_name("review_cleanup.py"), session],
                capture_output=True,
                check=False,
                timeout=5,
            )
            self.assertEqual(result.returncode, 2)
            self.assertEqual(result.stdout, b"")
            self.assertIn(b"ordinary Jimaku session", result.stderr)

    def sample_events(self) -> list[dict]:
        return [
            {
                "kind": "asr_coverage",
                "start": 0.0,
                "end": 11.0,
                "startSample": 0,
                "endSample": 176_000,
            },
            {
                "kind": "utterance",
                "utterance": 1,
                "revision": 1,
                "start": 0.0,
                "end": 7.0,
                "source": "ゆ",
            },
            {
                "kind": "utterance",
                "utterance": 2,
                "revision": 2,
                "start": 7.0,
                "end": 11.0,
                "source": "っくり",
            },
            {
                "kind": "translation",
                "utterance": 2,
                "revision": 3,
                "start": 7.0,
                "end": 11.0,
                "translationStartBlock": 1,
                "translation": "Slowly",
            },
            {
                "kind": "speaker_window",
                "start": 0.0,
                "end": 12.0,
                "status": "ready",
                "turns": [{"start": 0.5, "end": 10.5, "speaker": 1}],
            },
            {
                "kind": "utterance",
                "utterance": 3,
                "revision": 4,
                "start": 12.0,
                "end": 14.0,
                "source": "Good",
            },
            {
                "kind": "utterance",
                "utterance": 4,
                "revision": 5,
                "start": 14.0,
                "end": 16.0,
                "source": "morning",
            },
            {
                "kind": "translation",
                "utterance": 4,
                "revision": 6,
                "start": 14.0,
                "end": 16.0,
                "translationStartBlock": 3,
                "translation": "おはようございます",
            },
            {
                "kind": "speaker_window",
                "start": 12.0,
                "end": 16.0,
                "status": "ready",
                "turns": [
                    {"start": 12.0, "end": 15.0, "speaker": None},
                    {"start": 15.0, "end": 16.0, "speaker": 2},
                ],
            },
            {
                "kind": "utterance",
                "utterance": 5,
                "revision": 7,
                "start": 59.9996,
                "end": 61.2,
                "source": "x < y & z --> 0",
            },
            {
                "kind": "speaker_window",
                "start": 59.0,
                "end": 62.0,
                "status": "ready",
                "turns": [
                    {"start": 59.9996, "end": 60.5998, "speaker": 1},
                    {"start": 60.5998, "end": 61.2, "speaker": 2},
                ],
            },
        ]

    def test_local_identity_requires_full_evidence_in_the_current_turn(self):
        with tempfile.TemporaryDirectory() as scratch:
            events = self.sample_events()
            events.append(
                {
                    "kind": "speaker_match",
                    "status": "self",
                    "turns": [
                        {"speaker": 1, "start": 0.5, "end": 10.5},
                        {"speaker": 2, "start": 12, "end": 16},
                        {"speaker": 1, "start": 59.9996, "end": 61.2},
                    ],
                }
            )
            session = self.write_session(Path(scratch) / "meeting", events)
            for fmt in ("text", "srt", "vtt"):
                result = export_session(session, fmt)
                self.assertEqual(result.count("自分"), 1)
            events[-1]["turns"][0]["end"] = 9
            session = self.write_session(Path(scratch) / "partial", events)
            result = export_session(session)
            self.assertNotIn("自分", result)
            self.assertIn("Speaker 1", result)

    def test_exports_grouped_translations_and_unambiguous_speakers_across_formats(self):
        with tempfile.TemporaryDirectory() as scratch:
            session = self.write_session(
                Path(scratch) / "meeting", self.sample_events()
            )

            self.assertEqual(
                export_session(session, fmt="text", content="both"),
                "[00:00:00.000 - 00:00:11.000] Speaker 1: ゆっくり\n"
                "  Slowly\n"
                "[00:00:12.000 - 00:00:16.000] Good morning\n"
                "  おはようございます\n"
                "[00:01:00.000 - 00:01:01.200] x < y & z --> 0\n",
            )

            self.assertEqual(
                export_session(session, fmt="srt", content="both"),
                "1\n"
                "00:00:00,000 --> 00:00:11,000\n"
                "[Speaker 1] ゆっくり\n"
                "Slowly\n\n"
                "2\n"
                "00:00:12,000 --> 00:00:16,000\n"
                "Good morning\n"
                "おはようございます\n\n"
                "3\n"
                "00:01:00,000 --> 00:01:01,200\n"
                "x < y & z -> 0\n",
            )

            self.assertEqual(
                export_session(session, fmt="vtt", content="both"),
                "WEBVTT\n\n"
                "00:00:00.000 --> 00:00:11.000\n"
                "[Speaker 1] ゆっくり\n"
                "Slowly\n\n"
                "00:00:12.000 --> 00:00:16.000\n"
                "Good morning\n"
                "おはようございます\n\n"
                "00:01:00.000 --> 00:01:01.200\n"
                "x &lt; y &amp; z --&gt; 0\n",
            )

            self.assertEqual(
                export_session(session, fmt="text", content="source"),
                "[00:00:00.000 - 00:00:07.000] Speaker 1: ゆ\n"
                "[00:00:07.000 - 00:00:11.000] Speaker 1: っくり\n"
                "[00:00:12.000 - 00:00:14.000] Good\n"
                "[00:00:14.000 - 00:00:16.000] morning\n"
                "[00:01:00.000 - 00:01:01.200] x < y & z --> 0\n",
            )

            self.assertEqual(
                export_session(session, fmt="srt", content="translation"),
                "1\n"
                "00:00:00,000 --> 00:00:11,000\n"
                "[Speaker 1] Slowly\n\n"
                "2\n"
                "00:00:12,000 --> 00:00:16,000\n"
                "おはようございます\n",
            )

    def test_legacy_schema_one_without_provider_is_supported_and_empty_vtt_keeps_header(
        self,
    ):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            legacy = self.write_session(
                root / "legacy",
                [
                    {
                        "kind": "utterance",
                        "utterance": 1,
                        "start": 1.0,
                        "end": 1.0,
                        "source": "旧形式",
                    }
                ],
                metadata={"schema": 1, "id": "legacy"},
            )
            self.assertEqual(
                export_session(legacy, fmt="srt", content="source"),
                "1\n00:00:01,000 --> 00:00:01,001\n旧形式\n",
            )

            empty = self.write_session(root / "empty", [])
            self.assertEqual(export_session(empty, fmt="text"), "")
            self.assertEqual(export_session(empty, fmt="srt"), "")
            self.assertEqual(export_session(empty, fmt="vtt"), "WEBVTT\n")

            for index, invalid in enumerate(
                (
                    {"schema": 1, "id": "bad", "provider": "jimaku"},
                    {"schema": True, "id": "bad", "provider": "jimaku"},
                    {"schema": 99, "id": "bad", "provider": "jimaku"},
                )
            ):
                bad_dir = self.write_session(
                    root / f"invalid-{index}", [], metadata=invalid
                )
                with self.assertRaisesRegex(ValueError, "Unsupported session schema"):
                    export_session(bad_dir)

    def test_rejects_unclosed_incomplete_and_confidential_sessions(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            unclosed = self.write_session(root / "open", [], closed=False)
            with self.assertRaisesRegex(ValueError, "jimaku session recover"):
                export_session(unclosed)

            incomplete = self.write_session(root / "incomplete", [])
            with (incomplete / "events.jsonl").open("ab") as journal:
                journal.write(b'{"seq":2')
            with self.assertRaisesRegex(ValueError, "Incomplete or oversized"):
                export_session(incomplete)

            confidential = self.write_session(
                root / "recording" / "reprocessed" / "child", []
            )
            alias = root / "alias"
            alias.symlink_to(confidential)
            (root / ".recording.confidential").symlink_to("missing")
            with self.assertRaisesRegex(ValueError, "reserved for local minutes"):
                export_session(alias)

            provider_session = self.write_session(
                root / "jimaku-providers" / "session", []
            )
            with self.assertRaisesRegex(ValueError, "reserved for local minutes"):
                export_session(provider_session)

    def test_shared_edge_roundoff_does_not_hide_a_speaker(self):
        index = SpeakerIndex([(0, 0.1 + 0.2, 1), (0.1 + 0.2, 1, 2)])
        self.assertEqual(index.evidence(0.3, 1)[0], 2)
        self.assertIsNone(index.evidence(0.299, 1)[0])

    def test_group_never_assigns_one_speaker_to_a_change_overlap_or_sparse_match(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            for i, turns in enumerate(
                [
                    [(0, 10, 1), (10, 11, 2)],
                    [(0, 10, 1), (7, 8, None)],
                    [(0, 10, 1), (7, 8, 2)],
                    [(1, 4, 1), (1, 4, 1)],
                ]
            ):
                events = self.sample_events()[:5]
                events[-1]["turns"] = [
                    {"start": a, "end": b, "speaker": s} for a, b, s in turns
                ]
                session = self.write_session(root / str(i), events)
                self.assertNotIn("Speaker", export_session(session))
                self.assertNotIn(
                    "Speaker", export_session(session, content="translation")
                )
                self.assertIn("ゆっくり", export_session(session))

    def test_missing_records_mismatched_end_and_invalid_timestamps_fail_closed(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            first = self.sample_events()[1]
            for i, event in enumerate(
                [
                    {**first, "seq": 2},
                    {**first, "end": 1e300},
                    {**first, "start": 10, "end": 2},
                    self.sample_events()[3],
                ]
            ):
                session = self.write_session(root / str(i), [event])
                with self.assertRaises(ValueError):
                    export_session(session)
            session = self.write_session(root / "mismatch", [first])
            (session / "end.json").write_text('{"kind":"end","seq":3}')
            with self.assertRaisesRegex(ValueError, "disagree"):
                export_session(session)

    def test_reprocessed_requires_one_complete_related_ordinary_session(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            parent = self.write_session(root / "parent", [])
            with self.assertRaisesRegex(ValueError, "No reprocessing"):
                reprocessed_session(parent)
            child = parent / "reprocessed" / "first"
            metadata = dict(
                schema=2, provider="jimaku", id="replay", reprocessOf="session-1"
            )
            self.write_session(child, [], metadata=metadata, closed=False)
            with self.assertRaisesRegex(ValueError, "incomplete"):
                reprocessed_session(parent)
            self.write_session(child, [], metadata=metadata)
            self.assertEqual(reprocessed_session(parent), child.resolve())
            (child / "end.json").write_text('{"status":"stopped"}')
            with self.assertRaisesRegex(ValueError, "incomplete"):
                reprocessed_session(parent)
            self.write_session(child, [], metadata={**metadata, "reprocessOf": "other"})
            with self.assertRaisesRegex(ValueError, "another recording"):
                reprocessed_session(parent)
            self.write_session(
                child, [], metadata={**metadata, "privacy": "confidential"}
            )
            with self.assertRaisesRegex(ValueError, "reserved"):
                reprocessed_session(parent)
            self.write_session(child, [], metadata=metadata)
            (parent / ".confidential").touch()
            with self.assertRaisesRegex(ValueError, "reserved"):
                reprocessed_session(parent)
            (parent / ".confidential").unlink()
            (child.parent / "second").mkdir()
            with self.assertRaisesRegex(ValueError, "Multiple"):
                reprocessed_session(parent)

    def test_reprocessed_rejects_symlinks_to_other_directories(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            parent = self.write_session(root / "parent", [])
            runs = parent / "reprocessed"
            runs.symlink_to(root)
            with self.assertRaisesRegex(ValueError, "link"):
                reprocessed_session(parent)
            runs.unlink()
            runs.mkdir()
            (runs / "first").symlink_to(root)
            with self.assertRaisesRegex(ValueError, "link"):
                reprocessed_session(parent)

    def test_individual_files_cannot_link_to_a_confidential_recording(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            private = self.write_session(root / "private", self.sample_events())
            (private / ".confidential").touch()
            for name in ("events.jsonl", "session.json", "end.json"):
                alias = self.write_session(root / name, self.sample_events())
                (alias / name).unlink()
                (alias / name).symlink_to(private / name)
                with self.assertRaises((ValueError, OSError)):
                    export_session(alias)

    def test_cli_writes_new_private_output_file_and_never_overwrites(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            session = self.write_session(root / "session", self.sample_events())
            output_file = root / "captions.vtt"

            created = subprocess.run(
                [
                    sys.executable,
                    "-B",
                    str(SCRIPT_PATH),
                    str(session),
                    "--format",
                    "vtt",
                    "--output",
                    str(output_file),
                ],
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertEqual(created.returncode, 0, created.stderr)
            self.assertEqual(created.stdout, "")
            self.assertTrue(
                output_file.read_text(encoding="utf-8").startswith("WEBVTT\n")
            )
            self.assertEqual(output_file.stat().st_mode & 0o077, 0)

            original_bytes = output_file.read_bytes()
            duplicate = subprocess.run(
                [
                    sys.executable,
                    "-B",
                    str(SCRIPT_PATH),
                    str(session),
                    "--output",
                    str(output_file),
                ],
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertEqual(duplicate.returncode, 2)
            self.assertEqual(output_file.read_bytes(), original_bytes)

            unclosed = self.write_session(root / "unclosed", [], closed=False)
            failed_output = root / "should_not_exist.txt"
            failed = subprocess.run(
                [
                    sys.executable,
                    "-B",
                    str(SCRIPT_PATH),
                    str(unclosed),
                    "--output",
                    str(failed_output),
                ],
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertEqual(failed.returncode, 2)
            self.assertFalse(failed_output.exists())


if __name__ == "__main__":
    unittest.main()
