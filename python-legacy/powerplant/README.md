# Engine-sound listener: reference prototype

The numpy reference for `ios/ATCTranscribe/Powerplant/`. The Swift port is checked against it.

| File | What |
|---|---|
| `synth.py` | Deterministic synthetic cabin audio for a piston engine: N cylinders, prop blade-pass tones, per-cylinder strength, intermittent misfire, noise. The Swift test target has a bit-exact port, `EngineSynth.swift`. |
| `detector.py` | RPM tracking without a tach, half-order ratio (HOR) and between-line floor features, per-RPM-band baseline, gated 3-of-5 monitor. |
| `evaluate.py` | Builds a baseline from 40 healthy windows per engine, then scores healthy and faulty windows. |

```bash
python3 python-legacy/powerplant/evaluate.py        # about 1 min
python3 ios/Tools/gen_powerplant_fixtures.py        # Swift parity fixtures for PowerplantDSPTests
```

## What it shows on synthetic engines (2 s windows)

- **RPM tracking:** within ±2 RPM in every case, with no octave errors, even with a dead cylinder.
  - Cases covered: O-360 at 2400 and at 800, IO-550 (6 cylinders, 3 blades), IO-540 (6 cylinders, 2 blades), GTSIO-520 (geared 0.667).
  - The dead-cylinder case is where a tracker without a tach is easiest to fool. It needed:
    - scoring against quarter-order gaps
    - a check on the extra lines when choosing between octaves
    - a climb out of sub-harmonics
- **HOR is local.** Each between-firing line is compared with the firing lines either side of it, and the
  ratios are averaged in dB. The first version summed all between lines over all firing lines. A cabin
  resonance then decided the answer, because RPM moves different lines onto it. In a simulated mag check
  (BOTH against one mag 50–150 RPM lower), that made a healthy mag read up to 7.5 dB "rougher". The local
  version cuts that to 4.7 dB (under 2 dB on three of four engines). `evaluate.py` prints both checks.
- **Dead cylinder:** in-flight z ≈ 6.7–15 against the baseline (it was 5–21 with the summed version: higher
  at cruise on 4 of 5 engines, lower at idle).
- **Mag check:** a cylinder dead on one mag rises 8.3–17 dB against BOTH, and a healthy mag at most 4.7 dB.
  `MagCheckAssist` uses 6.5 dB, the midpoint.
- **5% random misfire:** shows mainly in the floor feature (z ≈ 3–4), and somewhat in HOR (z ≈ 1.5–6.6).
- **25% weak cylinder:** z ≈ 1.5–3 on a single window at cruise. That is marginal: it needs longer
  averaging or a tighter baseline. At idle and on the geared engine it reaches z ≈ 4–5.5.
- **10% weak cylinder:** not detectable. This matches the physics estimate of about −32 to −36 dB.
- **Between-firing lines above order ~12** compare noise with noise, because the firing lines there are
  faint too, so they read higher on a healthy engine. The average still sits in its normal range.

These are synthetic results. The open questions need real cabin recordings: how a phone microphone rolls off below 50–100 Hz, how real exhaust asymmetry affects the baseline, and twins out of sync.
