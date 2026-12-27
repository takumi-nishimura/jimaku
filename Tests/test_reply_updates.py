"""Offline validation and accounting for unattributed reply speaker updates."""

from __future__ import annotations

import contextlib
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from benchmarks import reply_updates

SENTINEL = "PRIVATE_UTTERANCE_DO_NOT_ECHO"


def unknown_event(block=1, *, start=1.0, end=1.5, origin="mixture", language="ja"):
    caption = dict(
        stage="final",
        block=block,
        revision=block,
        start=start,
        end=end,
        source=SENTINEL,
        translationComplete=False,
    )
    event = dict(side="unknown", sourceOnly=True, replyAudio=origin, caption=caption)
    if language is not None:
        event["from"] = caption["sourceLanguage"] = language
    return event


def attributed_pair(side):
    source = dict(
        stage="final",
        block=1,
        revision=1,
        start=0.0,
        end=2.0,
        source=SENTINEL,
        translationComplete=False,
    )
    event = dict(side=side, estimated=True, caption=source)
    return [
        event,
        {
            **event,
            "caption": {**source, "translation": SENTINEL, "translationComplete": True},
        },
    ]


def update_event(
    block=1, *, estimated_side="local", anchor_start=32_640, anchor_end=74_560
):
    return dict(
        speakerUpdate=dict(side="unknown", block=block, revision=block),
        estimatedSide=estimated_side,
        estimated=True,
        sourceOnly=True,
        anchor=dict(start=anchor_start, end=anchor_end),
    )


def jsonl(events: list[dict[str, Any]]) -> list[str]:
    return [json.dumps(event, ensure_ascii=False) + "\n" for event in events]


