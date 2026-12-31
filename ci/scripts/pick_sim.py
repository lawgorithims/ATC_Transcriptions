#!/usr/bin/env python3
"""Choose a simulator that exists on this machine.

Prints SIM_UDID, SIM_NAME and SIM_OS as NAME=value lines (for $GITHUB_ENV) and says what it chose on
stderr. Device names change with every Xcode, so nothing here is a fixed name: SIM_PREFERENCE is a
list of regular expressions, best first, separated by `|` at the top level.
"""
import json
import os
import re
import subprocess
import sys


def run(*args):
    return subprocess.run(args, capture_output=True, text=True, check=False).stdout


def split_top_level(pattern):
    """Split on `|` outside brackets, so `(M\\d+)` and `[ab|c]` stay whole."""
    parts, depth, current, escaped = [], 0, "", False
    for ch in pattern:
        if escaped:
            current += ch
            escaped = False
            continue
        if ch == "\\":
            current += ch
            escaped = True
            continue
        if ch in "([":
            depth += 1
        elif ch in ")]":
            depth = max(0, depth - 1)
        if ch == "|" and depth == 0:
            parts.append(current)
            current = ""
        else:
            current += ch
    parts.append(current)
    return [p for p in parts if p]


def main():
    sdk = tuple(int(x) for x in re.findall(r"\d+", run("xcrun", "--sdk", "iphonesimulator", "--show-sdk-version"))[:2])
    listing = json.loads(run("xcrun", "simctl", "list", "devices", "available", "-j") or "{}")
    preferences = split_top_level(os.environ.get("SIM_PREFERENCE", "") or "^iPad Pro 13-inch|^iPad|^iPhone")

    candidates = []
    for runtime, devices in listing.get("devices", {}).items():
        m = re.search(r"SimRuntime\.iOS-(\d+(?:-\d+)*)$", runtime)
        if not m:
            continue
        version = tuple(int(x) for x in m.group(1).split("-"))
        for d in devices:
            if d.get("isAvailable", True) is False:
                continue
            rank = next((i for i, p in enumerate(preferences) if re.search(p, d["name"])), None)
            if rank is None:
                continue
            fits_sdk = not sdk or version[:2] <= sdk          # a runtime newer than the SDK may not run
            # best = fits the SDK, then the preferred kind of device, then the newest system
            candidates.append(((0 if fits_sdk else 1, rank, tuple(-v for v in version)), d, version))

    if not candidates:
        sys.exit("@@SIM no usable simulator on this runner (see the list above)")
    candidates.sort(key=lambda c: c[0])
    _, device, version = candidates[0]
    os_name = ".".join(str(v) for v in version)
    print(f"SIM_UDID={device['udid']}")
    print(f"SIM_NAME={device['name']}")
    print(f"SIM_OS={os_name}")
    print(f"@@SIM name={device['name']} ios={os_name} udid={device['udid']} "
          f"(of {len(candidates)} that match; simulator SDK {'.'.join(map(str, sdk))})", file=sys.stderr)


if __name__ == "__main__":
    main()
