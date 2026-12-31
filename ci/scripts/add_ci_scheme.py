#!/usr/bin/env python3
"""Add a scheme with only the app and its unit tests to project.yml, for this job only.

The project's own scheme tests the unit tests and the UI tests together, so one file of the UI tests
that does not compile would keep every unit test from running. `CIUnitTests` leaves the UI tests out;
the job compiles those in a step of their own.
"""
import re
import sys

SCHEME = """
  # Added by CI for one job. Not part of the project.
  CIUnitTests:
    build:
      targets:
        ATCTranscribe: all
        ATCTranscribeTests: [test]
    run:
      config: Debug
    test:
      config: Debug
      targets:
        - ATCTranscribeTests
"""

path = sys.argv[1]
with open(path, encoding="utf-8") as f:
    text = f.read()

top_level = re.findall(r"^([A-Za-z_]\w*):", text, flags=re.M)
if not top_level or top_level[-1] != "schemes":
    sys.exit(f"@@PREP `schemes:` is no longer the last section of {path} ({top_level}); "
             "look at ci/scripts/add_ci_scheme.py")
with open(path, "w", encoding="utf-8") as f:
    f.write(text.rstrip("\n") + "\n" + SCHEME)
print(f"@@PREP scheme CIUnitTests (app + unit tests, no UI tests) added to {path}")
