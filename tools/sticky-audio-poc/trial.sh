#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
. "$SCRIPT_DIR/lib.sh"

usage() { echo "usage: ANDROID_SERIAL=<serial> $0 prepare|launch|baseline|preflight|terminate-observe|pull|record-stop|cleanup|review [args]"; }
[[ $# -ge 1 ]] || { usage; exit 2; }
parse_protocol "${PROTOCOL_FILE:-$SCRIPT_DIR/protocol.env}"
command -v adb >/dev/null || die "adb is required"
: "${ANDROID_SERIAL:?ANDROID_SERIAL is required}"

emit_signal() {
    local output="$1" signal="$output/known-signal.wav" host_before host_after device_before device_after
    [[ -f "$signal" ]] || die "managed known signal is missing"
    host_before="$(python3 -c 'import time; print(time.monotonic_ns())')"
    device_before="$(device_uptime_nanos)"
    afplay "$signal"
    host_after="$(python3 -c 'import time; print(time.monotonic_ns())')"
    device_after="$(device_uptime_nanos)"
    durable_append "$output/emissions.tsv" "$host_before	$host_after	$device_before	$device_after	$PROTOCOL_SIGNAL_ID"
}

copy_device_file() {
    local remote="$1" local_file="$2"
    adb -s "$ANDROID_SERIAL" exec-out run-as "$POC_PACKAGE" cat "$remote" > "$local_file"
}

case "$1" in
    prepare)
        [[ -z "$(git -C "$REPO_ROOT" status --porcelain)" ]] || die "source worktree is dirty"
        apk="${2:-$REPO_ROOT/androidApp/build/outputs/apk/debug/androidApp-universal-debug.apk}"
        [[ -f "$apk" ]] || die "built debug APK is missing"
        sdk_root="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
        aapt="$(find "$sdk_root/build-tools" -mindepth 2 -maxdepth 2 -name aapt -type f | sort -V | tail -1)"
        [[ -x "$aapt" ]] || die "Android aapt is required for package identity"
        output="$(private_root "${POC_HOST_TEMP_ROOT:-${TMPDIR:-/tmp}}")"
        "$SCRIPT_DIR/generate-signal.py" "$output/known-signal.wav"
        built_hash="$(shasum -a 256 "$apk" | awk '{print $1}')"
        badging="$("$aapt" dump badging "$apk" | sed -n '1p')"
        built_package="$(printf '%s\n' "$badging" | sed -n "s/^package: name='\([^']*\)'.*/\1/p")"
        built_code="$(printf '%s\n' "$badging" | sed -n "s/.*versionCode='\([^']*\)'.*/\1/p")"
        built_name="$(printf '%s\n' "$badging" | sed -n "s/.*versionName='\([^']*\)'.*/\1/p")"
        [[ "$built_package" == "$POC_PACKAGE" ]] || die "unexpected built package: $built_package"
        adb -s "$ANDROID_SERIAL" install -r "$apk" >/dev/null
        device_apk="$(adb -s "$ANDROID_SERIAL" exec-out pm path "$built_package" | sed -n 's/^package://p' | tr -d '\r')"
        installed_hash="$(adb -s "$ANDROID_SERIAL" exec-out cat "$device_apk" | shasum -a 256 | awk '{print $1}')"
        package_dump="$(adb -s "$ANDROID_SERIAL" shell dumpsys package "$built_package" | tr -d '\r')"
        installed_code="$(printf '%s\n' "$package_dump" | sed -n 's/.*versionCode=\([0-9]*\).*/\1/p' | head -1)"
        installed_name="$(printf '%s\n' "$package_dump" | sed -n 's/.*versionName=//p' | head -1)"
        [[ "$built_hash" == "$installed_hash" ]] || die "installed APK differs from built APK"
        [[ "$built_code" == "$installed_code" && "$built_name" == "$installed_name" ]] || die "installed package metadata differs from built APK"
        {
            echo "commit=$(git -C "$REPO_ROOT" rev-parse HEAD)"
            echo "packageName=$built_package"
            echo "versionCode=$built_code"
            echo "versionName=$built_name"
            echo "builtApkSha256=$built_hash"
            echo "installedBaseApkSha256=$installed_hash"
            echo "startToDeathBudgetSeconds=180"
            echo "restartDeadlineSeconds=600"
            echo "evidenceFinalizationGraceSeconds=15"
            device_snapshot
        } > "$output/artifact-and-device.txt"
        available_kib="$(adb -s "$ANDROID_SERIAL" shell run-as "$POC_PACKAGE" df -Pk no_backup | tail -1 | awk '{print $4}')"
        required_bytes=$((16000 * 2 * 900 * 2 + 16 * 1024 * 1024))
        ((available_kib * 1024 >= required_bytes)) || die "insufficient no-backup storage"
        echo "$output"
        ;;
    launch)
        output="${2:?managed trial directory required}"; assert_managed_root "$output"
        args=()
        for key in "${PROTOCOL_KEYS[@]}"; do args+=(--es "$key" "$(protocol_value "$key")"); done
        adb -s "$ANDROID_SERIAL" shell am start -n "$POC_PACKAGE/$POC_ACTIVITY" "${args[@]}" >/dev/null
        echo "Press the visible Start button, then run: $0 baseline $output"
        ;;
    baseline)
        output="${2:?managed trial directory required}"; assert_managed_root "$output"
        state="$(device_state)"
        session="$(printf '%s' "$state" | json_field sessionId)"; require_uuid "$session"
        active="$(printf '%s' "$state" | json_field active)"; [[ "$active" == True ]] || die "capture is not active"
        started="$(printf '%s' "$state" | json_field startedElapsedRealtimeNanos)"
        pre_pid="$(process_pid)"; [[ "$pre_pid" =~ ^[0-9]+$ ]] || die "one pre-termination PID is required"
        now="$(device_uptime_nanos)"; ((now <= started + 180000000000)) || die "Start-origin termination budget already expired"
        python3 - "$output/trial-state.json" "$session" "$started" "$pre_pid" <<'PY'
