#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
. "$SCRIPT_DIR/lib.sh"

usage() { echo "usage: ANDROID_SERIAL=<serial> $0 prepare|launch|baseline|preflight|terminate-observe|pull|record-stop|cleanup|review [args]"; }
[[ $# -ge 1 ]] || { usage; exit 2; }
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
    durable_append "$output/emissions.tsv" "$host_before	$host_after	$device_before	$device_after	$PROTOCOL_SIGNAL_ID	$PROTOCOL_SIGNAL_ASSET_SHA256	$FROZEN_PROTOCOL_SHA256"
}

copy_device_file() {
    local remote="$1" local_file="$2"
    adb -s "$ANDROID_SERIAL" exec-out run-as "$POC_PACKAGE" cat "$remote" > "$local_file"
}

prompt_verdict() {
    local verdict
    while true; do
        read -r -p "Verdict (CONFIRMED / NOT_CONFIRMED / AMBIGUOUS): " verdict
        case "$verdict" in CONFIRMED|NOT_CONFIRMED|AMBIGUOUS) printf '%s\n' "$verdict"; return;; esac
    done
}

launch_activity() {
    local -a args=()
    local key
    for key in "${PROTOCOL_KEYS[@]}"; do args+=(--es "$key" "$(protocol_value "$key")"); done
    adb -s "$ANDROID_SERIAL" shell am start -n "$POC_PACKAGE/$POC_ACTIVITY" "${args[@]}" >/dev/null
}

pull_session() {
    local output="$1" session="$2"
    mkdir -p "$output/device/$session"
    device_manifest "$session" > "$output/device-manifest.txt" || die "device manifest retrieval failed"
    adb -s "$ANDROID_SERIAL" exec-out run-as "$POC_PACKAGE" tar -C no_backup/sticky-audio-poc -cf - "$session" | \
        tar -C "$output/device" -xf - || die "session pull failed"
    host_manifest "$output/device/$session" > "$output/host-manifest.txt" || die "host manifest failed"
    diff -u "$output/device-manifest.txt" "$output/host-manifest.txt" || die "device and host name/size/hash differ"
}

verify_normal_stop() {
    local output="$1" session state dump events first second
    session="$(json_field sessionId < "$output/trial-state.json")"
    state="$(device_state)" || return 1
    [[ "$(printf '%s' "$state" | json_field active)" == False ]] || return 1
    dump="$(service_dump)" || return 1
    [[ "$dump" != *"$POC_SERVICE"* && "$dump" != *"Restarting"* ]] || return 1
    events="$(session_events "$session")" || return 1
    printf '%s\n' "$events" | grep -q '"eventType":"USER_STOP"' || return 1
    first="$(device_manifest "$session")" || return 1
    sleep 2
    second="$(device_manifest "$session")" || return 1
    [[ "$first" == "$second" ]] || return 1
    durable_append "$output/normal-stop.tsv" "$(date -u +%FT%TZ)	$session	VERIFIED"
}

remove_pulled_session() {
    local output="$1" session="$2" state dump current
    state="$(device_state)" || die "device state retrieval failed"
    [[ "$(printf '%s' "$state" | json_field active)" == False ]] || die "persisted session became active"
    dump="$(service_dump)" || die "service state retrieval failed"
    [[ "$dump" != *"$POC_SERVICE"* && "$dump" != *"Restarting"* ]] || die "service or pending restart remains"
    current="$(device_manifest "$session")" || die "device manifest retrieval failed"
    [[ "$current" == "$(cat "$output/device-manifest.txt")" ]] || die "device snapshot changed after pull"
    [[ "$(host_manifest "$output/device/$session")" == "$current" ]] || die "host snapshot differs before cleanup"
    adb -s "$ANDROID_SERIAL" shell run-as "$POC_PACKAGE" rm -r -- "no_backup/sticky-audio-poc/$session" || die "device session removal failed"
    adb -s "$ANDROID_SERIAL" shell run-as "$POC_PACKAGE" sh -c \
        "'[ ! -e no_backup/sticky-audio-poc/$session ]'" || die "device session deletion failed"
}

