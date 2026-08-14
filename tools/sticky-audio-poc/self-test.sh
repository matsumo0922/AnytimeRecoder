#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"

expect_failure() { if "$@" >/dev/null 2>&1; then echo "expected failure: $*" >&2; exit 1; fi; }
valid="$(mktemp)"; test_root="$(mktemp -d)"; trap 'rm -rf "$valid" "$valid.bad" "$valid.dup" "$test_root"' EXIT
cp "$SCRIPT_DIR/protocol.env" "$valid"
bash -c '. "$1/lib.sh"; parse_protocol "$2"; [[ "$PROTOCOL_SIGNAL_ID" == three_tone_660_880_660 ]]' _ "$SCRIPT_DIR" "$valid"
printf '%s\n' 'UNKNOWN=value' > "$valid.bad"
expect_failure bash -c '. "$1/lib.sh"; parse_protocol "$2"' _ "$SCRIPT_DIR" "$valid.bad"
{ cat "$valid"; echo 'SIGNAL_ID=duplicate'; } > "$valid.dup"
expect_failure bash -c '. "$1/lib.sh"; parse_protocol "$2"' _ "$SCRIPT_DIR" "$valid.dup"
expect_failure bash -c '. "$1/lib.sh"; require_uuid "../../escape"' _ "$SCRIPT_DIR"
expect_failure bash -c '. "$1/lib.sh"; assert_managed_root /tmp' _ "$SCRIPT_DIR"
expect_failure bash -c '. "$1/lib.sh"; reject_worktree_path "$2/child"' _ "$SCRIPT_DIR" "$(cd "$SCRIPT_DIR/../.." && pwd -P)"
managed="$(bash -c '. "$1/lib.sh"; private_root "$2"' _ "$SCRIPT_DIR" "$test_root")"
bash -c '. "$1/lib.sh"; assert_managed_root "$2"' _ "$SCRIPT_DIR" "$managed"
mkdir -p "$managed/device/session"
touch "$managed/device/session/captured.wav" "$managed/device/session/captured.wav.part" "$managed/device/session/events.jsonl" "$managed/known-signal.wav"
bash -c '. "$1/lib.sh"; delete_captured_audio "$2"' _ "$SCRIPT_DIR" "$managed"
[[ -f "$managed/device/session/events.jsonl" && -f "$managed/known-signal.wav" ]]
[[ -z "$(find "$managed/device" -type f \( -name '*.wav' -o -name '*.wav.part' \) -print -quit)" ]]
ln -s "$managed" "$test_root/managed-link"
expect_failure bash -c '. "$1/lib.sh"; assert_managed_root "$2"' _ "$SCRIPT_DIR" "$test_root/managed-link"
signal="$test_root/signal.wav"
"$SCRIPT_DIR/generate-signal.py" "$signal"
[[ "$(shasum -a 256 "$signal" | awk '{print $1}')" == f78463d4837a8fff066c05398a344e1897b5a62e3cb7e8780730d5488790dd82 ]]
protocol_hash="$(bash -c '. "$1/lib.sh"; parse_protocol "$2"; protocol_sha256' _ "$SCRIPT_DIR" "$valid")"
bash -c '. "$1/lib.sh"; parse_protocol "$2"; normalized_protocol > "$3/frozen-protocol.env"; protocol_sha256 > "$3/frozen-protocol.sha256"' \
    _ "$SCRIPT_DIR" "$valid" "$managed"
printf '%s\n' 'PROTOCOL_VERSION=mutated' > "$valid"
bash -c '. "$1/lib.sh"; load_frozen_protocol "$2"; [[ "$FROZEN_PROTOCOL_SHA256" == "$3" ]]' \
    _ "$SCRIPT_DIR" "$managed" "$protocol_hash"
expect_failure env PROTOCOL_FILE="$valid" bash -c '. "$1/lib.sh"; load_frozen_protocol "$2"' _ "$SCRIPT_DIR" "$managed"
app_hash="$(printf '%s' '{"protocol":{"PROTOCOL_VERSION":"1","SIGNAL_ID":"three_tone_660_880_660","SIGNAL_ASSET_SHA256":"f78463d4837a8fff066c05398a344e1897b5a62e3cb7e8780730d5488790dd82","PLAYBACK_VOLUME_PERCENT":"80","DISTANCE_CM":"20","EMISSION_INTERVAL_MS":"5000"}}' | bash -c '. "$1/lib.sh"; state_protocol_sha256' _ "$SCRIPT_DIR")"
[[ "$app_hash" == "$protocol_hash" ]]
expect_failure bash -c '. "$1/lib.sh"; require_protocol_hash "$2" "$3"' _ "$SCRIPT_DIR" "$app_hash" \
    0000000000000000000000000000000000000000000000000000000000000000
