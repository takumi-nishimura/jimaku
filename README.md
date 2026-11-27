# jimaku

Live captions and two-way English–Japanese translation for macOS

Apple Silicon Mac で，再生音声やマイク音声を端末内で認識・翻訳し，操作中のウィンドウに字幕を重ねる．

## セットアップと起動

macOS 15 以降の Apple Silicon Mac，Xcode 16 以降の Command Line Tools，Git，CMake 3.20 以降，`uv` が必要．初回はインターネットに接続し，クローンしたディレクトリでインストールする．

```sh
./jimaku install
```

`install` は初回に GitHub から固定コミットの whisper.cpp を取得し，Hugging Face から Whisper large-v3-turbo の GGML 量子化モデル，Silero VAD，PLaMo 3 Translate を取得する．Whisper と Silero VAD のファイルは SHA-256 で検証する．この Mac 上でビルドしたアプリと音声認識ワーカーは `~/Library/Application Support/jimaku` に，コマンド `jimaku` と `jimaku-asr-worker` は `~/.local/bin` に配置する．モデルの取得量は合計約 1.6 GB．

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
```

- 初回はシステム設定で起動元の「システムオーディオ録音のみ」（`--mic` は「マイク」）を許可する．
- 入力言語の既定は `--from auto` で，各発話区間の言語を判定する．`--to en`／`--to ja` を指定すると訳先を固定し，同じ言語の区間は原文を表示する．`--to off` は原文字幕のみ．1区間に複数言語が混ざる発話は区間全体で判定する．
- 字幕が出ない場合は `jimaku --check-audio`（マイクは `jimaku --mic --check-audio`）で最大 5 秒の入力診断を行える．
- `--headless` は確定した字幕を標準出力に出す．`--json` を併用すると途中の更新も JSONL で出力する．
- `--timing` で認識・翻訳の所要時間（ms）を標準エラーに出力する．

### 字幕表示とマルチディスプレイ操作

直近の確定字幕（最大 2 件）を上に残し，進行中の暫定字幕を下段に表示する．字幕のクリックは背後のウィンドウに届く．メニューバーのアイコンから以下を操作できる．

- **位置を調整**：一時的に透過を解除し，ドラッグ移動（別ディスプレイ間も可）と左右端のドラッグによる幅変更を行う．`Esc` または「完了」でクリック透過へ戻る．
- **ディスプレイへ移動**：接続中のディスプレイ一覧からワンクリック移動．
- **位置をリセット**：下中央／上中央へ戻す．
- **原文を表示**／**文字サイズ（小・標準・大）**／**終了**．
- 位置・幅はディスプレイ識別子ごとに `~/Library/Application Support/jimaku/overlay.json` へ保存され，外部ディスプレイをつなぎ直したときに復元される．

## 認識・翻訳パイプライン

- **音声認識**は `whisper.cpp` の Metal GPU と Flash Attention を使い，`ggml-large-v3-turbo-q5_0.bin` を読み込む．入力言語を固定すると，確定認識で前の区間の原文を引き継ぐ．
- **文節優先 VAD と発話区切り**：適応ノイズフロア＋Silero VAD で発話区間を検出し，有音 0.4 秒ごとに進行中ブロック全体を暫定認識．3.5 秒以降は 0.26 秒の短い息継ぎで文節確定し，末尾 0.35 秒の余白を残して語尾欠けを防ぐ（連続発話の上限は 9 秒・前後重ね合わせ境界トリミング）．
- **ストリーミング翻訳**：PLaMo 3 Translate 0.8B MLX 4bit を `mlx_lm.stream_generate` で逐次生成し，暫定更新中も直前の訳文を保持してチラつきを防ぐ．直近の確定原文を最大3区間・計420文字まで参考情報として渡し，現在の区間を訳す．前の区間から12秒以上空くと，参考情報をリセットする．

## ASR ワーカー

```sh
jimaku worker --language ja    # jimaku-asr-worker --language ja also works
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
