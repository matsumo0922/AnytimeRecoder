#!/usr/bin/env python3
"""Extracts one old-PID ApplicationExitInfo block without inferring its reason."""

import os
import pathlib
import re
import sys


if len(sys.argv) != 4 or not sys.argv[2].isdigit():
    raise SystemExit("usage: extract-exit-info.py DUMPSYS OLD_PID OUTPUT")

text = pathlib.Path(sys.argv[1]).read_text()
blocks = re.split(r"(?=ApplicationExitInfo\s+#\d+:)", text)
pid = re.escape(sys.argv[2])
pattern = re.compile(rf"(?m)^\s*timestamp=.*?\s+pid={pid}(?:\s|$)")
matches = [block for block in blocks if pattern.search(block)]
if len(matches) == 1:
    fd = os.open(sys.argv[3], os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    os.write(fd, matches[0].encode())
    os.fsync(fd)
    os.close(fd)
    print("AVAILABLE")
elif not matches:
    print("UNAVAILABLE")
else:
    print("AMBIGUOUS")
