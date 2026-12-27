#!/bin/sh
set -eu

repo=$(dirname "$(dirname "$(realpath "$0")")")
cli=${1:-$repo/jimaku}
state=$(mktemp -d "${TMPDIR:-/tmp}/jimaku-cli.XXXXXX")
trap 'rm -rf "$state"' EXIT
export JIMAKU_STATE="$state"

app_bin="$state/jimaku.app/Contents/MacOS/jimaku"
mkdir -p "$(dirname "$app_bin")"
cat > "$app_bin" <<'APP'
#!/bin/sh
printf 'launched\n'
for argument do
    printf '<%s>\n' "$argument"
done
APP
chmod +x "$app_bin"

expect() {
    expected=$1
    shift
    actual=$("$cli" "$@")
    if [ "$actual" != "$expected" ]; then
        printf 'Unexpected output from %s %s\nExpected:\n%s\nActual:\n%s\n' \
            "$cli" "$*" "$expected" "$actual" >&2
        exit 1
    fi
}

expect_usage_error() {
    action=$1
    shift
    set +e
    output=$("$cli" "$action" "$@" 2>&1)
    status=$?
    set -e
    if [ "$status" -ne 2 ]; then
        printf 'Expected %s %s to exit 2, got %s with output:\n%s\n' \
            "$action" "$*" "$status" "$output" >&2
        exit 1
    fi
    expected=$(printf 'Usage: ./jimaku %s [--with-cohere] [--with-speakers]' "$action")
    case $output in
        *"$expected"*) ;;
        *)
            printf 'Expected usage for %s %s to include:\n%s\nActual:\n%s\n' \
                "$action" "$*" "$expected" "$output" >&2
            exit 1
            ;;
    esac
}

expect 'launched'
expect "$(printf 'launched\n<record>\n<session folder>\n<--mic>')" record 'session folder' --mic
expect "$(printf 'launched\n<voice>\n<register>\n<--file>\n<my voice.wav>')" voice register --file 'my voice.wav'
file='sample audio.wav'
forwarded=$(printf 'launched\n<--file>\n<%s>\n<--check-audio>' "$file")
expect "$forwarded" --file "$file" --check-audio
expect "$(printf 'launched\n<--mic>')" --mic
expect "$(printf 'launched\n<--mic>')" live --mic
expect "$(printf 'launched\n<--draft-model>\n<base>')" --draft-model base
expect "$(printf 'launched\n<--engine>\n<cohere>')" --engine cohere
expect "$(printf 'launched\n<--engine>\n<cohere>\n<--draft-model>\n<nano>')" \
    --engine cohere --draft-model nano
expect "$(printf 'launched\n<--engine>\n<whispercpp>')" --engine whispercpp
expect "$(printf 'launched\n<--translate-final-only>')" --translate-final-only
expect "$(printf 'launched\n<--machine-readable>')" --machine-readable
expect "$(printf 'launched\n<duplex>\n<--mic>\n<--system>\n<--json>')" duplex --mic --system --json
shared=$(printf 'launched\n<duplex>\n<--shared-file>\n<%s>\n<--local-reference>\n<a>\n<--peer-reference>\n<b>' "$file")
expect "$(printf '%s\n<--unattributed-replies>\n<ja>\n<--json>' "$shared")" \
    duplex --shared-file "$file" --local-reference a --peer-reference b --unattributed-replies ja --json
expect "$(printf 'launched\n<--list-input-devices>')" --list-input-devices
"$cli" --help | grep -Fqx 'Live captions and two-way English–Japanese translation for macOS'
"$cli" --help | grep -Fq -- '[--draft-model MODEL]'
"$cli" --help | grep -Fq -- '[--engine whispercpp|cohere|speechcpp]'
"$cli" --help | grep -Fq -- '[--cohere-transcript-mode verbatim|clean]'
"$cli" --help | grep -Fq -- '--with-cohere'
"$cli" --help | grep -Fq -- '--with-speakers'
"$cli" --help | grep -Fq -- 'setup-separation'
"$cli" separate --help | grep -Fq -- '--peer-reference'
"$cli" --help | grep -Fq -- 'jimaku install [--with-cohere] [--with-speakers]'
"$cli" --help | grep -Fq -- 'jimaku export DIRECTORY'
"$cli" --help | grep -Fq -- 'jimaku recover DIRECTORY'
"$cli" --help | grep -Fq -- '[--whole-file]'
"$cli" --help | grep -Fq -- '[--machine-readable]'
expect_usage_error install unexpected
expect_usage_error install --with-cohere unexpected
expect_usage_error install --with-speakers unexpected
expect_usage_error install --with-cohere --with-speakers unexpected
expect_usage_error install --with-speakers --with-cohere unexpected
expect_usage_error setup --with-speakers unexpected

