"""Causal MaAI VAP predictions for two synchronized mono tracks or a raw duplex pipe."""

from __future__ import annotations

import argparse
import base64
import json
import math
import os
import select
import subprocess
import sys
import wave
from pathlib import Path

VERSION = "0.20.1"
MODEL = "vap-medium-mc-jp-kyoto"
RATE = 16000
FRAME = 1280
FRAME_BYTES = 4 * FRAME
ID = "turns"


def wav_frames(a: Path, b: Path):
    if not a.is_file() or not b.is_file() or a.samefile(b):
        raise ValueError("two separate WAV files required")
    with wave.open(str(a), "rb") as left, wave.open(str(b), "rb") as right:
        for wav in (left, right):
            if wav.getparams()[:3] != (1, 2, RATE):
                raise ValueError("expected mono PCM16 WAV at 16 kHz")
        if left.getnframes() != right.getnframes():
            raise ValueError("input lengths differ")
        for offset in range(0, left.getnframes(), FRAME):
            count = min(FRAME, left.getnframes() - offset)
            x, y = left.readframes(count), right.readframes(count)
            if len(x) != 2 * count or len(y) != 2 * count:
                raise ValueError("truncated WAV")
            if count == FRAME:
                interleaved = bytearray(FRAME_BYTES)
                interleaved[0::4], interleaved[1::4] = x[::2], x[1::2]
                interleaved[2::4], interleaved[3::4] = y[::2], y[1::2]
                yield interleaved


def pipe_frames(stream):
    while True:
        data = stream.read(FRAME_BYTES)
        if len(data) != FRAME_BYTES:
            if len(data) % 4:
                raise ValueError("incomplete stereo sample")
            return
        yield data


def probabilities(values, count):
    return (
        isinstance(values, list)
        and len(values) == count
        and all(
            type(value) in (float, int) and math.isfinite(value) and 0 <= value <= 1
            for value in values
        )
    )


class Timing:
    """Relative speaker probabilities do not distinguish silence from a turn."""

    def __init__(self):
        self.quiet = [0, 0]

    def update(self, message, index):
        if (
            message.get("type") != "prediction"
            or message.get("id") != ID
            or message.get("seq") != index
        ):
            raise ValueError("incorrect prediction sequence")
        frame = message["frame"]
        if not math.isclose(
            frame["time_sec"], (index + 1) * FRAME / RATE, abs_tol=1e-5
        ):
            raise ValueError("prediction timestamp drift")
        for name in ("vad", "p_now", "p_future", "p_bins_now", "p_bins_future"):
            if not probabilities(frame[name], 2):
                raise ValueError("invalid probability pair")
        if len(frame["p_bins"]) != 2 or not all(
            probabilities(row, 4) for row in frame["p_bins"]
        ):
            raise ValueError("invalid prediction bins")
        for channel in (0, 1):
            busy = max(frame["vad"][channel], frame["p_bins_now"][channel]) >= 0.5
            self.quiet[channel] = 0 if busy else self.quiet[channel] + 1
        return {**frame, "seq": index, "waitFor": [count < 3 for count in self.quiet]}


def read_message(pipe):
    # Each command produces exactly one reply. Use an unbuffered descriptor so
    # partial replies from a stalled worker cannot block the reader forever.
    data = bytearray()
    while len(data) < 65536:
        if not select.select([pipe], [], [], 30)[0]:
            raise TimeoutError("worker timeout")
        chunk = os.read(pipe.fileno(), 65536)
        if not chunk:
            raise EOFError("turn worker exited")
        data.extend(chunk)
        if b"\n" in data:
            return json.loads(data)
    raise ValueError("oversized turn reply")


def predict(frames, worker: Path, model: Path, device: str, emit):
    settings = Timing()
    command = [str(worker), "worker", str(model), "--device", device]
    if device == "cpu":
        command += ["--threads", "2"]
    with subprocess.Popen(
        command,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        bufsize=0,
    ) as process:
        pipe = process.stdin
        assert pipe is not None and process.stdout is not None

        def send(kind, **fields):
            line = json.dumps(dict(type=kind, id=ID, **fields)).encode() + b"\n"
            while line:
                count = pipe.write(line)
                if not count:
                    raise BrokenPipeError
                line = line[count:]

        try:
            ready = read_message(process.stdout)
            info = ready.get("model", {})
            if (
                ready.get("type") != "ready"
                or ready.get("version") != VERSION
                or ready.get("protocol") != 4
                or info.get("task") != "turn_taking"
                or info.get("sample_rate") != RATE
                or info.get("frame_samples") != FRAME
            ):
                raise ValueError("incompatible VAP worker")
            send("turn_taking", sample_rate=RATE)
            count = 0
            for data in frames:
                send("chunk", seq=count, pcm=base64.b64encode(data).decode("ascii"))
                emit(settings.update(read_message(process.stdout), count))
                count += 1
            send("hang_up")
            end = read_message(process.stdout)
            if (
                end.get("type") != "end"
                or end.get("id") != ID
                or end.get("frames") != count
            ):
                raise ValueError("incomplete turn predictions")
            pipe.close()
            if process.wait(timeout=5):
                raise ValueError("abnormal turn worker exit")
        finally:
            if process.poll() is None:
                process.kill()


def main():
    parser = argparse.ArgumentParser(prog="jimaku audio turns", description=__doc__)
    parser.add_argument("tracks", nargs="*", type=Path)
    parser.add_argument(
        "--stdin", action="store_true", help="16 kHz interleaved PCM16LE, A then B"
    )
    parser.add_argument("--device", choices=("cpu", "gpu", "auto"), default="auto")
    args = parser.parse_args()
    if len(args.tracks) != (0 if args.stdin else 2):
        parser.error("give two synchronized tracks or --stdin")
    sdk = Path(os.environ["JIMAKU_STATE"]) / "speech" / VERSION
    worker, model = sdk / "speech", sdk / (MODEL + ".gguf")
    if not os.access(worker, os.X_OK) or not model.is_file():
        parser.error(f"run ./jimaku setup speech {MODEL}")
    frames = pipe_frames(sys.stdin.buffer) if args.stdin else wav_frames(*args.tracks)
    try:
        predict(
            frames,
            worker,
            model,
            args.device,
            lambda item: print(json.dumps(item), flush=True),
        )
    except KeyboardInterrupt:
        raise SystemExit(130)
    except (
        OSError,
        TypeError,
        KeyError,
        AttributeError,
        EOFError,
        ValueError,
        wave.Error,
        subprocess.SubprocessError,
    ):
        raise SystemExit(
            "jimaku audio turns: 同期した16 kHzのPCM16入力とモデルの状態を確認する．"
        )


if __name__ == "__main__":
    main()
