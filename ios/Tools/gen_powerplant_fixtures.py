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
    # From idle to redline, with the octave guard, these two read 1161 and 2399.
    ("o360ThreeBladesDead2320", EngineSpec(seed=777, rpm0=2320.0, blades=3, strength=dead([1.0, 0.97, 1.02, 0.99])),
     Powerplant(blades=3)),
    ("o360ThreeBladesIdle800", EngineSpec(seed=777, rpm0=800.0, blades=3), Powerplant(blades=3)),
    # The mag check's band. From idle to redline this one reads 1702, half its RPM, and that fits a little better.
    ("rotax912Dead3400RunUp", EngineSpec(seed=777, rpm0=3400.0, cylinders=4, blades=3, gear_ratio=0.412,
                                         strength=dead([1.0, 0.97, 1.02, 0.99])),
     Powerplant(cylinders=4, blades=3, gear_ratio=0.412, rpm_max=5800.0), (2900.0, 5684.0)),
    # The throttle is closed during a mag check: below the band, which holds double the RPM. Clearly better.
    ("o360Idle1000RunUp", EngineSpec(seed=777, rpm0=1000.0), Powerplant(), (1450.0, 2842.0)),
    # A mag that drops by a third. In its band 1.5 times the RPM fits nearly as well, so only TWO_THIRDS finds it.
    ("o360ThreeBladesDead1140Mag", EngineSpec(seed=777, rpm0=1140.0, blades=3, strength=dead([1.0, 0.97, 1.02, 0.99])),
     Powerplant(blades=3), (1340.0, 1827.0)),
    # The same sound on a twin can be the other engine, at idle, so the band wins.
    ("twinThreeBladesDead1140Mag", EngineSpec(seed=777, rpm0=1140.0, blades=3, strength=dead([1.0, 0.97, 1.02, 0.99])),
     Powerplant(blades=3, engines=2), (1340.0, 1827.0)),
]


def swift_doubles(v):
    return "[" + ", ".join(f"{x:.6g}" for x in v) + "]"


print("    static let fixtures: [Fixture] = [")
for name, spec, pp, *rest in SCENARIOS:
    band = rest[0] if rest else None
    r = analyze_window(synthesize(copy.deepcopy(spec)), pp, band=band)
    extra = f", band: {band[0]:.0f}...{band[1]:.0f}" if band else ""
    extra += f", engines: {pp.engines}" if pp.engines > 1 else ""
    print(f"        Fixture(name: \"{name}\", rpm0: {spec.rpm0}, cylinders: {spec.cylinders}, "
          f"blades: {spec.blades}, gearRatio: {spec.gear_ratio}, strength: {swift_doubles(spec.strength)}, "
          f"misfireProb: {spec.misfire_prob}, rpmMax: {int(pp.rpm_max)},")
    print(f"                expectedRPM: {r.rpm:.3f}, expectedConfidence: {r.confidence:.4f}, "
          f"expectedHOR: {r.hor_db:.3f}, expectedFloor: {r.floor_db:.3f}{extra}),")
print("    ]")
