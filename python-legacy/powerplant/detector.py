"""Reference engine-roughness detector (prototype for `ios/ATCTranscribe/Powerplant/`).

Pipeline, per analysis window (2 s of 4 kHz mono audio, hop 0.5 s):
  1. Hann-windowed power spectrum, zero-padded to 16384 points (0.244 Hz bins).
  2. RPM without a tach: grid-search crank rate E over the aircraft's RPM range, scoring
        mean log-power on the firing + prop harmonic template
      - mean log-power at the midpoints between firing harmonics (sub-harmonic penalty).
     The penalty stops the pick landing an octave too high; a too-low pick scores worse because
     half its template lines land on gaps. Parabolic refinement of the best grid point.
  3. Features at the tracked E, over lines between F_MIN (mic roll-off) and F_MAX:
        HOR_dB   = 10 log10( power on non-firing half-order lines / power on firing lines )
                   (prop-only lines, e.g. a geared engine's k*B*ratio orders, are excluded)
        floor_dB = between-line spectral floor relative to the mean firing line
                   (random/intermittent misfire raises the floor, not the lines)
  4. Per-aircraft baseline per 100-RPM bin (Welford mean/variance) -> z-scores.
  5. Monitor: gated (confidence, RPM slew, clipping, baseline size), alert on 3 of the last 5 windows.

This is the order analysis in the frequency domain on a short, slew-gated window. Angle-domain
resampling (computed order tracking) is deliberately not in v1: with the slew gate the smear at
16E stays inside the line tolerance (0.1E), and it keeps the Swift port simple and allocation-free.
"""

from dataclasses import dataclass, field
import math

import numpy as np

SR = 4000
WIN = 8000            # 2 s analysis window
HOP = 2000            # 0.5 s
NFFT = 16384
BIN_HZ = SR / NFFT
F_MIN = 25.0          # below this phone mics are too rolled-off to trust
F_MAX = 1000.0
MAX_ORDER = 16.0      # highest crank order used in features
GRID_HZ = 0.05        # RPM search grid in crank Hz (= 3 RPM)
LINE_TOL_ORDER = 0.1  # +/- tolerance around each line, in crank orders
EPS = 1e-12


@dataclass
class Powerplant:
    cylinders: int = 4
    blades: int = 2
    gear_ratio: float = 1.0
    rpm_min: float = 500.0
    rpm_max: float = 2900.0


@dataclass
class WindowResult:
    rpm: float
    confidence: float
    hor_db: float
    floor_db: float
    clipped: bool


def power_spectrum(x: np.ndarray) -> np.ndarray:
    assert len(x) == WIN
    w = np.hanning(WIN)
    buf = np.zeros(NFFT)
    buf[:WIN] = (x - np.mean(x)) * w
    spec = np.fft.rfft(buf)
    return (spec.real ** 2 + spec.imag ** 2) / NFFT


PEAK_BINS = 2         # +/- bins searched around a template line


def peak_log_power(P: np.ndarray, f: float) -> float:
    """log10 of the strongest bin within +/-PEAK_BINS of f.

    The template stops at MAX_ORDER, so a half-grid-step error in E moves the top line by at most
    16 * 0.025 Hz = 0.4 Hz, inside the +/-2 bin (0.49 Hz) search."""
    b = int(round(f / BIN_HZ))
    lo, hi = max(b - PEAK_BINS, 0), min(b + PEAK_BINS, len(P) - 1)
    return math.log10(float(np.max(P[lo:hi + 1])) + EPS)


def line_power(P: np.ndarray, f: float, tol_hz: float) -> float:
    lo = max(int(math.floor((f - tol_hz) / BIN_HZ)), 0)
    hi = min(int(math.ceil((f + tol_hz) / BIN_HZ)), len(P) - 1)
    return float(np.sum(P[lo:hi + 1]))


def is_prop_order(order: float, pp: Powerplant) -> bool:
    step = pp.blades * pp.gear_ratio
    k = round(order / step)
    return k >= 1 and abs(order - k * step) < 0.05


def _band(f: float) -> bool:
    return F_MIN <= f <= F_MAX


def _top(order: float, E: float) -> bool:
    """True once a template line is past the order cap or the analysis band."""
    return order > MAX_ORDER or order * E > F_MAX


