#!/bin/bash
# Sourced by build.sh. Only package the two JNI dependencies, VAD and notices.
NANO=${NANO:-build/nano}
NANO=$(cd "$NANO" && pwd)
(
cd "$NANO"
shasum -a 256 -c - <<'SUMS'
8d8064c1636fdaef7189dd9055c7d59950a8940a12f2293956446ec3c109fd82  qr.jar
f31cc53f105a7e48c093683bbd5437561d1233920513774b470805641bedbc09  stdlib.jar
00eddc01af58afef93d870df1138e41711619b4b7c1c505b48106ee003daa833  cam-v1.onnx
6becd2713a5cda1a27ee88283db3bd31ae03e1c87b7360a089ebaab25807dca2  m.apk
03ab166485e64e0a492bd69439e30df1064cbc71a87f298dee5a367dbc9d9893  encoder.onnx
037de299bc7f69d36ccefa0c01eb034f086478b4f6361d528113df91fdb5a7f6  decoder.onnx
21ab6cd6f8e45f78021764f2e904e66434ff3a82508463a7f0a218eada320899  tokens.txt
SUMS
)
mkdir -p "$stage/assets" "$stage/lib/arm64-v8a"
cp "$NANO"/{cam-v1.onnx,encoder.onnx,decoder.onnx,tokens.txt} "$stage/assets/"
unzip -q "$NANO/m.apk" 'lib/arm64-v8a/libsherpa-onnx-jni.so' 'lib/arm64-v8a/libonnxruntime.so' 'assets/vad/silero_vad.onnx' 'assets/licenses/*' -d "$stage"
cp "$NANO/marm/LICENSE" "$stage/assets/licenses/zxing-core-3.5.3-Apache-2.0.txt"
cp "$NANO/marm/NOTICE.md" "$stage/assets/"
[[ $(git -C "$NANO/marm" rev-parse HEAD) == a180aafe8a114ff1e2cd19ffee6657467457cd36 ]] || exit 1
api="$NANO/marm/app/src/main/java/com/k2fsa/sherpa/onnx"
kotlinc -language-version 2.0 -no-stdlib -jvm-target 11 -cp "$ANDROID_JAR:$NANO/stdlib.jar" "$api"/{OnlineStream,Speaker,SpeakerEmbeddingExtractorConfig,QnnConfig,FeatureConfig,HomophoneReplacerConfig,OfflineRecognizer,OfflineStream,Vad}.kt -d "$stage/api.jar"
stdlib="$NANO/stdlib.jar"
