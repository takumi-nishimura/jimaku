# Android実機用の日本語ASR比較

MacとAndroidで同じC++プログラムを使い，FFmpegで一度だけ変換した16 kHzモノラルFloat32音声を両モデルに渡す．TinyASRは日本語ファイル認識（Silero VADあり，beam 4），Cohere Nanoはspeech.cppの逐語認識を使い，どちらもCPU 2スレッドとする．モデルごとにプロセスを分け，その中で各クリップを独立に処理する．

## 依存物

環境変数 `TINY` に [tinyasr](https://github.com/dkaraush/tinyasr/tree/c2e03f26442ab2e4b9e14c3919a85eede2f86d84) のソースディレクトリを絶対パスで指定する．外部の作業ディレクトリ `WORK` に次のファイルを用意し，ハッシュを照合する．モデルや会議データはリポジトリに置かない．

|ファイル|取得元|展開後SHA-256|
|---|---|---|
|ja.tzf|[TinyASR](https://huggingface.co/TelegramMessenger/TinyASR)|`a26b9d0a81371d26fd8bb53feff6488051496d9843da86a74f5838dc560b6da8`|
|silero_vad.onnx|同上|`f6f4407b41e05e277e7f5cfd9b9ae957b1dfe763c6076a934734c0b448e09b31`|
|nano.gguf|[Cohere Nano Q8_0](https://huggingface.co/sakasegawa/cohere-transcribe-2.0-nano-GGUF/tree/4155e4a616703c5ca9c62e75b3fb73c12abaaecf)|`5c697c255404e2dfc006c96500d34db677f2c750172065f5ff1ff3ce982fc672`|

以下のコマンドはこのディレクトリから実行する．

## Apple Silicon Macで先に動作を確認する

```sh
SDK="$HOME/Library/Application Support/jimaku/speech/0.20.1"
cargo build --release --features c-api --manifest-path "$TINY/Cargo.toml"
cmake -S . -B "$WORK/mac" -DTINY="$TINY" -DSPEECH="$SDK" -DCMAKE_BUILD_TYPE=Release
cmake --build "$WORK/mac" --target asr-probe
cp "$WORK/mac/asr-probe" "$WORK/"
uv run --no-project python asr_compare.py --local "$WORK" clip1.wav clip2.wav
```

## Android向けビルドと実行

`SPEECH` はggmlを含む [speech.cpp v0.20.1](https://github.com/nyosegawa/speech.cpp/tree/v0.20.1) のソース，`ANDROID_NDK_HOME` はAndroid NDKの絶対パス．NDK r27d，arm64-v8a，API 28指定でビルドし，Nothing A142（Android 16）で実行を確認した．この端末では下記に加えて `-DGGML_CPU_ARM_ARCH=armv8.2-a+dotprod+fp16` を指定した．非対応の端末にはこの追加オプションを使わない．

```sh
rustup target add aarch64-linux-android
cargo build --release --features c-api --target aarch64-linux-android --manifest-path "$TINY/Cargo.toml"
cmake -S . -B "$WORK/android" -DTINY="$TINY" -DSPEECH="$SPEECH" \
  -DCMAKE_TOOLCHAIN_FILE="$ANDROID_NDK_HOME/build/cmake/android.toolchain.cmake" \
  -DANDROID_ABI=arm64-v8a -DANDROID_PLATFORM=android-28 -DANDROID_STL=c++_static -DANDROID_SUPPORT_FLEXIBLE_PAGE_SIZES=ON -DCMAKE_BUILD_TYPE=Release
cmake --build "$WORK/android" --target asr-probe
```

許可された実機のADBシリアルを `SERIAL` に指定する．専用ディレクトリを新規作成し，既に存在する場合は内容と所有者を確認する．端末にはバイナリとモデルだけを置き，音声は各モデルの標準入力に送る．機密会議には使わない．

```sh
set -e
remote=/data/local/tmp/jimaku-asr
adb -s "$SERIAL" shell mkdir -m 700 "$remote"
adb -s "$SERIAL" push "$WORK/android/asr-probe" "$WORK/ja.tzf" "$WORK/silero_vad.onnx" "$WORK/nano.gguf" "$remote/"
adb -s "$SERIAL" shell chmod 700 "$remote/asr-probe"
uv run --no-project python asr_compare.py --serial "$SERIAL" clip1.wav clip2.wav
```

各音声は30秒以内．複数回試し，冷却後に `--nano-first` でも順序を入れ替えて測る．

- `load_s` はロード時間．`latency_s` はクリップ全体の端末内認識時間で，音声転送や収録時間を含まない．中央値とP95に初回も含む．`rtf` は総認識秒数を総音声秒数で割った値．リアルタイム字幕の初回表示や発話末尾の遅延は別途計測する．
- `max_rss_kib` はプロセスの最大RSS．`battery_before/after` は取得可能な範囲での `dumpsys battery` の値．充電状態や端末温度の確認用であり，短時間の差分から電力効率は判断できない．
- `--references` は各クリップに対応した人手正解のJSON文字列配列を読む．CERはNFKCとcasefoldを適用して英数字・日本語等の文字を残し，編集距離の総和を参照文字数の総和で割る．正解がなければCERは出さない．`--show-text` のみ認識本文も出す．
- 回帰テストは `uvx pytest -q test_android_asr_compare.py` で実行できる．

`incomplete` は認識が正常に終了しなかった区間数．Cohere Nanoの `stop_code` はspeech.cppの終了理由（0は完了，1は時間上限，2はモデル上限，3はキャンセル）を表す．未完了の出力は空として扱い，処理時間とCERの計算に残す．TinyASRのファイルAPIには同じ終了理由がないため，0でも音声が認識されたとは限らない．`characters` が0の件数と合わせて確認する．


## TinyASRの逐次認識

`uv run --no-project python asr_compare.py --serial "$SERIAL" --tiny-live clip1.wav clip2.wav` で，クリップごとに新しいセッション（low_cpu有効，beam 4）を作り，端末内で80 msずつ実時間に合わせて投入する．初期化とUSB転送は計測から除く．認識イベントはMacのメモリ上で集計し，出力に本文を残さない．

- `first_text_s` と `first_commit_s` は音声先頭から最初の非空の候補または確定語が返るまでの秒数．冒頭の無音を含む．終了処理前に出なければ null．
- `push_s` は1回の呼び出しの処理秒数，`lag_s` はそのブロックの入力予定時刻から処理完了までの秒数．前の処理の遅れを含む．`finish_s` は終了処理だけの秒数．マイク収録や画面描画の遅延は含まない．
