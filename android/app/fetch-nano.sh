#!/bin/bash
# Prepare a local cache. nano-build.sh checks the release hashes before packaging.
set -eu
cd "$(dirname "$0")"
mkdir -p "${NANO:-build/nano}"
cd "${NANO:-build/nano}"
fetch() {
    [[ -f "$2" ]] && return
    curl -fLsS --retry 3 --speed-limit 50000 --speed-time 45 "$1" -o "$2.part"
    mv "$2.part" "$2"
}
fetch https://repo.maven.apache.org/maven2/com/google/zxing/core/3.5.3/core-3.5.3.jar qr.jar
base=https://github.com/maxwhipw
fetch https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/wespeaker_en_voxceleb_CAM++.onnx cam-v1.onnx
fetch https://repo.maven.apache.org/maven2/org/jetbrains/kotlin/kotlin-stdlib/2.0.21/kotlin-stdlib-2.0.21.jar stdlib.jar
fetch "$base/marmalade-stt-android/releases/download/v1.3.1/marmalade-stt-1.3.1-arm64-v8a.apk" m.apk
for file in decoder.onnx encoder.onnx tokens.txt; do
    fetch "$base/marmalade-stt-engines/releases/download/v24/cohere-transcribe-2-nano-$file" "$file"
done
if [[ ! -d marm ]]; then
    git clone --depth 1 --branch v1.3.1 "$base/marmalade-stt-android.git" marm
fi
