#!/usr/bin/env python3
"""Add two schemes to project.yml, for this job only.

The project's own scheme tests the unit tests and the UI tests together, so one file of the UI tests
that does not compile would keep every unit test from running. `CIUnitTests` is the app and its unit
tests, without the UI tests. `CIUITests` is the app and its UI tests, without the unit tests: the job
uses it when ci/ui-only-testing.txt names UI tests to run, so that they do not wait on the unit tests
either.
"""
import re
import sys

SCHEMES = """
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
  CIUITests:
    build:
      targets:
        ATCTranscribe: all
        ATCTranscribeUITests: [test]
    run:
      config: Debug
    test:
      config: Debug
      targets:
        - ATCTranscribeUITests
"""

path = sys.argv[1]
with open(path, encoding="utf-8") as f:
    text = f.read()

top_level = re.findall(r"^([A-Za-z_]\w*):", text, flags=re.M)
if not top_level or top_level[-1] != "schemes":
    sys.exit(f"@@PREP `schemes:` is no longer the last section of {path} ({top_level}); "
             "look at ci/scripts/add_ci_scheme.py")
with open(path, "w", encoding="utf-8") as f:
    f.write(text.rstrip("\n") + "\n" + SCHEMES)
print(f"@@PREP scheme CIUnitTests (app + unit tests, no UI tests) added to {path}")
print(f"@@PREP scheme CIUITests (app + UI tests, no unit tests) added to {path}")
