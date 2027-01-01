#!/usr/bin/env python3
"""Print what a simulator has on record about the app's use of location.

    location_record.py TAG SIM_UDID BUNDLE_ID

    TAG location record: icom.example.app: {'Authorization': 4, …}

`simctl privacy grant` does not say whether a grant held, and an app that was never granted shows
the system's question over its first screen. This reads the simulator's own file. Its place is not
a promise: when it cannot be read, that is said and nothing fails.
"""
import os
import plistlib
import sys

tag, udid, bundle = sys.argv[1], sys.argv[2], sys.argv[3]
path = os.path.expanduser(
    f"~/Library/Developer/CoreSimulator/Devices/{udid}/data/Library/Caches/locationd/clients.plist")
try:
    with open(path, "rb") as f:
        clients = plistlib.load(f)
except Exception as e:
    print(f"{tag} location record: not readable ({type(e).__name__})")
    sys.exit(0)

found = {k: v for k, v in clients.items() if bundle in k and isinstance(v, dict)}
if not found:
    print(f"{tag} location record: none for the app (expect the system's question over its first screen)")
for key, value in found.items():
    fields = {k: value[k] for k in sorted(value) if "uthoriz" in k}
    print(f"{tag} location record: {key} {fields}")
