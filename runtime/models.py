"""Download the pinned model assets used by jimaku."""

import argparse
import hashlib
import shutil
from pathlib import Path
from tempfile import TemporaryDirectory

from cohere_model import FULL, NANO, install_snapshot
from huggingface_hub import hf_hub_download, snapshot_download

GGML_MODELS = (
    (
        "ggerganov/whisper.cpp",
        "5359861c739e955e79d9a303bcbc70fb988958b1",
        "ggml-large-v3-turbo-q5_0.bin",
        "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2",
    ),
    (
        "ggerganov/whisper.cpp",
        "5359861c739e955e79d9a303bcbc70fb988958b1",
        "ggml-base-q5_1.bin",
        "422f1ae452ade6f30a004d7e5c6a43195e4433bc370bf23fac9cc591f01a8898",
    ),
    (
        "ggml-org/whisper-vad",
        "9ffd54a1e1ee413ddf265af9913beaf518d1639b",
        "ggml-silero-v6.2.0.bin",
        "2aa269b785eeb53a82983a20501ddf7c1d9c48e33ab63a41391ac6c9f7fb6987",
    ),
)
PLAMO_REVISION = "1e4243070fec9e40810240f894b60a86c792fc10"
PLAMO_REPO = "pfnet/plamo-3-translate-0.8b-MLX-4bit"


def sha256(path: Path) -> str:
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def install_model(
    models: Path, repo: str, revision: str, filename: str, expected_sha256: str
) -> None:
    destination = models / filename
    if destination.is_file() and sha256(destination) == expected_sha256:
        return

    with TemporaryDirectory(prefix=".download-", dir=models) as directory:
        staged = Path(directory) / filename
        for force_download in (False, True):
            cached = hf_hub_download(
                repo, filename, revision=revision, force_download=force_download
            )
            shutil.copyfile(cached, staged)
            if sha256(staged) == expected_sha256:
                staged.replace(destination)
                return
    raise RuntimeError(f"SHA-256 mismatch for {repo}/{filename} at {revision}")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("models", type=Path)
    parser.add_argument("plamo_required_files")
    parser.add_argument("--with-cohere", action="store_true")
    args = parser.parse_args()
    models = args.models
    plamo_required_files = args.plamo_required_files.splitlines()
    models.mkdir(parents=True, exist_ok=True)
    for model in GGML_MODELS:
        install_model(models, *model)
    plamo = models / "plamo"
    snapshot_download(
        PLAMO_REPO,
        revision=PLAMO_REVISION,
        local_dir=plamo,
        allow_patterns=[
            "*.json",
            "*.jsonl",
            "*.safetensors",
            "*.jinja",
            "*.py",
            "LICENSE",
            "LICENSE.*",
            "LICENSE/*",
        ],
    )
    for filename in plamo_required_files:
        path = plamo / filename
        if path.is_file() and path.stat().st_size > 0:
            continue
        # The Hub can consider an empty local file current if its metadata survived.
        hf_hub_download(
            PLAMO_REPO,
            filename,
            revision=PLAMO_REVISION,
            local_dir=plamo,
            force_download=True,
        )
        if not path.is_file() or path.stat().st_size == 0:
            raise RuntimeError(f"PLaMo asset is missing or empty: {filename}")
    if args.with_cohere:
        install_snapshot(models, FULL)
        install_snapshot(models, NANO)


if __name__ == "__main__":
    main()
