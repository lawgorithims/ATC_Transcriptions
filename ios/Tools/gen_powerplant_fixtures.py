"""Generate Swift parity fixtures for the engine-sound listener (ios/ATCTranscribe/Powerplant/).

    python3 ios/Tools/gen_powerplant_fixtures.py

Runs the reference detector in python-legacy/powerplant on deterministic synthetic engines and
prints the expected RPM / confidence / HOR / floor for each, as a Swift array to paste into
ATCTranscribeTests/PowerplantDSPTests.swift. The Swift test rebuilds the SAME signal with its own
port of synth.py (EngineSynth in the test target) and checks its detector lands within tolerance.
"""

import copy
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "..", "python-legacy", "powerplant"))

from detector import Powerplant, analyze_window  # noqa: E402
from synth import EngineSpec, synthesize  # noqa: E402

SIX = [1.0, 0.98, 1.01, 0.99, 1.02, 0.97]


def dead(strength, i=1):
    s = list(strength)
    s[i] = 0.0
    return s


SCENARIOS = [
    ("o360Healthy2400", EngineSpec(seed=777), Powerplant()),
    ("o360Dead2400", EngineSpec(seed=777, strength=dead([1.0, 0.97, 1.02, 0.99])), Powerplant()),
    ("o360Idle800", EngineSpec(seed=777, rpm0=800.0), Powerplant()),
    ("o360Misfire2400", EngineSpec(seed=777, misfire_prob=0.05), Powerplant()),
    ("io550Dead2500", EngineSpec(seed=777, rpm0=2500.0, cylinders=6, blades=3, strength=dead(SIX)),
     Powerplant(cylinders=6, blades=3)),
    ("gtsio520Dead3200", EngineSpec(seed=777, rpm0=3200.0, cylinders=6, blades=3, gear_ratio=0.667,
                                    strength=dead(SIX)),
     Powerplant(cylinders=6, blades=3, gear_ratio=0.667, rpm_max=3500.0)),
]


def swift_doubles(v):
    return "[" + ", ".join(f"{x:.6g}" for x in v) + "]"


print("    static let fixtures: [Fixture] = [")
for name, spec, pp in SCENARIOS:
    r = analyze_window(synthesize(copy.deepcopy(spec)), pp)
    print(f"        Fixture(name: \"{name}\", rpm0: {spec.rpm0}, cylinders: {spec.cylinders}, "
          f"blades: {spec.blades}, gearRatio: {spec.gear_ratio}, strength: {swift_doubles(spec.strength)}, "
          f"misfireProb: {spec.misfire_prob}, rpmMax: {int(pp.rpm_max)},")
    print(f"                expectedRPM: {r.rpm:.3f}, expectedConfidence: {r.confidence:.4f}, "
          f"expectedHOR: {r.hor_db:.3f}, expectedFloor: {r.floor_db:.3f}),")
print("    ]")