import json, os, sys
with open(sys.argv[1], "x") as f:
    json.dump({"sessionId":sys.argv[2], "startedDeviceNanos":int(sys.argv[3]), "prePid":int(sys.argv[4])}, f)
    f.flush(); os.fsync(f.fileno())
PY
        echo "baseline recorded for session $session and PID $pre_pid"
        ;;
    preflight)
        output="${2:?managed trial directory required}"; mode="${3:?positive or negative required}"; verdict="${4:?verdict required}"
        assert_managed_root "$output"; [[ "$mode" == positive || "$mode" == negative ]] || die "invalid control mode"
        [[ -f "$output/trial-state.json" ]] || die "baseline is absent"
        session="$(json_field sessionId < "$output/trial-state.json")"
        before="$(device_manifest "$session" | awk '$3 ~ /\.wav$/ {print $3}' | sort)"
        [[ "$mode" == negative ]] || emit_signal "$output"
        deadline=$((SECONDS + 15)); wav=""
        while ((SECONDS <= deadline)); do
            after="$(device_manifest "$session" | awk '$3 ~ /\.wav$/ {print $3}' | sort)"
            wav="$(comm -13 <(printf '%s\n' "$before") <(printf '%s\n' "$after") | tail -1)"
            [[ -n "$wav" ]] && break
            sleep 1
        done
        [[ -n "$wav" ]] || die "no finalized preflight WAV"
        mkdir -p "$output/preflight"
        copy_device_file "no_backup/sticky-audio-poc/$session/$wav" "$output/preflight/$wav"
        adb -s "$ANDROID_SERIAL" shell run-as "$POC_PACKAGE" sh -c "'cat no_backup/sticky-audio-poc/$session/events-*.jsonl'" > "$output/preflight/events.jsonl"
        "$SCRIPT_DIR/analyze-evidence.py" "$output/preflight/events.jsonl" "$output/emissions.tsv" "$wav" "$mode"
        afplay "$output/preflight/$wav"
        durable_append "$output/preflight-review.tsv" "$(date -u +%FT%TZ)	$mode	$wav	$(shasum -a 256 "$output/preflight/$wav" | awk '{print $1}')	$verdict"
        find "$output/preflight" -type f \( -name '*.wav' -o -name '*.wav.part' \) -delete
        ;;
    terminate-observe)
        output="${2:?managed trial directory required}"; mechanism="${3:?mechanism required}"; mode="${4:?positive or negative required}"
        assert_managed_root "$output"; [[ "$mode" == positive || "$mode" == negative ]] || die "invalid control mode"
        started="$(json_field startedDeviceNanos < "$output/trial-state.json")"; old_pid="$(json_field prePid < "$output/trial-state.json")"
        now="$(device_uptime_nanos)"; remaining=$(((started + 180000000000 - now) / 1000000000))
        ((remaining > 0)) || { durable_append "$output/result.tsv" "TERMINATION_NOT_ESTABLISHED	START_BUDGET_EXPIRED"; die "Start-origin death budget expired"; }
        status=0
        case "$mechanism" in
            crash) adb -s "$ANDROID_SERIAL" shell am crash "$POC_PACKAGE" || status=$? ;;
            am-kill) adb -s "$ANDROID_SERIAL" shell am kill "$POC_PACKAGE" || status=$? ;;
            force-stop) adb -s "$ANDROID_SERIAL" shell am force-stop "$POC_PACKAGE" || status=$? ;;
            reboot) adb -s "$ANDROID_SERIAL" reboot || status=$? ;;
            signal) [[ -n "${POC_SIGNAL_COMMAND:-}" ]] || die "POC_SIGNAL_COMMAND is unavailable"; adb -s "$ANDROID_SERIAL" shell sh -c "$POC_SIGNAL_COMMAND" || status=$? ;;
            memory-pressure) [[ -n "${POC_MEMORY_PRESSURE_COMMAND:-}" ]] || die "POC_MEMORY_PRESSURE_COMMAND is unavailable"; adb -s "$ANDROID_SERIAL" shell sh -c "$POC_MEMORY_PRESSURE_COMMAND" || status=$? ;;
            task-manager-stop) echo "Use the device Task Manager Stop UI now." ;;
            *) die "unsupported mechanism" ;;
        esac
        deadline=$((SECONDS + remaining)); dead=0
        while ((SECONDS <= deadline)); do
            current="$(process_pid)"
            [[ " $current " != *" $old_pid "* ]] && { dead=1; break; }
            sleep 1
        done
        durable_append "$output/termination.tsv" "commandTime=$(date -u +%FT%TZ)	mechanism=$mechanism	commandStatus=$status	oldPid=$old_pid	commandPostPid=$(process_pid)"
        ((dead == 1)) || { durable_append "$output/result.tsv" "TERMINATION_NOT_ESTABLISHED	OLD_PID_PRESENT"; die "old PID did not disappear"; }

        observation_start="$(python3 -c 'import time; print(time.monotonic_ns())')"; observation_deadline=$((SECONDS + 600))
        last_poll=$SECONDS; next_emit=$SECONDS; service_restart=0; recorder_restart=0; finalized=0; replacement_pid=""
        mkdir -p "$output/polls"
        while ((SECONDS <= observation_deadline)); do
            now_seconds=$SECONDS; gap=$((now_seconds - last_poll))
            ((gap <= 4)) || { durable_append "$output/result.tsv" "HOST_OBSERVATION_LOST	gap=$gap"; die "continuous observation was lost"; }
            dump="$(service_dump 2>&1)" || { durable_append "$output/result.tsv" "HOST_OBSERVATION_LOST	adb"; die "service poll failed"; }
            pid="$(process_pid)"
            { date -u +%FT%TZ; echo "pid=$pid"; printf '%s\n' "$dump"; } >> "$output/polls/continuous.log"
            if [[ "$dump" == *"$POC_SERVICE"* ]]; then service_restart=1; fi
            if [[ -n "$pid" && "$pid" != "$old_pid" ]]; then replacement_pid="$pid"; fi
            events="$(adb -s "$ANDROID_SERIAL" shell run-as "$POC_PACKAGE" sh -c "'cat no_backup/sticky-audio-poc/*/events-*.jsonl 2>/dev/null'" 2>/dev/null || true)"
            if [[ -n "$replacement_pid" ]] && printf '%s\n' "$events" | grep -q "\"eventType\":\"RECORDER_STARTED\".*\"pid\":$replacement_pid"; then recorder_restart=1; fi
            if [[ -n "$replacement_pid" ]] && printf '%s\n' "$events" | grep -q "\"eventType\":\"CHUNK_FINALIZED\".*\"pid\":$replacement_pid"; then finalized=1; fi
            if [[ "$mode" == positive && $SECONDS -ge $next_emit ]]; then emit_signal "$output"; next_emit=$((SECONDS + PROTOCOL_EMISSION_INTERVAL_MS / 1000)); fi
            last_poll=$SECONDS
            sleep 2
        done
        if ((recorder_restart == 1 && finalized == 0)); then
            grace=$((SECONDS + 15))
            while ((SECONDS <= grace)); do
                events="$(adb -s "$ANDROID_SERIAL" shell run-as "$POC_PACKAGE" sh -c "'cat no_backup/sticky-audio-poc/*/events-*.jsonl 2>/dev/null'" 2>/dev/null || true)"
                printf '%s\n' "$events" | grep -q "\"eventType\":\"CHUNK_FINALIZED\".*\"pid\":$replacement_pid" && { finalized=1; break; }
                sleep 1
            done
        fi
        durable_append "$output/termination.tsv" "observationStartMonotonicNanos=$observation_start	replacementPid=$replacement_pid"
        durable_append "$output/result.tsv" "OBSERVED	serviceRestart=$service_restart	recorderStarted=$recorder_restart	finalizedWav=$finalized	mode=$mode"
        if ((service_restart == 0)); then outcome="SERVICE_NOT_OBSERVED_WITHIN_WINDOW"
        elif ((recorder_restart == 0)); then outcome="SERVICE_RESTARTED_RECORDER_FAILED"
        elif ((finalized == 0)); then outcome="AUDIO_EVIDENCE_NOT_FINALIZED"
        else outcome="RESTART_EVIDENCE_READY_FOR_REVIEW"
        fi
        durable_append "$output/result.tsv" "OUTCOME	$outcome"
        ;;
    pull)
        output="${2:?managed trial directory required}"; assert_managed_root "$output"
        session="$(json_field sessionId < "$output/trial-state.json")"; require_uuid "$session"
        mkdir -p "$output/device/$session"
        device_manifest "$session" > "$output/device-manifest.txt"
        adb -s "$ANDROID_SERIAL" exec-out run-as "$POC_PACKAGE" tar -C no_backup/sticky-audio-poc -cf - "$session" | tar -C "$output/device" -xf -
        host_manifest "$output/device/$session" > "$output/host-manifest.txt"
        diff -u "$output/device-manifest.txt" "$output/host-manifest.txt" || die "device and host name/size/hash differ"
        ;;
    record-stop)
        output="${2:?managed trial directory required}"; assert_managed_root "$output"
        session="$(json_field sessionId < "$output/trial-state.json")"
        state="$(device_state)"; [[ "$(printf '%s' "$state" | json_field active)" == False ]] || die "persisted session remains active"
        dump="$(service_dump 2>&1 || true)"; [[ "$dump" != *"$POC_SERVICE"* && "$dump" != *"Restarting"* ]] || die "service or pending restart remains"
        events="$(adb -s "$ANDROID_SERIAL" shell run-as "$POC_PACKAGE" sh -c "'cat no_backup/sticky-audio-poc/$session/events-*.jsonl'" 2>/dev/null)"
        printf '%s\n' "$events" | grep -q '"eventType":"USER_STOP"' || die "normal Stop evidence is absent"
        first="$(device_manifest "$session")"; sleep 2; second="$(device_manifest "$session")"; [[ "$first" == "$second" ]] || die "session is not quiescent"
        durable_append "$output/normal-stop.tsv" "$(date -u +%FT%TZ)	$session	VERIFIED"
        ;;
    cleanup)
        output="${2:?managed trial directory required}"; assert_managed_root "$output"
        session="$(json_field sessionId < "$output/trial-state.json")"; require_uuid "$session"
        [[ -s "$output/normal-stop.tsv" ]] || die "verified normal Stop is absent"
        state="$(device_state)"; [[ "$(printf '%s' "$state" | json_field active)" == False ]] || die "persisted session became active"
        dump="$(service_dump 2>&1 || true)"; [[ "$dump" != *"$POC_SERVICE"* && "$dump" != *"Restarting"* ]] || die "service or pending restart remains"
        events="$(adb -s "$ANDROID_SERIAL" shell run-as "$POC_PACKAGE" sh -c "'cat no_backup/sticky-audio-poc/$session/events-*.jsonl'" 2>/dev/null)"
        printf '%s\n' "$events" | grep -q '"eventType":"USER_STOP"' || die "normal Stop evidence disappeared"
        current="$(device_manifest "$session")"; sleep 2; stable="$(device_manifest "$session")"
        [[ "$current" == "$stable" ]] || die "device session changed during cleanup verification"
        [[ "$current" == "$(cat "$output/device-manifest.txt")" ]] || die "device snapshot changed after pull"
        [[ "$(host_manifest "$output/device/$session")" == "$current" ]] || die "host snapshot differs before cleanup"
        adb -s "$ANDROID_SERIAL" shell run-as "$POC_PACKAGE" rm -r -- "no_backup/sticky-audio-poc/$session"
        ;;
    review)
        output="${2:?managed trial directory required}"; wav="${3:?managed WAV required}"; mode="${4:?positive or negative required}"; verdict="${5:?verdict required}"
        assert_managed_root "$output"; canonical_wav="$(cd "$(dirname "$wav")" && pwd -P)/$(basename "$wav")"
        [[ "$verdict" == CONFIRMED || "$verdict" == NOT_CONFIRMED || "$verdict" == AMBIGUOUS ]] || die "invalid verdict"
        [[ "$canonical_wav" == "$output/device/"* && "$canonical_wav" == *.wav ]] || die "WAV is outside managed capture root"
        events_file="$output/review-events.jsonl"; find "$output/device" -name 'events-*.jsonl' -exec cat {} + > "$events_file"
        "$SCRIPT_DIR/analyze-evidence.py" "$events_file" "$output/emissions.tsv" "$(basename "$wav")" "$mode"
        afplay "$canonical_wav"
        durable_append "$output/human-review.tsv" "$(date -u +%FT%TZ)	$mode	$(basename "$wav")	$(shasum -a 256 "$canonical_wav" | awk '{print $1}')	$verdict"
        case "$verdict" in
            CONFIRMED) outcome="SERVICE_RESTARTED_SIGNAL_CONFIRMED" ;;
            NOT_CONFIRMED) outcome="SERVICE_RESTARTED_SIGNAL_NOT_CONFIRMED" ;;
            AMBIGUOUS) outcome="SIGNAL_REVIEW_AMBIGUOUS" ;;
        esac
        durable_append "$output/result.tsv" "REVIEW_OUTCOME	$outcome"
        find "$output/device" -type f \( -name '*.wav' -o -name '*.wav.part' \) -delete
        [[ -z "$(find "$output/device" -type f \( -name '*.wav' -o -name '*.wav.part' \) -print -quit)" ]] || die "raw WAV deletion failed"
        ;;
    *) usage; exit 2 ;;
esac
