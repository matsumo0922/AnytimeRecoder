#!/usr/bin/env python3
"""Summarizes observed silencing and failure fields for one process PID."""

import json
import sys


if len(sys.argv) != 2 or not sys.argv[1].isdigit():
    raise SystemExit("usage: summarize-process-events.py PID")

pid = int(sys.argv[1])
client_silenced = "NOT_OBSERVED"
failure_stage = "NOT_OBSERVED"
failure_exception = "NOT_OBSERVED"
for line in sys.stdin:
    try:
        event = json.loads(line)
    except json.JSONDecodeError:
        continue
    if event.get("pid") != pid:
        continue
    if event.get("eventType") == "CLIENT_SILENCED":
        value = event.get("value")
        if isinstance(value, bool):
            client_silenced = str(value).upper()
        elif value in ("UNSUPPORTED", "UNAVAILABLE"):
            client_silenced = value
    if event.get("eventType") == "FAILURE":
        failure_stage = str(event.get("stage", "UNAVAILABLE"))
        failure_exception = str(event.get("exception", "UNAVAILABLE"))
print(json.dumps({
    "clientSilenced": client_silenced,
    "failureStage": failure_stage,
    "failureException": failure_exception,
}, separators=(",", ":")))
