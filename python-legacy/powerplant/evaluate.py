"""Run the prototype detector over synthetic scenarios and print what it sees.

    python3 python-legacy/powerplant/evaluate.py

For each engine configuration: 40 healthy 2 s windows (different seeds and +/-15 RPM jitter), then
healthy and faulty ones, with their RPM error, HOR_dB, floor_dB and how many standard deviations
of the healthy ones both are away.
"""

import copy
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import numpy as np  # noqa: E402

from detector import Powerplant, analyze_window  # noqa: E402
from synth import EngineSpec, synthesize  # noqa: E402

CONFIGS = {
    "O-360 4cyl 2-blade 2400": (EngineSpec(), Powerplant()),
    "O-360 4cyl idle 800": (EngineSpec(rpm0=800.0), Powerplant()),
    "IO-550 6cyl 3-blade 2500": (
        EngineSpec(rpm0=2500.0, cylinders=6, blades=3, strength=[1.0, 0.98, 1.01, 0.99, 1.02, 0.97]),
        Powerplant(cylinders=6, blades=3)),
    "IO-540 6cyl 2-blade 2400": (
        EngineSpec(cylinders=6, blades=2, strength=[1.0, 0.98, 1.01, 0.99, 1.02, 0.97]),
        Powerplant(cylinders=6, blades=2)),
    "GTSIO-520 geared 0.667 3-blade 3200": (
        EngineSpec(rpm0=3200.0, cylinders=6, blades=3, gear_ratio=0.667,
                   strength=[1.0, 0.98, 1.01, 0.99, 1.02, 0.97]),
        Powerplant(cylinders=6, blades=3, gear_ratio=0.667, rpm_max=3500.0)),
}


def faults(spec: EngineSpec):
    def weak(frac):
        s = copy.deepcopy(spec)
        s.strength = list(s.strength)
        s.strength[1] *= (1.0 - frac)
        return s

    intermittent = copy.deepcopy(spec)
    intermittent.misfire_prob = 0.05
    return {"healthy": spec, "dead cyl": weak(1.0), "25% weak": weak(0.25),
            "10% weak": weak(0.10), "5% random misfire": intermittent}


def healthy_windows(spec: EngineSpec, pp: Powerplant) -> np.ndarray:
    """HOR_dB and floor_dB of 40 windows."""
    out = []
    for i in range(40):
        s = copy.deepcopy(spec)
        s.seed = 1000 + i
        s.rpm0 = spec.rpm0 + ((i * 7) % 31 - 15)
        r = analyze_window(synthesize(s), pp)
        out.append((r.hor_db, r.floor_db))
    return np.array(out)


def main():
    for name, (spec, pp) in CONFIGS.items():
        healthy = healthy_windows(spec, pp)
        usual, spread = healthy.mean(0), np.maximum(healthy.std(0, ddof=1), 0.75)
        print(f"\n== {name}")
        print(f"{'case':<20}{'rpm err':>9}{'conf':>7}{'HOR dB':>9}{'floor dB':>10}{'z HOR':>8}{'z floor':>9}")
        for case, s in faults(spec).items():
            s = copy.deepcopy(s)
            s.seed = 777
            r = analyze_window(synthesize(s), pp)
            z = (np.array([r.hor_db, r.floor_db]) - usual) / spread
            print(f"{case:<20}{r.rpm - s.rpm0:>9.1f}{r.confidence:>7.2f}{r.hor_db:>9.1f}"
                  f"{r.floor_db:>10.1f}{z[0]:>8.1f}{z[1]:>9.1f}")


def rpm_sensitivity():
    """A healthy engine's HOR across a mag-drop-sized RPM range. What a mag check compares is BOTH
    against one mag 50-175 RPM lower, so anything RPM alone does here is a false "rougher" reading."""
    print("\n== healthy HOR across RPM (mag-drop range), and a dead cylinder for scale")
    print(f"{'engine':<34}{'healthy min':>12}{'max':>7}{'spread':>8}{'dead min':>10}")
    for name, (spec, pp) in CONFIGS.items():
        rpms = [spec.rpm0 - 200 + 25 * k for k in range(9)]
        healthy, dead = [], []
        for rpm in rpms:
            for st, out in ((spec.strength, healthy), (faults(spec)["dead cyl"].strength, dead)):
                s = copy.deepcopy(spec)
                s.rpm0, s.strength, s.seed = rpm, list(st), 777
                out.append(analyze_window(synthesize(s), pp).hor_db)
        print(f"{name:<34}{min(healthy):>12.1f}{max(healthy):>7.1f}{max(healthy) - min(healthy):>8.1f}{min(dead):>10.1f}")


if __name__ == "__main__":
    main()
    rpm_sensitivity()
