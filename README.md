# jimaku

Live captions and two-way English–Japanese translation for macOS

Apple Silicon Mac で，再生音声やマイク音声を端末内で認識・翻訳し，操作中のウィンドウに字幕を重ねる．

## セットアップと起動

macOS 15 以降の Apple Silicon Mac，Xcode 16 以降の Command Line Tools，Git，CMake 3.20 以降，`uv` が必要．初回はインターネットに接続し，クローンしたディレクトリでインストールする．

```sh
./jimaku install
```

`install` は初回に GitHub から固定コミットの whisper.cpp を取得し，Hugging Face から Whisper large-v3-turbo の GGML 量子化モデル，暫定認識用の Whisper base GGML 量子化モデル，Silero VAD，PLaMo 3 Translate を取得する．Whisper と Silero VAD のファイルは SHA-256 で検証する．この Mac 上でビルドしたアプリと音声認識ワーカーは `~/Library/Application Support/jimaku` に，コマンド `jimaku` と `jimaku-asr-worker` は `~/.local/bin` に配置する．モデルの取得量は合計約 1.7 GB．

`command -v jimaku` でパスが表示されない場合は，現在のシェルで次の行を実行する．zsh で新しいターミナルにも反映するには，同じ行を `~/.zshrc` に追記する．

```sh
export PATH="$HOME/.local/bin:$PATH"
```

インストール後はどのディレクトリからでも `jimaku` で字幕を起動できる．`jimaku doctor` でアプリとモデルの準備状況を確認できる．
翻訳に必要なモデルファイルの欠損は `plamo_missing_files` に表示される．クローンしたディレクトリで `./jimaku install` を再実行すると，欠損したファイルを取得し直す．

### ライブ字幕（デスクトップ音声・マイク）

```sh
jimaku                              # System audio, with automatic translation in either direction
jimaku --mic                        # Microphone audio, with the same language defaults
jimaku --from en                    # English to Japanese
jimaku --mic --from ja --to off     # Japanese microphone captions without translation
jimaku --mic --from ja --to en      # Japanese to English from the microphone
jimaku --from ja --to en            # Japanese to English from system audio
jimaku --to off                     # Source-language captions
jimaku --file speech.wav --headless --json --timing
jimaku --translate-final-only       # Translate only finalized captions to reduce power use
```

- 初回はシステム設定で起動元の「システムオーディオ録音のみ」（`--mic` は「マイク」）を許可する．
- 入力言語の既定は `--from auto` で，最初に判定した言語を連続した発話では固定して再判定の計算を省く．12秒以上の無音を挟んだ後は言語を再判定する．`--to en`／`--to ja` を指定すると訳先を固定し，同じ言語の区間は原文を表示する．`--to off` は原文字幕のみ．1区間に複数言語が混ざる発話は区間全体で判定する．
- 字幕が出ない場合は `jimaku --check-audio`（マイクは `jimaku --mic --check-audio`）で最大 5 秒の入力診断を行える．
- `--headless` は確定した字幕を標準出力に出し，省電力のためドラフト ASR を無効化する．`--json` 併用時も既定では確定結果だけを出力する．途中更新が必要な場合は `--drafts` で有効化でき，字幕表示時は `--no-drafts` で無効化できる．
- `--timing` で認識・翻訳の所要時間（ms）を標準エラーに出力する．
- 暫定翻訳は電力消費を抑えるため，前回開始から 0.8 秒未満の更新を間引き，12 文字以上の変化または句読点区切りがある場合だけ再実行する．新しい暫定本文へ切り替えるときは実行中の古い翻訳をキャンセルする．`--translate-final-only` を指定すると確定字幕だけを翻訳する．

### 文字起こしと録音の保存

```sh
jimaku --save                                   # 確定原文と訳文を日時名で保存
jimaku --save ./lecture                         # 再生音声の確定原文と訳文を保存
jimaku --mic --save ./meeting --record          # マイク音声も保存
jimaku open                                     # 既定の保存先を Finder で開く
jimaku watch ./meeting --wait 30                # 別のターミナルから確定発話を読む
jimaku reprocess ./meeting --from ja --to off   # 保存済みの録音から再文字起こし
```

