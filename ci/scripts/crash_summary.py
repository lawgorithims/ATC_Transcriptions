#!/usr/bin/env python3
"""Say in a few lines why the app died: crash_summary.py NAME REPORT_FOLDER

Reads the newest ATCTranscribe-*.ips in the folder (the format the system writes for a crash) and
prints the exception and the top of the thread that crashed, each line starting with `@@CRASH`.
"""
import glob
import json
import os
import sys

name, folder = sys.argv[1], os.path.expanduser(sys.argv[2])
reports = sorted(glob.glob(os.path.join(folder, "ATCTranscribe-*.ips")), key=os.path.getmtime)
if not reports:
    print(f"@@CRASH name={name} the app is gone and left no crash report (it may have exited by itself)")
    sys.exit(0)

with open(reports[-1], encoding="utf-8", errors="replace") as f:
    text = f.read()
try:
    _, body = text.split("\n", 1)                 # line 1 is a header, the rest is the report
    report = json.loads(body)
except ValueError:
    print(f"@@CRASH name={name} could not read {os.path.basename(reports[-1])}; its first lines:")
    for line in text.split("\n")[:20]:
        print(f"@@CRASH   {line[:300]}")
    sys.exit(0)

exception = report.get("exception", {})
print(f"@@CRASH name={name} type={exception.get('type')} signal={exception.get('signal')} "
      f"codes={exception.get('codes')} subtype={exception.get('subtype', '')}")
termination = report.get("termination", {})
if termination:
    print(f"@@CRASH   termination: {termination.get('namespace')} {termination.get('indicator')} "
          f"{' '.join(termination.get('reasons', []))[:300]}")
for library, messages in (report.get("asi") or {}).items():      # what the runtime said as it stopped
    for message in messages:
        print(f"@@CRASH   {library}: {str(message)[:400]}")

images = report.get("usedImages", [])
for thread in report.get("threads", []):
    if not thread.get("triggered"):
        continue
    print(f"@@CRASH   crashed thread: {thread.get('name') or thread.get('queue') or thread.get('id')}")
    for index, frame in enumerate(thread.get("frames", [])[:24]):
        image = images[frame["imageIndex"]].get("name", "?") if frame.get("imageIndex", -1) < len(images) else "?"
        symbol = frame.get("symbol") or hex(frame.get("imageOffset", 0))
        source = f" ({frame['sourceFile']}:{frame.get('sourceLine')})" if frame.get("sourceFile") else ""
        print(f"@@CRASH   {index:2d} {image}  {symbol[:160]}{source}")
