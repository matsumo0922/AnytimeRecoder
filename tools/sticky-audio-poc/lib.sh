#!/usr/bin/env bash
set -euo pipefail

readonly POC_PACKAGE="me.matsumo.recoder.debug"
readonly POC_ACTIVITY="me.matsumo.recoder.poc.StickyAudioPocActivity"
readonly POC_SERVICE="me.matsumo.recoder.poc.StickyAudioPocService"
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

protocol_extras() {
    local key
    for key in "${PROTOCOL_KEYS[@]}"; do printf '%s\0%s\0%s\0' --es "$key" "$(protocol_value "$key")"; done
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

require_uuid() { [[ "$1" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$ ]] || die "invalid app-generated UUID"; }

private_root() {
    local requested="${1:-${TMPDIR:-/tmp}}" canonical trial
    canonical="$(cd "$requested" && pwd -P)"
    case "$canonical/" in "$PWD/"*|*/AnytimeRecoder*/*) die "host root overlaps a worktree";; esac
    if command -v tmutil >/dev/null; then tmutil isexcluded "$canonical" | grep -q '\[Excluded\]' || die "host root is not excluded from backup"; fi
    trial="$(mktemp -d "$canonical/sticky-audio-poc.XXXXXX")"
    chmod 700 "$trial"
    [[ "$(stat -f '%Lp' "$trial")" == 700 ]] || die "host directory is not mode 0700"
    printf '%s\n' "$trial"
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
process_pid() { adb -s "$ANDROID_SERIAL" shell pidof "$POC_PACKAGE" 2>/dev/null | tr -d '\r' || true; }