events_dir="$test_root/events"; mkdir "$events_dir"
cat > "$events_dir/events-main.jsonl" <<'EOF'
{"eventType":"CHUNK_FINALIZED","name":"chunk.wav","pid":42,"protocolHash":"PROTOCOL_HASH","mappingStatus":"AVAILABLE","mappingToleranceFrames":1600,"mappingUncertaintyNanos":100000000,"mappingStartAnchorFramePosition":0,"mappingStartAnchorBootNanos":1000000000,"mappingStartExtrapolationFrames":0,"mappingStartFreshnessFrames":0,"mappingEndAnchorFramePosition":16000,"mappingEndAnchorBootNanos":2000000000,"mappingEndExtrapolationFrames":0,"mappingEndFreshnessFrames":0,"frameAxis":"DELIVERED_PCM_SINCE_RECORDER_START","firstFramePosition":0,"lastFramePositionExclusive":16000,"captureStartNanos":1000000000,"captureEndNanos":2000000000}
EOF
sed -i '' "s/PROTOCOL_HASH/$protocol_hash/" "$events_dir/events-main.jsonl"
printf '{"eventType":"OLD_PROCESS"}\n{"eventType":' > "$events_dir/events-old-torn.jsonl"
printf '1\t2\t1200000000\t1300000000\tthree_tone_660_880_660\tf78463d4837a8fff066c05398a344e1897b5a62e3cb7e8780730d5488790dd82\t%s\n' "$protocol_hash" > "$test_root/emissions.tsv"
analyzer=("$SCRIPT_DIR/analyze-evidence.py" "$events_dir" "$test_root/emissions.tsv" chunk.wav positive)
metadata=("$protocol_hash" three_tone_660_880_660 f78463d4837a8fff066c05398a344e1897b5a62e3cb7e8780730d5488790dd82)
"${analyzer[@]}" 42 "${metadata[@]}" >/dev/null
expect_failure "${analyzer[@]}" 43 "${metadata[@]}"
expect_failure "$SCRIPT_DIR/analyze-evidence.py" "$events_dir" "$test_root/emissions.tsv" chunk.wav negative 42 "${metadata[@]}"
expect_failure "${analyzer[@]}" 42 0000000000000000000000000000000000000000000000000000000000000000 "${metadata[@]:1}"
expect_failure "${analyzer[@]}" 42 "$protocol_hash" three_tone_660_880_660 0000000000000000000000000000000000000000000000000000000000000000
printf '{broken}\n{"eventType":"VALID"}\n' > "$events_dir/events-invalid-middle.jsonl"
expect_failure "${analyzer[@]}" 42 "${metadata[@]}"
rm "$events_dir/events-invalid-middle.jsonl"
sed 's/AVAILABLE/DISCONTINUOUS/' "$events_dir/events-main.jsonl" > "$events_dir/events-discontinuous.jsonl"
rm "$events_dir/events-main.jsonl"
expect_failure "${analyzer[@]}" 42 "${metadata[@]}"
mock_bin="$test_root/mock-bin"; mkdir "$mock_bin"
cat > "$mock_bin/adb" <<'EOF'
#!/usr/bin/env bash
[[ "${MOCK_ADB:-fail}" != fail ]] || exit 41
[[ "$3" != get-state ]] || { echo device; exit 0; }
exit 0
EOF
chmod +x "$mock_bin/adb"
expect_failure env PATH="$mock_bin:$PATH" MOCK_ADB=fail ANDROID_SERIAL=test bash -c '. "$1/lib.sh"; process_pid' _ "$SCRIPT_DIR"
[[ -z "$(PATH="$mock_bin:$PATH" MOCK_ADB=empty ANDROID_SERIAL=test bash -c '. "$1/lib.sh"; process_pid' _ "$SCRIPT_DIR")" ]]
expect_failure env PATH="$mock_bin:$PATH" MOCK_ADB=fail ANDROID_SERIAL=test bash -c '. "$1/lib.sh"; session_events 00000000-0000-4000-8000-000000000001' _ "$SCRIPT_DIR"
[[ -z "$(PATH="$mock_bin:$PATH" MOCK_ADB=empty ANDROID_SERIAL=test bash -c '. "$1/lib.sh"; session_events 00000000-0000-4000-8000-000000000001' _ "$SCRIPT_DIR")" ]]
cat > "$test_root/exit-info.txt" <<'EOF'
ApplicationExitInfo #0:
  timestamp=2026-08-14 12:00:00.000 pid=42 realUid=10123 packageUid=10123
    reason=4 (REASON_CRASH)
ApplicationExitInfo #1:
  timestamp=2026-08-14 11:00:00.000 pid=43 realUid=10123 packageUid=10123
    reason=6 (REASON_ANR)
    description=unrelated free text pid=42
EOF
[[ "$("$SCRIPT_DIR/extract-exit-info.py" "$test_root/exit-info.txt" 42 "$test_root/old-pid.txt")" == AVAILABLE ]]
grep -q 'reason=4' "$test_root/old-pid.txt"
[[ "$("$SCRIPT_DIR/extract-exit-info.py" "$test_root/exit-info.txt" 99 "$test_root/missing.txt")" == UNAVAILABLE ]]
summary="$(printf '%s\n' \
    '{"eventType":"CLIENT_SILENCED","pid":42,"value":true}' \
    '{"eventType":"FAILURE","pid":42,"stage":"AUDIO_RECORD_START","exception":"java.lang.IllegalStateException"}' | \
    "$SCRIPT_DIR/summarize-process-events.py" 42)"
[[ "$(printf '%s' "$summary" | python3 -c 'import json,sys; print(json.load(sys.stdin)["clientSilenced"])')" == TRUE ]]
[[ "$(printf '%s' "$summary" | python3 -c 'import json,sys; print(json.load(sys.stdin)["failureStage"])')" == AUDIO_RECORD_START ]]
echo "host self-tests passed"
