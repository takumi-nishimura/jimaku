#!/bin/bash
set -eu
cd "$(dirname "$0")"
: "${BUILD_TOOLS:?}" "${ANDROID_JAR:?}"
out="$PWD/build"
mkdir -p "$out"
stage=$(mktemp -d "$out/stage.XXXXXX")
trap 'rm -r "$stage"' EXIT
mkdir "$stage/classes"
export PATH="$BUILD_TOOLS:$PATH"
if ! command -v kotlinc >/dev/null && [[ -x "$out/kotlinc/bin/kotlinc" ]]; then
    export PATH="$out/kotlinc/bin:$PATH"
fi
source ./nano-build.sh
cp ../../Sources/JimakuCore/Resources/ja-cleanup.json "$stage/assets/"
cp AndroidManifest.xml "$stage/"
sources=(Terms.java TermRetry.java InputLanguage.java RecordingFiles.java Edits.java TranscriptEditor.java Sync.java Wave.java Library.java Player.java TurnText.java TurnLayout.java SpeakerTracker.java Speakers.java Agreement.java Nano.java Main.java Meeting.java History.java Pause.java Preview.java Review.java Recovery.java Transcript.java ../cleanup/src/main/java/jimaku/cleanup/JapaneseCleanup.java)
apk="$out/jimaku.apk"
if [[ ${REPLAY_TEST:-0} == 1 ]]; then
    sources+=(test/ReplayApp.java test/ReplayTrace.java)
    apk="$out/replay.apk"
    sed -e 's/package="jp.jimaku.mobile"/package="jp.jimaku.nanoreplay"/' \
        -e '/permission.RECORD_AUDIO/d' \
        -e 's/FOREGROUND_SERVICE_MICROPHONE/FOREGROUND_SERVICE_DATA_SYNC/' \
        -e '/permission.FOREGROUND_SERVICE_MEDIA_PROJECTION/d' \
        -e 's/foregroundServiceType="microphone|mediaProjection"/foregroundServiceType="dataSync"/' \
        -e 's/android:name="\./android:name="jp.jimaku.mobile./g' \
        -e 's/<application /<application android:name="jp.jimaku.mobile.ReplayApp" android:debuggable="true" /' \
        -e 's/android:label="jimaku"/android:label="Jimaku Replay"/' \
        AndroidManifest.xml > "$stage/AndroidManifest.xml"
elif [[ ${TRANSFER_TEST:-0} == 1 ]]; then
    sources+=(test/TransferProbe.java)
    if [[ -n "${TEST_PCM:-}" ]]; then cp "$TEST_PCM" "$stage/test.pcm"; fi
    apk="$out/transfer-test.apk"
    sed -e 's/package="jp.jimaku.mobile"/package="jp.jimaku.transferprobe"/' \
        -e '/<application/,/<\/application>/c\
    <application android:label="jimaku test"/>\
    <instrumentation android:name="jp.jimaku.mobile.TransferProbe" android:targetPackage="jp.jimaku.transferprobe"/>' AndroidManifest.xml > "$stage/AndroidManifest.xml"
elif [[ -n "${TEST_PCM:-}" ]]; then
    sources+=(test/Probe.java)
    sed 's|</manifest>|<instrumentation android:name=".Probe" android:targetPackage="jp.jimaku.mobile"/></manifest>|' AndroidManifest.xml > "$stage/AndroidManifest.xml"
    cp "$TEST_PCM" "$stage/test.pcm"
fi
aapt2 compile --dir res -o "$stage/res.zip"
aapt2 link -I "$ANDROID_JAR" --manifest "$stage/AndroidManifest.xml" --custom-package jp.jimaku.mobile --java "$stage/gen" -0 onnx -A "$stage/assets" -o "$stage/raw.apk" "$stage/res.zip"
sources+=("$stage/gen/jp/jimaku/mobile/R.java")
javac --release 11 -encoding UTF-8 -cp "$ANDROID_JAR:$stage/api.jar:$NANO/qr.jar:$stdlib" -d "$stage/classes" "${sources[@]}"
d8 --min-api 33 --lib "$ANDROID_JAR" --output "$stage" "$stage/api.jar" "$NANO/qr.jar" "$stdlib" "$stage"/classes/*/*/*.class "$stage"/classes/*/*/*/*.class
(cd "$stage" && zip -q raw.apk lib/arm64-v8a/*.so)
(cd "$stage" && zip -q raw.apk classes.dex && if [[ -e test.pcm ]]; then mkdir -p assets; mv test.pcm assets/; zip -q raw.apk assets/test.pcm; fi)
zipalign -f 4 "$stage/raw.apk" "$stage/app.apk"
if [[ ! -f "$out/debug.jks" ]]; then
    keytool -genkeypair -alias debug -keyalg RSA -keystore "$out/debug.jks" -storepass android -keypass android -dname CN=Debug -validity 3650
fi
apksigner sign --ks "$out/debug.jks" --ks-pass pass:android --out "$apk" "$stage/app.apk"
apksigner verify "$apk"
