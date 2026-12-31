#!/bin/sh
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
case "${1:-}" in
    --test) set -- "$root/Tests/Fixtures/ja-cleanup.json" ;;
    "") set -- ;;
    *) echo "usage: $0 [--test]" >&2; exit 2 ;;
esac

# Use Android's org.json on the JVM. No library is added to the Android app.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
jar=${ANDROID_JSON_JAR:-"$tmp/android-json.jar"}
if [ -z "${ANDROID_JSON_JAR:-}" ]; then
    curl -fsSL https://repo.maven.apache.org/maven2/com/vaadin/external/google/android-json/0.0.20131108.vaadin1/android-json-0.0.20131108.vaadin1.jar -o "$jar"
fi
sha=dfb7bae2f404cfe0b72b4d23944698cb716b7665171812a0a4d0f5926c0fac79
printf '%s  %s\n' "$sha" "$jar" | shasum -a 256 -c - >/dev/null
javac -Xlint:-options --release 8 -encoding UTF-8 -cp "$jar" -d "$tmp" "$here/src/main/java/jimaku/cleanup/JapaneseCleanup.java"
javac --release 11 -encoding UTF-8 -cp "$jar:$tmp" -d "$tmp" "$here/CleanupHost.java"
java -Dfile.encoding=UTF-8 -cp "$jar:$tmp" CleanupHost "$root/Sources/JimakuCore/Resources/ja-cleanup.json" "$@"
