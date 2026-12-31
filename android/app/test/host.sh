#!/bin/sh
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
# Use Android's org.json on the JVM. No library is added to the Android app.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
javac --release 11 -encoding UTF-8 -d "$tmp" "$here/../TermRetry.java" "$here/TermRetryTest.java"
java -cp "$tmp" jp.jimaku.mobile.TermRetryTest
javac --release 11 -encoding UTF-8 -d "$tmp" "$here/../InputLanguage.java" "$here/InputLanguageTest.java"
java -cp "$tmp" jp.jimaku.mobile.InputLanguageTest
javac --release 11 -d "$tmp" "$here/../RecordingFiles.java" "$here/RecordingFilesTest.java"
java -cp "$tmp" jp.jimaku.mobile.RecordingFilesTest "$tmp"
javac --release 11 -encoding UTF-8 -d "$tmp" "$here/../Agreement.java" "$here/AgreementTest.java"
java -cp "$tmp" jp.jimaku.mobile.AgreementTest
javac --release 11 -d "$tmp" "$here/../SpeakerTracker.java" "$here/SpeakerTest.java"
java -cp "$tmp" jp.jimaku.mobile.SpeakerTest
jar=${ANDROID_JSON_JAR:-"$tmp/android-json.jar"}
if [ -z "${ANDROID_JSON_JAR:-}" ]; then
    curl -fsSL https://repo.maven.apache.org/maven2/com/vaadin/external/google/android-json/0.0.20131108.vaadin1/android-json-0.0.20131108.vaadin1.jar -o "$jar"
fi
sha=dfb7bae2f404cfe0b72b4d23944698cb716b7665171812a0a4d0f5926c0fac79
printf '%s  %s\n' "$sha" "$jar" | shasum -a 256 -c - >/dev/null
javac --release 11 -encoding UTF-8 -cp "$jar" -d "$tmp" \
    "$here/../../cleanup/src/main/java/jimaku/cleanup/JapaneseCleanup.java" \
    "$here/../TurnLayout.java" "$here/../Transcript.java" "$here/../Review.java" "$here/../Recovery.java" "$here/TranscriptHost.java" \
    "$here/../Edits.java" "$here/EditsTest.java"
java -Dfile.encoding=UTF-8 -cp "$jar:$tmp" jp.jimaku.mobile.EditsTest "$tmp"
java -Dfile.encoding=UTF-8 -cp "$jar:$tmp" jp.jimaku.mobile.TranscriptHost \
    "$root/Sources/JimakuCore/Resources/ja-cleanup.json" "$tmp" "$@"
