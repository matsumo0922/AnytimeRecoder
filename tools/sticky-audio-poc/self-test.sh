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
ln -s "$managed" "$test_root/managed-link"
expect_failure bash -c '. "$1/lib.sh"; assert_managed_root "$2"' _ "$SCRIPT_DIR" "$test_root/managed-link"
signal="$test_root/signal.wav"
"$SCRIPT_DIR/generate-signal.py" "$signal"
[[ "$(shasum -a 256 "$signal" | awk '{print $1}')" == f78463d4837a8fff066c05398a344e1897b5a62e3cb7e8780730d5488790dd82 ]]
events_dir="$test_root/events"; mkdir "$events_dir"
cat > "$events_dir/events-main.jsonl" <<'EOF'
{"eventType":"CHUNK_FINALIZED","name":"chunk.wav","pid":42,"mappingStatus":"AVAILABLE","frameAxis":"DELIVERED_PCM_SINCE_RECORDER_START","firstFramePosition":0,"lastFramePositionExclusive":16000,"captureStartNanos":1000000000,"captureEndNanos":2000000000}
EOF
printf '{"eventType":"OLD_PROCESS"}\n{"eventType":' > "$events_dir/events-old-torn.jsonl"
printf '1\t2\t1200000000\t1300000000\tsignal\n' > "$test_root/emissions.tsv"
"$SCRIPT_DIR/analyze-evidence.py" "$events_dir" "$test_root/emissions.tsv" chunk.wav positive 42 >/dev/null
expect_failure "$SCRIPT_DIR/analyze-evidence.py" "$events_dir" "$test_root/emissions.tsv" chunk.wav positive 43
expect_failure "$SCRIPT_DIR/analyze-evidence.py" "$events_dir" "$test_root/emissions.tsv" chunk.wav negative 42
printf '{broken}\n{"eventType":"VALID"}\n' > "$events_dir/events-invalid-middle.jsonl"
expect_failure "$SCRIPT_DIR/analyze-evidence.py" "$events_dir" "$test_root/emissions.tsv" chunk.wav positive 42
rm "$events_dir/events-invalid-middle.jsonl"
sed 's/AVAILABLE/DISCONTINUOUS/' "$events_dir/events-main.jsonl" > "$events_dir/events-discontinuous.jsonl"
rm "$events_dir/events-main.jsonl"
expect_failure "$SCRIPT_DIR/analyze-evidence.py" "$events_dir" "$test_root/emissions.tsv" chunk.wav positive 42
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