def template_score(P: np.ndarray, E: float, pp: Powerplant) -> float:
    """Contrast (log10) of the candidate's firing + prop lines over its quarter-order gaps.

    Every engine line, healthy or faulty, sits on the 0.5E grid, so the quarter orders between
    them ((m + 0.5) * 0.5E) are gaps for the TRUE E whatever the fault. A too-low candidate puts
    half its firing template on gaps or weaker fault lines and loses. A too-high candidate (2E) can
    tie on a healthy engine; `track_rpm` resolves that by preferring the lowest near-best peak.
    """
    fire = pp.cylinders / 2.0
    step = pp.blades * pp.gear_ratio
    on, off = [], []
    for k in range(1, 64):
        if _top(k * fire, E):
            break
        if _band(k * fire * E):
            on.append(peak_log_power(P, k * fire * E))
    if abs(step / fire - round(step / fire)) > 1e-6:          # prop lines off the firing grid
        for k in range(1, 64):
            if _top(k * step, E):
                break
            if _band(k * step * E):
                on.append(peak_log_power(P, k * step * E))
    for m in range(0, 128):
        gap = (m + 0.5) * 0.5
        if _top(gap, E):
            break
        if _band(gap * E) and not is_prop_order(gap, pp):
            off.append(peak_log_power(P, gap * E))
    if len(on) < 3 or len(off) < 3:
        return -math.inf
    return float(np.mean(on) - np.mean(off))


PEAK_HALF_WIDTH = 0.05     # a grid point is a peak if it is the max within +/-5% in E
OCTAVE_MARGIN = 0.5        # lower peaks within this score (log10) of the best are octave suspects
EXTRA_LINE_DROP = 0.5      # a lower peak's extra firing lines must be within 5 dB of the shared ones
FAULT_LINE_DROP = 0.75     # extra lines > 7.5 dB weaker than shared ones are fault lines: move up
UP_MULTIPLES = (2, 3)      # dead cylinder: a 4-cyl looks like E/2 or E/4, a 6-cyl like E/2 or E/3
TRACK_WINDOW = 0.15        # once locked, search only +/-15% of the previous RPM


def _peaks(grid: np.ndarray, scores: np.ndarray):
    out = []
    for i in range(len(grid)):
        if not np.isfinite(scores[i]):
            continue
        near = np.abs(grid - grid[i]) <= PEAK_HALF_WIDTH * grid[i]
        if scores[i] >= np.max(scores[near]):
            out.append(i)
    return out


def _refine(grid: np.ndarray, scores: np.ndarray, i: int) -> float:
    E = grid[i]
    if 0 < i < len(grid) - 1 and np.isfinite(scores[i - 1]) and np.isfinite(scores[i + 1]):
        a, b, c = scores[i - 1], scores[i], scores[i + 1]
        den = a - 2 * b + c
        if den < 0:
            E += 0.5 * (a - c) / den * GRID_HZ
    return E


def _extra_vs_shared(P: np.ndarray, low: float, high: float, pp: Powerplant) -> float:
    """Mean log-power of `low`'s firing lines that `high` does not explain, minus the shared ones.

    Healthy engine, low = E, high = 2E: the extra lines are real firing lines (about 0).
    Dead cylinder, low = E/2, high = E: the extra lines are the weaker half-order fault lines (< -0.95).
    """
    fire = pp.cylinders / 2.0
    shared, extra = [], []
    for k in range(1, 64):
        if _top(k * fire, low):
            break
        f = k * fire * low
        if not _band(f):
            continue
        ratio = f / (fire * high)
        (shared if abs(ratio - round(ratio)) < 0.02 and round(ratio) >= 1 else extra).append(
            peak_log_power(P, f))
    if not shared or not extra:
        return -math.inf
    return float(np.mean(extra) - np.mean(shared))


def _choose(P: np.ndarray, grid: np.ndarray, scores: np.ndarray, peaks, pp: Powerplant) -> int:
    """Best peak, unless a lower near-best peak is the true fundamental (octave-up guard)."""
    best = max(peaks, key=lambda i: scores[i])
    for i in sorted(peaks, key=lambda i: grid[i]):
        if i == best or grid[i] >= grid[best]:
            break
        if scores[i] < scores[best] - OCTAVE_MARGIN:
            continue
        if _extra_vs_shared(P, grid[i], grid[best], pp) >= -EXTRA_LINE_DROP:
            return i
    return best


