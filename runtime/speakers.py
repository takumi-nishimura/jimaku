"""Stream anonymous speaker turns from 16 kHz mono Float32 PCM."""

from __future__ import annotations

import json
import resource
import struct
import sys
from typing import TypedDict


class Turn(TypedDict):
    start: float
    end: float
    speaker: int | None


def turns_for_span(
    segments: list[tuple[float, float, int]], start: float, end: float
) -> list[Turn]:
    clipped = [
        (max(start, left), min(end, right), speaker)
        for left, right, speaker in segments
        if left < end and right > start
    ]
    boundaries = sorted(
        {point for left, right, _ in clipped for point in (left, right)}
    )
    turns: list[Turn] = []
    for left, right in zip(boundaries, boundaries[1:]):
        active = {speaker for a, b, speaker in clipped if a < right and b > left}
        if not active:
            continue
        speaker = next(iter(active)) + 1 if len(active) == 1 else None
        if turns and turns[-1]["speaker"] == speaker and turns[-1]["end"] == left:
            turns[-1]["end"] = right
        else:
            turns.append({"start": left, "end": right, "speaker": speaker})
    return turns


def main() -> None:
    import mlx.core as mx
    import numpy as np
    from mlx_audio.vad import load

    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    model = load(sys.argv[1], strict=True)
    model.set_streaming_config(
        "offline" if "--offline" in sys.argv[2:] else "ultra_low"
    )
    mx.eval(model.parameters())
    state = model.init_streaming_state()
    stride = model._processor_config.hop_length / model.sample_rate
    print(json.dumps({"ready": True}), flush=True)

    while header := sys.stdin.buffer.read(4):
        (size,) = struct.unpack("<I", header)
        if size > 30 * 16000 * 4 or size % 4:
            raise ValueError("Invalid speaker window size")
        pcm = sys.stdin.buffer.read(size)
        if len(pcm) != size:
            raise EOFError("Incomplete speaker window")
        samples = np.frombuffer(pcm, dtype="<f4")
        start = min(state.frames_processed * stride, state.samples_received / 16000)
        result, state = model.feed(
            np.where(np.isfinite(samples), samples, 0),
            state,
            final=size == 0,
            threshold=0.5,
            min_duration=0.2,
            merge_gap=0.1,
        )
        end = min(state.frames_processed * stride, state.samples_received / 16000)
        if size == 0:
            end = state.samples_received / 16000
        segments = [(s.start, s.end, int(s.speaker)) for s in result.segments]
        turns = turns_for_span(segments, start, end)
        print(
            json.dumps({"start": start, "end": end, "turns": turns}, allow_nan=False),
            flush=True,
        )
        mx.clear_cache()
        if size == 0:
            return


if __name__ == "__main__":
    main()
