#!/usr/bin/env bash
set -euo pipefail

readonly POC_PACKAGE="me.matsumo.recoder.debug"
readonly POC_ACTIVITY="me.matsumo.recoder.poc.StickyAudioPocActivity"
readonly POC_SERVICE="me.matsumo.recoder.poc.StickyAudioPocService"
readonly REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
readonly -a PROTOCOL_KEYS=(PROTOCOL_VERSION SIGNAL_ID SIGNAL_ASSET_SHA256 PLAYBACK_VOLUME_PERCENT DISTANCE_CM EMISSION_INTERVAL_MS)

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

parse_protocol() {
    local protocol_file="$1" line key value seen="|" count=0
    [[ -f "$protocol_file" ]] || die "protocol file missing"
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" != *$'\r'* && "$line" == *=* ]] || die "malformed protocol line"
        key="${line%%=*}"; value="${line#*=}"
        [[ -n "$key" && -n "$value" && "$seen" != *"|$key|"* ]] || die "empty or duplicate protocol value"
        case "$key" in
            PROTOCOL_VERSION) [[ "$value" == 1 ]] || die "unsupported protocol version" ;;
            SIGNAL_ID) [[ "$value" =~ ^[A-Za-z0-9_-]{1,64}$ ]] || die "invalid signal id" ;;
            SIGNAL_ASSET_SHA256) [[ "$value" =~ ^[0-9a-f]{64}$ ]] || die "invalid signal hash" ;;
            PLAYBACK_VOLUME_PERCENT) decimal_range "$value" 1 100 || die "invalid volume" ;;
            DISTANCE_CM) decimal_range "$value" 1 500 || die "invalid distance" ;;
            EMISSION_INTERVAL_MS) decimal_range "$value" 1000 60000 || die "invalid emission interval" ;;
            *) die "unknown protocol key: $key" ;;
        esac
        case "$key" in
            PROTOCOL_VERSION) PROTOCOL_VERSION="$value" ;;
            SIGNAL_ID) PROTOCOL_SIGNAL_ID="$value" ;;
            SIGNAL_ASSET_SHA256) PROTOCOL_SIGNAL_ASSET_SHA256="$value" ;;
            PLAYBACK_VOLUME_PERCENT) PROTOCOL_PLAYBACK_VOLUME_PERCENT="$value" ;;
            DISTANCE_CM) PROTOCOL_DISTANCE_CM="$value" ;;
            EMISSION_INTERVAL_MS) PROTOCOL_EMISSION_INTERVAL_MS="$value" ;;
        esac
        seen="$seen$key|"; count=$((count + 1))
    done < "$protocol_file"
    [[ "$count" -eq "${#PROTOCOL_KEYS[@]}" ]] || die "protocol key set is incomplete"
}

decimal_range() {
    local value="$1" minimum="$2" maximum="$3"
    [[ "$value" =~ ^[0-9]+$ ]] && ((10#$value >= minimum && 10#$value <= maximum))
}

protocol_value() {
    case "$1" in
        PROTOCOL_VERSION) printf '%s' "$PROTOCOL_VERSION" ;;
        SIGNAL_ID) printf '%s' "$PROTOCOL_SIGNAL_ID" ;;
        SIGNAL_ASSET_SHA256) printf '%s' "$PROTOCOL_SIGNAL_ASSET_SHA256" ;;
        PLAYBACK_VOLUME_PERCENT) printf '%s' "$PROTOCOL_PLAYBACK_VOLUME_PERCENT" ;;
        DISTANCE_CM) printf '%s' "$PROTOCOL_DISTANCE_CM" ;;
        EMISSION_INTERVAL_MS) printf '%s' "$PROTOCOL_EMISSION_INTERVAL_MS" ;;
        *) die "unknown protocol key" ;;
    esac
}

normalized_protocol() {
    printf 'DISTANCE_CM=%s\n' "$PROTOCOL_DISTANCE_CM"
    printf 'EMISSION_INTERVAL_MS=%s\n' "$PROTOCOL_EMISSION_INTERVAL_MS"
    printf 'PLAYBACK_VOLUME_PERCENT=%s\n' "$PROTOCOL_PLAYBACK_VOLUME_PERCENT"
    printf 'PROTOCOL_VERSION=%s\n' "$PROTOCOL_VERSION"
    printf 'SIGNAL_ASSET_SHA256=%s\n' "$PROTOCOL_SIGNAL_ASSET_SHA256"
    printf 'SIGNAL_ID=%s\n' "$PROTOCOL_SIGNAL_ID"
}

protocol_sha256() { normalized_protocol | shasum -a 256 | awk '{print $1}'; }
require_protocol_hash() { [[ "$1" == "$2" ]] || die "protocol hash mismatch"; }

load_frozen_protocol() {
    local output="$1" actual expected
    assert_managed_root "$output"
    [[ -z "${PROTOCOL_FILE:-}" ]] || die "PROTOCOL_FILE is accepted only by prepare"
    parse_protocol "$output/frozen-protocol.env"
    actual="$(protocol_sha256)"; expected="$(cat "$output/frozen-protocol.sha256")"
    require_protocol_hash "$actual" "$expected"
    FROZEN_PROTOCOL_SHA256="$actual"
}

state_protocol_sha256() {
    python3 -c 'import hashlib,json,sys
p=json.load(sys.stdin)["protocol"]
text="".join(f"{key}={p[key]}\n" for key in sorted(p))
print(hashlib.sha256(text.encode()).hexdigest())'
}

require_uuid() { [[ "$1" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$ ]] || die "invalid app-generated UUID"; }

