# Android向け日本語字幕補正

`src/main/java` をAndroidのソースに，リポジトリ直下の `Sources/JimakuCore/Resources` を assets の入力に追加する．共有JSONを複製せず，アプリ同梱の `ja-cleanup.json` をUTF-8で読み込む．Android標準の `org.json` を使う．

```java
JapaneseCleanup cleanup = new JapaneseCleanup(new JSONObject(rulesJson), new JSONObject());
JapaneseCleanup.Result result = cleanup.apply(source);
```

第2引数には個人辞書のJSONオブジェクトを渡せる．初期化は辞書ごとに1回行う．日本語の確定発話の原文だけに適用し，`result.text` が空なら字幕を表示しない．原文は保持し，変更時のみ `text`，`rules`，`version` を補正情報として保存する．

## Macでの確認

リポジトリ直下からJDK 11以上と `shasum` を使って実行する．

```sh
android/cleanup/host.sh --test
printf '%s\n' '{"source":"えっと、明日。","dictionary":{"明日":"あした"}}' | android/cleanup/host.sh
```

`--test` は `Tests/Fixtures/ja-cleanup.json` の期待本文と適用ルールを照合する．引数なしではUTF-8のJSONLを標準入力から読み，各行に対応する補正結果を標準出力へ返す．

ホスト検証用の `android-json` はMaven Centralから一時取得し，SHA-256を照合する．同じjarを `ANDROID_JSON_JAR` で指定すればオフラインで検証できる．実機の正規表現エンジンや処理時間は別途実機で確認する．

## 保存済み会議でSwift版との一致を検証する

リポジトリ直下から，Python 3.10以上で実行する．会議本文を検証結果に含めず，本文，適用ルール，版が一致しない発話番号を出す．差分や入力エラーがあれば非ゼロで終了する．個人辞書を使う場合は両コマンドに同じ `--dictionary FILE` を指定する．

```sh
set -o pipefail
./jimaku dev review-cleanup ./meeting --reprocessed |
  uv run --offline --no-project python android/cleanup/verify.py
```
