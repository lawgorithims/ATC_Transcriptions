#!/usr/bin/env python3
"""A second opinion on the RPM in a recording from a test build of Obelisk, by another method.

    python3 ios/Tools/engine_replay/rpm_check.py <recording folder> ...

The listener finds RPM from the engine's cylinders, blades and gearing. This script knows none of them. Every tone of an
engine and its prop moves by the same factor when RPM changes, which is a plain shift on a logarithmic frequency axis. The
shift that lines a moment's spectrum up best with a steady stretch of the same recording is RPM against that stretch. It
works on the sound file itself and shares no code with the app. It cannot tell whether the RPM of the steady stretch is
right: for that there is the tach. Needs numpy.
"""
import json
import sys
import wave
from pathlib import Path

import numpy as np

STEP = 0.0005                       # of the axis: 0.05%, or 1 RPM at 1,800
AXIS = np.arange(np.log(45.0), np.log(1000.0), STEP)
SPAN = (-0.85, 0.85)                # natural logarithm of the ratio that is searched, 0.43 to 2.34: a steady run goes from 1,000 to 2,000 RPM
SMOOTH = 0.12                       # a tone counts against what is within 12% of it
SECONDS = 2.0                       # the listener's window
CLEAR = 0.05                        # the best shift has to match this much better than any other
CLOSE = 0.01                        # the two methods agree


def smooth(v, n):
    c = np.cumsum(np.concatenate([np.full(n + 1, v[0]), v, np.full(n, v[-1])]))
    return (c[2 * n + 1:] - c[:-2 * n - 1]) / (2 * n + 1)


def spectrum(x, rate):
    n = 1 << int(np.ceil(np.log2(len(x) * 4)))
    power = np.abs(np.fft.rfft((x - x.mean()) * np.hanning(len(x)), n)) ** 2
    v = np.interp(np.exp(AXIS), np.arange(len(power)) * rate / n, np.log10(power + 1e-14))
    return np.maximum(v - smooth(v, int(SMOOTH / STEP)), -0.5)      # deep notches between tones say nothing


def shift(reference, v):
    """RPM against the reference, and how much better this shift matches than the next best one elsewhere."""
    n, m = len(reference), 2 * len(reference)
    fft, one = np.fft.rfft, np.fft.rfft(np.ones(n), m)
    match = np.fft.irfft(np.conj(fft(reference, m)) * fft(v, m), m)
    a = np.fft.irfft(np.conj(fft(reference ** 2, m)) * one, m)
    b = np.fft.irfft(np.conj(one) * fft(v ** 2, m), m)
    s = np.arange(round(SPAN[0] / STEP), round(SPAN[1] / STEP) + 1)
    r = (match / np.sqrt(np.maximum(a * b, 1e-12)))[s % m]
    i = int(np.argmax(r))
    return float(np.exp(s[i] * STEP)), float(r[i] - r[np.abs(s - s[i]) > 0.02 / STEP].max())


def visits(events):
    """The windows from one tap to the next."""
    all_, name = [], "no tap"
    windows = []
    for e in events:
        if e["event"] in ("tap", "startOver"):
            all_.append((name, windows))
            name, windows = e.get("position", "started over").upper(), []
        elif e["event"] == "window" and e.get("rpm"):
            windows.append(e)
    return [v for v in all_ + [(name, windows)] if v[1]]


def steadiest(windows, most=12):
    """The run of windows with the smallest change of RPM: the reference."""
    n = min(most, len(windows))
    spread = [max(w["rpm"] for w in windows[i:i + n]) - min(w["rpm"] for w in windows[i:i + n]) for i in range(len(windows) - n + 1)]
    i = int(np.argmin(spread))
    return windows[i:i + n]


def check(folder):
    print("==", folder.name)
    if not (folder / "sound.wav").exists():
        return print("  no sound in it\n")                            # a flight
    lines = [json.loads(line) for line in (folder / "log.jsonl").read_text().splitlines() if line.endswith("}")]
    with wave.open(str(folder / "sound.wav")) as f:
        rate = f.getframerate()
        sound = np.frombuffer(f.readframes(f.getnframes()), dtype="<i2") / 32768.0
    n = int(SECONDS * rate)
    spectra = {}

    def at(e):
        end = round(e["t"] * rate)
        if end not in spectra and n <= end <= len(sound):
            spectra[end] = spectrum(sound[end - n:end], rate)
        return spectra.get(end)

    found = visits(lines[1:])
    if not found:
        return print("  no RPM in it\n")
    # A mag check has its reference on BOTH. A recording of the sound screen has it where RPM was steady.
    both = [w for name, windows in found if name == "BOTH" for w in windows if w.get("confidence", 0) >= 0.5]
    steady = steadiest(both or [w for _, windows in found for w in windows if w.get("confidence", 0) >= 0.5] or found[0][1])
    usable = [v for v in map(at, steady) if v is not None]
    if not usable:
        return print("  too short\n")
    reference, rpm = np.mean(usable, axis=0), float(np.median([w["rpm"] for w in steady]))
    print(f"  measured against {rpm:.0f} RPM at {steady[0]['t']:.0f} to {steady[-1]['t']:.0f} s")
    print(f"  {'tapped':13} {'at':>6} {'app':>6} {'this':>6} {'agree':>10}")
    agree = total = 0
    for name, windows in found:
        pairs = []
        for w in windows:
            v = at(w)
            if v is None:
                continue
            ratio, lead = shift(reference, v)
            if lead >= CLEAR:
                pairs.append((w["rpm"], ratio * rpm))
        good = sum(abs(a / b - 1) <= CLOSE for a, b in pairs)
        agree, total = agree + good, total + len(pairs)
        late = pairs[-max(4, len(pairs) // 2):]                      # the engine has settled
        app, this = (f"{np.median([p[k] for p in late]):.0f}" if late else "-" for k in (0, 1))
        print(f"  {name:13} {windows[0]['t']:6.1f} {app:>6} {this:>6} {f'{good} of {len(pairs)}':>10}")
    print(f"  The two methods agree within 1% in {agree} of {total} windows. Both start from the {rpm:.0f} RPM that the app read:")
    print("  only the tach can tell whether that was right.\n")


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    for path in sys.argv[1:]:
        check(Path(path))