`--save` だけを指定すると，既定の `~/Jimaku/sessions/` に，開始時のローカル日時 `YYYY-MM-DD_HH-mm-ss` でセッションフォルダを作る．同じ名前があれば `-2`，`-3` のように連番を付ける．`JIMAKU_SESSIONS_DIR` で親フォルダを変更できる．1回分の保存先を明示するには `--save DIRECTORY` を使う．親ディレクトリが存在する新規パスを指定する．実際の保存先は標準エラーの `Session:` に表示する．

録音する場合は `--record` を追加する．音声はローカルの `audio.caf` に16 kHz・モノラル・Float32で保存する．ファイルとディレクトリは手元で管理する．`--file` からの入力も保存できる．

`jimaku open` は `--save` の既定の保存先を Finder で開く．保存先のフォルダがまだなければ作成する．

以前のセッションは元の保存先から利用できる．`jimaku watch DIRECTORY` や `jimaku reprocess DIRECTORY` に，`~/Library/Application Support/jimaku/sessions/`（旧版で `JIMAKU_STATE` を指定していた場合はその配下の `sessions/`）にあるセッションのパスを指定する．

`jimaku watch` は JSON で `session`，`events`，`cursor`，`has_more`，`closed` を返す．クライアントは処理した応答の `cursor` を次回の `--cursor` に渡す．`--wait` は最大30秒で，`has_more` が真なら続きがある．終了までは `closed` が偽となり，終了後も未読イベントを取得できる．

- `utterance` は原文が確定した時点で出力する．`translation` は訳文が確定した時点で出力する．両方をセッションIDと `utterance` 番号で対応付ける．各イベントの `seq` はセッション内で単調増加する．
- 時刻は取得済み音声の先頭からの秒数．ライブ入力のハードウェア時刻に0.25秒以上の空きが検出された場合は，`input_gap` に録音内の位置と欠落時間の見積もりを残す．`end` の `status` は `complete`・`stopped`・`failed` のいずれか．
- `reprocess` は終了済みの録音を使い，`reprocessed/<id>/` に別の発話記録を作る．元の言語・翻訳先・話者分離設定を引き継ぎ，コマンドのオプションで上書きできる．出力パスは標準エラーに表示する．

### 匿名の話者分離

```sh
./jimaku setup-speakers
jimaku --mic --save ./meeting --record --speakers
jimaku reprocess ./meeting --speakers
```

話者分離は追加セットアップで用意し，`jimaku doctor` の `speakers_ready` でファイルの準備状況を確認する．`--speakers` を指定すると，字幕の処理と並行して匿名の話者番号を推定し，`speaker_window` イベントとして追記する．クライアントは発話と話者区間を時刻で対応付けられる．重なった区間は番号を省き，処理が滞った場合は判定できなかった範囲を記録する．番号と音声特徴はセッションごとに初期化する．

### 字幕表示とマルチディスプレイ操作

直近の確定字幕（最大 2 件）を上に残し，進行中の暫定字幕を下段に表示する．字幕のクリックは背後のウィンドウに届く．メニューバーのアイコンから以下を操作できる．

- **位置を調整**：一時的に透過を解除し，ドラッグ移動（別ディスプレイ間も可）と左右端のドラッグによる幅変更を行う．`Esc` または「完了」でクリック透過へ戻る．
- **ディスプレイへ移動**：接続中のディスプレイ一覧からワンクリック移動．
- **位置をリセット**：下中央／上中央へ戻す．
- **原文を表示**／**文字サイズ（小・標準・大）**／**終了**．
- **文字揃え**で字幕と原文を「中央」（既定）または「左」に切り替える．「左」では暫定字幕に文字が追加されても行頭の横位置が固定される．待機中などの状態表示は中央揃え．
- 文字揃え，文字サイズ，原文の表示設定，ディスプレイごとの位置・幅は `~/Library/Application Support/jimaku/overlay.json` に保存される．外部ディスプレイをつなぎ直すと，そのディスプレイの位置と幅が復元される．

