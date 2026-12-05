"""
95% confidence intervals for the field reports (Weeks 11 and 12). Standard library only.

    wilson(k, n)              a proportion (recall, accuracy): k of n, with the Wilson interval
    poisson(k)                a count of rare events: the exact interval for its mean
    rate(k, exposure, per)    events per unit of exposure (false alerts per 10 min, per 8 h...)

The TDR asks for a 95% interval with every small-sample result, and for R4 and R6 as rates
with their exposure time, not as counts.
"""

from __future__ import annotations

import math

Z95 = 1.959964


def wilson(k: int, n: int) -> tuple[float | None, float | None, float | None]:
    """(k/n, low, high). Good for small n and for k = 0 or k = n, unlike the simple +-1.96 SE."""
    if n <= 0:
        return None, None, None
    p = k / n
    z2 = Z95 * Z95
    centre = (p + z2 / (2 * n)) / (1 + z2 / n)
    half = Z95 * math.sqrt(p * (1 - p) / n + z2 / (4 * n * n)) / (1 + z2 / n)
    return p, max(0.0, centre - half), min(1.0, centre + half)


def _poisson_cdf(k: int, mu: float) -> float:
    """P(X <= k) for a Poisson mean mu."""
    if k < 0:
        return 0.0
    if mu <= 0:
        return 1.0
    term = math.exp(-mu)
    total = term
    for i in range(1, k + 1):
        term *= mu / i
        total += term
    return min(1.0, total)


def _solve(f, lo: float, hi: float) -> float:
    """f is decreasing in mu; find mu with f(mu) = 0 by bisection."""
    for _ in range(200):
        mid = (lo + hi) / 2
        if f(mid) > 0:
            lo = mid
        else:
            hi = mid
    return (lo + hi) / 2


def poisson(k: int) -> tuple[float, float]:
    """Exact (Garwood) 95% interval for the mean of a Poisson count k."""
    hi_start = k + 10 + 10 * math.sqrt(k + 1)
    upper = _solve(lambda mu: _poisson_cdf(k, mu) - 0.025, 0.0, hi_start)
    lower = 0.0 if k == 0 else _solve(lambda mu: _poisson_cdf(k - 1, mu) - 0.975, 0.0, hi_start)
    return lower, upper


def rate(k: int, exposure: float, per: float = 1.0) -> tuple[float | None, float | None, float | None]:
    """(rate, low, high) of k events in `exposure` units, scaled to `per` units (e.g. per 10 minutes)."""
    if not exposure or exposure <= 0:
        return None, None, None
    low, high = poisson(k)
    scale = per / exposure
    return k * scale, low * scale, high * scale
