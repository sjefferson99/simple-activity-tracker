"""Grade adjusted pace (issue #254): the flat-ground speed that would take
the same effort as the actual speed on the actual gradient.

Effort is the energy cost of running against gradient from Minetti et al.
(2002), J. Appl. Physiol. 93:1039-1046, which is published (Strava's model is
HR-calibrated and isn't). The cost factor at gradient g is Cr(g) / Cr(0), and
GAP speed = actual speed x cost factor, so a climb makes GAP faster than the
actual pace and a descent makes it slower.

Minetti credits descents heavily: at -10% the factor is ~0.6, i.e. a runner
"should" go 1.7x faster for the same effort. In practice downhill gives only
a little extra speed and is hard to control, so the factor never goes below
GAP_MIN_COST_FACTOR (docs/GAP-PLAN.md has the reasoning and the stored-run
evidence it was checked against).

Gradient comes from the elevation profile the analyzer already uses (the
zero-lag smoothed profile on phone tracks, terrain-corrected where that
applied), taken over a GAP_GRADIENT_WINDOW_M stretch of distance centred on
each step, so fix-to-fix altitude noise doesn't become fake gradients.

Running and walking only: cycling effort depends on speed and drag far more
than gradient, and would need power.
"""

import bisect
from collections.abc import Sequence

GAP_ACTIVITY_TYPES = ("running", "walking")

GAP_GRADIENT_WINDOW_M = 40.0
# A window cut short by the start or end of the track still gives a gradient
# down to this length; shorter than that, the step counts as flat.
GAP_MIN_GRADIENT_SPAN_M = 20.0
# Minetti measured between -45% and +45%; the polynomial is only a good fit
# well inside that, and anything steeper on a run is a bad altitude anyway.
GAP_MAX_GRADIENT = 0.3
GAP_MIN_COST_FACTOR = 0.9


def _energy_cost(g: float) -> float:
    """Minetti's energy cost of running, J/(kg m), at gradient g (rise/run)."""
    return 155.4 * g**5 - 30.4 * g**4 - 43.3 * g**3 + 46.3 * g**2 + 19.5 * g + 3.6


_FLAT_COST = _energy_cost(0.0)


def cost_factor(gradient: float) -> float:
    """How much harder (>1) or easier (<1) than flat ground running at
    `gradient` is, with the downhill benefit capped at GAP_MIN_COST_FACTOR."""
    g = min(max(gradient, -GAP_MAX_GRADIENT), GAP_MAX_GRADIENT)
    return max(_energy_cost(g) / _FLAT_COST, GAP_MIN_COST_FACTOR)


class ElevationByDistance:
    """Elevation as a function of distance along the track, linearly
    interpolated between the fixes that have one."""

    def __init__(self, distances_m: Sequence[float], elevations_m: Sequence[float | None]) -> None:
        pairs = [(d, e) for d, e in zip(distances_m, elevations_m, strict=True) if e is not None]
        self._d = [d for d, _ in pairs]
        self._e = [e for _, e in pairs]

    def __bool__(self) -> bool:
        return len(self._d) >= 2 and self._d[-1] > self._d[0]

    def _at(self, d: float) -> float:
        i = bisect.bisect_right(self._d, d)
        if i == 0:
            return self._e[0]
        if i == len(self._d):
            return self._e[-1]
        d0, d1 = self._d[i - 1], self._d[i]
        if d1 <= d0:
            return self._e[i]
        return self._e[i - 1] + (d - d0) / (d1 - d0) * (self._e[i] - self._e[i - 1])

    def gradient_at(self, d: float) -> float:
        """Rise over run across the window centred on `d`, clipped to the
        profile's own extent; 0 where too little of it is left."""
        lo = max(d - GAP_GRADIENT_WINDOW_M / 2, self._d[0])
        hi = min(d + GAP_GRADIENT_WINDOW_M / 2, self._d[-1])
        if hi - lo < GAP_MIN_GRADIENT_SPAN_M:
            return 0.0
        return (self._at(hi) - self._at(lo)) / (hi - lo)