class ReplyUpdateAuditTests(unittest.TestCase):
    def test_counts_preceding_and_following_updates_without_counting_channels(self):
        self.assertEqual(
            reply_updates.summarize([]),
            {
                "unattributed": 0,
                "resolved": 0,
                "unresolved": 0,
                "byAnchor": {"before": 0, "after": 0},
                "bySide": {"local": 0, "peer": 0},
                "byAnchorSide": {
                    "before": {"local": 0, "peer": 0},
                    "after": {"local": 0, "peer": 0},
                },
            },
        )

        # Colliding (block, revision) numbers on local/peer source and translation
        # lines must neither inflate counts nor alias unknown caption keys.
        events = [
            *attributed_pair("local"),
            *attributed_pair("peer"),
            unknown_event(1, start=0.50, end=1.34),
            update_event(
                1,
                estimated_side="local",
                anchor_start=32_640,
                anchor_end=74_560,
            ),
            unknown_event(2, start=3.60, end=4.10, language="en"),
            update_event(
                2,
                estimated_side="peer",
                anchor_start=0,
                anchor_end=48_000,
            ),
            unknown_event(3, start=6.00, end=6.40, origin="residual", language=None),
        ]
        summary = reply_updates.summarize(jsonl(events))
        self.assertEqual(
            summary,
            {
                "unattributed": 3,
                "resolved": 2,
                "unresolved": 1,
                "byAnchor": {"before": 1, "after": 1},
                "bySide": {"local": 1, "peer": 1},
                "byAnchorSide": {
                    "before": {"local": 0, "peer": 1},
                    "after": {"local": 1, "peer": 0},
                },
            },
        )
        self.assertNotIn(SENTINEL, json.dumps(summary))

    def test_anchor_bounds_allow_timestamp_drift_but_reject_one_sample_errors(self):
        # The latest legal end of a preceding turn is 400 ms before the reply.
        reply = unknown_event(start=3.1, end=3.1 + 0.5)
        for start, end in [
            (0, 25_600),
            (0, 43_200),
            (64_000, 96_000),
            (89_600, 121_600),
        ]:
            event = update_event(anchor_start=start, anchor_end=end)
            self.assertEqual(
                reply_updates.summarize(jsonl([reply, event]))["resolved"], 1
            )
        for start, end in [
            (-1, 32_000),
            (32_000, 32_000),
            (0.0, 32_000),
            (False, 32_000),
            (0, 25_599),
            (0, 43_201),
            (63_999, 96_000),
            (89_601, 121_600),
            (10_000, 65_000),
            (64_000, 65_280),
            (10**400, 10**401),
        ]:
            with self.subTest(start=start, end=end):
                event = update_event(anchor_start=start, anchor_end=end)
                with self.assertRaises(reply_updates.StreamValidationError) as ctx:
                    reply_updates.summarize(jsonl([reply, event]))
                self.assertEqual(ctx.exception.line, 2)

    def test_rejects_missing_duplicate_stale_or_ineligible_updates(self):
        caption = unknown_event()
        event = update_event()
        target = event["speakerUpdate"]
        cases = [
            [caption, caption],
            [caption, event, event],
            [*attributed_pair("local"), event],
            [event],
            [caption, unknown_event(2), event],
            [caption, dict(event, speakerUpdate=dict(target, side="local"))],
            [caption, dict(event, speakerUpdate=dict(target, revision=2))],
            [unknown_event(origin="separated"), event],
            [unknown_event(origin="residual"), event],
            [unknown_event(end=1.48), event],
            [dict(caption, threeWayOverlap=[{"start": 16000, "end": 19200}]), event],
        ]
        for i, events in enumerate(cases):
            with (
                self.subTest(i=i),
                self.assertRaises(reply_updates.StreamValidationError) as ctx,
            ):
                reply_updates.summarize(jsonl(events))
            self.assertEqual(ctx.exception.line, len(events))

    def test_update_possibility_is_not_a_promise_and_absence_is_not_a_veto(self):
        events = [
            dict(unknown_event(1, end=1.22), speakerUpdatePossible=False),
            dict(unknown_event(2), speakerUpdatePossible=True),
            dict(unknown_event(3), speakerUpdatePossible=False),
            unknown_event(4),
            update_event(4),
            dict(unknown_event(5), speakerUpdatePossible=True),
            update_event(5),
        ]
        summary = reply_updates.summarize(jsonl(events))
        self.assertEqual(summary["resolved"], 2)
        self.assertEqual(summary["unresolved"], 3)
        self.assertEqual(
            summary["byEligibility"],
            dict(possible=2, finalUnknown=2, unspecified=1),
        )
        self.assertNotIn(SENTINEL, json.dumps(summary))

    def test_rejects_contradictory_or_misplaced_update_decisions(self):
        for events in [
            [dict(unknown_event(), speakerUpdatePossible=False), update_event()],
            [dict(unknown_event(end=1.48), speakerUpdatePossible=True)],
            [dict(unknown_event(origin="residual"), speakerUpdatePossible=True)],
            [dict(attributed_pair("peer")[0], speakerUpdatePossible=False)],
            [dict(unknown_event(), speakerUpdatePossible=None)],
            [dict(unknown_event(), speakerUpdatePossible=1)],
            [dict(unknown_event(), speakerUpdatePossible="false")],
        ]:
            with (
                self.subTest(events=events),
                self.assertRaises(reply_updates.StreamValidationError) as ctx,
            ):
                reply_updates.summarize(jsonl(events))
            self.assertEqual(ctx.exception.line, len(events))

    def test_errors_carry_line_numbers_and_never_disclose_text_or_raw_lines(self):
        base_unknown = json.dumps(unknown_event(1, start=1.0, end=1.5)) + "\n"
        valid_upd = update_event()
        corrupted_lines = (
            f'{{"broken": "{SENTINEL}"\n',
            json.dumps(SENTINEL) + "\n",
            f'{{"speakerUpdate": NaN, "note": "{SENTINEL}"}}\n',
            '{"estimatedSide":"local","estimatedSide":"peer"}\n',
            json.dumps({**valid_upd, "caption": {"source": SENTINEL}}) + "\n",
            json.dumps({**valid_upd, "translation": SENTINEL}) + "\n",
            json.dumps({**valid_upd, "to": "en"}) + "\n",
            json.dumps({**valid_upd, "synthesis": {"text": SENTINEL}}) + "\n",
            json.dumps({**valid_upd, "estimated": False}) + "\n",
            json.dumps({**valid_upd, "estimated": 1}) + "\n",
            json.dumps({**valid_upd, "sourceOnly": False}) + "\n",
            json.dumps({**valid_upd, "estimatedSide": [SENTINEL]}) + "\n",
            json.dumps({**valid_upd, "estimatedSide": SENTINEL}) + "\n",
            json.dumps({**unknown_event(2), "sourceOnly": False}) + "\n",
            json.dumps(
                {
                    **unknown_event(2),
                    "caption": {
                        **unknown_event(2)["caption"],
                        "translation": SENTINEL,
                    },
                }
            )
            + "\n",
        )
        for index, bad_line in enumerate(corrupted_lines):
            with self.subTest(case=index):
                stdout = io.StringIO()
                stderr = io.StringIO()
                with (
                    patch.object(sys, "stdin", io.StringIO(base_unknown + bad_line)),
                    contextlib.redirect_stdout(stdout),
                    contextlib.redirect_stderr(stderr),
                    self.assertRaises(SystemExit) as ctx,
                ):
                    reply_updates.main(["-"])
                self.assertEqual(ctx.exception.code, 1)
                self.assertEqual(stdout.getvalue(), "")
                err_text = stderr.getvalue()
                self.assertIn("line 2:", err_text)
                self.assertNotIn(SENTINEL, err_text)

    def test_cli_reads_single_file_or_stdin_without_echoing_paths_or_text(self):
        events = [
            unknown_event(),
            update_event(
                1,
                estimated_side="local",
                anchor_start=32_640,
                anchor_end=74_560,
            ),
        ]
        payload = "".join(jsonl(events))
        with tempfile.TemporaryDirectory() as folder:
            secret_path = Path(folder) / f"{SENTINEL}.jsonl"
            secret_path.write_text(payload, encoding="utf-8")

            file_out = io.StringIO()
            with contextlib.redirect_stdout(file_out):
                reply_updates.main([str(secret_path)])
            raw_file_out = file_out.getvalue()
            self.assertEqual(len(raw_file_out.splitlines()), 1)
            self.assertNotIn(SENTINEL, raw_file_out)
            parsed = json.loads(raw_file_out)
            self.assertEqual(parsed["unattributed"], 1)
            self.assertEqual(parsed["resolved"], 1)
            self.assertEqual(parsed["unresolved"], 0)

            stdin_out = io.StringIO()
            with (
                patch.object(sys, "stdin", io.StringIO(payload)),
                contextlib.redirect_stdout(stdin_out),
            ):
                reply_updates.main(["-"])
            self.assertEqual(json.loads(stdin_out.getvalue()), parsed)

            missing_err = io.StringIO()
            missing = Path(folder) / f"missing-{SENTINEL}.jsonl"
            with (
                contextlib.redirect_stderr(missing_err),
                self.assertRaises(SystemExit) as ctx,
            ):
                reply_updates.main([str(missing)])
            self.assertEqual(ctx.exception.code, 1)
            self.assertNotIn(SENTINEL, missing_err.getvalue())


if __name__ == "__main__":
    unittest.main()