## 認識・翻訳パイプライン

- **音声認識**は `whisper.cpp` の Metal GPU と Flash Attention を使い，既定では暫定・確定の両方に `ggml-large-v3-turbo-q5_0.bin` を読み込む．`--draft-model base` を指定すると，暫定認識には軽量な `ggml-base-q5_1.bin`，確定認識には高精度な large-v3-turbo を使い分けて消費電力を抑える．ドラフトモデルには `tiny`・`base`・`small` の名前，モデルディレクトリ内の `.bin` ファイル名，またはモデルファイルへのパスを指定できる．セットアップで取得するのは `base` なので，それ以外の名前を使う場合は対応する GGML ファイルをモデルディレクトリへ配置する．入力言語を固定すると，確定認識で前の区間の原文を引き継ぐ．
- **文節優先 VAD と発話区切り**：適応ノイズフロア＋Silero VAD で発話区間を検出し，有音 0.4 秒ごとに進行中ブロック全体を暫定認識．3.5 秒以降は 0.26 秒の短い息継ぎで文節確定し，末尾 0.35 秒の余白を残して語尾欠けを防ぐ（連続発話の上限は 9 秒・前後重ね合わせ境界トリミング）．
- **ストリーミング翻訳**：PLaMo 3 Translate 0.8B MLX 4bit を `mlx_lm.stream_generate` で逐次生成し，暫定更新中も直前の訳文を保持してチラつきを防ぐ．直近の確定原文を最大3区間・計420文字まで参考情報として渡し，現在の区間を訳す．前の区間から12秒以上空くと，参考情報をリセットする．

## ASR ワーカー

```sh
jimaku worker --language ja    # jimaku-asr-worker --language ja also works
jimaku worker --language ja --draft-model base
```

`OPAS`/`OPAT` バイナリ入力（16 kHz Float32 PCM＋ジョブ単位の語彙プロンプト）と JSONL 出力（`ready` / `segment` / `chunk_done`）に対応し，`ja`・`en`・`auto` をサポートする．

## 開発

ソースディレクトリ内で使う場合は `./jimaku setup` でモデルを取得してビルドし，`./jimaku` で起動する．準備済みの依存を使う再ビルドは `./jimaku build` で行う．

```sh
./jimaku check
```

## ライセンス

jimaku 本体は [MIT ライセンス](LICENSE)で公開する．モデルはセットアップ時に配布元から取得し，それぞれの利用条件が適用される．

whisper.cpp，Whisper GGML，Silero VAD は MIT ライセンスで公開されている．アプリにはビルドに使った whisper.cpp のライセンス文を収録する． [whisper.cpp](https://github.com/ggml-org/whisper.cpp/blob/a8d002cfd879315632a579e73f0148d06959de36/LICENSE) · [Whisper GGML](https://huggingface.co/ggerganov/whisper.cpp) · [Silero VAD](https://huggingface.co/ggml-org/whisper-vad)

翻訳に使う PLaMo 3 Translate 0.8B MLX 4bit には，商用利用条件を含む PLaMo コミュニティライセンスが適用される． [モデルカード](https://huggingface.co/pfnet/plamo-3-translate-0.8b-MLX-4bit) · [PLaMo コミュニティライセンス](https://plamo.preferredai.jp/info/plamo-community-license-ja)

任意の話者分離には [MLX Audio](https://github.com/Blaizzy/mlx-audio) と [Nemotron 3 Diarization の MLX 変換版](https://huggingface.co/mlx-community/Nemotron-3-Diarization) を使う．モデルには [NVIDIA が示す Open Model License 1.1](https://huggingface.co/nvidia/Nemotron-3-Diarization#licenseterms-of-use) が適用される．
