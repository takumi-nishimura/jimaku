"""Bounded utterance-based separation for a private duplex worker pipe."""

from __future__ import annotations

import base64
import json
import os
import sys
from contextlib import redirect_stdout
from dataclasses import dataclass
from functools import cache
from pathlib import Path

if __package__:
    from .separate import (
        FRAME,
        MIN_SIMILARITY,
        RATE,
        SIDES,
        Separator,
        blocks,
        level,
        pcm16,
        read_pcm,
        samples,
    )
else:
    from separate import (
        FRAME,
        MIN_SIMILARITY,
        RATE,
        SIDES,
        Separator,
        blocks,
        level,
        pcm16,
        read_pcm,
        samples,
    )

QUIET = 20
# The separator needs more than a single silent pause to distinguish
# anonymous slots. This is past audio only and is never emitted twice.
CONTEXT = 2 * RATE
LONG_CONTEXT = 5 * RATE
LONG_WINDOW = 2 * RATE
LIMIT = 8 * RATE
PACKET = 4 * FRAME
BRIEF = 75  # 1.5 seconds on the same frame grid as ReplyRouting.


def aligned(context: bytes, data: bytes, *, ended: bool):
    """Align the first 20 ms energy crossing independently of callback phase."""
    import numpy as np

    # A long segment can contain simultaneous speech. Give the separator
    # more past speaker context while keeping short replies inexpensive.
    history = LONG_CONTEXT if len(data) // 2 >= LONG_WINDOW else CONTEXT
    prior = samples(context)[-history:]
    current = samples(data)
    signal = np.concatenate((np.pad(prior, (history - len(prior), 0)), current))
    power = signal[history - FRAME :] ** 2
    total = np.cumsum(np.concatenate(([0.0], power)), dtype=np.float64)
    onsets = np.flatnonzero(total[FRAME:] - total[:-FRAME] > FRAME * 0.002**2)
    onset = min(int(onsets[0]), FRAME) if onsets.size else 0
    prefix = history - onset
    signal = signal[onset:]
    if ended and onsets.size:
        # Normalize the last, silent frame too. Never drop captured samples.
        length = prefix + int(onsets[-1]) + (QUIET + 1) * FRAME
        length = ((length + FRAME - 1) // FRAME) * FRAME
        signal = np.pad(signal, (0, max(0, length - len(signal))))
    return signal, prefix


@dataclass(frozen=True)
class ReplyCandidate:
    """The only state retained beyond a single separation call."""

    start: int
    end: int
    side: int

    @property
    def brief(self):
        return self.end - self.start <= BRIEF * FRAME


class ReplyReview:
    """Check the preceding utterance again inside the new separation window."""

    def __init__(self, *, compare_previous=False):
        self.compare_previous = compare_previous
        self.continuity = None
        self.history = None
        self.past = None
        self.evidence = None

    @staticmethod
    def matching_side(matches, boundary):
        """Compare two regions identified separately in one short-window pass."""
        if len(matches) != 2:
            return None
        before, after = sorted(matches, key=lambda m: m[0])
        a, b, side, projected, raw = before
        c, d, other, next_projected, next_raw = after
        # The separator's grid can precede the current onset by one frame.
        if (
            side != other
            or b > boundary
            or c < boundary - FRAME
            or min(b - a, d - max(c, boundary)) < 25 * FRAME
            or not projected @ next_projected >= MIN_SIMILARITY
            or not raw @ next_raw >= MIN_SIMILARITY
        ):
            return None
        return side

    @staticmethod
    def exclusive(audio, tracks, side):
        """Require a near-identity projection, with the other side silent."""
        import numpy as np

        if tracks[1 - side].any():
            return False
        energy = np.sum(audio**2)
        return energy > 0 and np.sum((audio - tracks[side]) ** 2) <= 0.05**2 * energy

    def candidate(self, start, audio, tracks, views):
        """Neither recovery, a single separator view nor turn order establishes identity."""
        import numpy as np

        if self.evidence is None:
            return None
        active = level(blocks(audio)) > 0.002
        hits = np.flatnonzero(active)
        # Match the minimum evidence required by Matcher.identify.
        if hits.size < 25:
            return None
        if hits[-1] - hits[0] >= BRIEF and hits.size < BRIEF:
            return None
        side = int(tracks[1].any())
        if not self.exclusive(audio, tracks, side):
            return None
        # A projection can be quieter with a shorter history. Require the
        # same side on the active frames, not identical gain on every retry.
        for view in views:
            if (
                view[1 - side].any()
                or (level(blocks(view[side]))[active] > 0.002).mean() < 0.9
            ):
                return None
        scores = self.evidence[:, np.repeat(active, 2)[: self.evidence.shape[1]]]
        competing = scores[:, :, [1 - side, 2]].max(axis=2)
        clear = (scores[:, :, side] > 0.9) & (competing < 0.1)
        if competing.max() >= 0.5 or clear.all(axis=0).mean() < 0.9:
            return None
        return ReplyCandidate(
            start + int(hits[0]) * FRAME, start + (int(hits[-1]) + 1) * FRAME, side
        )

    def link(self, previous, current, start):
        """Verify the preceding span on the current pass, accounting for the onset shift."""
        if (
            previous is None
            or current is None
            or current.side != previous.side
            or previous.brief == current.brief
            or not QUIET * FRAME <= current.start - previous.end <= CONTEXT
            or self.history is None
            or self.past is None
        ):
            return None
        offset = len(self.past) - start
        a, b = previous.start + offset, previous.end + offset
        if current.brief:
            # Only a tail of the earlier long turn fits in the two-second
            # history. Neither adjacency nor a single merged match is enough.
            a = max(0, a)
            if self.continuity != current.side or b - a < 25 * FRAME:
                return None
        if (
            a < 0
            or b > len(self.past)
            or not self.exclusive(self.past[a:b], self.history[:, a:b], current.side)
        ):
            return None
        reply, anchor = (current, previous) if current.brief else (previous, current)
        return dict(
            start=reply.start,
            end=reply.end,
            side=SIDES[current.side],
            anchorStart=anchor.start,
            anchorEnd=anchor.end,
        )


def resolve(separate, signal, prefix, count, *, refine=None, review=None):
    """Recheck disputed assignments and offer two lazy, aligned boundary retries."""
    import numpy as np

    tails = []

    def view(skip, padding=0, *, endings=tails):
        first = prefix - skip
        source = signal[skip:]
        if padding:
            source = np.pad(source, (0, padding))
        if refine is not None and count >= LONG_WINDOW:
            candidate = np.zeros((2, len(source)), dtype=np.float32)
            result, _ = separate(source, tails=candidate)
            endings.append(candidate[:, first : first + count])
        elif review is not None and review.compare_previous:
            # Keep the embeddings local to this call. Only the agreed side
            # survives, and no extra embedding or separation is requested.
            matches = []
            result, _ = separate(source, on_match=lambda *m: matches.append(m))
            review.continuity = review.matching_side(matches, first)
        else:
            result, _ = separate(source)
        if (
            result.shape != (2, len(signal) - skip + padding)
            or not np.isfinite(result).all()
        ):
            raise ValueError("bad output")
        if review is not None and skip == 0:
            # The primary pass already saw both utterances. Do not run it again.
            review.history = result[:, :first]
            review.past = signal[:first]
        return result[:, first : first + count]

    def finish(tracks, views, disputed=None):
        if refine is not None:
            # Change only the boundary condition. No future samples are read.
            @cache
            def alternative(short):
                extra = []
                history = RATE // 2 if short else RATE
                verified = view(LONG_CONTEXT - history, QUIET * FRAME, endings=extra)
                return verified, extra[0]

            def retry(short=False):
                return alternative(short)

            tracks = refine(
                signal[prefix : prefix + count],
                tracks,
                views,
                tails,
                retry if count >= LONG_WINDOW else None,
            )
        return tracks, disputed

    primary = view(0)
    if count < LONG_WINDOW:
        return finish(primary, [primary])
    # Short histories can lose the onset of an overlapping turn. Use the
    # original split when both enrolled speakers have sustained evidence in
    # this window, excluding any speech carried over from earlier windows.
    if all(np.count_nonzero(level(blocks(track)) > 0.002) >= 25 for track in primary):
        return finish(primary, [primary])
    # All estimates are projections of the same input timeline. A reply
    # attributed to a speaker by only one history cannot survive the median.
    estimates = [primary, view(LONG_CONTEXT - RATE), view(LONG_CONTEXT - RATE // 2)]
    disputed = []
    for side in range(2):
        active = np.stack([level(blocks(part[side])) > 0.002 for part in estimates])
        different = active.any(axis=0) & ~active.all(axis=0)
        # Count the real samples of the last frame, excluding zero padding.
        disputed.append(int(np.repeat(different, FRAME)[:count].sum()))
    return finish(np.median(np.stack(estimates), axis=0), estimates, disputed)


class Utterances:
    """Commit each input sample once and bound latency during continuous speech."""

    def __init__(
        self, separate, *, refine=None, residual_replies=False, resolve_replies=False
    ):
        self.separate = separate
        self.refine = refine
        self.residual_replies = residual_replies
        self.resolve_replies = resolve_replies
        self.previous = None
        self.continuing = False
        self.context = b""
        self.pending = bytearray()
        self.scanned = 0
        self.quiet = 0
        self.start = 0

    def push(self, audio: bytes, final=False):
        if len(audio) % 2 or len(audio) > PACKET * 2:
            raise ValueError("bad chunk")
        import numpy as np

        self.pending.extend(audio)
        start = self.start
        output = bytearray()
        held = []
        checks = []
        adjustments = []
        three_way = []
        residuals = []
        links = []
        windows = forced = 0

        def commit(count, speech, *, ended=False):
            nonlocal windows
            data = bytes(self.pending[: count * 2])
            del self.pending[: count * 2]
            self.scanned = 0
            self.quiet = 0
            review = None
            brief = count <= (BRIEF + QUIET) * FRAME
            if (
                self.resolve_replies
                and speech
                and ended
                and not self.continuing
                and (brief or count >= LONG_WINDOW)
            ):
                review = ReplyReview(
                    compare_previous=(
                        brief and self.previous is not None and not self.previous.brief
                    )
                )
            self.continuing = speech and not ended
            if speech:
                previous, self.previous = self.previous, None
                signal, prefix = aligned(self.context, data, ended=ended)

                def refine(current, tracks, views, tails, retry):
                    if self.refine is None:
                        return tracks
                    overlaps = []
                    spans = []
                    updated = self.refine(
                        current,
                        tracks,
                        views,
                        tails,
                        retry,
                        overlaps=overlaps,
                        **({"residuals": spans} if self.residual_replies else {}),
                        **({"review": review} if review is not None else {}),
                    )
                    if len(spans) > 1:
                        raise ValueError("multiple residual replies")
                    for first, stop in spans:
                        if not (
                            0 <= first < stop <= count
                            and 6 * FRAME <= stop - first <= 75 * FRAME
                        ):
                            raise ValueError("bad residual reply interval")
                        residuals.append(
                            dict(start=self.start + first, end=self.start + stop)
                        )
                    overlap_end = 0
                    for first, stop in overlaps:
                        if not overlap_end <= first < stop <= count:
                            raise ValueError("bad overlap interval")
                        three_way.append(
                            dict(start=self.start + first, end=self.start + stop)
                        )
                        overlap_end = stop
                    if (
                        updated.shape != tracks.shape
                        or not np.isfinite(updated).all()
                        or updated[:, current == 0].any()
                    ):
                        raise ValueError("bad refinement")
                    if review is not None and not spans and not overlaps:
                        candidate = review.candidate(
                            self.start, current, updated, views
                        )
                        link = review.link(previous, candidate, self.start)
                        if link:
                            links.append(link)
                        # A long anchor may support both neighbors. An already
                        # labeled reply must never be offered a second time.
                        if candidate and not (link and candidate.brief):
                            self.previous = candidate
                    if updated is not tracks:
                        before = pcm16(tracks)
                        changed = (pcm16(updated) != before).sum(axis=1)
                        if changed.any():
                            # Tag an entirely new assignment separately from
                            # attenuation or an extension to a prior match.
                            recovered = {
                                key: True
                                for i, key in enumerate(
                                    ("localRecovered", "peerRecovered")
                                )
                                if changed[i] and not before[i].any()
                            }
                            adjustments.append(
                                dict(
                                    start=self.start,
                                    end=self.start + count,
                                    local=int(changed[0]),
                                    peer=int(changed[1]),
                                    **recovered,
                                )
                            )
                    return updated

                result, disputed = resolve(
                    self.separate,
                    signal,
                    prefix,
                    count,
                    refine=refine if self.refine is not None else None,
                    review=review,
                )
                if disputed is not None:
                    checks.append(
                        dict(
                            start=self.start,
                            end=self.start + count,
                            local=disputed[0],
                            peer=disputed[1],
                        )
                    )
                tracks = pcm16(result)
                output.extend(tracks.T.tobytes())
                windows += 1
                # Report intervals with activity in the mixture but no assignment.
                block = np.pad(samples(data), (0, -count % FRAME)).reshape(-1, FRAME)
                activity = np.mean(block**2, axis=1) > 0.002**2
                for i in np.flatnonzero(activity):
                    first, end = int(i) * FRAME, min((int(i) + 1) * FRAME, count)
                    if not tracks[:, first:end].any():
                        if held and held[-1][1] == self.start + first:
                            held[-1][1] = self.start + end
                        else:
                            held.append([self.start + first, self.start + end])
            else:
                output.extend(bytes(count * 4))
            self.context = (self.context + data)[-LONG_CONTEXT * 2 :]
            self.start += count
            if self.previous and self.start - self.previous.end > CONTEXT:
                self.previous = None

        while len(self.pending) >= (self.scanned + FRAME) * 2:
            frame = samples(self.pending[2 * self.scanned : 2 * (self.scanned + FRAME)])
            self.scanned += FRAME
            if np.mean(frame**2) > 0.002**2:
                self.quiet = QUIET
            elif self.quiet:
                self.quiet -= 1
            if not self.quiet or self.scanned == LIMIT:
                forced += int(self.quiet > 0)
                commit(self.scanned, self.scanned > FRAME, ended=not self.quiet)
        if final and self.pending:
            speech = self.quiet > 0 or np.mean(samples(self.pending) ** 2) > 0.002**2
            commit(len(self.pending) // 2, speech)
        # Announce a newly retained reply once, never its tentative identity.
        # A preceding-turn match already carries the interval in replyLinks.
        review = {}
        if self.resolve_replies:
            review["replyLinks"] = links
            pending = self.previous
            if pending and pending.brief and pending.start >= start:
                review["pendingReply"] = dict(start=pending.start, end=pending.end)
        return dict(
            start=start,
            count=self.start - start,
            pcm=base64.b64encode(output).decode("ascii"),
            held=held,
            checks=checks,
            windows=windows,
            forced=forced,
            **({"residualReplies": residuals} if self.residual_replies else {}),
            **review,
            **(
                {"adjustments": adjustments, "threeWayOverlap": three_way}
                if self.refine is not None
                else {}
            ),
        )


def load(config):
    state = Path(os.environ["JIMAKU_STATE"]).resolve()
    models = state / "models"
    local = None
    if config.get("localProfile"):
        if __package__:
            from .voice_profile import load_profile
        else:
            from voice_profile import load_profile

        local = load_profile(state)
        refs = [read_pcm(Path(config["peer"]), 30)]
    else:
        refs = [read_pcm(Path(config[key]), 30) for key in ("local", "peer")]
        if refs[0] == refs[1]:
            raise ValueError("duplicate references")
    references = [samples(raw) for raw in refs]
    model = Separator(models, references, local_profile=local)
    # Initialize the MLX kernels before starting a bounded live audio queue.
    import numpy as np

    warmup = np.random.default_rng(0).normal(0, 0.01, RATE).astype(np.float32)
    model.run(warmup)
    if config.get("speakerContext"):
        if __package__:
            from .speaker_context import load_context
        else:
            from speaker_context import load_context

        context = load_context(models, model.matcher, references)
        context.observe(warmup)
        return Utterances(
            model.run,
            refine=context.refine,
            residual_replies=config.get("residualReplies", False),
            resolve_replies=config.get("resolveReplies", False),
        )
    return Utterances(model.run)


def serve(stream, emit, initialize=load):
    def read():
        line = stream.readline(16385)
        if not line:
            raise EOFError
        if len(line) > 16384 or not line.endswith(b"\n"):
            raise ValueError("bad command")
        return json.loads(line)

    config = read()
    if config.get("type") != "configure":
        raise ValueError("missing configuration")
    enabled = config.get("speakerContext", False)
    if not isinstance(enabled, bool):
        raise ValueError("invalid speaker context option")
    profile = config.get("localProfile", False)
    if not isinstance(profile, bool) or (
        profile and (enabled or "local" in config or not config.get("peer"))
    ):
        raise ValueError("invalid profile request")
    residuals = config.get("residualReplies", False)
    if not isinstance(residuals, bool) or (residuals and not enabled):
        raise ValueError("invalid residual reply option")
    resolve_replies = config.get("resolveReplies", False)
    if not isinstance(resolve_replies, bool) or (resolve_replies and not residuals):
        raise ValueError("invalid delayed attribution option")
    processor = initialize(config)
    if enabled != (processor.refine is not None):
        raise ValueError("speaker context unavailable")
    if processor.residual_replies != residuals:
        raise ValueError("residual replies unavailable")
    if processor.resolve_replies != resolve_replies:
        raise ValueError("delayed attribution unavailable")
    version = (
        10
        if profile
        else 9
        if resolve_replies
        else 6
        if residuals
        else 5
        if enabled
        else 2
    )
    emit(dict(type="ready", version=version, rate=RATE))
    seq = 0
    while True:
        message = read()
        kind = message.get("type")
        if message.get("seq") != seq or kind not in ("pcm", "finish"):
            raise ValueError("unexpected sequence")
        final = kind == "finish"
        data = base64.b64decode(message["pcm"], validate=True)
        if bool(data) == final:
            raise ValueError("invalid payload")
        result = processor.push(data, final=final)
        emit(dict(type="end" if final else "audio", seq=seq, **result))
        if final:
            return
        seq += 1


def main():
    output = sys.stdout

    def emit(item):
        print(json.dumps(item, separators=(",", ":")), file=output, flush=True)

    os.environ.update(HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1")
    with redirect_stdout(sys.stderr):
        try:
            serve(sys.stdin.buffer, emit)
        except (EOFError, BrokenPipeError):
            return
        except Exception:
            # Do not disclose reference paths, private audio or model exceptions.
            emit(dict(type="error"))
            raise SystemExit(1) from None


if __name__ == "__main__":
    main()
