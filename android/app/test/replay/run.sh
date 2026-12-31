#!/bin/bash
set -eu
umask 077
here=$(cd "$(dirname "$0")" && pwd)
app=$(cd "$here/../.." && pwd)
root=$(cd "$app/../.." && pwd)
: "${TINY:?Path to TinyASR with a release build for macOS}" "${MODEL:?Absolute path to ja.tzf}"
if [ $# -eq 0 ]; then echo "usage: $0 session/audio.caf [...]" >&2; exit 2; fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
jar=${ANDROID_JSON_JAR:-"$tmp/json.jar"}
if [ -z "${ANDROID_JSON_JAR:-}" ];then
    curl -fsSL https://repo.maven.apache.org/maven2/com/vaadin/external/google/android-json/0.0.20131108.vaadin1/android-json-0.0.20131108.vaadin1.jar -o "$jar"
fi
printf '%s  %s\n' dfb7bae2f404cfe0b72b4d23944698cb716b7665171812a0a4d0f5926c0fac79 "$jar" | shasum -a 256 -c - >/dev/null
J=$(/usr/libexec/java_home)
clang++ -std=c++17 -O2 -dynamiclib -I"$J/include" -I"$J/include/darwin" -I"$TINY/include" \
    "$app/bridge.cpp" "$TINY/target/release/libtinyasr.a" -framework Accelerate -framework Security \
    -framework CoreFoundation -o "$tmp/libjimaku.dylib"
sed '/^import android/d' "$app/Preview.java" > "$tmp/Preview.java"
javac --release 11 -encoding UTF-8 -cp "$jar" -d "$tmp" "$tmp/Preview.java" "$here/Meeting.java" \
    "$app"/{Pause,TurnLayout,Transcript,Recovery,Review}.java "$app/../cleanup/src/main/java/jimaku/cleanup/JapaneseCleanup.java"
ln -s "$MODEL" "$tmp/model"
ln -s "$(dirname "$MODEL")/silero_vad.onnx" "$tmp/model.vad"
files=()
for audio in "$@"; do
    file="$tmp/${#files[@]}.pcm"
    ffmpeg -nostdin -v error -i "$audio" -ac 1 -ar 16000 -f s16le "$file"
    files+=("$file")
done
(cd "$tmp" && java -Djava.library.path=. -cp ".:$jar" jp.jimaku.mobile.Meeting \
    "$root/Sources/JimakuCore/Resources/ja-cleanup.json" "${files[@]}") > "$tmp/data"
mkdir -p "$app/build"
{ cat "$here/view.html"; echo '<script type="application/json" id="recordings">'; sed 's/</\\u003c/g' "$tmp/data"; echo '</script></body></html>'; } > "$tmp/replay.html"
mv "$tmp/replay.html" "$app/build/jimaku-live.html"
echo "$app/build/jimaku-live.html"
