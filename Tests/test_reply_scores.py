"""Paired-outcome accounting independent of the model and audio devices."""

import contextlib
import io
import json
import sys
import unittest
from pathlib import Path
from typing import Any
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from benchmarks import reply_scores


def trial(*, known=True, voice="alpha", gap=-0.25, opening=False) -> dict[str, Any]:
    row: dict[str, Any] = dict(
        language="ja",
        voice=voice,
        enrolled=known,
        gap=gap,
        inputSHA256="a" * 64,
        absentAudio=False,
        absentASR={},
        residualRatio=None,
    )
    if opening:
        row.update(sentence="first", openerGain=0, openerOtherGain=0, replyGain=1)
    else:
        row.update(word="yes", replyGain=0, otherGain=0)
        if gap is not None:
            row.update(
                cleanPrimaryMatch=False, primaryMatch=False, primarySameAsClean=True
            )
    if known:
        row.update(cleanMatch=True, match=True, sameAsClean=True)
    return dict(
        row, set="base", referenceSHA256=["b" * 64, "c" * 64], withoutContext=row
    )


class PairedCounts(unittest.TestCase):
    def test_gains_do_not_hide_lost_matches_or_silent_controls(self):
        gained = trial()
        gained["withoutContext"].update(match=False, sameAsClean=False)
        lost = trial(voice="beta")
        lost.update(match=False, primarySameAsClean=False, sameAsClean=False)
        silent = trial(voice="gamma")
        for r in (silent, silent["withoutContext"]):
            r.update(sameAsClean=None, cleanMatch=False, match=False)
        counts = reply_scores.summarize([gained, lost, silent])["counts"]
        self.assertEqual(
            counts["match"],
            dict(total=3, withoutContext=1, withContext=1, withoutOnly=1, withOnly=1),
        )
        self.assertEqual(counts["bothSameAsClean"]["total"], 2)
        self.assertEqual(counts["primarySameAsClean"]["withoutOnly"], 1)
        self.assertEqual(counts["sameAsClean"]["total"], 2)

    def test_outsider_can_leak_on_the_speaking_channel_only(self):
        paired = trial(known=False)
        paired.update(otherGain=-0.11, residualRatio=0.1)
        paired["withoutContext"].update(
            absentAudio=True,
            absentASR={"ja": dict(nonempty=True, matchesOutsider=True)},
            residualRatio=0.12,
            replyGain=0.8,
        )
        alone = trial(known=False, gap=None)
        alone.update(
            absentAudio=True,
            absentASR={"en": dict(nonempty=False, matchesOutsider=None)},
        )
        counts = reply_scores.summarize([paired, alone])["counts"]
        self.assertEqual(counts["outsiderOnPartnerOver10pct"]["total"], 1)
        self.assertEqual(counts["outsiderOnPartnerOver10pct"]["withOnly"], 1)
        self.assertEqual(counts["outsiderGainOver10pct"]["withContext"], 1)
        self.assertEqual(counts["exclusiveResidualOver10pct"]["total"], 1)
        self.assertEqual(counts["exclusiveResidualOver10pct"]["withoutOnly"], 1)
        self.assertEqual(counts["absentAudio"]["withContext"], 1)
        self.assertEqual(counts["absentText"]["withContext"], 0)
        self.assertEqual(counts["outsiderText"]["withoutOnly"], 1)

    def test_unregistered_openers_are_scored_on_the_opening_not_the_reply(self):
        r = trial(known=False, opening=True)
        r.update(openerOtherGain=0.5)
        counts = reply_scores.summarize([r])["counts"]
        self.assertEqual(counts["outsiderGainOver10pct"]["withOnly"], 1)
        self.assertNotIn("primaryMatch", counts)
        self.assertNotIn("exclusiveResidualOver10pct", counts)

    def test_unmatched_missing_or_mixed_observations_are_not_scored(self):
        a = trial()
        for field, value in [
            ("inputSHA256", "f" * 64),
            ("cleanMatch", False),
            ("absentAudio", True),
            ("sameAsClean", None),
            ("enrolled", False),
        ]:
            with self.subTest(field=field), self.assertRaises(ValueError):
                reply_scores.summarize([dict(a, **{field: value})])
        b = trial(gap=0.1)
        for batch in (
            [],
            [a, a],
            [a["withoutContext"]],
            [a, dict(b, leadSamples=10)],
            [a, dict(b, referenceSHA256=["d" * 64, "e" * 64])],
            [dict(trial(known=False), otherGain=float("nan"))],
            [dict(trial(known=False), residualRatio=0.4)],
        ):
            with self.assertRaises(ValueError):
                reply_scores.summarize(batch)

    def test_cli_accepts_piped_measurements_without_loading_models(self):
        row = trial(gap=None)
        output = io.StringIO()
        with (
            patch.object(sys, "argv", ["reply_scores.py"]),
            patch.object(sys, "stdin", io.StringIO(json.dumps(row) + "\n")),
            contextlib.redirect_stdout(output),
        ):
            reply_scores.main()
        result = json.loads(output.getvalue())
        self.assertEqual(result["trials"], 1)
        self.assertNotIn("overlapMatch", result["counts"])
        self.assertEqual(result["counts"]["wrongSideOnSolo"]["total"], 1)
