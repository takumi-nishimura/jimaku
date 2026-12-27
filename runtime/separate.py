"""Experimental two-speaker isolation for short recorded dialogue with two references."""

from __future__ import annotations

import argparse
import io
import json
import math
import os
import sys
import wave
from contextlib import redirect_stdout
from pathlib import Path

if __package__:
    from .reference_voice import read_private_file
    from .separation_model import ECAPA, SIDON, require_models
else:
    from reference_voice import read_private_file
    from separation_model import ECAPA, SIDON, require_models

RATE = 16_000
FRAME = 320
MAX_SECONDS = 60
SIDES = ("local", "peer")
MIN_SIMILARITY = 0.5


def read_pcm(path: Path, limit: int) -> bytes:
    with wave.open(io.BytesIO(read_private_file(path, 4 << 20)), "rb") as wav:
        n = wav.getnframes()
        if wav.getparams()[:3] != (1, 2, RATE) or not 0 < n <= limit * RATE:
            raise ValueError(f"Expected mono PCM16 16 kHz WAV of at most {limit} s")
        data = wav.readframes(n)
        if len(data) != n * 2:
            raise ValueError("Truncated input WAV")
        return data


def samples(data: bytes | bytearray):
    import numpy as np

    return np.frombuffer(data, dtype="<i2").astype(np.float32) / 32768


def decide(scores, voiced_frames: int) -> int | None:
    # Cosines are similarities, not calibrated probabilities.
    if voiced_frames < 25 or len(scores) != 2 or not all(map(math.isfinite, scores)):
        return None
    a, b = scores
    if max(a, b) < MIN_SIMILARITY or abs(a - b) < 0.15:
        return None
    return 0 if a > b else 1


def regions(active):
    """Join pauses up to 360 ms. Recheck identity at least every 3 s."""

    def split(start, stop):
        # Balance the pieces so a 3.1 s utterance never loses its last 0.1 s.
        length = stop - start
        count = (length + 149) // 150
        for k in range(count):
            yield start + length * k // count, start + length * (k + 1) // count

    start = None
    stop = 0
    for i, on in enumerate(active):
        if not on:
            continue
        if start is None or i - stop > 18:
            if start is not None:
                yield from split(start, stop)
            start = i
        stop = i + 1
    if start is not None:
        yield from split(start, stop)


def blocks(x):
    import numpy as np

    return np.pad(x, (0, -len(x) % FRAME)).reshape(-1, FRAME)


def level(block):
    import numpy as np

    return np.sqrt(np.mean(block**2, axis=1))


