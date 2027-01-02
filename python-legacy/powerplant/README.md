# Engine-sound listener: reference prototype

The numpy reference for `ios/ATCTranscribe/Powerplant/`. The Swift port is checked against it.

| File | What |
|---|---|
| `synth.py` | Deterministic synthetic cabin audio for a piston engine: N cylinders, prop blade-pass tones, per-cylinder strength, intermittent misfire, noise. The Swift test target has a bit-exact port, `EngineSynth.swift`. |
| `detector.py` | RPM tracking without a tach (`search_rpm` for the mag check's range), half-order ratio (HOR) and between-line floor features. |
| `evaluate.py` | Compares healthy and faulty windows with 40 healthy ones, for five engines. |

The app uses these windows for its screens and for the mag check. In flight it works in another way, which is only in Swift: see `ios/docs/ENGINE_IN_FLIGHT.md`.

```bash
python3 python-legacy/powerplant/evaluate.py        # about 1 min
python3 ios/Tools/gen_powerplant_fixtures.py        # Swift parity fixtures for PowerplantDSPTests
```

## What it shows on synthetic engines (2 s windows)

- **RPM tracking:** within about 2 RPM in the cases below, even with a dead cylinder. It does not hold
  for every engine and speed: a Rotax 912 with a dead cylinder reads half its RPM at 3190.
  - Cases covered: O-360 at 2400 and at 800, IO-550 (6 cylinders, 3 blades) at 2500, IO-540 (6 cylinders, 2 blades) at 2400, GTSIO-520 (geared 0.667) at 3200.
  - The dead-cylinder case is where a tracker without a tach is easiest to fool. It needed:
    - scoring against quarter-order gaps
    - a check on the extra lines when choosing between octaves
    - a climb out of sub-harmonics
    - from idle to redline, comparing exhaust lines with exhaust lines and prop lines with prop lines
  - **A real cabin is harder than these engines.** With cabin resonances, a prop nearly as loud as the exhaust
    and wind added (the Swift tests have a small version, `EngineSim.swift`), a search from idle to redline
    reads half, 1.5, 2 or 3 times the RPM on some airplanes. In 7,800 simulated ones that was 13% of the
    windows at idle and 1–2% at higher power, or 6% at cruise with a dead cylinder. The sound screen
    therefore asks the pilot to compare with the tach. It is also why `track_rpm` takes a `band`: the mag
    check looks where a run-up can be (50–93% of redline for BOTH, 40–78% on engines that turn fast, less on a six with
    two blades, then 77–105% of BOTH for each mag), and
    `search_rpm` takes an RPM from the search over everything only when it fits clearly better, or, at 2/3 of the
    band's RPM, when it fits better at all: the throttle moved, or a mag drops very far. (Not on a twin, whose
    other engine idles at about 2/3 of run-up RPM.) In 7,500 simulated run-ups 0.3% were misread this way, 0.4%
    with the band alone and 1.2% without one. The weak spot is a rare kind of engine: six cylinders, a 2:1 gearbox
    and 2 or 4 blades often fit 1.5 times their RPM clearly better, and about 7% of their healthy mag checks go
    wrong. Asking for a lead of 0.6 at 1.5 times the RPM would make that about 4%.
- **HOR is local.** Each between-firing line is compared with the firing lines either side of it, and the
  ratios are averaged in dB. The first version summed all between lines over all firing lines. A cabin
  resonance then decided the answer, because RPM moves different lines onto it. In a simulated mag check
  (BOTH against one mag 50–150 RPM lower), that made a healthy mag read up to 7.5 dB "rougher". The local
  version cuts that to 4.7 dB (under 2 dB on three of four engines). `evaluate.py` prints both checks.
- **Dead cylinder:** z ≈ 6.7–15 against 40 healthy windows (it was 5–21 with the summed version: higher
  at cruise on 4 of 5 engines, lower at idle).
- **Mag check:** a cylinder dead on one mag rises 8.3–17 dB in HOR against BOTH, and a healthy mag at most
  4.7 dB. That does not survive wind noise, which fills the faint high lines HOR averages over: at a realistic
  level it found 10 fouled plugs in 140. `MagCheckAssist` has its own measure instead, in Swift only: the mean of
  the three between lines up to order 4 that rise most above BOTH and the other mag, with a limit of 5.5 dB
  (6.5 dB above BOTH alone, for a fouled plug on each mag).
- **5% random misfire:** shows mainly in the floor feature (z ≈ 3–4), and somewhat in HOR (z ≈ 1.5–6.6).
- **25% weak cylinder:** z ≈ 1.5–3 on a single window at cruise. That is marginal: it needs longer
  averaging. At idle and on the geared engine it reaches z ≈ 4–5.5.
- **10% weak cylinder:** not detectable. This matches the physics estimate of about −32 to −36 dB.
- **Between-firing lines above order ~12** compare noise with noise, because the firing lines there are
  faint too, so they read higher on a healthy engine. The average still sits in its normal range.

These are synthetic results. The open questions need real cabin recordings: how a phone microphone rolls off below 50–100 Hz, how real exhaust asymmetry affects the baseline, and twins out of sync.
