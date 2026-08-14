#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"

expect_failure() { if "$@" >/dev/null 2>&1; then echo "expected failure: $*" >&2; exit 1; fi; }
valid="$(mktemp)"; trap 'rm -f "$valid" "$valid.bad" "$valid.dup"' EXIT
cp "$SCRIPT_DIR/protocol.env" "$valid"
bash -c '. "$1/lib.sh"; parse_protocol "$2"; [[ "$PROTOCOL_SIGNAL_ID" == three_tone_660_880_660 ]]' _ "$SCRIPT_DIR" "$valid"
printf '%s\n' 'UNKNOWN=value' > "$valid.bad"
expect_failure bash -c '. "$1/lib.sh"; parse_protocol "$2"' _ "$SCRIPT_DIR" "$valid.bad"
{ cat "$valid"; echo 'SIGNAL_ID=duplicate'; } > "$valid.dup"
expect_failure bash -c '. "$1/lib.sh"; parse_protocol "$2"' _ "$SCRIPT_DIR" "$valid.dup"
expect_failure bash -c '. "$1/lib.sh"; require_uuid "../../escape"' _ "$SCRIPT_DIR"
signal="$(mktemp)"; trap 'rm -f "$valid" "$valid.bad" "$valid.dup" "$signal"' EXIT
"$SCRIPT_DIR/generate-signal.py" "$signal"
[[ "$(shasum -a 256 "$signal" | awk '{print $1}')" == f78463d4837a8fff066c05398a344e1897b5a62e3cb7e8780730d5488790dd82 ]]
echo "host self-tests passed"