def _near_best(grid: np.ndarray, scores: np.ndarray, target: float) -> int:
    """Index of the best-scoring grid point within +/-2% of target, or -1 when out of range."""
    near = np.where(np.abs(grid - target) <= 0.02 * target)[0]
    if near.size == 0 or not np.any(np.isfinite(scores[near])):
        return -1
    return int(near[np.argmax(scores[near])])


def _move_up(P: np.ndarray, grid: np.ndarray, scores: np.ndarray, i: int, pp: Powerplant) -> int:
    """Climb out of a sub-harmonic: a rough engine's half-order lines can make E/2 or E/3 win."""
    for _ in range(3):                         # bounded: at most 3 climbs (E/4 -> E/2 -> E)
        moved = False
        for m in UP_MULTIPLES:
            j = _near_best(grid, scores, m * grid[i])
            if j >= 0 and _extra_vs_shared(P, grid[i], grid[j], pp) < -FAULT_LINE_DROP:
                i, moved = j, True
                break
        if not moved:
            return i
    return i


def track_rpm(P: np.ndarray, pp: Powerplant, prev_rpm: float = math.nan):
    """Return (rpm, confidence). Confidence is the chosen line-over-gap contrast in log10 (x10 = dB).

    With a previous confident RPM the search is limited to +/-15% around it (RPM cannot jump that far
    in one hop), which also keeps a sudden rough engine from pulling the track onto a sub-harmonic.
    """
    e_lo, e_hi = pp.rpm_min / 60.0, pp.rpm_max / 60.0
    if math.isfinite(prev_rpm):
        e_lo = max(e_lo, prev_rpm / 60.0 * (1 - TRACK_WINDOW))
        e_hi = min(e_hi, prev_rpm / 60.0 * (1 + TRACK_WINDOW))
    grid = np.arange(e_lo, e_hi + GRID_HZ / 2, GRID_HZ)
    scores = np.array([template_score(P, E, pp) for E in grid])
    peaks = _peaks(grid, scores)
    if not peaks:
        return math.nan, 0.0
    chosen = _move_up(P, grid, scores, _choose(P, grid, scores, peaks, pp), pp)
    return _refine(grid, scores, chosen) * 60.0, float(scores[chosen])


def _neighbour_firing(P: np.ndarray, order: float, E: float, tol: float, fire: float) -> float:
    """Mean power of the firing lines either side of `order` (one side at the band edges)."""
    lo = math.floor(order / fire) * fire
    refs = [line_power(P, k * E, tol) for k in (lo, lo + fire) if k > 0 and _band(k * E)]
    return float(np.mean(refs)) if refs else math.nan


def features(P: np.ndarray, rpm: float, pp: Powerplant):
    """(HOR_dB, floor_dB) at the tracked RPM.

    HOR is LOCAL: each between-firing line is compared with the firing lines either side of it,
    and the ratios are averaged in dB. The first version summed all between lines over all firing
    lines, which let a cabin resonance decide the answer: RPM moves different lines onto the
    resonance, and a healthy engine's HOR swung ~7 dB between 1,720 and 1,800 RPM, enough to call a
    normal mag drop a fouled plug. A resonance lifts a line and its neighbours together, so the
    local ratio cancels most of it (see evaluate.py, "healthy HOR across RPM").
    """
    E = rpm / 60.0
    tol = LINE_TOL_ORDER * E
    fire = pp.cylinders / 2.0
    p_fire, n_fire, hor_sum, n_non = 0.0, 0, 0.0, 0
    mask = np.ones(len(P), dtype=bool)
    lo_b, hi_b = int(math.ceil(F_MIN / BIN_HZ)), int(math.floor(F_MAX / BIN_HZ))
    for m in range(1, int(2 * MAX_ORDER) + 1):
        order = 0.5 * m
        f = order * E
        if f > F_MAX:
            break
        a = max(int(math.floor((f - tol) / BIN_HZ)), 0)
        b = min(int(math.ceil((f + tol) / BIN_HZ)), len(P) - 1)
        mask[a:b + 1] = False
        if f < F_MIN:
            continue
        lp = line_power(P, f, tol)
        if abs(order / fire - round(order / fire)) < 1e-6:
            p_fire += lp
            n_fire += 1
        elif not is_prop_order(order, pp):
            ref = _neighbour_firing(P, order, E, tol, fire)
            if math.isfinite(ref):
                hor_sum += 10 * math.log10((lp + EPS) / (ref + EPS))
                n_non += 1
    band = mask[lo_b:hi_b + 1]
    floor_bins = P[lo_b:hi_b + 1][band]
    if n_fire == 0 or n_non == 0 or floor_bins.size == 0:
        return math.nan, math.nan
    hor = hor_sum / n_non
    line_bins = 2 * tol / BIN_HZ + 1
    floor = 10 * math.log10((float(np.mean(floor_bins)) * line_bins + EPS) / (p_fire / n_fire + EPS))
    return hor, floor