wait_for_inactive_state() {
    local deadline=$((SECONDS + 60)) state
    while ((SECONDS <= deadline)); do
        state="$(device_state)" || return 1
        [[ "$(printf '%s' "$state" | json_field active)" == False ]] && return
        sleep 1
    done
    return 1
}

termination_not_established() {
    local output="$1" reason="$2" session
    durable_append "$output/result.tsv" "TERMINATION_NOT_ESTABLISHED	$reason"
    if ! adb -s "$ANDROID_SERIAL" get-state >/dev/null 2>&1; then
        durable_append "$output/result.tsv" "NORMAL_STOP_CLEANUP_PENDING	DEVICE_UNAVAILABLE"
        return 1
    fi
    read -r -p "Use the visible Activity or notification Stop, then press Enter: " _
    session="$(json_field sessionId < "$output/trial-state.json")"
    if (verify_normal_stop "$output" && pull_session "$output" "$session" && remove_pulled_session "$output" "$session" && delete_captured_audio "$output"); then
        durable_append "$output/result.tsv" "NORMAL_STOP_CLEANUP	VERIFIED_AND_REMOVED"
    else
        durable_append "$output/result.tsv" "NORMAL_STOP_CLEANUP_PENDING	VERIFICATION_OR_REMOVAL_FAILED"
    fi
    return 1
}

capture_exit_info() {
    local output="$1" phase="$2" old_pid="$3" file="$output/exit-info-$phase.txt" status
    if adb -s "$ANDROID_SERIAL" shell dumpsys activity exit-info "$POC_PACKAGE" > "$file" 2>&1; then
        status="$("$SCRIPT_DIR/extract-exit-info.py" "$file" "$old_pid" "$output/exit-info-$phase-old-pid.txt")"
    else
        status="UNAVAILABLE"
    fi
    durable_append "$output/termination.tsv" "exitInfoPhase=$phase\toldPid=$old_pid\tstatus=$status"
}

poll_observation() {
    local now_seconds gap dump pid events candidate_lines summary
    now_seconds=$SECONDS; gap=$((now_seconds - OBS_LAST_POLL))
    ((gap <= 4)) || { durable_append "$OBS_OUTPUT/result.tsv" "HOST_OBSERVATION_LOST\tgap=$gap"; die "continuous observation was lost"; }
    dump="$(service_dump 2>&1)" || { durable_append "$OBS_OUTPUT/result.tsv" "HOST_OBSERVATION_LOST\tadb"; die "service poll failed"; }
    if ! pid="$(process_pid)"; then
        durable_append "$OBS_OUTPUT/result.tsv" "HOST_OBSERVATION_LOST\tprocess-transport"
        die "process poll failed"
    fi
    { date -u +%FT%TZ; echo "pid=$pid"; printf '%s\n' "$dump"; } >> "$OBS_OUTPUT/polls/continuous.log"
    if ! events="$(session_events "$OBS_SESSION")"; then
        durable_append "$OBS_OUTPUT/result.tsv" "HOST_OBSERVATION_LOST\tevent-transport"
        die "event poll failed"
    fi
    if [[ -z "$OBS_REPLACEMENT_PID" && -n "$pid" && "$pid" != "$OBS_OLD_PID" ]]; then OBS_REPLACEMENT_PID="$pid"; fi
    if [[ -n "$OBS_REPLACEMENT_PID" ]]; then
        candidate_lines="$(printf '%s\n' "$events" | grep "\"pid\":$OBS_REPLACEMENT_PID" | grep '"eventType":"SERVICE_START"' | grep '"nullIntent":true' || true)"
        [[ -n "$candidate_lines" ]] && OBS_SERVICE_RESTART=1
        printf '%s\n' "$events" | grep "\"pid\":$OBS_REPLACEMENT_PID" | grep -q '"eventType":"RECORDER_STARTED"' && OBS_RECORDER_RESTART=1
        printf '%s\n' "$events" | grep "\"pid\":$OBS_REPLACEMENT_PID" | grep -q '"eventType":"CHUNK_FINALIZED"' && OBS_FINALIZED=1
        summary="$(printf '%s\n' "$events" | "$SCRIPT_DIR/summarize-process-events.py" "$OBS_REPLACEMENT_PID")"
        OBS_CLIENT_SILENCED="$(printf '%s' "$summary" | json_field clientSilenced)"
        OBS_FAILURE_STAGE="$(printf '%s' "$summary" | json_field failureStage)"
        OBS_FAILURE_EXCEPTION="$(printf '%s' "$summary" | json_field failureException)"
    fi
    if [[ "$OBS_MODE" == positive && $SECONDS -ge $OBS_NEXT_EMIT ]]; then
        emit_signal "$OBS_OUTPUT"
        OBS_NEXT_EMIT=$((SECONDS + PROTOCOL_EMISSION_INTERVAL_MS / 1000))
    fi
    OBS_LAST_POLL=$SECONDS
}

