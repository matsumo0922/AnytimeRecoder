#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
. "$SCRIPT_DIR/lib.sh"

usage() { echo "usage: ANDROID_SERIAL=<serial> $0 prepare|launch|emit|observe|terminate|reopen-observer|pull|review|cleanup [args]"; }
[[ $# -ge 1 ]] || { usage; exit 2; }
parse_protocol "${PROTOCOL_FILE:-$SCRIPT_DIR/protocol.env}"
command -v adb >/dev/null || die "adb is required"
: "${ANDROID_SERIAL:?ANDROID_SERIAL is required}"

case "$1" in
    prepare)
        [[ -z "$(git status --porcelain)" ]] || die "source worktree is dirty"
        apk="${2:-androidApp/build/outputs/apk/debug/androidApp-universal-debug.apk}"
        [[ -f "$apk" ]] || die "built debug APK is missing"
        output="$(private_root "${POC_HOST_TEMP_ROOT:-${TMPDIR:-/tmp}}")"
        "$SCRIPT_DIR/generate-signal.py" "$output/known-signal.wav"
        built_hash="$(shasum -a 256 "$apk" | awk '{print $1}')"
        adb -s "$ANDROID_SERIAL" install -r "$apk" >/dev/null
        adb -s "$ANDROID_SERIAL" exec-out pm path "$POC_PACKAGE" | sed -n 's/^package://p' | tr -d '\r' > "$output/base-apk-path"
        device_apk="$(cat "$output/base-apk-path")"
        installed_hash="$(adb -s "$ANDROID_SERIAL" exec-out cat "$device_apk" | shasum -a 256 | awk '{print $1}')"
        [[ "$built_hash" == "$installed_hash" ]] || die "installed APK differs from built APK"
        { echo "commit=$(git rev-parse HEAD)"; echo "builtApkSha256=$built_hash"; echo "installedBaseApkSha256=$installed_hash"; echo "startToDeathBudgetSeconds=180"; echo "restartDeadlineSeconds=600"; echo "evidenceFinalizationGraceSeconds=15"; device_snapshot; } > "$output/artifact-and-device.txt"
        available_kib="$(adb -s "$ANDROID_SERIAL" shell run-as "$POC_PACKAGE" df -Pk no_backup | tail -1 | awk '{print $4}')"
        required_bytes=$((16000 * 2 * 900 * 2 + 16 * 1024 * 1024))
        ((available_kib * 1024 >= required_bytes)) || die "insufficient no-backup storage"
        echo "$output"
        ;;
    launch)
        args=()
        for key in "${PROTOCOL_KEYS[@]}"; do args+=(--es "$key" "$(protocol_value "$key")"); done
        adb -s "$ANDROID_SERIAL" shell am start -n "$POC_PACKAGE/$POC_ACTIVITY" "${args[@]}"
        echo "Press Start on the visible Activity; the tool never starts capture itself."
        ;;
    emit)
        output="${2:?private trial directory required}"; signal="$output/known-signal.wav"
        [[ -f "$signal" ]] || die "managed known signal is missing"
        host_before="$(python3 -c 'import time; print(time.monotonic_ns())')"
        device_before="$(adb -s "$ANDROID_SERIAL" shell 'echo $(date +%s%3N) $(cat /proc/uptime)' | tr -d '\r')"
        afplay "$signal"
        host_after="$(python3 -c 'import time; print(time.monotonic_ns())')"
        device_after="$(adb -s "$ANDROID_SERIAL" shell 'echo $(date +%s%3N) $(cat /proc/uptime)' | tr -d '\r')"
        printf '%s\t%s\t%s\t%s\t%s\n' "$host_before" "$host_after" "$device_before" "$device_after" "$PROTOCOL_SIGNAL_ID" >> "$output/emissions.tsv"
        ;;
    observe)
        output="${2:?private trial directory required}"; duration="${3:-600}"; mkdir -p "$output/polls"
        start="$(date +%s)"; last="$start"
        while (( $(date +%s) - start <= duration )); do
            now="$(date +%s)"; gap=$((now - last)); ((gap <= 3)) || echo "HOST_OBSERVATION_LOST gap=$gap" >> "$output/result.tsv"
            { date -u +%FT%TZ; echo "pid=$(process_pid)"; service_dump; } >> "$output/polls/continuous.log" || echo "HOST_OBSERVATION_LOST poll" >> "$output/result.tsv"
            last="$now"; sleep 2
        done
        ;;
    terminate)
        mechanism="${2:?mechanism required}"; output="${3:?private trial directory required}"; before="$(process_pid)"; [[ -n "$before" ]] || die "no pre-termination PID"
        started="$(date +%s)"; status=0
        case "$mechanism" in
            crash) adb -s "$ANDROID_SERIAL" shell am crash "$POC_PACKAGE" || status=$? ;;
            am-kill) adb -s "$ANDROID_SERIAL" shell am kill "$POC_PACKAGE" || status=$? ;;
            force-stop) adb -s "$ANDROID_SERIAL" shell am force-stop "$POC_PACKAGE" || status=$? ;;
            reboot) adb -s "$ANDROID_SERIAL" reboot || status=$? ;;
            signal) [[ -n "${POC_SIGNAL_COMMAND:-}" ]] || die "POC_SIGNAL_COMMAND is not explicitly available"; adb -s "$ANDROID_SERIAL" shell sh -c "$POC_SIGNAL_COMMAND" || status=$? ;;
            memory-pressure) [[ -n "${POC_MEMORY_PRESSURE_COMMAND:-}" ]] || die "POC_MEMORY_PRESSURE_COMMAND is not explicitly available"; adb -s "$ANDROID_SERIAL" shell sh -c "$POC_MEMORY_PRESSURE_COMMAND" || status=$? ;;
            task-manager-stop) echo "Use the device Task Manager Stop UI now; no command is substituted." ;;
            *) die "unsupported mechanism" ;;
        esac
        after="$(process_pid)"; { echo "intendedPath=$mechanism"; echo "invokedMechanism=$mechanism"; echo "commandExitStatus=$status"; echo "prePid=$before"; echo "postCommandPid=$after"; echo "commandEpoch=$started"; } >> "$output/termination.txt"
        ;;
    reopen-observer)
        output="${2:?private trial directory required}"
        adb -s "$ANDROID_SERIAL" shell am start -n "$POC_PACKAGE/$POC_ACTIVITY" >/dev/null
        printf 'observerReopenPid=%s\n' "$(process_pid)" >> "$output/termination.txt"
        ;;
    pull)
        output="${2:?private trial directory required}"; session="${3:?session UUID required}"; require_uuid "$session"
        mkdir -p "$output/device"
        adb -s "$ANDROID_SERIAL" shell run-as "$POC_PACKAGE" sh -c "cd no_backup/sticky-audio-poc && find '$session' -type f -exec sha256sum {} +" | tr -d '\r' | sort > "$output/device-files.sha256"
        adb -s "$ANDROID_SERIAL" exec-out run-as "$POC_PACKAGE" tar -C no_backup/sticky-audio-poc -cf - "$session" | tar -C "$output/device" -xf -
        (cd "$output/device" && find "$session" -type f -exec shasum -a 256 {} \; | sort) > "$output/host-files.sha256"
        diff -u "$output/device-files.sha256" "$output/host-files.sha256" || die "device and host artifact hashes differ"
        ;;
    review)
        output="${2:?private trial directory required}"; wav="${3:?managed WAV required}"; verdict="${4:?CONFIRMED, NOT_CONFIRMED, or AMBIGUOUS required}"
        [[ "$verdict" == CONFIRMED || "$verdict" == NOT_CONFIRMED || "$verdict" == AMBIGUOUS ]] || die "invalid verdict"
        canonical_output="$(cd "$output" && pwd -P)"; canonical_wav="$(cd "$(dirname "$wav")" && pwd -P)/$(basename "$wav")"
        [[ "$canonical_wav" == "$canonical_output/"* && "$canonical_wav" == *.wav ]] || die "WAV is outside managed root"
        afplay "$canonical_wav"
        hash="$(shasum -a 256 "$canonical_wav" | awk '{print $1}')"
        printf '%s\t%s\t%s\t%s\t%s\n' "$(date -u +%FT%TZ)" "$PROTOCOL_SIGNAL_ID" "$(basename "$wav")" "$hash" "$verdict" >> "$output/human-review.tsv"
        find "$canonical_output/device" -type f \( -name '*.wav' -o -name '*.wav.part' \) -delete
        [[ -z "$(find "$canonical_output/device" -type f \( -name '*.wav' -o -name '*.wav.part' \) -print -quit)" ]] || die "raw WAV deletion failed"
        ;;
    cleanup)
        output="${2:?private trial directory required}"; session="${3:?session UUID required}"; require_uuid "$session"
        [[ -z "$(process_pid)" ]] || die "process remains active"
        service_dump | grep -q "$POC_SERVICE" && die "service remains present"
        state="$(adb -s "$ANDROID_SERIAL" exec-out run-as "$POC_PACKAGE" cat no_backup/sticky-audio-poc/session-state.json)"
        [[ "$state" == *'"active":false'* ]] || die "persisted session remains active"
        first="$(adb -s "$ANDROID_SERIAL" shell run-as "$POC_PACKAGE" find "no_backup/sticky-audio-poc/$session" -type f -exec stat -c '%n %s' {} +)"; sleep 2
        second="$(adb -s "$ANDROID_SERIAL" shell run-as "$POC_PACKAGE" find "no_backup/sticky-audio-poc/$session" -type f -exec stat -c '%n %s' {} +)"
        [[ "$first" == "$second" ]] || die "session is not quiescent"
        [[ -f "$output/device-files.sha256" ]] || die "verified pull record is absent"
        adb -s "$ANDROID_SERIAL" shell run-as "$POC_PACKAGE" rm -r -- "no_backup/sticky-audio-poc/$session"
        ;;
    *) usage; exit 2 ;;
esac
