#!/bin/bash
# Stage a private replay fixture only on a local emulator, never on a physical device.
set -eu
set -o pipefail
serial=${1:-}
audio=${2:-}
if [[ ! "$serial" =~ ^emulator-[0-9]+$ || ! -f "$audio" ]]; then
    echo "usage: $0 emulator-PORT session/audio.caf" >&2
    exit 2
fi
device=(adb -s "$serial")
[[ "$("${device[@]}" shell getprop ro.kernel.qemu | tr -d '\r')" == 1 ]]
package=jp.jimaku.nanoreplay
"${device[@]}" shell run-as "$package" mkdir -p files
ffmpeg -v error -nostdin -i "$audio" -ac 1 -ar 16000 -f s16le - |
    "${device[@]}" shell -T run-as "$package" sh -c "'cat > files/replay.new'"
"${device[@]}" shell run-as "$package" test -s files/replay.new
"${device[@]}" shell run-as "$package" mv files/replay.new files/replay.pcm
"${device[@]}" shell run-as "$package" wc -c files/replay.pcm
