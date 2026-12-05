"""
Small SVG charts for the QA reports (Week 10). Standard library only: an .svg opens in any
browser, and Word and PowerPoint take it as a picture. Hover a point to see its value.

    line_panels(...)   one small chart per measure, the rounds along the bottom (qa/progress.py)
    paired_chart(...)  one line per participant, from one condition to the other (qa/user_test.py)
"""

from __future__ import annotations

import math
from html import escape

# Categorical slots, light and dark (dataviz reference palette), in fixed order, never cycled.
SERIES_LIGHT = ["#257de0", "#f47230", "#00b894", "#f2a600", "#ee7fac", "#008a17", "#6a4ce2", "#ec4647"]
SERIES_DARK = ["#338ced", "#e76624", "#00a888", "#d28e05", "#e24d8b", "#0aac23", "#9887ef", "#eb6263"]


def _style(n_series: int) -> str:
    light = "".join(f"--s{i + 1}:{c};" for i, c in enumerate(SERIES_LIGHT[:n_series]))
    dark = "".join(f"--s{i + 1}:{c};" for i, c in enumerate(SERIES_DARK[:n_series]))
    return f"""<style>
  svg {{ --bg:#ffffff; --ink:#191919; --muted:#666666; --grid:#e6e6e6; --axis:#b3b3b3; --thin:#9c9c9c; {light} }}
  @media (prefers-color-scheme: dark) {{
    svg {{ --bg:#191919; --ink:#efefef; --muted:#9c9c9c; --grid:#2e2e2e; --axis:#555555; --thin:#6b6b6b; {dark} }}
  }}
  text {{ font-family: "DejaVu Sans", Arial, sans-serif; fill: var(--ink); }}
  .muted {{ fill: var(--muted); }}
  .t {{ font-size: 13px; font-weight: bold; }}
  .s {{ font-size: 11px; }}
  .grid {{ stroke: var(--grid); stroke-width: 1; }}
  .axis {{ stroke: var(--axis); stroke-width: 1; }}
  .target {{ stroke: var(--muted); stroke-width: 1.5; stroke-dasharray: 5 4; }}
</style>"""


def _nice_max(values, floor: float) -> float:
    """The top of the y axis: 4 equal steps of 1, 2, 2.5 or 5 x a power of ten, covering every value."""
    top = max([v for v in values if v is not None] + [floor])
    raw = top / 4
    mag = 10 ** math.floor(math.log10(raw))
    step = next(m * mag for m in (1, 2, 2.5, 5, 10) if m * mag >= raw - 1e-12)
    return step * 4


def _ticks(ymax: float, n: int = 4) -> list[float]:
    return [ymax * i / n for i in range(n + 1)]


def _fmt(v: float) -> str:
    return f"{v:.2f}".rstrip("0").rstrip(".") if v < 10 else f"{v:.0f}"


def _panel(x0, y0, w, h, title, xlabels, series, target, floor) -> list[str]:
    """series: [(name, slot 1..8, [value or None per x], bold)], target: (value, label) or None."""
    out = [f'<text class="t" x="{x0}" y="{y0 + 14}">{escape(title)}</text>']
    left, top, right, bottom = x0 + 40, y0 + 30, x0 + w - 12, y0 + h - 28
    values = [v for _, _, vals, _ in series for v in vals]
    ymax = _nice_max(values + ([target[0]] if target else []), floor)
    ypos = lambda v: bottom - (bottom - top) * (v / ymax if ymax else 0)
    n = len(xlabels)
    xpos = lambda i: left + (right - left) * (i + 0.5) / n
    for t in _ticks(ymax):
        y = ypos(t)
        out.append(f'<line class="grid" x1="{left}" x2="{right}" y1="{y:.1f}" y2="{y:.1f}"/>')
        out.append(f'<text class="s muted" x="{left - 6}" y="{y + 4:.1f}" text-anchor="end">{_fmt(t)}</text>')
    out.append(f'<line class="axis" x1="{left}" x2="{right}" y1="{bottom}" y2="{bottom}"/>')
    for i, label in enumerate(xlabels):
        out.append(f'<text class="s muted" x="{xpos(i):.1f}" y="{bottom + 17}" text-anchor="middle">'
                   f'{escape(label)}</text>')
    if target:
        y = ypos(target[0])
        out.append(f'<line class="target" x1="{left}" x2="{right}" y1="{y:.1f}" y2="{y:.1f}"/>')
        out.append(f'<line class="target" x1="{right - 112}" x2="{right - 88}" y1="{y0 + 10}" y2="{y0 + 10}"/>')
        out.append(f'<text class="s muted" x="{right - 84}" y="{y0 + 14}">{escape(target[1])}</text>')
    for name, slot, vals, bold in series:
        width = 3 if bold else 2
        run = []
        for i, v in enumerate(list(vals) + [None]):
            if v is None:
                if len(run) > 1:
                    pts = " ".join(f"{x:.1f},{y:.1f}" for x, y in run)
                    out.append(f'<polyline points="{pts}" fill="none" stroke="var(--s{slot})" '
                               f'stroke-width="{width}" stroke-linejoin="round" stroke-linecap="round"/>')
                run = []
                continue
            run.append((xpos(i), ypos(v)))
        for i, v in enumerate(vals):
            if v is not None:
                out.append(f'<circle cx="{xpos(i):.1f}" cy="{ypos(v):.1f}" r="{5 if bold else 4}" '
                           f'fill="var(--s{slot})" stroke="var(--bg)" stroke-width="2">'
                           f'<title>{escape(name)}, {escape(xlabels[i])}: {_fmt(v)}</title></circle>')
    return out