def analyze_window(x: np.ndarray, pp: Powerplant, prev_rpm: float = math.nan,
                   full_scale: float = 1.0) -> WindowResult:
    clipped = bool(np.max(np.abs(x)) >= 0.999 * full_scale)
    P = power_spectrum(x)
    rpm, conf = track_rpm(P, pp, prev_rpm)
    if not math.isfinite(rpm):
        return WindowResult(rpm, 0.0, math.nan, math.nan, clipped)
    hor, floor = features(P, rpm, pp)
    return WindowResult(rpm, conf, hor, floor, clipped)


@dataclass
class _Stats:
    n: int = 0
    mean: float = 0.0
    m2: float = 0.0

    def add(self, v: float):
        self.n += 1
        d = v - self.mean
        self.mean += d / self.n
        self.m2 += d * (v - self.mean)

    def merge(self, o: "_Stats"):
        """Chan et al. parallel combination of two Welford accumulators."""
        if o.n == 0:
            return
        n = self.n + o.n
        d = o.mean - self.mean
        self.mean += d * o.n / n
        self.m2 += o.m2 + d * d * self.n * o.n / n
        self.n = n

    def z(self, v: float, min_std: float) -> float:
        std = math.sqrt(self.m2 / (self.n - 1)) if self.n > 1 else 0.0
        return (v - self.mean) / max(std, min_std)


@dataclass
class Baseline:
    """Per-100-RPM-bin running stats for HOR_dB and floor_dB on this aircraft."""
    bin_rpm: float = 100.0
    min_windows: int = 30
    min_std_db: float = 0.75
    bins: dict = field(default_factory=dict)

    def _key(self, rpm: float) -> int:
        return int(rpm // self.bin_rpm)

    def learn(self, r: WindowResult):
        hor, floor = self.bins.setdefault(self._key(r.rpm), (_Stats(), _Stats()))
        hor.add(r.hor_db)
        floor.add(r.floor_db)

    def _pooled(self, rpm: float):
        """Stats of the RPM bin and its two neighbours combined (tracker jitter straddles bins)."""
        hor, floor = _Stats(), _Stats()
        k = self._key(rpm)
        for key in (k - 1, k, k + 1):
            if key in self.bins:
                hor.merge(self.bins[key][0])
                floor.merge(self.bins[key][1])
        return hor, floor

    def score(self, r: WindowResult):
        """(z_hor, z_floor) or None when the pooled bins hold too little baseline."""
        hor, floor = self._pooled(r.rpm)
        if hor.n < self.min_windows:
            return None
        return hor.z(r.hor_db, self.min_std_db), floor.z(r.floor_db, self.min_std_db)


@dataclass
class Monitor:
    """Gating + k-of-n persistence. `update` returns one of: 'no_assessment', 'normal', 'rough'."""
    baseline: Baseline
    min_confidence: float = 0.5   # 5 dB line-over-gap contrast
    max_slew_rpm_s: float = 30.0
    z_alert: float = 4.0
    need: int = 3
    of: int = 5
    history: list = field(default_factory=list)
    last_rpm: float = math.nan

    def update(self, r: WindowResult) -> str:
        slew = abs(r.rpm - self.last_rpm) / (HOP / SR) if math.isfinite(self.last_rpm) else 0.0
        self.last_rpm = r.rpm
        gated = r.clipped or r.confidence < self.min_confidence or slew > self.max_slew_rpm_s
        z = None if gated else self.baseline.score(r)
        if z is None:
            self.history.clear()
            return "no_assessment"
        self.history.append(max(z) > self.z_alert)
        del self.history[:-self.of]
        return "rough" if sum(self.history) >= self.need else "normal"


def windows(x: np.ndarray):
    for start in range(0, len(x) - WIN + 1, HOP):
        yield x[start:start + WIN]