mkdir "$state/bin"
cat > "$state/bin/open" <<'OPEN'
#!/bin/sh
set -eu
[ "$#" -eq 2 ] && [ "$1" = -- ] && [ -d "$2" ] || exit 1
printf '%s\n' "$2"
OPEN
chmod +x "$state/bin/open"
(
    export PATH="$state/bin:$PATH"
    export HOME="$state/home"
    export JIMAKU_STATE="$state/state with spaces"
    unset JIMAKU_SESSIONS_DIR
    expect "$HOME/Jimaku/sessions" open
    [ ! -e "$JIMAKU_STATE" ]
    export JIMAKU_SESSIONS_DIR="$state/saved sessions"
    expect "$JIMAKU_SESSIONS_DIR" open
    printf 'saved\n' > "$JIMAKU_SESSIONS_DIR/existing"
    expect "$JIMAKU_SESSIONS_DIR" open
    [ "$(cat "$JIMAKU_SESSIONS_DIR/existing")" = saved ]
)

helper="$state/jimaku.app/Contents/Helpers/jimaku-whisper-worker"
plamo="$state/models/plamo"
mkdir -p "$(dirname "$helper")" "$state/python/bin" "$plamo/LICENSE"
cp "$app_bin" "$helper"
ln -s "$(command -v python3)" "$state/python/bin/python"
printf 'fixture\n' > "$state/models/ggml-large-v3-turbo-q5_0.bin"
printf 'fixture\n' > "$state/models/ggml-base-q5_1.bin"
for asset in config.json model.safetensors modeling_plamo_mlx.py tokenizer.jsonl \
    tokenizer_config.json tokenization_plamo.py special_tokens_map.json chat_template.jinja \
    generation_config.json LICENSE/ja; do
    printf 'fixture\n' > "$plamo/$asset"
done

expect_translation_status() {
    report=$("$cli" doctor)
    printf '%s\n' "$report" | python3 -c '
import json
import sys

report = json.load(sys.stdin)
missing = sys.argv[1:]
expected = not missing
if report["translation_ready"] != expected or report["models"]["plamo"] != expected:
    raise SystemExit(f"Expected translation_ready={expected}, got {report}")
if report.get("plamo_missing_files", []) != missing:
    raise SystemExit(f"Expected missing PLaMo files {missing}, got {report}")
if report["models"].get("ggml_whisper_draft") is not True:
    raise SystemExit(f"Expected ggml_whisper_draft=True, got {report}")
if report["cohere_ready"] or report["models"]["cohere"]:
    raise SystemExit(f"Expected the missing Cohere snapshot to be reported, got {report}")
if report["cohere_nano_ready"] or report["models"]["cohere_nano"]:
    raise SystemExit(f"Expected the missing Nano snapshot to be reported, got {report}")
if report["separation_ready"] or set(report["separation"]) != {"ecapa-voxceleb", "fast-dialogue-sidon"}:
    raise SystemExit("Separation must remain optional and report both missing models")
if report["speaker_context_ready"]:
    raise SystemExit("Speaker context cannot be ready without the separation runtime")
if report["cohere_nano"]["revision"] != "a672c2ff33b580749bd81473b4526a1a0b021e9f":
    raise SystemExit(f"Expected the pinned Nano revision, got {report}")
' "$@"
}

expect_translation_status
rm "$plamo/modeling_plamo_mlx.py"
: > "$plamo/chat_template.jinja"
expect_translation_status modeling_plamo_mlx.py chat_template.jinja

expect "$(printf 'launched\n<--mic>\n<--save>\n<session folder>\n<--record>\n<--speakers>')" \
    --mic --save 'session folder' --record --speakers
expect "$(printf 'launched\n<recover>\n<session folder>\n<--json>')" \
    recover 'session folder' --json
expect "$(printf 'launched\n<reprocess>\n<session folder>\n<--from>\n<ja>')" \
    reprocess 'session folder' --from ja
expect "$(printf 'launched\n<reprocess>\n<session folder>\n<--engine>\n<cohere>\n<--whole-file>')" \
    reprocess 'session folder' --engine cohere --whole-file

mkdir -p "$state/jimaku.app/Contents/Resources" "$state/exported_session"
cp "$repo/runtime/session_watch.py" "$repo/runtime/session_export.py" \
    "$state/jimaku.app/Contents/Resources/"
printf '%s\n' '{"schema":2,"id":"cli-export","provider":"jimaku"}' \
    > "$state/exported_session/session.json"
printf '%s\n' '{"seq":1,"kind":"utterance","utterance":1,"start":0.0,"end":1.5,"source":"字幕テスト"}' \
    > "$state/exported_session/events.jsonl"
printf '%s\n' '{"seq":2,"kind":"end","status":"complete","reason":"input_processed","end":1.5,"endSample":24000}' \
    > "$state/exported_session/end.json"
cat "$state/exported_session/end.json" >> "$state/exported_session/events.jsonl"
"$cli" export "$state/exported_session" --format srt | grep -Fqx '字幕テスト'
cp "$cli" "$state/installed_jimaku"
chmod +x "$state/installed_jimaku"
"$state/installed_jimaku" watch "$state/exported_session" | grep -Fq '"closed": true'
"$state/installed_jimaku" export "$state/exported_session" --format vtt | grep -Fqx 'WEBVTT'
[ ! -e "$state/jimaku.app/Contents/Resources/__pycache__" ]

sh "$repo/Tests/install_fixture.sh" "$cli"