private_root() {
    local requested="${1:-${TMPDIR:-/tmp}}" canonical trial
    canonical="$(cd "$requested" && pwd -P)"
    reject_worktree_path "$canonical"
    if command -v tmutil >/dev/null; then tmutil isexcluded "$canonical" | grep -q '\[Excluded\]' || die "host root is not excluded from backup"; fi
    trial="$(mktemp -d "$canonical/sticky-audio-poc.XXXXXX")"
    chmod 700 "$trial"
    python3 - "$trial/.sticky-audio-poc-managed" <<'PY'
import os, secrets, sys
fd = os.open(sys.argv[1], os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
os.write(fd, (secrets.token_hex(32) + "\n").encode())
os.fsync(fd)
os.close(fd)
PY
    assert_managed_root "$trial"
    printf '%s\n' "$trial"
}

reject_worktree_path() {
    local candidate="$1" worktree
    while IFS= read -r worktree; do
        [[ -n "$worktree" ]] || continue
        case "$candidate/" in "$worktree/"*) die "host root overlaps git worktree: $worktree";; esac
    done < <(git -C "$REPO_ROOT" worktree list --porcelain | sed -n 's/^worktree //p')
}

assert_managed_root() {
    local requested="$1" canonical
    [[ -d "$requested" ]] || die "managed trial directory is missing"
    canonical="$(cd "$requested" && pwd -P)"
    [[ "$canonical" == "$requested" ]] || die "trial directory must be canonical"
    [[ -f "$canonical/.sticky-audio-poc-managed" ]] || die "tool-created marker is absent"
    [[ "$(stat -f '%Lp' "$canonical")" == 700 ]] || die "host directory is not mode 0700"
    reject_worktree_path "$canonical"
    if command -v tmutil >/dev/null; then tmutil isexcluded "$canonical" | grep -q '\[Excluded\]' || die "trial directory is not excluded from backup"; fi
}

durable_append() {
    local file="$1" row="$2"
    python3 - "$file" "$row" <<'PY'
import os, sys
fd = os.open(sys.argv[1], os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
os.write(fd, (sys.argv[2].replace("\\t", "\t") + "\n").encode())
os.fsync(fd)
os.close(fd)
PY
}

json_field() { python3 -c 'import json,sys; print(json.load(sys.stdin)[sys.argv[1]])' "$1"; }

device_state() { adb -s "$ANDROID_SERIAL" exec-out run-as "$POC_PACKAGE" cat no_backup/sticky-audio-poc/session-state.json | tr -d '\r'; }
optional_device_state() {
    adb -s "$ANDROID_SERIAL" get-state >/dev/null
    adb -s "$ANDROID_SERIAL" shell run-as "$POC_PACKAGE" sh -c \
        "'[ ! -e no_backup/sticky-audio-poc/session-state.json ] || cat no_backup/sticky-audio-poc/session-state.json'" | tr -d '\r'
}
device_uptime_nanos() { adb -s "$ANDROID_SERIAL" shell cat /proc/uptime | python3 -c 'import sys; print(int(float(sys.stdin.read().split()[0])*1_000_000_000))'; }

device_manifest() {
    local session="$1"
    adb -s "$ANDROID_SERIAL" shell run-as "$POC_PACKAGE" sh -c \
        "'for f in no_backup/sticky-audio-poc/$session/*; do [ -f \"\$f\" ] || continue; printf \"%s %s %s\\n\" \"\$(sha256sum \"\$f\" | cut -d\" \" -f1)\" \"\$(stat -c %s \"\$f\")\" \"\${f##*/}\"; done'" | tr -d '\r' | sort
}

host_manifest() {
    local directory="$1" file
    for file in "$directory"/*; do
        [[ -f "$file" ]] || continue
        printf '%s %s %s\n' "$(shasum -a 256 "$file" | awk '{print $1}')" "$(stat -f '%z' "$file")" "$(basename "$file")"
    done | sort
}

delete_captured_audio() {
    local output="$1"
    assert_managed_root "$output"
    [[ ! -d "$output/device" ]] || find "$output/device" -type f \( -name '*.wav' -o -name '*.wav.part' \) -delete
    [[ ! -d "$output/device" || -z "$(find "$output/device" -type f \( -name '*.wav' -o -name '*.wav.part' \) -print -quit)" ]] || die "captured audio deletion failed"
}

device_snapshot() {
    adb -s "$ANDROID_SERIAL" get-state
    adb -s "$ANDROID_SERIAL" shell getprop ro.build.fingerprint
    adb -s "$ANDROID_SERIAL" shell getprop ro.product.model
    adb -s "$ANDROID_SERIAL" shell getprop ro.build.version.sdk
    adb -s "$ANDROID_SERIAL" shell dumpsys battery
    adb -s "$ANDROID_SERIAL" shell dumpsys power
    adb -s "$ANDROID_SERIAL" shell dumpsys package "$POC_PACKAGE"
}

service_dump() { adb -s "$ANDROID_SERIAL" shell dumpsys activity services "$POC_PACKAGE/$POC_SERVICE"; }
process_pid() {
    adb -s "$ANDROID_SERIAL" get-state >/dev/null
    adb -s "$ANDROID_SERIAL" shell sh -c "'pidof $POC_PACKAGE || [ \$? -eq 1 ]'" | tr -d '\r'
}

session_events() {
    local session="$1"
    require_uuid "$session"
    adb -s "$ANDROID_SERIAL" get-state >/dev/null
    adb -s "$ANDROID_SERIAL" shell run-as "$POC_PACKAGE" sh -c \
        "'set -- no_backup/sticky-audio-poc/$session/events-*.jsonl; [ -e \"\$1\" ] || exit 0; cat \"\$@\"'" | tr -d '\r'
}
