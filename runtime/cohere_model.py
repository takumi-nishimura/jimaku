"""Verify pinned MLX snapshots and manage the Cohere Transcribe models."""

from __future__ import annotations

import argparse
import hashlib
import json
import shutil
import subprocess
from dataclasses import dataclass, field
from pathlib import Path
from tempfile import TemporaryDirectory

MLX_AUDIO_VERSION = "0.6.10"
COMMON_FILES = {
    "alignment_tokenizer/tokenizer.json": 1_639_617,
    "alignment_tokenizer/tokenizer_config.json": 269,
    "chat_template.jinja": 1921,
    "generation_config.json": 250,
    "processor_config.json": 1187,
    "special_tokens_map.json": 4086,
    "tokenizer.json": 1_816_684,
    "tokenizer_config.json": 4238,
}


@dataclass(frozen=True)
class Snapshot:
    directory: str
    repo: str
    revision: str
    weights_sha256: str
    files: dict[str, int]
    additional_sha256: dict[str, str] = field(default_factory=dict)
    primary: str = "model.safetensors"


FULL = Snapshot(
    "cohere",
    "mlx-community/cohere-transcribe-2.0-8bit",
    "062c60e1cbad7fdb2591235b569fb8ba6b709f8b",
    "e9b0b6e871d69f3a79567a335775d1db33cf88c5cfec6f90f2f0f2bdb43f8571",
    {
        **COMMON_FILES,
        "config.json": 2424,
        "model.safetensors": 2_567_665_059,
        "model.safetensors.index.json": 238_569,
    },
)
NANO = Snapshot(
    "cohere-nano",
    "mlx-community/cohere-transcribe-2.0-nano-8bit",
    "a672c2ff33b580749bd81473b4526a1a0b021e9f",
    "f2f6c7d47702ff49b4b17d94f1876d92e136d6abfd74cc2364ddf0769764790f",
    {
        **COMMON_FILES,
        "config.json": 2422,
        "model.safetensors": 564_756_357,
        "model.safetensors.index.json": 121_012,
    },
)


def verify(snapshot: Path, spec: Snapshot) -> tuple[str | None, str | None]:
    try:
        for name, size in spec.files.items():
            path = snapshot / name
            if not path.is_file():
                return None, f"Missing {name}"
            if path.stat().st_size != size:
                return None, f"Unexpected size for {name} (expected {size} bytes)"
        hashes = {spec.primary: spec.weights_sha256, **spec.additional_sha256}
        primary = None
        for name, expected in hashes.items():
            digest = hashlib.sha256()
            with (snapshot / name).open("rb") as data:
                for block in iter(lambda: data.read(1 << 20), b""):
                    digest.update(block)
            actual = digest.hexdigest()
            if name == spec.primary:
                primary = actual
            if actual != expected:
                return primary, f"SHA-256 mismatch for {name} (expected {expected})"
    except OSError as error:
        return None, str(error)
    return primary, None


def install_snapshot(models: Path, spec: Snapshot) -> None:
    from huggingface_hub import snapshot_download

    destination = models / spec.directory
    if verify(destination, spec)[1] is None:
        return
    with TemporaryDirectory(prefix=f".{spec.directory}-", dir=models) as temp:
        stage = Path(temp)
        for force_download in (False, True):
            cached = Path(
                snapshot_download(
                    spec.repo,
                    revision=spec.revision,
                    allow_patterns=list(spec.files),
                    force_download=force_download,
                )
            )
            for name in spec.files:
                source = cached / name
                if source.is_file():
                    target = stage / name
                    target.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copyfile(source, target)
            _, error = verify(stage, spec)
            if error is None:
                break
            for name in spec.files:
                (stage / name).unlink(missing_ok=True)
        else:
            raise RuntimeError(f"{spec.repo}@{spec.revision}: {error}")

        # Publish only verified files. Repeated or concurrent setup can reuse them.
        for name in spec.files:
            target = destination / name
            target.parent.mkdir(parents=True, exist_ok=True)
            (stage / name).replace(target)


def mlx_audio_version(python: Path) -> str | None:
    if not python.is_file():
        return None
    try:
        result = subprocess.run(
            [
                str(python),
                "-I",
                "-c",
                "from importlib.metadata import version; print(version('mlx-audio'))",
            ],
            capture_output=True,
            check=False,
            text=True,
            timeout=5,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    return result.stdout.strip() if result.returncode == 0 else None


def status(models: Path, spec: Snapshot, version: str | None) -> dict[str, object]:
    model = models / spec.directory
    digest, error = verify(model, spec)
    return {
        "model": str(model),
        "repo": spec.repo,
        "revision": spec.revision,
        "weights_size": spec.files[spec.primary],
        "sha256": digest,
        "model_error": error,
        "mlx_audio_version": version,
        "runtime_ready": version == MLX_AUDIO_VERSION,
    }


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("state", type=Path)
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--with-cohere", action="store_true")
    args = parser.parse_args()
    models = args.state / "models"
    version = mlx_audio_version(args.state / "python/bin/python")
    if args.check:
        specs = (FULL, NANO) if args.with_cohere else ()
        ready = (
            not specs
            or version == MLX_AUDIO_VERSION
            and all(verify(models / spec.directory, spec)[1] is None for spec in specs)
        )
        raise SystemExit(0 if ready else 1)
    print(
        json.dumps(
            {**status(models, FULL, version), "nano": status(models, NANO, version)}
        )
    )


if __name__ == "__main__":
    main()
