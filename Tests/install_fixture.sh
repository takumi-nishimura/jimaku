#!/bin/sh
set -eu

repo=$(dirname "$(dirname "$(realpath "$0")")")
cli=${1:-$repo/jimaku}
root=$(mktemp -d "${TMPDIR:-/tmp}/jimaku-install-fixture.XXXXXX")
trap 'rm -rf "$root"' EXIT

bin="$root/bin"
state="$root/state"
cache="$root/cache"
install_bin="$root/install-bin"
fake_bin="$root/swift-bin"
log="$root/log"
mkdir -p "$bin" "$fake_bin"
: > "$log"

export JIMAKU_STATE="$state"
export JIMAKU_CACHE="$cache"
export JIMAKU_BIN_DIR="$install_bin"
export JIMAKU_TEST_LOG="$log"
export JIMAKU_FAKE_EXECUTABLE="$fake_bin/jimaku"
export JIMAKU_REAL_PYTHON3="$(command -v python3)"
export PATH="$bin:$PATH"
export HOME="$root/home"

cat > "$bin/git" <<'GIT'
#!/bin/sh
while [ "${1:-}" = -C ]; do
    shift 2
done
case "${1:-}" in
    rev-parse)
        printf '%s\n' 'a8d002cfd879315632a579e73f0148d06959de36'
        ;;
    apply)
        case " $* " in
            *' --reverse '*) ;;
            *) exit 1 ;;
        esac
        ;;
esac
GIT

cat > "$bin/cmake" <<'CMAKE'
#!/bin/sh
if [ "${1:-}" = --build ]; then
    mkdir -p "$2"
    cp "$JIMAKU_FAKE_EXECUTABLE" "$2/jimaku-whisper-worker"
fi
CMAKE

cat > "$bin/ctest" <<'CTEST'
#!/bin/sh
exit 0
CTEST

cat > "$bin/swift" <<'SWIFT'
#!/bin/sh
for argument in "$@"; do
    if [ "$argument" = --show-bin-path ]; then
        dirname "$JIMAKU_FAKE_EXECUTABLE"
        exit 0
    fi
done
SWIFT

cat > "$bin/uv" <<'UV'
#!/bin/sh
set -eu
printf 'uv %s\n' "${1:-}" >> "$JIMAKU_TEST_LOG"
case "${1:-}" in
    venv)
        for target do :; done
        mkdir -p "$target/bin"
        cat > "$target/bin/python" <<'PYTHON'
#!/bin/sh
case "${1:-}" in
    -I|-c|-)
        exit 0
        ;;
esac
case "${1##*/}" in
    models.py)
        printf 'models' >> "$JIMAKU_TEST_LOG"
        for argument in "$@"; do
            case $argument in
                --with-*)
                    printf ' %s' "$argument" >> "$JIMAKU_TEST_LOG"
                    ;;
            esac
        done
        printf '\n' >> "$JIMAKU_TEST_LOG"
        ;;
    setup_speakers.py)
        printf 'speaker-model\n' >> "$JIMAKU_TEST_LOG"
        printf 'speaker-setup\n'
        ;;
    speakers.py)
        printf 'speaker-smoke\n' >> "$JIMAKU_TEST_LOG"
        printf 'speaker-smoke\n'
        ;;
esac
PYTHON
        chmod +x "$target/bin/python"
        ;;
    pip)
        [ "${JIMAKU_TEST_FAIL_UV_PIP:-0}" != 1 ] || exit 1
        ;;
esac
UV

cat > "$bin/python3" <<'PYTHON3'
#!/bin/sh
if [ "${1:-}" = -B ] && [ "${2##*/}" = cohere_model.py ]; then
    case " $* " in
        *' --check '*)
            case " $* " in
                *' --with-speakers '*)
                    exit 1
                    ;;
                *' --with-cohere '*)
                    printf 'cohere-check\n' >> "$JIMAKU_TEST_LOG"
                    exit 0
                    ;;
            esac
            exit 1
            ;;
    esac
fi
exec "$JIMAKU_REAL_PYTHON3" "$@"
PYTHON3

chmod +x "$bin/git" "$bin/cmake" "$bin/ctest" "$bin/swift" "$bin/uv" "$bin/python3"

cat > "$fake_bin/jimaku" <<'APP'
#!/bin/sh
exit 0
APP
chmod +x "$fake_bin/jimaku"

