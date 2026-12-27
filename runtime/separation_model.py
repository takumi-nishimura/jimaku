"""Pin and verify local two-speaker separation and embedding weights."""

from __future__ import annotations

import argparse
import json
from pathlib import Path

if __package__:
    from . import cohere_model as assets
else:
    import cohere_model as assets

ECAPA = assets.Snapshot(
    "ecapa-voxceleb",
    "aufklarer/SpeechBrain-ECAPA-VoxCeleb-20M-MLX",
    "e749e6e08557f4a3ceb6ce3bf6f0b79efe592a77",
    "76ea14d750a69f900c1545d586f8069f1805c38e7226a2eebf4c90b4dd5804c3",
    {"model.safetensors": 41_637_032},
)
SIDON = assets.Snapshot(
    "fast-dialogue-sidon",
    "higurashi-ai/FastDialogueSidon",
    "daa52c2df05813cb7295cd77d85cd485b810fdc6",
    "f6cc671bd8b00906b5d6c343ff4482e011eaae61f31075e9743f5b1024c21eab",
    {
        "config.json": 245,
        "diffusion_head/config.json": 178,
        "diffusion_head/model.safetensors": 354_870_480,
        "encoder/config.json": 1874,
        "encoder/model.safetensors": 1_258_354_248,
        "stats.safetensors": 672,
        "vocoder/config.json": 258,
        "vocoder/model.safetensors": 120_361_656,
    },
    {
        "config.json": "05760faf7ae334c07fa5d2e3ed0d39ab7da9df02fc2f04db94178765fa55bd5b",
        "diffusion_head/config.json": "315cc4b497512d13d868c9bc54a3eb3f2e6ef5863913f1a0a6b912371527ea04",
        "diffusion_head/model.safetensors": "42943e0faf414bfa40ccef53b50f6b3cbdef626a4028b633caea2a0e6a36e0ca",
        "encoder/config.json": "3c1e6784b9a2c68aa9dd0ae2f5a4e79a1030f5e173295331d4312a9d9242567e",
        "stats.safetensors": "614a49e588ae669bcdd2c9c7d01d514e069015e1840584798586e756dc2b2526",
        "vocoder/config.json": "28be978d923137ca8d765d1dbc76001700462a26f92603211712fd590b516137",
        "vocoder/model.safetensors": "fb94c1c53d131d658e56e6f87f9c3be4871075180922ff3666e4424e63db8362",
    },
    primary="encoder/model.safetensors",
)
SPECS = (ECAPA, SIDON)


def require_models(models: Path) -> None:
    from importlib.metadata import version

    if version("mlx-audio") != assets.MLX_AUDIO_VERSION:
        raise RuntimeError("Incompatible MLX Audio runtime")
    for spec in SPECS:
        _, error = assets.verify(models / spec.directory, spec)
        if error:
            raise RuntimeError(f"{spec.directory}: {error}")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("state", type=Path)
    parser.add_argument("action", choices=("setup", "setup-profile", "status"))
    args = parser.parse_args()
    python = args.state / "voice-python/bin/python"
    if not python.is_file():
        python = args.state / "python/bin/python"
    version = assets.mlx_audio_version(python)
    models = args.state / "models"
    specs = (ECAPA,) if args.action == "setup-profile" else SPECS
    if args.action != "status":
        if version != assets.MLX_AUDIO_VERSION:
            raise SystemExit("Missing MLX Audio runtime")
        models.mkdir(parents=True, exist_ok=True)
        for spec in specs:
            assets.install_snapshot(models, spec)
    print(json.dumps({s.directory: assets.status(models, s, version) for s in specs}))


if __name__ == "__main__":
    main()