def line_panels(title: str, xlabels: list[str], panels: list[dict], legend: list[tuple[str, int]]) -> str:
    """panels: [{"title", "series": [(name, slot, values, bold)], "target": (value, label) or None, "floor"}]"""
    cols, pw, ph = 2, 380, 230
    rows = (len(panels) + cols - 1) // cols
    width, height = cols * pw + 20, rows * ph + 80
    n_slots = max([slot for _, slot in legend] + [1])
    out = [f'<svg xmlns="http://www.w3.org/2000/svg" width="{width}" height="{height}" '
           f'viewBox="0 0 {width} {height}" role="img" aria-label="{escape(title)}">', _style(n_slots),
           f'<rect width="100%" height="100%" fill="var(--bg)"/>',
           f'<text class="t" x="10" y="22" style="font-size:16px">{escape(title)}</text>']
    x = 10
    for name, slot in legend:                                   # legend: always there for 2+ series
        out.append(f'<rect x="{x}" y="34" width="12" height="12" rx="2" fill="var(--s{slot})"/>')
        out.append(f'<text class="s" x="{x + 17}" y="44">{escape(name)}</text>')
        x += 30 + 7 * len(name)
    for k, p in enumerate(panels):
        out += _panel(10 + (k % cols) * pw, 60 + (k // cols) * ph, pw - 10, ph - 10, p["title"], xlabels,
                      p["series"], p.get("target"), p.get("floor", 1))
    out.append("</svg>")
    return "\n".join(out)


def paired_chart(title: str, labels: tuple[str, str], pairs: list[tuple[str, float, float]], unit: str) -> str:
    """One thin line per participant from labels[0] to labels[1], and the mean as a bold line."""
    width, height = 520, 360
    left, right, top, bottom = 70, width - 70, 60, height - 45
    values = [v for _, a, b in pairs for v in (a, b)]
    ymax = _nice_max(values, 2)
    ypos = lambda v: bottom - (bottom - top) * (v / ymax if ymax else 0)
    xa, xb = left + 40, right - 40
    out = [f'<svg xmlns="http://www.w3.org/2000/svg" width="{width}" height="{height}" '
           f'viewBox="0 0 {width} {height}" role="img" aria-label="{escape(title)}">', _style(1),
           '<rect width="100%" height="100%" fill="var(--bg)"/>',
           f'<text class="t" x="10" y="22" style="font-size:16px">{escape(title)}</text>',
           f'<text class="s muted" x="10" y="40">Thin grey lines: one participant each. Blue: the mean.</text>']
    for t in _ticks(ymax):
        y = ypos(t)
        out.append(f'<line class="grid" x1="{left}" x2="{right}" y1="{y:.1f}" y2="{y:.1f}"/>')
        out.append(f'<text class="s muted" x="{left - 6}" y="{y + 4:.1f}" text-anchor="end">{_fmt(t)}</text>')
    out.append(f'<text class="s muted" x="14" y="{(top + bottom) / 2:.0f}" '
               f'transform="rotate(-90 14 {(top + bottom) / 2:.0f})" text-anchor="middle">{escape(unit)}</text>')
    out.append(f'<line class="axis" x1="{left}" x2="{right}" y1="{bottom}" y2="{bottom}"/>')
    for x, label in ((xa, labels[0]), (xb, labels[1])):
        out.append(f'<text class="s" x="{x}" y="{bottom + 20}" text-anchor="middle">{escape(label)}</text>')
    for name, a, b in pairs:
        out.append(f'<line x1="{xa}" y1="{ypos(a):.1f}" x2="{xb}" y2="{ypos(b):.1f}" stroke="var(--thin)" '
                   f'stroke-width="1.5"><title>{escape(name)}: {_fmt(a)} then {_fmt(b)}</title></line>')
        for x, v in ((xa, a), (xb, b)):
            out.append(f'<circle cx="{x}" cy="{ypos(v):.1f}" r="4" fill="var(--thin)" stroke="var(--bg)" '
                       f'stroke-width="2"><title>{escape(name)}: {_fmt(v)}</title></circle>')
    if pairs:
        ma = sum(a for _, a, _ in pairs) / len(pairs)
        mb = sum(b for _, _, b in pairs) / len(pairs)
        out.append(f'<line x1="{xa}" y1="{ypos(ma):.1f}" x2="{xb}" y2="{ypos(mb):.1f}" stroke="var(--s1)" '
                   f'stroke-width="3" stroke-linecap="round"/>')
        for x, v, anchor, dx in ((xa, ma, "end", -10), (xb, mb, "start", 10)):
            out.append(f'<circle cx="{x}" cy="{ypos(v):.1f}" r="6" fill="var(--s1)" stroke="var(--bg)" '
                       f'stroke-width="2"><title>Mean: {v:.2f}</title></circle>')
            out.append(f'<text class="s" x="{x + dx}" y="{ypos(v) + 4:.1f}" text-anchor="{anchor}">'
                       f'mean {v:.1f}</text>')
    out.append("</svg>")
    return "\n".join(out)