case "$1" in
    prepare)
        parse_protocol "${PROTOCOL_FILE:-$SCRIPT_DIR/protocol.env}"
        [[ -z "$(git -C "$REPO_ROOT" status --porcelain)" ]] || die "source worktree is dirty"
        apk="${2:-$REPO_ROOT/androidApp/build/outputs/apk/debug/androidApp-universal-debug.apk}"
        [[ -f "$apk" ]] || die "built debug APK is missing"
        sdk_root="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
        aapt="$(find "$sdk_root/build-tools" -mindepth 2 -maxdepth 2 -name aapt -type f | sort -V | tail -1)"
        [[ -x "$aapt" ]] || die "Android aapt is required for package identity"
        output="$(private_root "${POC_HOST_TEMP_ROOT:-${TMPDIR:-/tmp}}")"
        normalized_protocol > "$output/frozen-protocol.env"
        FROZEN_PROTOCOL_SHA256="$(protocol_sha256)"
        printf '%s\n' "$FROZEN_PROTOCOL_SHA256" > "$output/frozen-protocol.sha256"
        chmod 600 "$output/frozen-protocol.env" "$output/frozen-protocol.sha256"
        "$SCRIPT_DIR/generate-signal.py" "$output/known-signal.wav"
        signal_hash="$(shasum -a 256 "$output/known-signal.wav" | awk '{print $1}')"
        [[ "$signal_hash" == "$PROTOCOL_SIGNAL_ASSET_SHA256" ]] || { printf 'retainedTrialRoot=%s\n' "$output" >&2; die "generated signal differs from frozen asset hash"; }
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
        available_bytes=$((available_kib * 1024))
        durable_append "$output/storage.tsv" "requiredBytes=$required_bytes	availableBytes=$available_bytes"
        ((available_bytes >= required_bytes)) || { printf 'retainedTrialRoot=%s\n' "$output" >&2; die "insufficient no-backup storage"; }
        echo "$output"
        ;;
    launch)
        output="${2:?managed trial directory required}"; load_frozen_protocol "$output"
        dump="$(service_dump)"; [[ "$dump" != *"$POC_SERVICE"* && "$dump" != *"Restarting"* ]] || die "prior service or pending restart remains"
        prior_state="$(optional_device_state)"
        if [[ -n "$prior_state" ]]; then [[ "$(printf '%s' "$prior_state" | json_field active)" == False ]] || die "prior active session remains"; fi
        launch_activity
        echo "Press the visible Start button, then run: $0 baseline $output"
        ;;
    baseline)
        output="${2:?managed trial directory required}"; load_frozen_protocol "$output"
        state="$(device_state)"
        session="$(printf '%s' "$state" | json_field sessionId)"; require_uuid "$session"
        active="$(printf '%s' "$state" | json_field active)"; [[ "$active" == True ]] || die "capture is not active"
        app_protocol_hash="$(printf '%s' "$state" | state_protocol_sha256)"
        require_protocol_hash "$app_protocol_hash" "$FROZEN_PROTOCOL_SHA256"
        power_file="$output/baseline-power.txt"; battery_file="$output/baseline-battery.txt"
        adb -s "$ANDROID_SERIAL" shell dumpsys power > "$power_file"
        adb -s "$ANDROID_SERIAL" shell dumpsys battery > "$battery_file"
        grep -q 'mWakefulness=Asleep\|Display Power: state=OFF' "$power_file" || die "screen must be off at baseline"
        for source in AC USB Wireless Dock; do
            grep -qi "${source} powered: false" "$battery_file" || die "$source charging source must be false"
        done
        started="$(printf '%s' "$state" | json_field startedElapsedRealtimeNanos)"
        pre_pid="$(process_pid)"; [[ "$pre_pid" =~ ^[0-9]+$ ]] || die "one pre-termination PID is required"
        boot_count="$(adb -s "$ANDROID_SERIAL" shell settings get global boot_count | tr -d '\r')"; [[ "$boot_count" =~ ^[0-9]+$ ]] || die "boot count unavailable"
        python3 - "$output/trial-state.json" "$session" "$started" "$pre_pid" "$boot_count" <<'PY'
