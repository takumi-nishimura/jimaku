"""Use two enrolled references to check activity in the current mixture only."""

from __future__ import annotations

from functools import cache, partial
from pathlib import Path

if __package__:
    from .separate import FRAME, RATE, blocks, decide, level, project, regions
    from .setup_speakers import verify
else:
    from separate import FRAME, RATE, blocks, decide, level, project, regions
    from setup_speakers import verify

HOP = FRAME // 2
WIDTH = 1024


def analysis_frames(audio):
    import numpy as np

    return np.lib.stride_tricks.sliding_window_view(np.pad(audio, WIDTH // 2), WIDTH)[
        ::HOP
    ]


def spectral_detail(audio):
    """Compare local spectral peaks at 10 ms intervals, independently of gain."""
    import numpy as np

    frames = analysis_frames(audio)
    energy = np.mean(frames**2, axis=1)
    kept = np.flatnonzero(energy > max(0.004**2, 0.005 * energy.max()))
    if not len(kept):
        return kept, np.empty((0, 64))
    spectrum = np.abs(np.fft.rfft(frames[kept] * np.hanning(WIDTH)))[:, :-1]
    bands = spectrum.reshape(len(kept), 64, 8).mean(axis=2)
    log = np.log10(np.maximum(bands / bands.max(axis=1, keepdims=True), 0.001))
    # Remove the broad envelope so an overall tilt is not a match.
    padded = np.pad(log, ((0, 0), (3, 3)), mode="edge")
    detail = log - np.lib.stride_tricks.sliding_window_view(padded, 7, axis=1).mean(-1)
    return kept, detail / np.maximum(
        np.linalg.norm(detail, axis=1, keepdims=True), 1e-12
    )


def voiced_periods(audio, times):
    """Return reliable periods in samples. Silent or aperiodic audio casts no vote."""
    import numpy as np

    # Normalize each autocorrelation lag by the energy of its two overlapping
    # segments, so weak syllables and reference level changes are comparable.
    frames = analysis_frames(audio)[times].astype(np.float64)
    frames -= frames.mean(axis=1, keepdims=True)
    low, high = RATE // 500, RATE // 50
    power = np.abs(np.fft.rfft(frames, n=2 * WIDTH)) ** 2
    corr = np.fft.irfft(power)[:, : high + 2]
    sums = np.cumsum(np.pad(frames**2, ((0, 0), (1, 0))), axis=1)
    energy = sums[:, [-1]] - sums[:, : high + 2] + sums[:, -1 : -high - 3 : -1]
    score = 2 * corr / np.maximum(energy, 1e-12)
    # Prefer the first strong local peak over an integer multiple.
    center = score[:, 1:-1]
    peaks = (center > score[:, :-2]) & (center >= score[:, 2:])
    candidates = np.where(peaks, center, -1)[:, low - 1 :]
    best = candidates.max(axis=1)
    period = (candidates >= 0.92 * best[:, None]).argmax(axis=1) + low
    return period[best > 0.58]


def pitch_agrees(enrollment, periods, weak_match):
    """Check the middle and upper register without relying on a single peak."""
    import numpy as np

    low, first, center, third, high, top = enrollment
    median, upper = np.percentile(RATE / periods, (50, 90))
    semitone = 2 ** (1 / 12)
    if weak_match and not low / semitone <= median <= high * semitone:
        return False
    # A flat enrollment cannot establish how far the speaker's pitch moves.
    if third < first * semitone:
        return True
    # Low estimates can be subharmonics. Compare the upper register and
    # require a shift in the same direction in the median. Allow two
    # semitones at 500 ms of periodic frames, more for very short replies
    # and at least one even on a long passage. This is a heuristic.
    seconds = len(periods) * HOP / RATE
    allowance = semitone ** max(1.0, 2 * (0.5 / seconds) ** 0.5)
    return not (
        (median < center and upper < third / allowance)
        or (median > center and upper > top * allowance)
    )


class VoiceProfile:
    """Veto an attribution. A spectral match alone never accepts speech."""

    def __init__(self, reference):
        import numpy as np

        times, self.bank = spectral_detail(reference)
        self.minimum = float("inf")
        self.pitch_range = None
        if len(self.bank) < 16:
            return
        scores = self.bank @ self.bank.T
        # Exclude near-duplicates in overlapping analysis frames. References
        # with highly repeatable detail need a closer match from a reply.
        scores[np.abs(times[:, None] - times) < 10] = -1
        lower, self.typical, peak = np.percentile(scores.max(axis=1), (25, 50, 90))
        self.minimum = max(0.7, (0.65 + peak) / 2)
        self.lower = min(lower, self.minimum)
        periods = voiced_periods(reference, times)
        if len(periods) >= max(32, len(times) / 4):
            self.pitch_range = np.percentile(RATE / periods, (10, 25, 50, 75, 90, 95))

    def accepts(self, audio, *, low_ending=False):
        import numpy as np

        times, frames = spectral_detail(audio)
        if len(frames) < 8 or not np.isfinite(self.minimum):
            return False
        nearest = (frames @ self.bank.T).max(axis=1)
        if np.percentile(nearest, 90) < self.minimum:
            return False
        if low_ending:
            # A final phrase can sit entirely in the lower register. It
            # still needs strong spectral support and enough voiced frames.
            if self.pitch_range is None or np.median(nearest) < self.lower:
                return False
            periods = voiced_periods(audio, times)
            if len(periods) < max(8, len(times) / 4):
                return False
            median, high = np.percentile(RATE / periods, (50, 90))
            return self.pitch_range[0] <= median <= high <= self.pitch_range[2]
        if self.pitch_range is not None:
            # Intonation can change the register of a whole question. Once
            # 800 ms of active frames match as well as the reference itself,
            # do not let pitch alone delete the sentence. A detached response
            # is checked separately below, without the sentence's support.
            typical = np.median(nearest)
            sustained = len(times) * HOP >= 40 * FRAME
            if sustained and typical >= self.typical:
                return True
            periods = voiced_periods(audio, times)
            if len(periods) >= max(8, len(times) / 4):
                # Local peaks in a short response are less informative than
                # the spectrum across a longer passage.
                threshold = self.lower if sustained else self.typical
                return pitch_agrees(self.pitch_range, periods, typical < threshold)
        return True

    def withheld(self, track, *, confirm=None):
        """Check each assignment and a short response attached after a pause."""
        import numpy as np

        active = np.flatnonzero(level(blocks(track)) > 0.002)
        if not len(active):
            return None
        if not self.accepts(track) and not (
            len(active) >= 25 and confirm is not None and confirm()
        ):
            return slice(None)
        if len(active) > 40:
            pauses = np.flatnonzero(np.diff(active) > 4)
            if not len(pauses):
                return None
            last = int(pauses[-1])
            if last < 24 or not 8 <= len(active) - last - 1 <= 40:
                return None
            start = int(active[last + 1]) * FRAME
            if not self.accepts(track[start:]):
                return slice(start, None)
        return None


class ReplyProfile:
    """Check short speech against short excerpts from the same enrollment."""

    EXCERPT_FRAMES = 20

    def __init__(self, audio, vector):
        import numpy as np

        frames = blocks(audio)
        voiced = frames[level(frames) > 0.003]
        if len(voiced) < 75:
            raise ValueError("Insufficient reference speech")
        self.vector = vector
        # Cover the whole reference with twelve 400 ms excerpts. Compare
        # each one with non-neighbors to avoid counting a shifted copy.
        starts = np.linspace(0, len(voiced) - self.EXCERPT_FRAMES, 12).astype(int)
        self.bank = np.stack(
            [
                self.embed(voiced[i : i + self.EXCERPT_FRAMES].reshape(-1))
                for i in starts
            ]
        )
        cross = self.bank @ self.bank.T
        support = [
            np.percentile(row[np.abs(np.arange(12) - i) >= 3], 80)
            for i, row in enumerate(cross)
        ]
        # Use a lower quartile of the within-speaker scores and allow for
        # degradation in the separated reply. This is a veto, not a match.
        self.minimum = max(0.0, float(sorted(support)[2]) - 0.15)

    @staticmethod
    def segment(audio, *, by_sample):
        """Normalize the encoder input without changing the separated signal."""
        import numpy as np

        normalized = audio * (0.95 / np.max(np.abs(audio)))
        if by_sample:
            first, last = np.flatnonzero(np.abs(normalized) > 0.01)[[0, -1]]
            clip = normalized[first : last + 1]
        else:
            active = np.flatnonzero(level(blocks(normalized)) > 0.01)
            clip = normalized[active[0] * FRAME : (active[-1] + 1) * FRAME]
        return clip * min(0.1 / np.sqrt(np.mean(clip**2)), 1.0)

    def embed(self, audio):
        import numpy as np

        return self.vector(np.pad(self.segment(audio, by_sample=False), RATE // 10))

    def supports(self, vector, other):
        """Check a single embedding against an enrollment and its competitor."""
        import numpy as np

        scores = self.bank @ vector
        if not np.percentile(scores, 80) > self.minimum:
            return False
        return other is None or bool(np.median(scores) > np.median(other.bank @ vector))

    def aligned(self, audio):
        """Compare the same sound at four offsets of a 10 ms encoder hop."""
        import numpy as np

        # A frame-aligned crop can change its vote when capture starts a
        # few samples later. Anchor on the sound itself, then cover one
        # ECAPA hop in quarter steps. Move padding, never speech samples.
        segment = self.segment(audio, by_sample=True)
        pad = RATE // 10
        hop = RATE // 100
        for shift in range(0, hop, hop // 4):
            shifted = np.pad(segment, (pad + shift, pad - shift))
            yield self.vector(shifted)

    def challenged(self, audio, other):
        """A short sample needs a consistent preference for the other voice."""
        import numpy as np

        votes = sum(
            np.median(other.bank @ v) > np.median(self.bank @ v)
            for v in self.aligned(audio)
        )
        return bool(votes > 2)

    def accepts(self, audio, *, other=None):
        if not audio.any() or not self.supports(self.embed(audio), other):
            return False
        return other is None or all(
            self.supports(v, other) for v in self.aligned(audio)
        )


def reference(audio):
    """Bound reference work and drop long silences before building the prefix."""
    import numpy as np

    frames = blocks(audio)
    voiced = np.flatnonzero(level(frames) > 0.003)
    if voiced.size < 75:
        raise ValueError("Insufficient reference speech")
    # Preserve short pauses. Never spend the whole prefix on leading silence.
    if voiced[-1] - voiced[0] < 250:
        trimmed = audio[int(voiced[0]) * FRAME : (int(voiced[-1]) + 1) * FRAME]
    else:
        trimmed = frames[voiced[:250]].reshape(-1)
    return np.pad(trimmed, (0, -len(trimmed) % HOP))


def prefix(first, second):
    """Include brief simultaneous speech, but map slots on the solo portions."""
    import numpy as np

    pad = np.zeros(RATE // 2, np.float32)
    overlap = min(len(first) // (3 * HOP), len(second) // (3 * HOP), 100) * HOP
    signal = np.concatenate(
        (
            pad,
            first[:-overlap],
            first[-overlap:] + second[:overlap],
            second[overlap:],
            pad,
        )
    )
    boundary = len(pad) + len(first)
    solo = (
        slice(len(pad) // HOP, (boundary - overlap) // HOP),
        slice(boundary // HOP, (len(signal) - len(pad)) // HOP),
    )
    return signal, solo


def activity(predict, context, audio):
    """Return per-hop scores for the enrolled pair and the strongest other slot."""
    import numpy as np

    lead, anchors = context
    signal = np.concatenate((lead, audio, np.zeros(RATE // 2, np.float32)))
    values = predict(signal)
    start = len(lead) // HOP
    end = start + (len(audio) + HOP - 1) // HOP
    if (
        values.ndim != 2
        or values.shape[1] < 3
        or len(values) < end
        or not np.isfinite(values).all()
        or values.min() < 0
        or values.max() > 1
    ):
        raise ValueError("Invalid diarization output")
    slots = []
    for region in anchors:
        strength = values[region].mean(axis=0)
        runner, best = np.argsort(strength)[-2:]
        if (
            strength[best] < 0.7
            or strength[best] - strength[runner] < 0.4
            or best in slots
        ):
            return None
        slots.append(best)
    current = values[start:end]
    unknown = np.delete(current, slots, axis=1).max(axis=1)
    return np.column_stack((current[:, slots], unknown))


def three_way_overlap(evidence, length):
    """Locate sustained agreement that both participants and another voice overlap."""
    import numpy as np

    if evidence is None:
        return []
    together = evidence.min(axis=(0, 2)) > 0.65
    edges = np.flatnonzero(np.diff(np.r_[False, together, False]))
    result = []
    for start, stop in edges.reshape(-1, 2):
        first = int(start) * HOP
        last = min(int(stop) * HOP, length)
        if last - first >= 8 * FRAME:
            result.append((first, last))
    return result


def residual_reply(audio, tracks, evidence):
    """Find one short second voice without assigning its residual to a speaker."""
    import numpy as np

    if evidence is None:
        return None
    live = [i for i, track in enumerate(tracks) if track.any()]
    if len(live) != 1:
        return None
    side = live[0]
    speech = np.flatnonzero(level(blocks(tracks[side])) > 0.002)
    if not speech.size or speech[-1] - speech[0] < 75:
        return None

    # Both reference orderings must hear someone else. They need not agree
    # whether that person is the other participant or a third voice.
    challenge = evidence[:, :, [1 - side, 2]].max(axis=2).min(axis=0)
    starts = np.arange(0, len(challenge), 2)
    other = np.maximum.reduceat(challenge, starts)
    current = np.maximum.reduceat(evidence[:, :, side].max(axis=0), starts)
    residual = level(blocks(audio - tracks[side]))
    signal = level(blocks(audio))
    active = (
        (other >= 0.5)
        & (signal > 0.002)
        & (residual > 0.002)
        & (residual > 0.5 * signal)
    )
    hits = np.flatnonzero(active)
    if len(hits) < 6 or hits[-1] - hits[0] >= 75 or other[active].mean() < 0.8:
        return None
    # Never infer the reply from a clipped word ending alone. Require 120 ms
    # of independent speech after the long projection, and only one utterance.
    alone = hits[(hits > speech[-1]) & (current[hits] < 0.2)]
    duration = np.minimum(FRAME, len(audio) - alone * FRAME).sum()
    if duration < 6 * FRAME or np.diff(hits).max() > 6:
        return None
    end = min(len(audio), (int(hits[-1]) + 1) * FRAME)
    return int(hits[0]) * FRAME, end


def weak_ending(audio, side, track, views, tails, certain, result):
    """Restore a quiet ending only where two projections support it."""
    import numpy as np

    end = int(np.flatnonzero(track)[-1]) + 1
    stop = min(end + RATE // 4, len(track))
    if end >= stop or not certain[end - 1]:
        return
    # A prior turn in the history never qualifies a projection for this one.
    section = slice(end, stop)
    candidates = []
    for view, tail in zip(views, tails, strict=True):
        assigned = np.flatnonzero(view[side])
        candidate = view[side, section].copy()
        if assigned.size:
            offset = max(0, int(assigned[-1]) + 1 - end)
            candidate[offset:] = tail[side, section][offset:]
        candidates.append(candidate)
    estimates = [blocks(part) for part in candidates]
    rms = np.stack([level(frames) for frames in estimates])
    mixture = level(blocks(audio[section]))
    # A quiet fricative can dominate the mix immediately before a reply.
    # Require weak absolute energy and a large sample-to-sample difference.
    change = np.stack([level(np.diff(frames, axis=1)) for frames in estimates])
    # The final 10 ms of a 250 ms tail is half a frame. Padding must not
    # lower the absolute energy used to qualify it as a quiet ending.
    absolute = rms.copy()
    if remaining := (stop - end) % FRAME:
        absolute[:, -1] *= np.sqrt(FRAME / remaining)
    fricative = (absolute < 0.015) & (change > 1.5 * rms)
    quiet = (rms > 0.001) & ((rms < 0.5 * mixture) | fricative)
    agreed = np.repeat(quiet.sum(axis=0) >= 2, FRAME)[: stop - end]
    use = agreed & np.logical_and.accumulate(certain[section])
    result[section][use] = np.median(candidates, axis=0)[use]


def complete_ending(audio, result, evidence, side, stop, retry):
    """Continue a reverified opening only with projections of the same speaker."""
    import numpy as np

    end = min(stop + RATE // 4, len(audio))
    if stop >= end:
        return
    support = evidence[:, :, side].min(axis=0) > 0.9
    allowed = np.logical_and.accumulate(np.repeat(support, HOP)[stop:end])
    if not allowed.any():
        return
    verified, endings = retry()
    # A view must match the current utterance, not just the past context.
    if np.count_nonzero(level(blocks(verified[side, :stop])) > 0.002) < 25:
        return
    section = slice(stop, end)
    samples = verified[side, section]
    use = allowed & (samples != 0)
    result[section][use] = samples[use]
    # Do not copy the mixture beyond the solo boundary. A weak projection
    # needs a second assignment with a different amount of past context.
    tail = endings[side]
    power = level(blocks(tail))
    weak = (power > 0.001) & (power < 0.5 * level(blocks(audio)))
    eligible = allowed & (samples == 0) & np.repeat(weak, FRAME)[section]
    if not eligible.any():
        return
    alternate, extra = retry(short=True)
    if np.count_nonzero(level(blocks(alternate[side, :stop])) > 0.002) < 25:
        return
    confirmed = level(blocks(alternate[side] + extra[side])) > 0.001
    use = eligible & np.repeat(confirmed, FRAME)[section]
    result[section][use] = tail[section][use]


def damp_intrusion(audio, tracks, evidence, original=None):
    """Require less evidence to filter a restored ending than an existing voice."""
    import numpy as np

    present = [i for i in range(2) if tracks[i].any()]
    if len(present) != 1:
        return tracks
    side = present[0]
    outside = evidence[:, :, 2].min(axis=0)
    partner = evidence[:, :, 1 - side].max(axis=0)
    track = tracks[side]
    if outside.max() >= 0.5:
        # The activity estimate can lag the acoustic onset by a few frames.
        upcoming = np.lib.stride_tricks.sliding_window_view(np.pad(outside, (0, 6)), 7)
        affected = (upcoming.max(axis=1) > 0.1) & (partner < 0.2)
        use = np.repeat(affected, HOP)[: len(audio)]
    else:
        # A tentative fricative can contain a competing onset. Do not
        # modify the assigned speech itself, or a newly recovered opener.
        if original is None or not original[side].any():
            return tracks
        end = int(np.flatnonzero(original[side])[-1]) + 1
        use = np.repeat((outside > 0.3) & (partner < 0.3), HOP)[: len(audio)]
        use[:end] = False
        use[end + RATE // 4 :] = False
    use &= (track != 0) & (audio != 0)
    if not use.any():
        return tracks
    filtered = project(audio, np.stack([track, 1.5 * (audio - track)]))[0]
    result = tracks.copy()
    result[side, use] = filtered[use]
    return result


def reconcile(tracks, views, evidence, *, audio=None, tails=()):
    """Extend only a sustained assignment with another verified projection."""
    import numpy as np

    if len(views) == 1:
        return tracks
    result = tracks.copy()
    for side, track in enumerate(tracks):
        if np.count_nonzero(level(blocks(track)) > 0.002) < 25:
            continue
        estimates = np.stack([view[side] for view in views])
        power = np.stack([level(blocks(estimate)) for estimate in estimates])
        votes = (power > 0.002).sum(axis=0)
        disputed = (votes > 0) & (votes < len(views))
        support = evidence[:, :, side].min(axis=0)
        supported = support >= 0.9
        certain = np.repeat(supported, HOP)[: len(track)]
        other = evidence[:, :, [1 - side, 2]].max(axis=(0, 2))
        # Keeping two existing matches needs less evidence than restoring
        # missing speech. Preserve them when no other voice challenges them.
        unchallenged = (support >= 0.5) & (other < 0.2)
        keep = certain | (
            np.repeat(unchallenged, HOP)[: len(track)]
            & np.repeat(votes >= 2, FRAME)[: len(track)]
        )
        result[side, ~keep & np.repeat(disputed, FRAME)[: len(track)]] = 0
        # Do not bring back a view which follows an intruder past the
        # speaker change, even just before the estimated boundary.
        conflict = (support < 0.4) & (other > 0.5)
        overlap = np.maximum.reduceat(conflict, np.arange(0, len(conflict), 2))
        trusted = np.count_nonzero((power > 0.002) & overlap, axis=1) < 3
        available = np.where(trusted[:, None], power, 0)
        missing = ~blocks(track).any(axis=1) & (available.max(axis=0) > 0.002)
        take = certain & np.repeat(missing & disputed, FRAME)[: len(track)]
        # Only complete an existing turn. A separate voiced interval must
        # pass its own identity check, even in the same processing window.
        edges = np.flatnonzero(np.diff(np.r_[False, certain, False]))
        for start, end in edges.reshape(-1, 2):
            if not track[start:end].any():
                take[start:end] = False
        # One 10 ms activity hop cannot corroborate an internal edit to a
        # 20 ms separation frame. Keep the consensus during such a pause.
        if take.any():
            first, last = np.flatnonzero(track)[[0, -1]]
            runs = np.flatnonzero(np.diff(np.r_[False, take, False]))
            for start, end in runs.reshape(-1, 2):
                if first < start and end <= last and end - start < FRAME:
                    take[start:end] = False
        best = np.repeat(available.argmax(axis=0), FRAME)[: len(track)]
        result[side, take] = estimates[best[take], np.flatnonzero(take)]
        if tails and audio is not None:
            weak_ending(audio, side, track, views, tails, certain, result[side])
    return result


class SpeakerContext:
    """Reference slots are local to each inference, including across input orders."""

    def __init__(self, predict, matcher, references):
        a, b = map(reference, references)
        self.contexts = (prefix(a, b), prefix(b, a))
        self.predict = predict
        self.matcher = matcher
        self.profiles = (VoiceProfile(a), VoiceProfile(b))
        self.replies = tuple(ReplyProfile(x, matcher.vector) for x in (a, b))

    def observe(self, audio):
        import numpy as np

        first = activity(self.predict, self.contexts[0], audio)
        if first is None:
            return None
        second = activity(self.predict, self.contexts[1], audio)
        if second is None:
            return None
        return np.stack((first, second[:, [1, 0, 2]]))

    def matches_solo(self, voiced, side):
        """Require an identified passage and independent support at both ends."""
        if len(voiced) < 25:
            return False
        scores = self.matcher.references @ self.matcher.vector(voiced)
        if decide(scores, len(voiced)) != side:
            return False
        confirmed = False
        for edge in (voiced[:40], voiced[-40:]):
            scores = self.matcher.references @ self.matcher.vector(edge)
            if scores[side] < 0.4 or scores[side] - scores[1 - side] < 0.15:
                return False
            confirmed |= decide(scores, len(edge)) == side
        return confirmed

    @staticmethod
    def pair_span(evidence):
        """Locate one sustained overlap agreed on by both reference orders."""
        import numpy as np

        if evidence is None or evidence[:, :, 2].max() >= 0.2:
            return None
        together = evidence[:, :, :2].min(axis=(0, 2)) > 0.85
        edges = np.flatnonzero(np.diff(np.r_[False, together, False])) * HOP
        spans = [(a, b) for a, b in edges.reshape(-1, 2) if b - a >= RATE // 2]
        return spans[0] if len(spans) == 1 else None

    def missing_edge(self, audio, track, side, evidence, span):
        """Only fill an outside boundary of the same continuously supported turn."""
        import numpy as np

        left, right = span
        right = min(right, len(track))
        support = np.repeat(evidence[:, :, side].min(0) > 0.5, HOP)[: len(track)]
        before = np.flatnonzero(~support[:left])
        after = np.flatnonzero(~support[right:])
        start = int(before[-1] + 1) if before.size else 0
        stop = int(right + after[0]) if after.size else len(track)
        anchors = np.flatnonzero(track)
        if anchors.size:
            first, last = anchors[0], anchors[-1] + 1
            if first < stop and last > start:
                if first - left >= RATE // 2:
                    return slice(start, first)
                if right - last >= RATE // 2:
                    return slice(last, stop)
            return None

        # An empty track needs another identifiable solo passage within the
        # turn. The mixture is used only for verification, never for playback.
        solo = (evidence[:, :, side].min(0) > 0.9) & (
            evidence[:, :, 1 - side].max(0) < 0.1
        )
        isolated = np.where(np.repeat(solo, HOP)[: len(audio)], audio, 0)[start:stop]
        frames = blocks(isolated)
        active = level(frames) > 0.002
        if (
            active.sum() >= 40
            and len(list(regions(active))) == 1
            and self.matches_solo(frames[active], side)
            and self.profiles[side].accepts(isolated)
        ):
            return slice(start, stop)
        return None

    @staticmethod
    def pair_ending(audio, other, part, tail, stop, support):
        """Use the residual only to check an already separated ending."""
        import numpy as np

        start = int(np.flatnonzero(part)[-1]) + 1
        end = min(stop, start + RATE // 4)
        if start >= end:
            return
        section = slice(start, end)
        if not other[section].any() or not (support[section] > 0.9).all():
            return
        estimate = tail[section]
        residual = audio[section] - other[section]
        left, right = np.linalg.norm(estimate), np.linalg.norm(residual)
        if (
            left > 0
            and left / 2 <= right <= 2 * left
            and estimate @ residual >= 0.9 * left * right
        ):
            part[section] = estimate

    def pair_projection(self, audio, tracks, side, region, evidence, retry):
        """Verify alternate projections and keep all previously assigned samples."""
        import numpy as np

        track = tracks[side]
        trials = []
        for short in (False, True):
            verified, tails = retry(short=short)
            proposal = verified[side]
            part = np.zeros_like(track)
            part[region] = proposal[region]
            frames = blocks(part)
            extra = frames[level(frames) > 0.002]
            if len(extra) < 25:
                continue
            frames = blocks(proposal)
            voiced = frames[level(frames) > 0.002]
            if (
                len(voiced) >= 40
                and self.matches_solo(voiced, side)
                and self.profiles[side].withheld(proposal) is None
            ):
                trials.append((part, extra, tails))

        if not trials:
            return None
        part, _, tails = max(trials, key=lambda entry: len(entry[1]))
        if len(trials) == 2:
            x, y = trials[0][0], trials[1][0]
            if x @ y < 0.85 * np.linalg.norm(x) * np.linalg.norm(y):
                return None
        elif not track.any() or not self.profiles[side].accepts(part):
            # A weak tail must not supply the speaker evidence for an
            # otherwise unsupported extension.
            return None
        if track[: region.start].any():
            support = np.repeat(evidence[:, :, side].min(0), HOP)
            self.pair_ending(
                audio, tracks[1 - side], part, tails[side], region.stop, support
            )
        if len(trials) == 1:
            # One history cannot populate a silent channel or supply most
            # of a sentence. Independently verify the new portion as well.
            known = np.count_nonzero(level(blocks(track)) > 0.002)
            frames = blocks(part)
            added = frames[level(frames) > 0.002]
            if len(added) > known or not self.matches_solo(added, side):
                return None

        candidate = track + part
        return candidate if self.profiles[side].withheld(candidate) is None else None

    def complete_pair(self, audio, tracks, original, evidence, retry):
        """Try to complete one interrupted sentence, never two at once."""
        import numpy as np

        span = self.pair_span(evidence)
        if span is None:
            return tracks
        for side, track in enumerate(tracks):
            if not np.array_equal(track, original[side]):
                continue
            other = tracks[1 - side]
            if np.count_nonzero(level(blocks(original[1 - side])) > 0.002) < 25:
                continue
            region = self.missing_edge(audio, track, side, evidence, span)
            if (
                region is None
                or not other[
                    max(span[0], region.start) : min(span[1], region.stop)
                ].any()
            ):
                continue
            # A mixture misidentified as the other participant can carry
            # a third voice. Check both ends of that assignment first.
            frames = blocks(other)
            voiced = frames[level(frames) > 0.002]
            if len(voiced) < 25 or not self.matches_solo(voiced, 1 - side):
                continue
            candidate = self.pair_projection(
                audio, tracks, side, region, evidence, retry
            )
            if candidate is not None:
                result = tracks.copy()
                result[side] = candidate
                return result
        return tracks

    def confirm_reply(self, audio, tracks, side, evidence, active):
        """Check an existing short projection against one continuous activity span."""
        import numpy as np

        target = evidence[:, :, side].min(axis=0)
        clear = (target > 0.9) & (evidence[:, :, 2].max(axis=0) < 0.05)
        edges = np.flatnonzero(np.diff(np.r_[False, clear, False]))
        first, last = np.flatnonzero(active)[[0, -1]]
        other = 1 - side
        isolated = (
            len(edges) == 2
            and not tracks[other].any()
            and evidence[:, :, [other, 2]].max() < 0.05
        )
        margin = 1 if isolated else 0
        for start, stop in edges.reshape(-1, 2):
            # A separation frame can straddle the activity boundary. Allow
            # one such frame only for a single, uncontested reply.
            overhang = max(start // 2 - first, last - (stop - 1) // 2)
            if stop - start > 80 or overhang > margin:
                continue
            section = slice(start * HOP, stop * HOP)
            region = np.zeros_like(audio)
            region[section] = audio[section]
            if not self.profiles[side].accepts(region):
                return False
            track = tracks[side]
            scale = np.linalg.norm(track) * np.linalg.norm(region)
            overlap = (
                tracks[other, section].any()
                and evidence[:, start:stop, other].min(axis=0).max() > 0.9
            )
            agreement = track @ region
            if not scale > 0 or agreement < 0.5**0.5 * scale:
                return False
            # A weak or slightly clipped projection needs independent
            # support from both full and short enrollment comparisons.
            recheck = overhang > 0 or (not overlap and agreement < 0.9 * scale)
            if recheck and not isolated:
                return False
            for candidate in (track, region):
                frames = blocks(candidate)
                speech = frames[level(frames) > 0.002]
                if len(speech) < 25:
                    return False
                scores = self.matcher.references @ self.matcher.vector(speech)
                if decide(scores, len(speech)) != side:
                    return False
                if recheck and (
                    len(speech) > 35
                    or not self.replies[side].accepts(
                        candidate, other=self.replies[other]
                    )
                ):
                    return False
            return True
        return False

    def confirm_projection(self, audio, track, side, observe, original):
        """Check possible mask distortion without copying the unseparated audio."""
        import numpy as np

        evidence = observe()
        if evidence is None:
            return False
        active = level(blocks(track)) > 0.002
        if active.sum() < 40:
            # A newly proposed reply cannot use this exception to bypass
            # the profile check or bring back any previously muted audio.
            return np.array_equal(track, original[side]) and self.confirm_reply(
                audio, original, side, evidence, active
            )
        support = evidence[:, :, side].min(axis=0)
        others = evidence[:, :, [1 - side, 2]].max(axis=(0, 2))
        solo = (support > 0.9) & (others < 0.1)
        mask = (
            np.repeat(solo, HOP)[: len(audio)] & np.repeat(active, FRAME)[: len(audio)]
        )
        clean = np.where(mask, audio, 0)
        frames = blocks(clean)
        selected = level(frames) > 0.002
        present = np.maximum.reduceat(support, np.arange(0, len(support), 2)) >= 0.5
        if (active & ~present).sum() >= 3 or len(list(regions(selected))) != 1:
            return False
        if selected.sum() < 40 or 3 * selected.sum() < 2 * active.sum():
            # When overlap occupies most of an existing projection, require
            # the entire voice, its edges and a separate 500 ms solo match.
            span = self.pair_span(evidence)
            if selected.sum() < 25 or span is None or not track[slice(*span)].any():
                return False
            if not self.matches_solo(blocks(track)[active], side):
                return False
            if not np.array_equal(track, original[side]):
                prior = blocks(original[side])
                voiced = prior[level(prior) > 0.002]
                if len(voiced) < 40 or not self.matches_solo(voiced, side):
                    return False
        projection = track[mask]
        source = audio[mask]
        scale = np.linalg.norm(projection) * np.linalg.norm(source)
        if not scale > 0 or projection @ source < 0.9 * scale:
            return False
        return self.profiles[side].accepts(clean) and self.matches_solo(
            frames[selected], side
        )

    def confirm_ending(self, audio, tracks, side, track, cut, observe):
        """Check a detached solo ending independently of the earlier overlap."""
        import numpy as np

        if not np.array_equal(track[cut], tracks[side, cut]):
            return False
        active = level(blocks(track[cut])) > 0.002
        if active.sum() < 25:
            return False
        evidence = observe()
        span = self.pair_span(evidence)
        if span is None or span[1] > cut.start:
            return False
        scores = evidence[:, cut.start // HOP :]
        if scores[:, :, [1 - side, 2]].max() >= 0.1:
            return False
        return self.confirm_reply(audio[cut], tracks[:, cut], side, scores, active)

    def low_ending(self, original, side, track, cut, observe):
        """Retain only an independently verified continuation across a brief pause."""
        import numpy as np

        if np.count_nonzero(level(blocks(track[cut])) > 0.002) < 25:
            return cut
        prior = blocks(track[: cut.start])
        voiced = level(prior) > 0.002
        if voiced.sum() < 40:
            return cut
        last = int(np.flatnonzero(voiced)[-1])
        if len(prior) - last - 1 > 8:
            return cut
        evidence = observe()
        if evidence is None:
            return cut
        # The pause itself must be attributed to this participant only.
        start = last * FRAME // HOP
        if evidence[:, start : cut.start // HOP, 1 - side].max() >= 0.1:
            return cut
        passage = evidence[:, start:]
        support = (passage[:, :, side].min(0) > 0.9) & (passage[:, :, 2].max(0) < 0.1)
        gaps = np.flatnonzero(~support)
        stop = (start + int(gaps[0])) * HOP if gaps.size else len(track)
        # A replacement or a newly added sample cannot use this exception.
        changed = np.flatnonzero(track[cut] != original[side, cut])
        if changed.size:
            stop = min(stop, cut.start + int(changed[0]))
        if stop - cut.start < 25 * FRAME:
            return cut
        part = track[cut.start : stop]
        frames = blocks(part)
        active = frames[level(frames) > 0.002]
        if (
            len(active) >= 25
            and self.profiles[side].accepts(part, low_ending=True)
            and self.matches_solo(active, side)
            and self.matches_solo(prior[voiced], side)
            and self.replies[side].accepts(part, other=self.replies[1 - side])
        ):
            return slice(stop, None)
        return cut

    def reply(self, audio, tracks, evidence):
        """Consider one brief residual only on a still empty side."""
        import numpy as np

        residual = audio - tracks.sum(axis=0)
        frames = blocks(residual)
        power = level(frames)
        active = (power > 0.002) & (power > 0.30 * level(blocks(audio)))
        absent = [i for i in range(2) if not tracks[i].any()]
        if not absent:
            return tracks
        support = evidence[:, :, absent].min(axis=0).max(axis=1)
        active &= np.maximum.reduceat(support, np.arange(0, len(support), 2)) > 0.5
        # A long rejected speech region must not sponsor a short fragment.
        spans = list(regions(active))
        if len(spans) != 1:
            return tracks
        a, b = spans[0]
        voiced = frames[active]
        if not 8 <= len(voiced) <= 35 or b - a > 40:
            return tracks
        sampled = np.repeat(active, 2)[: evidence.shape[1]]
        scores = evidence[:, sampled].mean(axis=1)
        side = max(absent, key=lambda i: scores[:, i].min())
        section = evidence[:, 2 * a : 2 * b]
        if (
            scores[:, side].min() < 0.85
            or scores[:, 2].max() > 0.05
            or section[:, :, 2].max() > 0.3
        ):
            return tracks
        # A simultaneous second voice must already have a separate track.
        other = 1 - side
        if scores[:, other].max() > 0.2 and not blocks(tracks[other])[active].any():
            return tracks
        cosine = self.matcher.references @ self.matcher.vector(voiced)
        if cosine[side] < 0.15 or cosine[side] + 0.05 < cosine[other]:
            return tracks
        # Never copy an unidentified voice between two supported fragments.
        allowed = np.repeat(section[:, :, side].min(axis=0) >= 0.5, HOP)
        segment = residual[a * FRAME : b * FRAME]
        candidate = np.where(allowed[: len(segment)], segment, 0)
        if np.count_nonzero(level(blocks(candidate)) > 0.002) < 8:
            return tracks
        # A short embedding is sensitive to frame alignment. Check the
        # actual proposed output with silence on both sides as a second view.
        padded = np.pad(candidate, RATE // 10)
        alternate = self.matcher.references @ self.matcher.vector(padded)
        if not (alternate[side] >= 0.15 and alternate[side] > alternate[other]):
            return tracks
        result = tracks.copy()
        result[side, a * FRAME : b * FRAME] = candidate
        return result

    def overlap(self, tracks, evidence, retry):
        """Recheck one sustained overlap when its own embedding is inconclusive."""
        import numpy as np

        present = [i for i in range(2) if tracks[i].any()]
        if len(present) != 1:
            return tracks
        side = present[0]
        # Require both orders to support the same speaker and another voice
        # outside the pair. Keep a registered partner's turn out of this path.
        mixed = (
            (evidence[:, :, side].min(axis=0) > 0.85)
            & (evidence[:, :, 2].min(axis=0) > 0.65)
            & (evidence[:, :, 1 - side].max(axis=0) < 0.2)
        )
        edges = np.flatnonzero(np.diff(np.r_[False, mixed, False])).reshape(-1, 2)
        if not len(edges):
            return tracks
        start, stop = max(edges, key=lambda pair: pair[1] - pair[0])
        if (stop - start) * HOP < RATE // 2:
            return tracks
        section = slice(start * HOP, stop * HOP)

        def match(track):
            frames = blocks(track[section])
            speech = frames[level(frames) > 0.002]
            if len(speech) < 25:
                return None, len(speech)
            scores = self.matcher.references @ self.matcher.vector(speech)
            return decide(scores, len(speech)), len(speech)

        original, n = match(tracks[side])
        if n < 25 or original is not None:
            return tracks
        candidate = retry()[side]
        alternative, m = match(candidate)
        if alternative != side or m < 0.9 * n:
            return tracks
        result = tracks.copy()
        result[side, section] = candidate[section]
        return result

    def opening(self, audio, tracks, evidence, retry=None):
        """Recheck a missing or heavily attenuated solo opening."""
        import numpy as np

        for side in range(2):
            intrusion = (
                retry is not None
                and not tracks[1 - side].any()
                and evidence[:, :, 2].min(axis=0).max() >= 0.5
            )
            if tracks[side].any() and not intrusion:
                continue
            other = evidence[:, :, [1 - side, 2]].max(axis=(0, 2))
            solo = (evidence[:, :, side].min(axis=0) > 0.9) & (other < 0.1)
            edges = np.flatnonzero(np.diff(np.r_[False, solo, False]))
            if not len(edges) or edges[0] > 10:
                continue
            start, stop = edges[:2] * HOP
            section = slice(start, stop)
            if stop - start > 3 * RATE or tracks[1 - side, section].any():
                continue
            if np.linalg.norm(tracks[side, section]) >= 0.7 * np.linalg.norm(
                audio[section]
            ):
                continue
            # Preserve the original frame phase for the acoustic checks.
            candidate = np.zeros_like(audio)
            candidate[section] = audio[section]
            frames = blocks(candidate)
            active = level(frames) > 0.002
            voiced = frames[active]
            if len(voiced) < 45 or len(list(regions(active))) != 1:
                continue
            if not self.matches_solo(voiced, side):
                continue
            result = tracks.copy()
            result[side, section] = candidate[section]
            if intrusion:
                complete_ending(audio, result[side], evidence, side, stop, retry)
            return result
        return tracks

    def refine(
        self,
        audio,
        tracks,
        views,
        tails=(),
        retry=None,
        *,
        overlaps=None,
        residuals=None,
        review=None,
    ):
        """Require a separate spectral check even for previously assigned replies."""
        import numpy as np

        if np.count_nonzero(level(blocks(audio)) > 0.002) < 8:
            return tracks

        @cache
        def observe():
            return self.observe(audio)

        # Report even if both tracks are assigned, or both remain silent.
        if overlaps is not None:
            overlaps.extend(three_way_overlap(observe(), len(audio)))
        if review is not None:
            review.evidence = observe()
        adjusted = tracks
        if not all(part.any() for part in tracks):
            evidence = observe()
            if evidence is not None:
                adjusted = reconcile(tracks, views, evidence, audio=audio, tails=tails)
                if retry is not None:
                    adjusted = self.overlap(adjusted, evidence, lambda: retry()[0])
                adjusted = self.reply(audio, adjusted, evidence)
                adjusted = self.opening(audio, adjusted, evidence, retry)
                if len(views) > 1:
                    adjusted = damp_intrusion(audio, adjusted, evidence, tracks)
        if retry is not None:
            adjusted = self.complete_pair(audio, adjusted, tracks, observe(), retry)
        # A veto must not make the same samples available for re-attribution.
        for side, profile in enumerate(self.profiles):
            track = adjusted[side]
            confirm = partial(
                self.confirm_projection, audio, track, side, observe, tracks
            )
            cut = profile.withheld(track, confirm=confirm)
            if cut is not None and cut.start is not None:
                if self.confirm_ending(audio, tracks, side, track, cut, observe):
                    cut = None
                else:
                    cut = self.low_ending(tracks, side, track, cut, observe)
            if cut is not None:
                if adjusted is tracks:
                    adjusted = tracks.copy()
                adjusted[side, cut] = 0
            elif not tracks[side].any() and track.any():
                count = np.count_nonzero(level(blocks(track)) > 0.002)
                if count > 35:
                    continue
                # At 500 ms the normal identification rule has enough data.
                # Between one enrollment excerpt and that cutoff, only a
                # majority vote for the other voice can add a veto.
                target, other = self.replies[side], self.replies[1 - side]
                if not target.accepts(track, other=other if count >= 25 else None) or (
                    ReplyProfile.EXCERPT_FRAMES <= count < 25
                    and target.challenged(track, other)
                ):
                    adjusted[side] = 0
        if residuals is not None:
            span = residual_reply(audio, adjusted, observe())
            if span is not None:
                residuals.append(span)
        return adjusted


def load_context(models: Path, matcher, references):
    directory = (models / "diarization").resolve()
    verify(directory)

    import mlx.core as mx
    import numpy as np
    from mlx_audio.vad import load

    model = load(str(directory), strict=True)

    def predict(signal):
        features = model.preprocessor(mx.array(signal, dtype=mx.float32))
        lengths = mx.array([features.shape[2]])
        return np.asarray(model(features, lengths)[0].astype(mx.float32))

    return SpeakerContext(predict, matcher, references)