whisper_src="$cache/src/whisper-a8d002cfd879"
mkdir -p "$whisper_src"
printf 'fixture\n' > "$whisper_src/CMakeLists.txt"
printf 'fixture\n' > "$whisper_src/LICENSE"

mkdir -p "$state/models/plamo/LICENSE" "$state/python/bin"
cat > "$state/python/bin/python" <<'PYTHON'
#!/bin/sh
exit 0
PYTHON
chmod +x "$state/python/bin/python"
printf 'fixture\n' > "$state/models/ggml-large-v3-turbo-q5_0.bin"
printf 'fixture\n' > "$state/models/ggml-base-q5_1.bin"
printf 'fixture\n' > "$state/models/ggml-silero-v6.2.0.bin"
for asset in config.json model.safetensors modeling_plamo_mlx.py tokenizer.jsonl \
    tokenizer_config.json tokenization_plamo.py special_tokens_map.json chat_template.jinja \
    generation_config.json LICENSE/ja; do
    printf 'fixture\n' > "$state/models/plamo/$asset"
done

expect_log() {
    expected=$1
    actual=$(cat "$log")
    if [ "$actual" != "$expected" ]; then
        printf 'Unexpected install fixture log\nExpected:\n%s\nActual:\n%s\n' \
            "$expected" "$actual" >&2
        exit 1
    fi
}

reset_log() {
    : > "$log"
}

run_cli() {
    set +e
    "$cli" "$@" >"$root/stdout" 2>"$root/stderr"
    status=$?
    set -e
    if [ "$status" -ne 0 ]; then
        printf 'Command failed with status %s: %s %s\n' "$status" "$cli" "$*" >&2
        cat "$root/stdout" "$root/stderr" >&2
        exit 1
    fi
    cat "$root/stdout"
}

speaker_log=$(printf 'uv venv\nuv pip\nspeaker-model\nspeaker-smoke')

reset_log
output=$(run_cli setup-speakers)
expect_log "$speaker_log"
printf '%s\n' "$output" | grep -Fq 'speaker-setup'
printf '%s\n' "$output" | grep -Fq 'speaker-smoke'

reset_log
run_cli setup speakers >/dev/null
expect_log "$speaker_log"

reset_log
output=$(run_cli install --with-speakers)
expect_log "$speaker_log"
for module in session_edits session_sync speaker_cli speaker_profiles meeting_search; do
    cmp "$repo/runtime/$module.py" "$state/jimaku.app/Contents/Resources/$module.py"
done
printf '%s\n' "$output" | "$JIMAKU_REAL_PYTHON3" -c '
import sys

text = sys.stdin.read()
setup = text.index("speaker-setup\n")
installed = text.index("Installed ")
if setup >= installed:
    raise SystemExit("speaker setup did not precede the install success message")
'

combined_log=$(printf 'cohere-check\nuv venv\nuv pip\nspeaker-model\nspeaker-smoke')
reset_log
output=$(run_cli install --with-cohere --with-speakers)
expect_log "$combined_log"
printf '%s\n' "$output" | grep -Fq 'Installed '

reset_log
output=$(run_cli install --with-speakers --with-cohere)
expect_log "$combined_log"
printf '%s\n' "$output" | grep -Fq 'Installed '

setup_log=$(printf 'uv venv\nuv pip\nmodels --with-cohere\nuv venv\nuv pip\nspeaker-model\nspeaker-smoke')
reset_log
output=$(run_cli setup --with-cohere --with-speakers)
expect_log "$setup_log"
printf '%s\n' "$output" | grep -Fqx 'Ready. Run ./jimaku to start captions.'

plain_setup_log=$(printf 'uv venv\nuv pip\nmodels\nuv venv\nuv pip\nspeaker-model\nspeaker-smoke')
reset_log
output=$(run_cli setup --with-speakers)
expect_log "$plain_setup_log"
printf '%s\n' "$output" | grep -Fqx 'Ready. Run ./jimaku to start captions.'

reset_log
set +e
failure_output=$(JIMAKU_TEST_FAIL_UV_PIP=1 "$cli" install --with-speakers 2>&1)
failure_status=$?
set -e
if [ "$failure_status" -eq 0 ]; then
    printf 'install --with-speakers unexpectedly succeeded when speaker setup failed\n' >&2
    exit 1
fi
case $failure_output in
    *Installed*)
        printf 'install --with-speakers printed a success message after speaker setup failed\n' >&2
        exit 1
        ;;
esac
