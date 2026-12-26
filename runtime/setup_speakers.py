"""Download and verify the optional speaker model from its pinned revision."""

import hashlib
import shutil
import sys
import tempfile
import urllib.request
from pathlib import Path

MODEL = (
    "https://huggingface.co/mlx-community/Nemotron-3-Diarization/"
    "resolve/59ed2dbfc1346dcea9d423c71306a3a2499c568f/"
)
FILES = {
    "config.json": "f215091252bc54f8dcc7d682962a659e03a6bcb26d1c86e4728b8c6730130eb4",
    "model.safetensors": "21e8427d1795c9c46c5800f56b16061734ffd0dcadd71d9bcf0b4d6ef7261da5",
    "README.md": "d1b1fbd0f419306e2de500e1e1884aff0a90d8cc0b9422152c18929d903e44e9",
}


def sha256(path: Path) -> str:
    # The launcher also verifies files with the system Python.
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        while block := stream.read(1024 * 1024):
            digest.update(block)
    return digest.hexdigest()


def verify(directory: Path) -> None:
    """Check the local snapshot without downloading or modifying any files."""
    for name, expected in FILES.items():
        if sha256(directory / name) != expected:
            raise ValueError("Invalid local diarization model")


def main(directory: Path) -> None:
    directory.mkdir(parents=True, exist_ok=True)
    for name, digest in FILES.items():
        path = directory / name
        if path.is_file() and sha256(path) == digest:
            continue
        with tempfile.TemporaryDirectory(dir=directory) as scratch:
            download = Path(scratch) / name
            with (
                urllib.request.urlopen(MODEL + name, timeout=60) as response,
                download.open("wb") as out,
            ):
                shutil.copyfileobj(response, out)
            if sha256(download) != digest:
                raise ValueError(f"Checksum mismatch for {name}")
            download.replace(path)


if __name__ == "__main__":
    main(Path(sys.argv[1]))
