"""Prepare and inspect the optional reference-conditioned English voice."""

from __future__ import annotations

import argparse
import json
from pathlib import Path

from cohere_model import (
    MLX_AUDIO_VERSION,
    Snapshot,
    install_snapshot,
    mlx_audio_version,
    status,
)

BASE = Snapshot(
    "qwen3-tts-base",
    "mlx-community/Qwen3-TTS-12Hz-0.6B-Base-bf16",
    "1eccf1cb2519b5a4e8a95b5f0544f3303568164f",
    "d7c7ed3e3464e3e59de0f955b3755891fa8319ff061c3f0307fe2e1343bc122d",
    {
        "config.json": 5317,
        "generation_config.json": 245,
        "merges.txt": 1671839,
        "model.safetensors": 1829344448,
        "model.safetensors.index.json": 38573,
        "preprocessor_config.json": 127,
        "tokenizer_config.json": 7344,
        "vocab.json": 2776833,
        "speech_tokenizer/config.json": 2336,
        "speech_tokenizer/configuration.json": 76,
        "speech_tokenizer/model.safetensors": 682293092,
        "speech_tokenizer/preprocessor_config.json": 234,
    },
    {
        "config.json": "ee1871ab778c89645f8806df736cb35958619c40276598a41aeaa014615656a4",
        "generation_config.json": "f1b90b4513f3b34c62851049e2492d7b4c5940daf1276f89c82b8ef04127f3aa",
        "merges.txt": "599bab54075088774b1733fde865d5bd747cbcc7a547c5bc12610e874e26f5e3",
        "model.safetensors.index.json": "e02433c97b2894586e8842af2b40381c5bb644bc1c6bf71a6a52a727efe92313",
        "preprocessor_config.json": "efdde1022ea9d76928bf7a9cd53139138f5ba2e466e837f08f6105ab1af1c119",
        "tokenizer_config.json": "dc3c31c3bdaedd5016382bb3cbe07323026775ad51f5a4fb564505992ae4a670",
        "vocab.json": "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910",
        "speech_tokenizer/config.json": "ee65bb901c876664ab8707c487157aa1a6ee57c65969b28fb5ec9dc211e68167",
        "speech_tokenizer/configuration.json": "6bc26d64eb5024b4d1dab5a52371958b429256d6c9d59787f1f5294a54e0cebd",
        "speech_tokenizer/model.safetensors": "836b7b357f5ea43e889936a3709af68dfe3751881acefe4ecf0dbd30ba571258",
        "speech_tokenizer/preprocessor_config.json": "fcb3805e597e786d4067706e602f6688524640f8d3396790e2e09b5942fcbdfb",
    },
)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("state", type=Path)
    parser.add_argument("action", choices=("setup", "status", "runtime"))
    args = parser.parse_args()
    python = args.state / "voice-python/bin/python"
    if not python.is_file():
        python = args.state / "python/bin/python"
    version = mlx_audio_version(python)
    if args.action == "runtime":
        raise SystemExit(0 if version == MLX_AUDIO_VERSION else 1)
    models = args.state / "models"
    if args.action == "setup":
        if version != MLX_AUDIO_VERSION:
            raise SystemExit("Missing MLX Audio runtime")
        models.mkdir(parents=True, exist_ok=True)
        install_snapshot(models, BASE)
    print(json.dumps(status(models, BASE, version)))


if __name__ == "__main__":
    main()
