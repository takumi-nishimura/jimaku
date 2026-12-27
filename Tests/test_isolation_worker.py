"""Exercise the bounded shared-microphone worker without any model or recording."""

import base64
import importlib.util
import io
import json
import subprocess
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from benchmarks.isolation import streaming
from runtime import isolation_worker as iso


def commands(*messages):
    return io.BytesIO(b"".join(json.dumps(item).encode() + b"\n" for item in messages))


class IsolationProtocolTests(unittest.TestCase):
    def test_profile_negotiation_requires_peer_and_forbids_raw_context(self):
        config = dict(type="configure", localProfile=True, peer="other.wav")
        for extra in (
            dict(localProfile=1),
            dict(peer=None),
            dict(speakerContext=True),
            dict(local="me.wav"),
        ):
            with self.assertRaises(ValueError):
                iso.serve(commands(config | extra), self.fail, self.fail)
        events = []
        with self.assertRaises(EOFError):
            iso.serve(commands(config), events.append, lambda _: iso.Utterances(None))
        self.assertEqual(events, [dict(type="ready", version=10, rate=16000)])

    def test_delayed_attribution_requires_both_prior_modes_and_explicit_support(self):
        config = dict(type="configure", speakerContext=True, residualReplies=True)
        for changes in (
            dict(resolveReplies=1),
            dict(resolveReplies=True, residualReplies=False),
            dict(resolveReplies=True, speakerContext=False),
            dict(resolveReplies=True),
        ):
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                iso.serve(
                    commands(config | changes),
                    self.fail,
                    lambda _: iso.Utterances(
                        None, refine=lambda *args: None, residual_replies=True
                    ),
                )
        events = []
        with self.assertRaises(EOFError):
            iso.serve(
                commands(config | dict(resolveReplies=True)),
                events.append,
                lambda _: iso.Utterances(
                    None,
                    refine=lambda *args: None,
                    residual_replies=True,
                    resolve_replies=True,
                ),
            )
        self.assertEqual(events, [dict(type="ready", version=9, rate=16000)])

    def test_residual_reply_requires_explicit_context_and_support(self):
        for row in (
            dict(residualReplies=True),
            dict(residualReplies=1, speakerContext=True),
            dict(residualReplies=True, speakerContext=True),
        ):
            with self.assertRaises(ValueError):
                iso.serve(
                    commands(dict(type="configure", **row)),
                    self.fail,
                    lambda _: iso.Utterances(None, refine=lambda *args: None),
                )

    def test_context_negotiation_does_not_silently_fall_back(self):
        for value in (True, "true", 1, None):
            with self.assertRaises(ValueError):
                iso.serve(
                    commands(dict(type="configure", speakerContext=value)),
                    self.fail,
                    lambda _: iso.Utterances(None),
                )

    def test_malformed_requests_fail_before_any_recognition(self):
        for message in (
            dict(type="pcm", seq=0, pcm=""),
            dict(type="finish", seq=0, pcm="AAAA"),
            dict(type="pcm", seq=1, pcm="AAE="),
            dict(type="pcm", seq=0, pcm="%%%bad"),
            dict(type="pcm", seq=0, pcm="AA=="),
            dict(type="pcm", seq=0, pcm="A" * 20000),
        ):
            emitted = []
            with self.assertRaises(ValueError):
                iso.serve(
                    commands(dict(type="configure"), message),
                    emitted.append,
                    lambda _: iso.Utterances(None),
                )
            self.assertEqual(emitted, [dict(type="ready", version=2, rate=16000)])

    def test_failed_enrollment_never_discloses_reference_path(self):
        result = subprocess.run(
            [sys.executable, "-B", str(iso.__file__)],
            input=commands(
                dict(
                    type="configure", local="PRIVATE_REFERENCE", peer="OTHER_REFERENCE"
                )
            ).read(),
            capture_output=True,
            timeout=5,
        )
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stderr, b"")
        self.assertEqual(json.loads(result.stdout), dict(type="error"))


