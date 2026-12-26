"""Prepare the optional speech.cpp SDK, native worker and verified catalog models."""

import argparse
import hashlib
import json
import os
import platform
import shutil
import subprocess
import tempfile
import zipfile
from pathlib import Path

VERSION = "0.20.1"
ARCHIVE = f"speech-{VERSION}-macos-arm64-metal.zip"
URL = f"https://github.com/nyosegawa/speech.cpp/releases/download/v{VERSION}/{ARCHIVE}"
SHA256 = "bb232656cb29c705590288d855c7182725324fa5dbc2852a921f301adfa4e690"
LIB = "libspeech.4.dylib"
WORKER = "jimaku-speech-worker"
MODELS = (
    "cohere-transcribe-2.0",
    "cohere-transcribe-2.0-nano",
    "haas-ja-v1.5",
    "nemotron-3.5-asr-streaming-0.6b",
    "nemotron-3.5-transcribe",
    "kanaria-v1.0",
    "qwen3-tts-0.6b",
    "irodori-tts-v5-pdd4",
    "vap-medium-mc-jp-kyoto",
)


def digest(path: Path) -> str:
    checksum = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1 << 20), b""):
            checksum.update(block)
    return checksum.hexdigest()


def verified(path: Path, size: int, expected: str) -> bool:
    return path.is_file() and path.stat().st_size == size and digest(path) == expected


def install_sdk(cache: Path, staging: Path) -> None:
    cache.mkdir(parents=True, exist_ok=True)
    archive = cache / ARCHIVE
    if not archive.is_file() or digest(archive) != SHA256:
        with tempfile.TemporaryDirectory(dir=cache) as temp:
            download = Path(temp) / ARCHIVE
            subprocess.run(
                [
                    "curl",
                    "--fail",
                    "--silent",
                    "--show-error",
                    "--location",
                    "--proto",
                    "=https",
                    "--retry",
                    "2",
                    "--max-time",
                    "180",
                    "--output",
                    str(download),
                    URL,
                ],
                check=True,
            )
            if digest(download) != SHA256:
                raise ValueError("speech.cpp SDK SHA-256 mismatch")
            download.replace(archive)
    with zipfile.ZipFile(archive) as sdk:
        for name in ("speech", LIB, "speech.h"):
            with sdk.open(name) as source, (staging / name).open("wb") as target:
                shutil.copyfileobj(source, target)
            if name != "speech.h":
                (staging / name).chmod(0o755)


def build(sdk: Path, destination: Path) -> None:
    repo = Path(__file__).resolve().parents[1]
    source = repo / "native/speech_worker"
    subprocess.run(
        [
            "clang++",
            "-std=c++17",
            "-O3",
            "-Wall",
            "-Wextra",
            "-Werror",
            "-I",
            str(sdk),
            "-I",
            str(repo / "native/whisper_worker/src"),
            str(source / "worker.cpp"),
            str(sdk / LIB),
            "-Wl,-rpath,@loader_path",
            "-o",
            str(destination),
        ],
        check=True,
    )


def catalog(sdk: Path, env: dict[str, str]) -> dict[str, dict]:
    release = json.loads(
        subprocess.check_output([str(sdk / "speech"), "models", "--json"], env=env)
    )
    if release["version"] != VERSION:
        raise ValueError("unexpected speech.cpp catalog version")
    return {m["name"]: m for m in release["models"] if m["name"] in MODELS}


def model_pin(model: dict) -> dict:
    # The catalog is embedded in the SHA-256 pinned executable.
    pin = next(f for f in model["files"] if f["type"] == model["type"])
    return {key: pin[key] for key in ("sha256", "size", "file", "type")} | {
        key: model[key] for key in ("repository", "revision", "task")
    }


def setup(state: Path, cache: Path, names: list[str]) -> None:
    if platform.system() != "Darwin" or platform.machine() != "arm64":
        raise ValueError("speech.cpp requires an Apple Silicon Mac")
    root = state / "speech" / VERSION
    root.mkdir(parents=True, exist_ok=True)
    models = state / "models" / "speech"
    env = {**os.environ, "SPEECH_MODEL_DIR": str(models)}
    with tempfile.TemporaryDirectory(dir=root) as temp:
        staged = Path(temp)
        install_sdk(cache, staged)
        build(staged, staged / WORKER)
        pins = catalog(staged, env)
        (staged / "catalog.json").write_text(
            json.dumps({name: model_pin(model) for name, model in pins.items()}) + "\n"
        )
        for name in dict.fromkeys(names):
            model = pins[name]
            pin = model_pin(model)
            output = subprocess.check_output(
                [str(staged / "speech"), "pull", name], env=env, text=True
            )
            source = Path(output.strip()).resolve(strict=True)
            if not source.is_relative_to(models.resolve()) or not verified(
                source, pin["size"], pin["sha256"]
            ):
                raise ValueError(f"unverified speech.cpp model {name}")
            (staged / f"{name}.gguf").symlink_to(os.path.relpath(source, root))
        for entry in staged.iterdir():
            entry.replace(root / entry.name)


def rebuild(state: Path) -> None:
    root = state / "speech" / VERSION
    if not (root / "catalog.json").is_file():
        return
    with tempfile.TemporaryDirectory(dir=root) as temp:
        worker = Path(temp) / WORKER
        build(root, worker)
        worker.replace(root / WORKER)


def status(state: Path) -> dict:
    root = state / "speech" / VERSION
    ready = (root / LIB).is_file() and all(
        (root / name).is_file() and os.access(root / name, os.X_OK)
        for name in ("speech", WORKER)
    )
    models: dict[str, dict] = {}
    result = {"version": VERSION, "runtime_ready": ready, "models": models}
    try:
        pins = json.loads((root / "catalog.json").read_text())
        for name in MODELS:
            path = root / f"{name}.gguf"
            if not path.is_symlink() and not path.exists():
                continue
            pin = pins[name]
            models[name] = {
                **pin,
                "ready": ready and verified(path, pin["size"], pin["sha256"]),
            }
    except (OSError, ValueError, KeyError, TypeError):
        result["runtime_ready"] = False
        result["models"] = {}
    return result


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["status", "setup", "rebuild"])
    parser.add_argument("state", type=Path)
    parser.add_argument("--cache", type=Path)
    parser.add_argument("models", nargs="*")
    args = parser.parse_args()
    state = args.state.resolve()
    if args.action == "status":
        print(json.dumps(status(state)))
    elif args.action == "rebuild":
        rebuild(state)
    else:
        if not args.cache or not args.models or set(args.models) - set(MODELS):
            parser.error("choose at least one model from " + ", ".join(MODELS))
        setup(state, args.cache.resolve(), args.models)


if __name__ == "__main__":
    main()