def project(mixture, slots):
    """Use only the separator's power ratio. Keep the input spectrum and phase."""
    import numpy as np

    hop = FRAME // 2
    width = 4 * hop
    window = np.hanning(width)
    padding = (width // 2, width // 2 + (-len(mixture)) % hop)

    def spectrum(audio):
        frames = np.lib.stride_tricks.sliding_window_view(np.pad(audio, padding), width)
        return np.fft.rfft(frames[::hop] * window)

    if slots.shape != (2, len(mixture)) or not np.isfinite(slots).all():
        raise ValueError("Invalid separation result")
    power = np.abs(np.stack([spectrum(track) for track in slots])) ** 2
    masks = power / (power.sum(axis=0) + 1e-9)
    frames = np.fft.irfft(spectrum(mixture) * masks, axis=2) * window
    result = np.zeros((2, len(mixture) + sum(padding)))
    norm = np.zeros(result.shape[1])
    for phase in range(4):
        overlap = frames[:, phase::4].reshape(2, -1)
        part = slice(phase * hop, phase * hop + overlap.shape[1])
        result[:, part] += overlap
        norm[part] += np.tile(window**2, overlap.shape[1] // width)
    valid = slice(padding[0], padding[0] + len(mixture))
    return (result[:, valid] / norm[valid]).astype(np.float32)


class Matcher:
    """Compare two distinct identities. Never write the peer embedding to disk."""

    def __init__(self, encode, references, *, local_profile=None):
        import numpy as np

        self.encode = encode
        vectors = []
        if local_profile is not None:
            vectors.append(np.asarray(local_profile, dtype=np.float32))
        for audio in references:
            frames = blocks(audio)
            speech = frames[level(frames) > 0.003]
            if len(speech) < 75:
                raise ValueError("Each reference needs at least 1.5 s of active speech")
            vectors.append(self.vector(speech))
        self.references = np.stack(vectors)
        if len(vectors) != 2 or float(vectors[0] @ vectors[1]) >= 0.5:
            raise ValueError("Provide two distinguishable reference voices")

    def vector(self, frames):
        import numpy as np

        v = np.asarray(self.encode(frames.reshape(-1))).reshape(-1)
        size = float(np.linalg.norm(v))
        if not 0 < size < math.inf:
            raise ValueError("Invalid speaker embedding")
        return v / size

    def identify(
        self, frames, active, start, stop, *, original=None, split=True, on_match=None
    ):
        """A confident long passage must not vouch for an unrelated short reply."""
        import numpy as np

        voiced = frames[start:stop][active[start:stop]]
        side = None
        clean = None
        if len(voiced) >= 25:
            projected = self.vector(voiced)
            scores = self.references @ projected
            projected_side = (
                decide(scores, len(voiced)) if on_match is not None else None
            )
            # A near-identity mask can distort weak consonants enough to change
            # the embedding. Use the unmodified recording for verification only
            # when the residual over the entire region is small.
            if original is not None:
                section = original[start:stop]
                if np.linalg.norm(section - frames[start:stop]) < 0.05 * np.linalg.norm(
                    section
                ):
                    clean = self.vector(section[active[start:stop]])
                    raw = self.references @ clean
                    if (
                        np.argmax(raw) != np.argmax(scores)
                        or abs(scores[0] - scores[1]) < 0.15
                    ):
                        yield start, stop, None
                        return
                    scores = raw
            side = decide(scores, len(voiced))
        if side is not None and len(voiced) > 30:
            for leading, edge in ((True, voiced[:30]), (False, voiced[-30:])):
                scores = self.references @ self.vector(edge)
                # Short windows may veto a match but never establish one.
                if scores[side] >= 0.35 and scores[side] - scores[1 - side] >= 0.1:
                    continue
                if split:
                    # Try a second pass across a real pause close to the
                    # conflicting edge. Without a pause withhold the region.
                    for n in range(2, min(stop - start - 1, 31)):
                        i = start + n if leading else stop - n
                        if active[i - 1] or active[i]:
                            continue
                        left, right = i - 1, i + 1
                        while left > start and not active[left - 1]:
                            left -= 1
                        while right < stop and not active[right]:
                            right += 1
                        if start < left < right < stop:
                            yield from self.identify(
                                frames,
                                active,
                                start,
                                left,
                                original=original,
                                split=False,
                            )
                            yield from self.identify(
                                frames,
                                active,
                                right,
                                stop,
                                original=original,
                                split=False,
                            )
                            return
                side = None
                break
        # Only pass independently identified, unsplit regions to the local
        # observer. Keep embeddings out of public events and worker messages.
        if (
            on_match is not None
            and clean is not None
            and side is not None
            and side == projected_side
        ):
            on_match(start * FRAME, stop * FRAME, side, projected, clean)
        yield start, stop, side

    def assign(self, mixture, slots, *, tails=None, on_match=None):
        import numpy as np

        output = np.zeros((2, len(mixture)), dtype=np.float32)
        original = blocks(mixture)
        energy = level(original)
        events = []
        for track, estimate in zip(project(mixture, slots), slots, strict=True):
            frames = blocks(track)
            rms = level(frames)
            active = (
                (rms > 0.002)
                & (level(blocks(estimate)) > 0.004)
                & (rms > energy * 0.24)
            )
            decisions = (
                result
                for first, last in regions(active)
                for result in self.identify(
                    frames, active, first, last, original=original, on_match=on_match
                )
            )
            for start, stop, side in decisions:
                first = start * FRAME
                end = min(len(mixture), stop * FRAME)
                events.append(
                    dict(
                        start=first / RATE,
                        end=end / RATE,
                        side=SIDES[side] if side is not None else None,
                    )
                )
                if side is not None:
                    # Both slots can contain the same person. Recombine them
                    # on the same timeline rather than emitting a second turn.
                    output[side, first:end] += track[first:end]
                    if tails is not None:
                        # The activity floor can trim a weak final consonant.
                        # Keep its projection separate from the accepted PCM.
                        tail = slice(end, end + RATE // 4)
                        tails[side, tail] += track[tail]
        # An estimate cannot create energy during digitally silent input.
        output[:, mixture == 0] = 0
        if tails is not None:
            tails[:, mixture == 0] = 0
        return output, sorted(events, key=lambda e: e["start"])


class Separator:
    def __init__(self, models: Path, references, *, local_profile=None):
        require_models(models)
        from mlx_audio.codec.models.ecapa_tdnn.speaker import (
            EcapaSpeakerEmbeddingExtractor,
        )
        from mlx_audio.sts import load

        encoder = EcapaSpeakerEmbeddingExtractor.from_pretrained(
            models / ECAPA.directory
        )
        self.matcher = Matcher(encoder.encode, references, local_profile=local_profile)
        self.model = load(str(models / SIDON.directory))

    def run(self, mixture, *, tails=None, on_match=None):
        import numpy as np
        from mlx_audio.utils import resample_audio

        if not 0 < len(mixture) <= MAX_SECONDS * RATE or not np.isfinite(mixture).all():
            raise ValueError("Invalid mixture")
        if np.count_nonzero(level(blocks(mixture)) > 0.002) < 25:
            return np.zeros((2, len(mixture)), dtype=np.float32), []
        split = self.model.separate(mixture, sample_rate=RATE, seed=0)
        tracks = np.stack(
            [
                np.asarray(resample_audio(np.asarray(y), split.sample_rate, RATE))[
                    : len(mixture)
                ]
                for y in split.speakers
            ]
        )
        return self.matcher.assign(mixture, tracks, tails=tails, on_match=on_match)


def pcm16(audio):
    import numpy as np

    return np.clip(np.rint(audio * 32768), -32768, 32767).astype("<i2")


def save(directory: Path, audio) -> None:
    directory.mkdir(mode=0o700)
    for side, track in zip(SIDES, audio, strict=True):
        with (directory / f"{side}.wav").open("xb") as binary:
            with wave.open(binary, "wb") as out:
                out.setparams((1, 2, RATE, 0, "NONE", ""))
                out.writeframes(pcm16(track).tobytes())


def main() -> None:
    parser = argparse.ArgumentParser(
        prog="jimaku audio separate", description=__doc__, allow_abbrev=False
    )
    parser.add_argument("mixture", type=Path, help="mono PCM16 16 kHz WAV, up to 60 s")
    parser.add_argument(
        "--local-reference",
        type=Path,
        required=True,
        help="authorized single-voice WAV, up to 30 s",
    )
    parser.add_argument(
        "--peer-reference",
        type=Path,
        required=True,
        help="authorized single-voice WAV, up to 30 s",
    )
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument(
        "--output", type=Path, help="new directory for local.wav and peer.wav"
    )
    mode.add_argument(
        "--pcm",
        action="store_true",
        help="raw stereo PCM16LE to stdout, local then peer",
    )
    args = parser.parse_args()
    try:
        if args.pcm and sys.stdout.isatty():
            parser.error("redirect raw PCM to a file or pipe")
        if args.output and os.path.lexists(args.output):
            parser.error("output must be a new directory")
        data = read_pcm(args.mixture, MAX_SECONDS)
        refs = [
            read_pcm(path, 30) for path in (args.local_reference, args.peer_reference)
        ]
        if refs[0] == refs[1] or data in refs:
            parser.error("use separate reference clips and a different test recording")
        models = Path(os.environ["JIMAKU_STATE"]).resolve() / "models"
        with redirect_stdout(sys.stderr):
            runner = Separator(models, [samples(raw) for raw in refs])
            tracks, events = runner.run(samples(data))
        if args.pcm:
            sys.stdout.buffer.write(pcm16(tracks.T).tobytes())
        else:
            save(args.output, tracks)
        print(json.dumps(dict(samples=len(data) // 2, regions=events)), file=sys.stderr)
    except (ImportError, RuntimeError) as exc:
        raise SystemExit(
            f"jimaku audio separate: {exc}. Run ./jimaku setup separation"
        ) from None
    except (OSError, EOFError, wave.Error):
        raise SystemExit(
            "jimaku audio separate: Check the input WAVs and output directory"
        ) from None
    except ValueError as exc:
        raise SystemExit(f"jimaku audio separate: {exc}") from None


if __name__ == "__main__":
    main()