import json, os, sys
with open(sys.argv[1], "x") as f:
    json.dump({"sessionId":sys.argv[2], "startedDeviceNanos":int(sys.argv[3]), "prePid":int(sys.argv[4]), "bootCount":int(sys.argv[5])}, f)
    f.flush(); os.fsync(f.fileno())
PY
        durable_append "$output/baseline.tsv" "protocolHash=$FROZEN_PROTOCOL_SHA256	signalId=$PROTOCOL_SIGNAL_ID	assetHash=$PROTOCOL_SIGNAL_ASSET_SHA256	bootCount=$boot_count	screenState=OFF	ac=false	usb=false	wireless=false	dock=false"
        now="$(device_uptime_nanos)"; ((now <= started + 180000000000)) || termination_not_established "$output" START_BUDGET_EXPIRED
        echo "baseline recorded for session $session and PID $pre_pid"
        ;;
    preflight)
        output="${2:?managed trial directory required}"; mode="${3:?positive or negative required}"
        load_frozen_protocol "$output"; [[ "$mode" == positive || "$mode" == negative ]] || die "invalid control mode"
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
        preflight_dir="$output/preflight-$mode"; mkdir -p "$preflight_dir"
        copy_device_file "no_backup/sticky-audio-poc/$session/$wav" "$preflight_dir/$wav"
        while read -r event_name; do
            [[ -n "$event_name" ]] && copy_device_file "no_backup/sticky-audio-poc/$session/$event_name" "$preflight_dir/$event_name"
        done < <(device_manifest "$session" | awk '$3 ~ /^events-.*\.jsonl$/ {print $3}')
        original_pid="$(json_field prePid < "$output/trial-state.json")"
        "$SCRIPT_DIR/analyze-evidence.py" "$preflight_dir" "$output/emissions.tsv" "$wav" "$mode" "$original_pid" \
            "$FROZEN_PROTOCOL_SHA256" "$PROTOCOL_SIGNAL_ID" "$PROTOCOL_SIGNAL_ASSET_SHA256"
        afplay "$preflight_dir/$wav"
        verdict="$(prompt_verdict)"
        hash="$(shasum -a 256 "$preflight_dir/$wav" | awk '{print $1}')"
        expected="CONFIRMED"; [[ "$mode" == negative ]] && expected="NOT_CONFIRMED"
        result="FAILED"; [[ "$verdict" == "$expected" ]] && result="SUCCESS"
        durable_append "$output/preflight-review.tsv" "$(date -u +%FT%TZ)	$mode	$wav	$hash	$verdict	$result	$FROZEN_PROTOCOL_SHA256	$PROTOCOL_SIGNAL_ID	$PROTOCOL_SIGNAL_ASSET_SHA256"
        find "$preflight_dir" -type f \( -name '*.wav' -o -name '*.wav.part' \) -delete
        [[ "$result" == SUCCESS ]] || die "$mode preflight verdict must be $expected"
        ;;
    terminate-observe)
        output="${2:?managed trial directory required}"; mechanism="${3:?mechanism required}"; mode="${4:?positive or negative required}"
        load_frozen_protocol "$output"; [[ "$mode" == positive || "$mode" == negative ]] || die "invalid control mode"
        awk -F '\t' -v mode="$mode" -v protocol="$FROZEN_PROTOCOL_SHA256" -v signal="$PROTOCOL_SIGNAL_ID" \
            -v asset="$PROTOCOL_SIGNAL_ASSET_SHA256" \
            '$2 == mode && $6 == "SUCCESS" && $7 == protocol && $8 == signal && $9 == asset { found=1 } END { exit !found }' \
            "$output/preflight-review.tsv" || die "successful $mode preflight is required"
        started="$(json_field startedDeviceNanos < "$output/trial-state.json")"; old_pid="$(json_field prePid < "$output/trial-state.json")"
        now="$(device_uptime_nanos)"; remaining=$(((started + 180000000000 - now) / 1000000000))
        ((remaining > 0)) || termination_not_established "$output" START_BUDGET_EXPIRED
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
        if [[ "$mechanism" == reboot ]]; then
            command_post_pid="EXPECTED_ADB_DISCONNECT"
        elif ! command_post_pid="$(process_pid)"; then
            command_post_pid="TRANSPORT_UNAVAILABLE"
        fi
        durable_append "$output/termination.tsv" "commandTime=$(date -u +%FT%TZ)	mechanism=$mechanism	commandStatus=$status	oldPid=$old_pid	commandPostPid=$command_post_pid"
        deadline=$((SECONDS + remaining)); dead=0
        if [[ "$mechanism" == reboot ]]; then
            baseline_boot_count="$(json_field bootCount < "$output/trial-state.json")"
            while ((SECONDS <= deadline)); do
                if adb -s "$ANDROID_SERIAL" get-state >/dev/null 2>&1; then
                    current_boot_count="$(adb -s "$ANDROID_SERIAL" shell settings get global boot_count 2>/dev/null | tr -d '\r')"
                    if [[ "$current_boot_count" =~ ^[0-9]+$ && "$current_boot_count" != "$baseline_boot_count" ]]; then
                        dead=1
                        durable_append "$output/termination.tsv" "rebootBoundary=VERIFIED	baselineBootCount=$baseline_boot_count	currentBootCount=$current_boot_count"
                        break
                    fi
                fi
                sleep 1
            done
            ((dead == 1)) || termination_not_established "$output" REBOOT_BOUNDARY_NOT_ESTABLISHED
        else
            while ((SECONDS <= deadline)); do
                if ! current="$(process_pid)"; then
                    termination_not_established "$output" PROCESS_POLL_TRANSPORT_FAILURE
                fi
                [[ " $current " != *" $old_pid "* ]] && { dead=1; break; }
                sleep 1
            done
            ((dead == 1)) || termination_not_established "$output" OLD_PID_PRESENT
        fi
        capture_exit_info "$output" after-death "$old_pid"
        durable_append "$output/termination.tsv" "observerReopenPid=NOT_USED_DUMPSYS"

        observation_start="$(python3 -c 'import time; print(time.monotonic_ns())')"; observation_deadline=$((SECONDS + 600))
        OBS_OUTPUT="$output"; OBS_SESSION="$(json_field sessionId < "$output/trial-state.json")"; OBS_OLD_PID="$old_pid"; OBS_MODE="$mode"
        OBS_LAST_POLL=$SECONDS; OBS_NEXT_EMIT=$SECONDS; OBS_SERVICE_RESTART=0; OBS_RECORDER_RESTART=0; OBS_FINALIZED=0; OBS_REPLACEMENT_PID=""
        OBS_CLIENT_SILENCED="NOT_OBSERVED"; OBS_FAILURE_STAGE="NOT_OBSERVED"; OBS_FAILURE_EXCEPTION="NOT_OBSERVED"
        mkdir -p "$output/polls"
        while ((SECONDS <= observation_deadline)); do
            poll_observation
            sleep 2
        done
        recorder_before_deadline=$OBS_RECORDER_RESTART
        if ((recorder_before_deadline == 1 && OBS_FINALIZED == 0)); then
            grace=$((SECONDS + 15))
            while ((SECONDS <= grace)); do
                poll_observation
                ((OBS_FINALIZED == 1)) && break
                sleep 2
            done
        fi
        capture_exit_info "$output" after-window "$old_pid"
        durable_append "$output/replacement-pid.txt" "${OBS_REPLACEMENT_PID:-NOT_OBSERVED}"
        durable_append "$output/termination.tsv" "observationStartMonotonicNanos=$observation_start	replacementPid=$OBS_REPLACEMENT_PID"
        durable_append "$output/result.tsv" "OBSERVED	serviceRestart=$OBS_SERVICE_RESTART	recorderStarted=$OBS_RECORDER_RESTART	finalizedWav=$OBS_FINALIZED	clientSilenced=$OBS_CLIENT_SILENCED	failureStage=$OBS_FAILURE_STAGE	failureException=$OBS_FAILURE_EXCEPTION	mode=$mode"
        if ((OBS_SERVICE_RESTART == 0)); then outcome="SERVICE_NOT_OBSERVED_WITHIN_WINDOW"
        elif ((OBS_RECORDER_RESTART == 0)); then outcome="SERVICE_RESTARTED_RECORDER_FAILED"
        elif [[ "$OBS_CLIENT_SILENCED" == TRUE ]]; then outcome="SERVICE_RESTARTED_CLIENT_SILENCED"
        elif ((OBS_FINALIZED == 0)); then outcome="AUDIO_EVIDENCE_NOT_FINALIZED"
        else outcome="RESTART_EVIDENCE_READY_FOR_REVIEW"
        fi
        durable_append "$output/result.tsv" "OUTCOME	$outcome"
        ;;
    pull)
        output="${2:?managed trial directory required}"; load_frozen_protocol "$output"
        session="$(json_field sessionId < "$output/trial-state.json")"; require_uuid "$session"
        pull_session "$output" "$session"
        ;;
    record-stop)
        output="${2:?managed trial directory required}"; load_frozen_protocol "$output"
        session="$(json_field sessionId < "$output/trial-state.json")"
        dump="$(service_dump)"; [[ "$dump" != *"$POC_SERVICE"* && "$dump" != *"Restarting"* ]] || die "service or pending restart remains"
        state="$(device_state)"
        if [[ "$(printf '%s' "$state" | json_field active)" == True ]]; then
            launch_activity
            observer_pid="$(process_pid)"; [[ "$observer_pid" =~ ^[0-9]+$ ]] || die "cleanup observer PID is unavailable"
            durable_append "$output/cleanup-observer.tsv" "$(date -u +%FT%TZ)	observerPid=$observer_pid	purpose=STOP_SURFACE"
            read -r -p "Press Stop in the visible Activity, then press Enter: " _
            wait_for_inactive_state || die "persisted session did not become inactive"
        fi
        verify_normal_stop "$output" || die "normal Stop verification failed"
        ;;
    cleanup)
        output="${2:?managed trial directory required}"; load_frozen_protocol "$output"
        session="$(json_field sessionId < "$output/trial-state.json")"; require_uuid "$session"
        [[ -s "$output/normal-stop.tsv" ]] || die "verified normal Stop is absent"
        state="$(device_state)"; [[ "$(printf '%s' "$state" | json_field active)" == False ]] || die "persisted session became active"
        dump="$(service_dump)"; [[ "$dump" != *"$POC_SERVICE"* && "$dump" != *"Restarting"* ]] || die "service or pending restart remains"
        events="$(session_events "$session")"
        printf '%s\n' "$events" | grep -q '"eventType":"USER_STOP"' || die "normal Stop evidence disappeared"
        current="$(device_manifest "$session")"; sleep 2; stable="$(device_manifest "$session")"
        [[ "$current" == "$stable" ]] || die "device session changed during cleanup verification"
        remove_pulled_session "$output" "$session"
        ;;
    review)
        output="${2:?managed trial directory required}"; wav="${3:?managed WAV required}"; mode="${4:?positive or negative required}"
        load_frozen_protocol "$output"; canonical_wav="$(cd "$(dirname "$wav")" && pwd -P)/$(basename "$wav")"
        [[ "$canonical_wav" == "$output/device/"* && "$canonical_wav" == *.wav ]] || die "WAV is outside managed capture root"
        session="$(json_field sessionId < "$output/trial-state.json")"
        awk -F '\t' '$1 == "OUTCOME" && $2 == "RESTART_EVIDENCE_READY_FOR_REVIEW" { found=1 } END { exit !found }' \
            "$output/result.tsv" || die "trial is not ready for measured review"
        replacement_pid="$(tail -1 "$output/replacement-pid.txt")"
        [[ "$replacement_pid" =~ ^[0-9]+$ ]] || die "observed replacement PID is unavailable"
        "$SCRIPT_DIR/analyze-evidence.py" "$output/device/$session" "$output/emissions.tsv" "$(basename "$wav")" "$mode" "$replacement_pid" \
            "$FROZEN_PROTOCOL_SHA256" "$PROTOCOL_SIGNAL_ID" "$PROTOCOL_SIGNAL_ASSET_SHA256"
        afplay "$canonical_wav"
        verdict="$(prompt_verdict)"
        durable_append "$output/human-review.tsv" "$(date -u +%FT%TZ)	$mode	$(basename "$wav")	$(shasum -a 256 "$canonical_wav" | awk '{print $1}')	$verdict	$FROZEN_PROTOCOL_SHA256	$PROTOCOL_SIGNAL_ID	$PROTOCOL_SIGNAL_ASSET_SHA256"
        if [[ "$mode" == negative ]]; then
            case "$verdict" in
                NOT_CONFIRMED) outcome="NEGATIVE_CONTROL_PASSED" ;;
                CONFIRMED) outcome="NEGATIVE_CONTROL_FAILED_SIGNAL_PRESENT" ;;
                AMBIGUOUS) outcome="NEGATIVE_CONTROL_AMBIGUOUS" ;;
            esac
        else
            case "$verdict" in
                CONFIRMED) outcome="SERVICE_RESTARTED_SIGNAL_CONFIRMED" ;;
                NOT_CONFIRMED) outcome="SERVICE_RESTARTED_SIGNAL_NOT_CONFIRMED" ;;
                AMBIGUOUS) outcome="SIGNAL_REVIEW_AMBIGUOUS" ;;
            esac
        fi
        durable_append "$output/result.tsv" "REVIEW_OUTCOME	$outcome"
        find "$output/device" -type f \( -name '*.wav' -o -name '*.wav.part' \) -delete
        [[ -z "$(find "$output/device" -type f \( -name '*.wav' -o -name '*.wav.part' \) -print -quit)" ]] || die "raw WAV deletion failed"
        ;;
    *) usage; exit 2 ;;
esac
