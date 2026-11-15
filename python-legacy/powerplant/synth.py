"""Deterministic synthetic piston-engine cabin audio, for prototyping the engine-roughness detector.

The generator is deliberately simple and bit-reproducible so the Swift port
(`ios/ATCTranscribe/Powerplant/EngineSynth.swift`, test-only) can rebuild the *same* signal from the
same parameters and check its detector against the numbers this prototype prints
(`ios/Tools/gen_powerplant_fixtures.py`).

Model (all at the 4 kHz analysis rate):
  * crank revolutions  revs(t) = (rpm0*t + 0.5*slope*t^2) / 60
  * combustion events  N per 720 deg; event e fires cylinder (e mod N) at the first sample where
                       floor(revs * N/2) reaches e. Amplitude = strength[cyl] * (1 + cov*u) and is zeroed
                       with probability `misfire_prob` (intermittent misfire). u is uniform [-1, 1).
  * pulse kernel       damped 350 Hz ring (combustion/exhaust "bark") + slower 60 Hz thump, 50 ms long
  * propeller          sum_h prop_amp/h * sin(2 pi h * blades * gear_ratio * revs), h = 1..6
  * noise              white, uniform, scaled to `noise_rms`

Noise and per-event draws come from a 32-bit LCG (Numerical Recipes constants) so both languages agree.
"""

from dataclasses import dataclass, field
import math

import numpy as np

SR = 4000            # analysis sample rate (Hz)
KERNEL_LEN = 200     # 50 ms pulse kernel
PROP_HARMONICS = 6


class LCG:
    """32-bit linear congruential generator; `uniform()` returns a float in [-1, 1)."""

    def __init__(self, seed: int):
        self.state = seed & 0xFFFFFFFF

    def uniform(self) -> float:
        self.state = (self.state * 1664525 + 1013904223) & 0xFFFFFFFF
        return self.state / 4294967296.0 * 2.0 - 1.0


@dataclass
class EngineSpec:
    rpm0: float = 2400.0
    slope: float = 0.0               # RPM per second
    cylinders: int = 4
    blades: int = 2
    gear_ratio: float = 1.0          # prop RPM / crank RPM
    strength: list = field(default_factory=lambda: [1.0, 0.97, 1.02, 0.99])
    cov: float = 0.03                # cycle-to-cycle combustion variation
    misfire_prob: float = 0.0
    prop_amp: float = 0.6
    noise_rms: float = 0.05
    seconds: float = 2.0
    seed: int = 12345


def make_kernel() -> np.ndarray:
    """Pulse shape shared by every combustion event."""
    t = np.arange(KERNEL_LEN) / SR
    ring = np.exp(-t / 0.004) * np.sin(2 * math.pi * 350.0 * t)
    thump = 0.5 * np.exp(-t / 0.012) * np.sin(2 * math.pi * 60.0 * t)
    return ring + thump


def revs_at(spec: EngineSpec, n: int) -> float:
    t = n / SR
    return (spec.rpm0 * t + 0.5 * spec.slope * t * t) / 60.0


def impulse_train(spec: EngineSpec, n_samples: int, rng: LCG) -> np.ndarray:
    """One impulse per combustion event, at the first sample the event angle is reached."""
    assert len(spec.strength) == spec.cylinders
    imp = np.zeros(n_samples)
    next_event = 0
    for n in range(n_samples):
        reached = math.floor(revs_at(spec, n) * spec.cylinders / 2.0)
        if reached < next_event:
            continue
        cyl = next_event % spec.cylinders
        amp = spec.strength[cyl] * (1.0 + spec.cov * rng.uniform())
        if rng.uniform() * 0.5 + 0.5 < spec.misfire_prob:
            amp = 0.0
        imp[n] = amp
        next_event = reached + 1
    return imp


def synthesize(spec: EngineSpec) -> np.ndarray:
    n_samples = int(round(spec.seconds * SR))
    rng = LCG(spec.seed)
    imp = impulse_train(spec, n_samples, rng)
    y = np.convolve(imp, make_kernel())[:n_samples]
    revs = np.array([revs_at(spec, n) for n in range(n_samples)])
    for h in range(1, PROP_HARMONICS + 1):
        y += spec.prop_amp / h * np.sin(2 * math.pi * h * spec.blades * spec.gear_ratio * revs)
    noise = np.array([rng.uniform() for _ in range(n_samples)])
    y += noise * spec.noise_rms * math.sqrt(3.0)
    return y
