#!/usr/bin/env python3
"""Rejects verdicts that cannot be tied to a continuous capture range."""

import json
import pathlib
import sys


def fail(message: str) -> None:
    raise SystemExit(f"error: {message}")


if len(sys.argv) != 9 or not sys.argv[5].isdigit():
    fail(
        "usage: analyze-evidence.py EVENTS_DIR EMISSIONS WAV positive|negative "
        "EXPECTED_PID PROTOCOL_SHA256 SIGNAL_ID SIGNAL_ASSET_SHA256"
    )

(
    events_path,
    emissions_path,
    wav_name,
    mode,
    expected_pid_text,
    expected_protocol_hash,
    expected_signal_id,
    expected_asset_hash,
) = sys.argv[1:]
expected_pid = int(expected_pid_text)
if mode not in ("positive", "negative"):
    fail("invalid control mode")

matches = []
event_files = sorted(pathlib.Path(events_path).glob("events-*.jsonl"))
if not event_files:
    fail("per-process event files are missing")
for event_file in event_files:
    content = event_file.read_text()
    lines = content.splitlines()
    for index, line in enumerate(lines):
        if not line:
            fail(f"empty JSONL line: {event_file.name}")
        try:
            event = json.loads(line)
        except json.JSONDecodeError:
            is_incomplete_tail = index == len(lines) - 1 and not content.endswith("\n")
            if is_incomplete_tail:
                continue
            fail(f"invalid non-final JSONL line: {event_file.name}")
        if event.get("eventType") == "CHUNK_FINALIZED" and event.get("name") == wav_name:
            matches.append(event)
if len(matches) != 1:
    fail("finalized WAV event is missing or ambiguous")
event = matches[0]
if event.get("pid") != expected_pid:
    fail("finalized WAV belongs to a different process")
if event.get("mappingStatus") != "AVAILABLE":
    fail("capture timestamp evidence is unavailable or discontinuous")
if event.get("frameAxis") != "DELIVERED_PCM_SINCE_RECORDER_START":
    fail("capture frame axis is missing or unsupported")
if event.get("protocolHash") != expected_protocol_hash:
    fail("finalized WAV protocol hash differs from frozen protocol")
try:
    capture_start = int(event["captureStartNanos"])
    capture_end = int(event["captureEndNanos"])
    first_frame = int(event["firstFramePosition"])
    last_frame = int(event["lastFramePositionExclusive"])
    tolerance_frames = int(event["mappingToleranceFrames"])
    uncertainty_nanos = int(event["mappingUncertaintyNanos"])
    start_anchor_frame = int(event["mappingStartAnchorFramePosition"])
    start_anchor_nanos = int(event["mappingStartAnchorBootNanos"])
    start_extrapolation = int(event["mappingStartExtrapolationFrames"])
    start_freshness = int(event["mappingStartFreshnessFrames"])
    end_anchor_frame = int(event["mappingEndAnchorFramePosition"])
    end_anchor_nanos = int(event["mappingEndAnchorBootNanos"])
    end_extrapolation = int(event["mappingEndExtrapolationFrames"])
    end_freshness = int(event["mappingEndFreshnessFrames"])
except (KeyError, TypeError, ValueError):
    fail("capture range fields are unavailable")
if not (capture_start < capture_end and first_frame < last_frame):
    fail("capture range is invalid")
if tolerance_frames <= 0 or uncertainty_nanos != tolerance_frames * 1_000_000_000 // 16_000:
    fail("capture mapping tolerance is invalid")
mapping_values = (
    start_anchor_frame,
    start_anchor_nanos,
    start_extrapolation,
    start_freshness,
    end_anchor_frame,
    end_anchor_nanos,
    end_extrapolation,
    end_freshness,
)
if any(value < 0 for value in mapping_values):
    fail("capture mapping anchor is invalid")
if max(start_extrapolation, start_freshness, end_extrapolation, end_freshness) > tolerance_frames:
    fail("capture endpoint exceeds mapping tolerance")

overlaps = 0
emissions = pathlib.Path(emissions_path)
if emissions.exists():
    for line in emissions.read_text().splitlines():
        columns = line.split("\t")
        if len(columns) != 7:
            fail("malformed emission record")
        if columns[4:] != [expected_signal_id, expected_asset_hash, expected_protocol_hash]:
            fail("emission is not bound to the frozen protocol")
        emission_start, emission_end = int(columns[2]), int(columns[3])
        if emission_start <= capture_end and emission_end >= capture_start:
            overlaps += 1
if mode == "positive" and overlaps == 0:
    fail("known signal emission does not overlap the WAV capture range")
if mode == "negative" and overlaps != 0:
    fail("negative control contains a known signal emission")
print(f"evidence mapping verified: mode={mode} overlappingEmissions={overlaps}")
