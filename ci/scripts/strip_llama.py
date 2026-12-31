#!/usr/bin/env python3
"""Take the llama.xcframework entries out of project.yml, for this job only.

The framework is built locally and git-ignored, and the code that uses it is behind
`#if canImport(llama)`, so the app builds without it once the project stops asking for the file.
"""
import re
import sys

path = sys.argv[1]
with open(path, encoding="utf-8") as f:
    lines = f.read().split("\n")

kept, removed, i = [], 0, 0
while i < len(lines):
    if re.match(r"^\s*-\s*framework:\s*Vendor/llama\.xcframework\s*$", lines[i]):
        removed += 1
        i += 1
        if i < len(lines) and re.match(r"^\s*embed:\s*(true|false)\s*$", lines[i]):
            i += 1
        continue
    kept.append(lines[i])
    i += 1

with open(path, "w", encoding="utf-8") as f:
    f.write("\n".join(kept))

print(f"@@PREP llama entries taken out of {path}: {removed}")
if removed == 0:
    sys.exit("@@PREP no llama entry found: project.yml has changed shape, look at ci/scripts/strip_llama.py")
