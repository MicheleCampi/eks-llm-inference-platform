"""Static SVG charts for the soak report, standard library only: they render
on GitHub as they are, diff as text and need no plotting package on the
machine that runs the analysis. Light surface, one y axis per chart, thin
marks, direct labels for reference lines, injections as grey bands.
Colours: slots 1-2 of a validated categorical palette (blue, orange) and a
neutral grey for references."""
from xml.sax.saxutils import escape

BLUE, ORANGE, GRAY = "#257de0", "#f47230", "#8a8a8a"
TEXT, TEXT2, GRID, BAND, SURFACE = "#191919", "#666666", "#e6e6e6", "#f0f0f0", "#ffffff"
W, H = 960, 360
L, R, T, B = 64, 24, 52, 56   # margins


def _nice(lo, hi, n=5):
    span = (hi - lo) or 1
    step = 1
    for s in (0.01, 0.02, 0.05, 0.1, 0.2, 0.25, 0.5, 1, 2, 5, 10, 20, 25, 50, 100, 200, 500, 1000):
        step = s
        if span / s <= n:
            break
    first = (lo // step) * step
    ticks, v = [], first
    while v <= hi + 1e-9:
        if v >= lo - 1e-9:
            ticks.append(round(v, 6))
        v += step
    return ticks


def _fmt(v):
    return f"{v:g}"


def _frame(title, legend):
    out = [f'<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" viewBox="0 0 {W} {H}" '
           f'font-family="system-ui, -apple-system, Segoe UI, sans-serif" font-size="12">',
           f'<rect width="{W}" height="{H}" fill="{SURFACE}"/>',
           f'<text x="{L}" y="22" font-size="14" font-weight="600" fill="{TEXT}">{escape(title)}</text>']
    x = L
    for name, color in legend:
        out.append(f'<rect x="{x}" y="31" width="14" height="3" rx="1.5" fill="{color}"/>')
        out.append(f'<text x="{x + 20}" y="36" fill="{TEXT2}">{escape(name)}</text>')
        x += 28 + 7 * len(name)
    return out


def line_chart(path, title, series, x, y, y_unit="", x_ticks=(), bands=(), hlines=()):
    x0, x1 = x
    y0, y1 = y
    if y1 <= y0:
        y1 = y0 + 1
    pw, ph = W - L - R, H - T - B
    sx = lambda v: L + (v - x0) / ((x1 - x0) or 1) * pw  # noqa: E731
    sy = lambda v: T + ph - (min(max(v, y0), y1) - y0) / (y1 - y0) * ph  # noqa: E731
    out = _frame(title, [(n, c) for n, c, _ in series] if len(series) > 1 else [])
    for a, b, label in bands:
        if b < x0 or a > x1:
            continue
        xa, xb = sx(max(a, x0)), sx(min(b, x1))
        out.append(f'<rect x="{xa:.1f}" y="{T}" width="{max(xb - xa, 1.5):.1f}" height="{ph}" fill="{BAND}"/>')
        out.append(f'<text x="{(xa + xb) / 2:.1f}" y="{T + ph - 6}" text-anchor="middle" font-size="10" fill="{TEXT2}">{escape(label)}</text>')
    for v in _nice(y0, y1):
        out.append(f'<line x1="{L}" x2="{W - R}" y1="{sy(v):.1f}" y2="{sy(v):.1f}" stroke="{GRID}" stroke-width="1"/>')
        out.append(f'<text x="{L - 6}" y="{sy(v) + 4:.1f}" text-anchor="end" fill="{TEXT2}">{_fmt(v)}{escape(y_unit)}</text>')
    for v, label in x_ticks:
        if x0 <= v <= x1:
            out.append(f'<text x="{sx(v):.1f}" y="{H - B + 18}" text-anchor="middle" fill="{TEXT2}">{escape(label)}</text>')
    for v, label in hlines:
        if y0 <= v <= y1:
            out.append(f'<line x1="{L}" x2="{W - R}" y1="{sy(v):.1f}" y2="{sy(v):.1f}" stroke="{GRAY}" stroke-width="1" stroke-dasharray="4 4"/>')
            ty = sy(v) + 13 if sy(v) - T < 14 else sy(v) - 4  # under the line when it runs along the top
            out.append(f'<text x="{L + 4}" y="{ty:.1f}" font-size="11" fill="{TEXT2}">{escape(label)}</text>')
    for name, color, pts in series:
        seg = []
        for px, py in list(pts) + [(None, None)]:
            if py is None or px is None:
                if len(seg) > 1:
                    d = " ".join(f"{'M' if i == 0 else 'L'}{sx(a):.1f},{sy(b):.1f}" for i, (a, b) in enumerate(seg))
                    out.append(f'<path d="{d}" fill="none" stroke="{color}" stroke-width="2" stroke-linejoin="round" stroke-linecap="round"/>')
                elif len(seg) == 1:
                    out.append(f'<circle cx="{sx(seg[0][0]):.1f}" cy="{sy(seg[0][1]):.1f}" r="2" fill="{color}"/>')
                seg = []
            else:
                seg.append((px, py))
    out.append(f'<line x1="{L}" x2="{W - R}" y1="{T + ph}" y2="{T + ph}" stroke="{TEXT2}" stroke-width="1"/>')
    out.append("</svg>")
    with open(path, "w") as f:
        f.write("\n".join(out) + "\n")


def bar_chart(path, title, bars, color=BLUE, y_unit=""):
    pw, ph = W - L - R, H - T - B
    top = max((v for _, v in bars), default=1) * 1.15 or 1
    sy = lambda v: T + ph - v / top * ph  # noqa: E731
    out = _frame(title, [])
    for v in _nice(0, top):
        out.append(f'<line x1="{L}" x2="{W - R}" y1="{sy(v):.1f}" y2="{sy(v):.1f}" stroke="{GRID}" stroke-width="1"/>')
        out.append(f'<text x="{L - 6}" y="{sy(v) + 4:.1f}" text-anchor="end" fill="{TEXT2}">{_fmt(v)}{escape(y_unit)}</text>')
    n = len(bars) or 1
    slot = pw / n
    bw = max(min(slot * 0.6, 40), 2)
    for i, (label, v) in enumerate(bars):
        cx = L + slot * (i + 0.5)
        hgt = T + ph - sy(v)
        out.append(f'<path d="M{cx - bw / 2:.1f},{T + ph} V{sy(v) + 4:.1f} Q{cx - bw / 2:.1f},{sy(v):.1f} {cx - bw / 2 + 4:.1f},{sy(v):.1f} '
                   f'H{cx + bw / 2 - 4:.1f} Q{cx + bw / 2:.1f},{sy(v):.1f} {cx + bw / 2:.1f},{sy(v) + 4:.1f} V{T + ph} Z" fill="{color}"/>'
                   if hgt > 4 else f'<rect x="{cx - bw / 2:.1f}" y="{sy(v):.1f}" width="{bw:.1f}" height="{hgt:.1f}" fill="{color}"/>')
        out.append(f'<text x="{cx:.1f}" y="{sy(v) - 6:.1f}" text-anchor="middle" font-size="10" fill="{TEXT}">{v:.2f}</text>')
        out.append(f'<text x="{cx:.1f}" y="{H - B + 18}" text-anchor="middle" fill="{TEXT2}">{escape(label)}</text>')
    out.append(f'<line x1="{L}" x2="{W - R}" y1="{T + ph}" y2="{T + ph}" stroke="{TEXT2}" stroke-width="1"/>')
    out.append("</svg>")
    with open(path, "w") as f:
        f.write("\n".join(out) + "\n")