@unittest.skipUnless(
    importlib.util.find_spec("numpy"), "NumPy is part of the MLX runtime"
)
class StreamingTests(unittest.TestCase):
    def setUp(self):
        import numpy as np

        self.np = np

    def reply_sequence(
        self, lengths, *, enabled=True, modify=None, packet=iso.PACKET, match=None
    ):
        np = self.np
        calls = []
        windows = []

        def separate(x, *, tails=None, on_match=None):
            calls.append(len(x))
            if on_match:
                voice = np.array([1.0, 0])
                edges = np.flatnonzero(np.diff(np.r_[False, x != 0, False]))
                for i, (a, b) in enumerate(edges.reshape(-1, 2)):
                    args = (a, b, 0, voice, voice)
                    if match:
                        args = match(i, args)
                    if args:
                        on_match(*args)
            return np.stack((x, np.zeros_like(x))), []

        def refine(
            current, tracks, views, tails, retry, *, overlaps, residuals, review=None
        ):
            windows.append(len(current))
            if review is not None:
                votes = np.zeros((2, len(current) // (iso.FRAME // 2), 3))
                votes[:, :, 0] = 1
                review.evidence = votes
                if modify:
                    modify(len(windows), review, views, tracks)
            return tracks

        worker = iso.Utterances(
            separate, refine=refine, residual_replies=True, resolve_replies=enabled
        )
        raw = np.concatenate(
            [
                np.full(abs(n) * iso.FRAME, 0.1 if n > 0 else 0, np.float32)
                for n in lengths
            ]
        )
        rows = [
            worker.push(iso.pcm16(raw[i : i + packet]).tobytes())
            for i in range(0, len(raw), packet)
        ]
        rows.append(worker.push(b"", final=True))
        return calls, windows, rows

    def test_prior_speech_labels_the_current_reply_only_once_and_without_more_calls(
        self,
    ):
        lengths = [-11, 101, -30, 29, -25, 95, -20]
        for packet in (iso.PACKET, 487):
            before = self.reply_sequence(lengths, enabled=False, packet=packet)
            after = self.reply_sequence(lengths, packet=packet)
            self.assertEqual(before[:2], after[:2])
            links = []
            for old, new in zip(before[2], after[2], strict=True):
                for link in new.pop("replyLinks"):
                    self.assertEqual(link["start"], new["start"])
                    links.append(link)
                self.assertEqual(old, new)
            self.assertEqual(
                links,
                [
                    dict(
                        start=142 * iso.FRAME,
                        end=171 * iso.FRAME,
                        side="local",
                        anchorStart=11 * iso.FRAME,
                        anchorEnd=112 * iso.FRAME,
                    )
                ],
            )

    def test_order_alone_never_confirms_a_reply_and_a_later_anchor_can_still_help(self):
        other = self.np.array([0.0, 1.0])
        for match in (
            lambda i, v: None if i else v,
            lambda i, v: (*v[:3], other, v[4]) if i else v,
            lambda i, v: (*v[:4], other) if i else v,
            lambda i, v: (v[0], v[1], 1, *v[3:]) if i else v,
            lambda i, v: (v[0], v[0] + iso.FRAME, *v[2:]) if not i else v,
        ):
            _, _, rows = self.reply_sequence([95, -25, 31, -25, 95, -20], match=match)
            links = [link for row in rows for link in row["replyLinks"]]
            self.assertEqual([x["anchorStart"] for x in links], [176 * iso.FRAME])

    def test_prior_speech_requires_an_intact_adjacent_anchor_and_enough_of_its_tail(
        self,
    ):
        for lengths in [
            [90, -85, 31, -25],
            [90, -23, 8, -25, 31, -25],
            [90, -25, 24, -25],
            [90, -25, 31],
            [405, -25, 31, -25],
            [77, -25, 31, -25],
            [90, -25, 96, -25],
        ]:
            with self.subTest(lengths=lengths):
                _, _, rows = self.reply_sequence(lengths)
                self.assertFalse(any(row["replyLinks"] for row in rows))

    def test_joint_history_confirms_exactly_one_earlier_span_without_extra_inference(
        self,
    ):
        lengths = [-11, 30, -32, 92, -29, 95, -20]
        for packet in (iso.PACKET, 487):
            before = self.reply_sequence(lengths, enabled=False, packet=packet)
            after = self.reply_sequence(lengths, packet=packet)
            self.assertEqual(before[:2], after[:2])
            links, pending = [], []
            for previous, current in zip(before[2], after[2], strict=True):
                if span := current.pop("pendingReply", None):
                    self.assertEqual(span["start"], current["start"])
                    pending.append(span)
                updates = current.pop("replyLinks")
                if updates:
                    self.assertEqual(current["start"], 73 * iso.FRAME)
                links.extend(updates)
                self.assertEqual(previous, current)
            self.assertEqual(pending, [dict(start=11 * iso.FRAME, end=41 * iso.FRAME)])
            self.assertEqual(
                links,
                [
                    dict(
                        start=11 * iso.FRAME,
                        end=41 * iso.FRAME,
                        side="local",
                        anchorStart=73 * iso.FRAME,
                        anchorEnd=165 * iso.FRAME,
                    )
                ],
            )

    def test_pending_reply_depends_on_voiced_frames_and_agreement_not_duration(self):
        def conflict(index, review, views, tracks):
            review.evidence[1, :, 2] = 1

        for lengths, modify, expected in [
            ([24, -30], None, []),
            ([12, -5, 12, -30], None, []),
            ([25, -30], conflict, []),
            ([25, -30], None, [dict(start=0, end=25 * iso.FRAME)]),
            ([30], None, []),
        ]:
            with self.subTest(lengths=lengths, modify=modify):
                _, _, rows = self.reply_sequence(lengths, modify=modify)
                self.assertEqual(
                    [r["pendingReply"] for r in rows if "pendingReply" in r], expected
                )
                self.assertFalse(any(r["replyLinks"] for r in rows))

    def test_delayed_attribution_abstains_on_weak_history_or_an_intervening_turn(self):
        def conflict(index, review, views, tracks):
            if index == 1:
                review.evidence[1, :, 2] = 1

        def missing(index, review, views, tracks):
            if index == 2:
                review.history[:] = 0

        def disputed(index, review, views, tracks):
            if index == 2:
                views[-1][:] = 0

        def rival(index, review, views, tracks):
            if index == 2:
                views[-1][1, 20:60] = 0.1

        def sparse(index, review, views, tracks):
            if index == 2:
                views[0][:, : 15 * iso.FRAME] = 0

        def other(index, review, views, tracks):
            if index == 2:
                tracks[:] = tracks[::-1].copy()
                for v in views:
                    v[:] = v[::-1].copy()
                review.evidence[:] = review.evidence[:, :, [1, 0, 2]]

        for lengths, modify in [
            ([-7, 30, -32, 92, -26], f)
            for f in (conflict, missing, disputed, rival, sparse, other)
        ] + [
            ([24, -24, 95, -25], None),
            ([30, -101, 95, -25], None),
            ([30, -25, 9, -25, 95, -25], None),
            ([30, -25, 92], None),
            ([30, -25, 401, -30], None),
            ([425, -22, 95, -20], None),
        ]:
            with self.subTest(lengths=lengths, modify=modify):
                _, _, rows = self.reply_sequence(lengths, modify=modify)
                self.assertFalse(any(row["replyLinks"] for row in rows))

    def test_a_quieter_retry_can_support_but_never_replace_the_final_projection(self):
        def quieter(i, review, views, tracks):
            if i == 2:
                views[-1] *= 0.8

        def attenuated(i, review, views, tracks):
            if i == 2:
                tracks *= 0.8

        for modify, count in ((quieter, 1), (attenuated, 0)):
            _, _, rows = self.reply_sequence([30, -30, 92, -20], modify=modify)
            self.assertEqual(sum(len(row["replyLinks"]) for row in rows), count)

    def test_residual_ranges_use_absolute_samples_and_leave_both_tracks_alone(self):
        np = self.np
        raw = iso.pcm16(np.full(iso.PACKET, 0.1)).tobytes()

        def serve(spans):
            def refine(current, tracks, *args, overlaps, residuals):
                residuals.extend(spans)
                return tracks

            worker = iso.Utterances(
                lambda s: (np.zeros((2, len(s))), []),
                refine=refine,
                residual_replies=True,
            )
            out = []
            stream = commands(
                dict(type="configure", speakerContext=True, residualReplies=True),
                dict(
                    type="pcm",
                    seq=0,
                    pcm=base64.b64encode(bytes(iso.FRAME * 2)).decode(),
                ),
                *(
                    dict(type="pcm", seq=i, pcm=base64.b64encode(raw).decode())
                    for i in (1, 2)
                ),
                dict(type="finish", seq=3, pcm=""),
            )
            iso.serve(stream, out.append, lambda _: worker)
            return out

        out = serve([(0, iso.PACKET * 2)])
        self.assertEqual(out[0]["version"], 6)
        self.assertEqual(out[1]["residualReplies"], [])
        self.assertEqual(out[-1]["residualReplies"], [dict(start=320, end=2880)])
        self.assertEqual(base64.b64decode(out[-1]["pcm"]), bytes(2 * iso.PACKET * 4))
        for bad in [[(0, 1)], [(-1, 2000)], [(0, 2600)], [(0, 2000)] * 2]:
            with self.assertRaises(ValueError):
                serve(bad)

    def process(self, data, size, reject=False):
        calls = []

        def mock(x):
            calls.append(len(x))
            return self.np.stack((x * 0 if reject else x, x * 0)), []

        pipe = iso.Utterances(mock)
        result = []
        for offset in range(0, len(data), size * 2):
            result.append(pipe.push(data[offset : offset + size * 2]))
            self.assertLessEqual(len(pipe.pending), 2 * iso.LIMIT)
            self.assertLessEqual(len(pipe.context), 2 * iso.LONG_CONTEXT)
        result.append(pipe.push(b"", final=True))
        count = 0
        pcm = bytearray()
        for record in result:
            part = base64.b64decode(record["pcm"])
            self.assertEqual(record["start"], count)
            self.assertEqual(len(part), 4 * record["count"])
            pcm.extend(part)
            count += record["count"]
        self.assertEqual(2 * count, len(data))
        decoded = self.np.frombuffer(pcm, "<i2").reshape(-1, 2)
        self.assertFalse(decoded[:, 1].any())
        self.assertEqual(decoded[:, 0].tobytes(), bytes(len(data)) if reject else data)
        return result, calls

    def test_packet_splits_and_forced_continuations_never_duplicate_context_or_lose_the_tail(
        self,
    ):
        rng = self.np.random.default_rng(3)
        voice = rng.integers(
            -10000, 10000, size=iso.LIMIT + 23417, dtype="<i2"
        ).tobytes()
        pcm = bytes(6000) + voice + bytes(14000) + voice[:18000]
        for packet in (113, 320, 995, 1280):
            result, calls = self.process(pcm, packet)
            self.assertEqual(sum(item["forced"] for item in result), 1)
            # Only the first, forced, single-voice window needs two rechecks.
            self.assertEqual(len(calls), 5)
            self.assertTrue(
                all(n <= iso.LIMIT + iso.LONG_CONTEXT + 2 * iso.FRAME for n in calls)
            )

    def test_single_view_reply_is_removed_and_preceding_audio_is_not_counted(self):
        np = self.np
        count = iso.LONG_WINDOW + 127
        prefix = iso.LONG_CONTEXT - 123
        signal = np.linspace(0.05, 0.2, prefix + count + 34, dtype=np.float32)
        calls = []

        def split(x):
            calls.append(len(x))
            first = prefix - (len(signal) - len(x))
            out = np.zeros((2, len(x)), dtype=np.float32)
            # A previous peer turn must not count as part of the current one.
            out[1, :first] = x[:first]
            out[0, first:] = x[first:]
            if len(calls) != 1:
                out[0, first + count - 4000 :] = 0
            return out, []

        result, disputed = iso.resolve(split, signal, prefix, count)
        self.assertEqual(disputed, [count - 88 * iso.FRAME, 0])
        self.assertEqual(len(calls), 3)
        self.assertEqual(result.shape, (2, count))
        np.testing.assert_array_equal(
            result[0, :-4000], signal[prefix : prefix + count - 4000]
        )
        self.assertFalse(result[0, -4000:].any())
        self.assertFalse(result[1].any())

    def test_rechecks_use_absolute_samples_and_do_not_count_tail_padding(self):
        calls = []

        def split(x):
            calls.append(len(x))
            return self.np.stack([x * 0, x if len(calls) == 1 else x * 0]), []

        pipe = iso.Utterances(split)
        lead = iso.PACKET
        self.assertEqual(pipe.push(bytes(2 * lead))["checks"], [])
        count = iso.LONG_WINDOW + 137
        for offset in range(0, count, iso.PACKET):
            chunk = b"\x00\x20" * min(iso.PACKET, count - offset)
            self.assertEqual(pipe.push(chunk)["checks"], [])
        final = pipe.push(b"", final=True)
        self.assertEqual(
            final["checks"], [dict(start=lead, end=lead + count, local=0, peer=count)]
        )
        self.assertEqual(final["held"], [[lead, lead + count]])
        self.assertEqual(base64.b64decode(final["pcm"]), bytes(count * 4))

    def test_benchmark_collects_regular_and_final_rechecks_once(self):
        np = self.np

        class Model:
            def run(self, x):
                return np.stack([x, x * 0]), []

        first = iso.LONG_WINDOW
        pause = iso.QUIET * iso.FRAME
        second = first + 57
        audio = np.full(first + pause + second, 0.125, dtype=np.float32)
        audio[first : first + pause] = 0
        checks = []
        tracks = streaming(Model(), audio, checks=checks)
        self.assertEqual(
            checks,
            [
                dict(start=0, end=first + pause, local=0, peer=0),
                dict(start=first + pause, end=len(audio), local=0, peer=0),
            ],
        )
        np.testing.assert_array_equal(tracks[0], audio)
        self.assertFalse(tracks[1].any())

    def test_verified_pair_keeps_long_history_and_malformed_fallback_fails(self):
        np = self.np
        prefix = iso.LONG_CONTEXT
        count = iso.LONG_WINDOW
        audio = np.full(prefix + count, 0.125, dtype=np.float32)
        calls = []

        def split(x):
            calls.append(len(x))
            return np.stack([x / 3, x * 2 / 3]), []

        result, disputed = iso.resolve(split, audio, prefix, count)
        self.assertIsNone(disputed)
        self.assertEqual(calls, [len(audio)])
        np.testing.assert_allclose(result.sum(axis=0), audio[prefix:])

        def invalid(x):
            if len(x) == len(audio):
                return np.stack([x, x * 0]), []
            return np.stack([x[:-1], x[:-1]]), []

        with self.assertRaises(ValueError):
            iso.resolve(invalid, audio, prefix, count)

    def test_unassigned_offsets_and_silence_skip(self):
        voice = b"\x00\x40" * (iso.FRAME * 34 + 31)
        lead = 50 * iso.FRAME
        records, calls = self.process(bytes(2 * lead) + voice, 640, reject=True)
        self.assertEqual(len(calls), 1)
        self.assertEqual(records[-1]["held"], [[lead, lead + len(voice) // 2]])
        _, calls = self.process(bytes(64048), 1280)
        self.assertEqual(calls, [])

    def test_onset_is_independent_of_audio_callback_phase(self):
        np = self.np
        reference = None
        for offset in (0, 7, 51, 92, 155, 272, 314):
            voice = b"\x00\x20" * 16532
            data = bytes(2 * offset) + voice + bytes(2 * iso.QUIET * iso.FRAME)
            signal, prefix = iso.aligned(b"", data, ended=True)
            if reference is None:
                reference = signal
            np.testing.assert_array_equal(signal, reference)
            np.testing.assert_array_equal(
                signal[prefix : prefix + len(data) // 2], iso.samples(data)
            )

    def test_end_message_flushes_once_after_any_partial_packet(self):
        out = []
        proc = commands(
            dict(type="configure"),
            dict(type="pcm", seq=0, pcm=base64.b64encode(b"\x00\x40" * 13).decode()),
            dict(type="finish", seq=1, pcm=""),
        )
        iso.serve(
            proc,
            out.append,
            lambda _: iso.Utterances(lambda x: (self.np.stack([x, x * 0]), [])),
        )
        self.assertEqual([m["type"] for m in out], ["ready", "audio", "end"])
        self.assertEqual(out[-1]["count"], 13)
        self.assertEqual(out[-1]["start"], 0)

    def test_adjustments_count_only_changed_pcm_in_the_current_window(self):
        np = self.np
        audio = b"\x00\x40" * 729
        observed = []

        def refine(current, tracks, views, tails, retry, *, overlaps):
            observed.append(current.tobytes())
            self.assertEqual(overlaps, [])
            self.assertEqual(len(views), 1)
            self.assertEqual(tails, [])
            self.assertIsNone(retry)
            updated = tracks.copy()
            updated[1, 17:] = current[17:]
            updated[0] = 1e-8
            return updated

        messages = commands(
            dict(type="configure", speakerContext=True),
            dict(
                type="pcm", seq=0, pcm=base64.b64encode(bytes(2 * iso.FRAME)).decode()
            ),
            dict(type="pcm", seq=1, pcm=base64.b64encode(audio).decode()),
            dict(type="finish", seq=2, pcm=""),
        )
        worker = iso.Utterances(lambda x: (np.zeros((2, len(x))), []), refine=refine)
        out = []
        iso.serve(messages, out.append, lambda _: worker)
        self.assertEqual(observed, [iso.samples(audio).tobytes()])
        self.assertEqual(out[0], dict(type="ready", version=5, rate=16000))
        self.assertEqual(out[1]["adjustments"], [])
        self.assertEqual(out[1]["threeWayOverlap"], [])
        self.assertEqual(
            out[-1]["adjustments"],
            [
                dict(
                    start=iso.FRAME,
                    end=iso.FRAME + 729,
                    local=0,
                    peer=712,
                    peerRecovered=True,
                )
            ],
        )
        self.assertFalse(out[-1]["checks"])
        self.assertFalse(out[-1]["held"])

    def test_recovery_tag_does_not_cover_attenuation_or_removal(self):
        np = self.np

        def refine(x, tracks, *args, **kwargs):
            return np.stack([tracks[0] * 0.5, tracks[1] * 0])

        worker = iso.Utterances(lambda x: (np.stack([x, x]), []), refine=refine)
        result = worker.push(b"\x00\x40" * 457, final=True)
        self.assertEqual(
            result["adjustments"], [dict(start=0, end=457, local=457, peer=457)]
        )

    def test_three_way_ranges_keep_absolute_time_when_neither_channel_is_recovered(
        self,
    ):
        np = self.np

        def refine(audio, tracks, views, tails, retry, *, overlaps):
            overlaps.append((160, len(audio)))
            return tracks

        worker = iso.Utterances(lambda x: (np.zeros((2, len(x))), []), refine=refine)
        worker.push(bytes(2 * iso.FRAME))
        for _ in range(3):
            worker.push(b"\x00\x40" * 1200)
        result = worker.push(b"", final=True)
        self.assertEqual(result["threeWayOverlap"], [dict(start=480, end=3920)])
        self.assertEqual(result["held"], [[320, 3920]])
        self.assertEqual(result["adjustments"], [])
        self.assertEqual(base64.b64decode(result["pcm"]), bytes(4 * 3600))

    def test_retry_pads_the_end_and_preserves_the_original_window_coordinates(self):
        np = self.np
        count = iso.LONG_WINDOW + 71
        prefix = iso.LONG_CONTEXT - 219
        signal = np.linspace(0.03, 0.24, prefix + count + 13, dtype=np.float32)
        inputs = []

        def split(x, *, tails=None):
            inputs.append(x)
            if tails is not None:
                tails[1] = x
            return np.stack([x * 0, x]), []

        def refine(current, tracks, views, tails, retry):
            self.assertEqual(len(views), 3)
            self.assertEqual(len(tails), 3)
            for extra in tails:
                np.testing.assert_array_equal(extra[1], current)
            verified, ending = retry()
            self.assertIs(verified, retry()[0])
            self.assertEqual(len(tails), 3)
            np.testing.assert_array_equal(ending[1], current)
            return verified

        tracks, disagreement = iso.resolve(split, signal, prefix, count, refine=refine)
        self.assertEqual(len(inputs), 4)
        np.testing.assert_array_equal(
            inputs[-1], np.pad(inputs[1], (0, iso.QUIET * iso.FRAME))
        )
        self.assertEqual(disagreement, [0, 0])
        np.testing.assert_array_equal(tracks[1], signal[prefix : prefix + count])

    def test_both_sustained_projections_still_allow_a_veto_without_running_retries(
        self,
    ):
        np = self.np
        signal = np.full(iso.LONG_CONTEXT + iso.LONG_WINDOW, 0.1, np.float32)
        calls = []

        def split(x, *, tails=None):
            calls.append(len(x))
            return np.stack([x, x]), []

        def veto(current, tracks, views, tails, retry):
            self.assertEqual(len(views), 1)
            self.assertTrue(callable(retry))
            return np.stack([tracks[0], tracks[1] * 0])

        tracks, disputed = iso.resolve(
            split, signal, iso.LONG_CONTEXT, iso.LONG_WINDOW, refine=veto
        )
        self.assertIsNone(disputed)
        self.assertEqual(calls, [len(signal)])
        self.assertTrue(tracks[0].any())
        self.assertFalse(tracks[1].any())

    def test_overlap_retries_are_lazy_aligned_and_bounded_to_two_histories(self):
        np = self.np
        prefix = iso.LONG_CONTEXT - 17
        count = iso.LONG_WINDOW + 73
        signal = np.linspace(0.05, 0.15, prefix + count + 215, dtype=np.float32)
        calls = []

        def split(x, *, tails=None):
            calls.append(len(x))
            assert tails is not None
            tails[:] = np.stack([x * 0, x])
            return np.stack([x, x]), []

        def complete(current, tracks, views, tails, retry):
            self.assertEqual(len(calls), 1)
            self.assertEqual(len(views), 1)
            self.assertIs(retry(), retry(short=False))
            self.assertIs(retry(short=True), retry(short=True))
            for alternative, endings in (retry(), retry(short=True)):
                np.testing.assert_array_equal(alternative, tracks)
                np.testing.assert_array_equal(
                    endings[1], signal[prefix : prefix + count]
                )
            return tracks

        result, disputed = iso.resolve(split, signal, prefix, count, refine=complete)
        self.assertIsNone(disputed)
        self.assertEqual(len(calls), 3)
        self.assertEqual(calls[1] - calls[2], iso.RATE // 2)
        np.testing.assert_array_equal(result[0], signal[prefix : prefix + count])

    def test_malformed_refinement_does_not_emit_audio(self):
        np = self.np
        for invalid in (np.zeros((2, 31)), np.full((2, 32), np.inf)):
            worker = iso.Utterances(
                lambda x: (np.zeros((2, len(x))), []),
                refine=lambda *args, **kw: invalid,
            )
            with self.assertRaises(ValueError):
                worker.push(b"\x00\x40" * 32, final=True)
