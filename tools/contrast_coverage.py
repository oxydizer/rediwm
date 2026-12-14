#!/usr/bin/env python3
"""D3.6b: classification accuracy of the taskbar contrast sampling strategies.

Compares the four candidates — the five-point mean (the D3.5 control), the
five-point median, a stratified 3x3 median and a stratified 5x3 median —
against the dense area median over the sampling rectangle, which is the
target the approved policy names. Every strategy's taps and the reference
read the SAME field, so the comparison isolates sampling geometry.

The field is the backdrop the shader actually sees: the bar's glass blurs
it before any tap reads it, so each shape is evaluated through its exact
Gaussian-smoothed closed form, and the sweep runs from the idealized
sigma 0 (raw sampling coverage) through half and full production blur
(the reproduction bar: sigma 24 over a ~96 px title box). Sharp thin
features survive sampling at all only before the blur; the blurred rows
say what production can ever see.

Pure analysis, no renderer: the pass gates cover the renderer's own
behaviour (src/scene_pass_test_backdrop.c). Deterministic; prints one
table. Run: python3 tools/contrast_coverage.py
"""
import math
from typing import Callable, Dict, List, Sequence, Tuple

THRESHOLD = 0.179
DARK, BRIGHT = 0.05, 0.75
WALLPAPER, BORDER = 0.69, 0.8  # the reproduction: light wallpaper, golden border
DENSE = 101  # odd: the dense reference majority is exactly (DENSE*DENSE + 1) / 2

Field = Callable[[float, float], float]


def step(x: float, edge: float, sigma: float) -> float:
    """The Gaussian-smoothed indicator of x > edge (a step at sigma 0)."""
    s = max(sigma, 1e-9)
    return 0.5 * (1.0 + math.erf((x - edge) / (s * math.sqrt(2.0))))


def band_field(vertical: bool, lo: float, hi: float, inside: float, outside: float, sigma: float) -> Field:
    """A smoothed band lo..hi across the box, bright or dark inside."""
    def field(x: float, y: float) -> float:
        at = x if vertical else y
        return outside + (inside - outside) * (step(at, lo, sigma) - step(at, hi, sigma))
    return field


def diagonal_band_field(lo: float, hi: float, inside: float, outside: float, sigma: float) -> Field:
    """A smoothed 45-degree band, lo..hi along (x - y) / sqrt(2)."""
    def field(x: float, y: float) -> float:
        at = (x - y) / math.sqrt(2.0)
        return outside + (inside - outside) * (step(at, lo, sigma) - step(at, hi, sigma))
    return field


def corner_field(x_edge: float, y_edge: float, inside: float, outside: float, sigma: float) -> Field:
    """A smoothed bright (or dark) quadrant beyond x_edge and y_edge."""
    def field(x: float, y: float) -> float:
        return outside + (inside - outside) * step(x, x_edge, sigma) * step(y, y_edge, sigma)
    return field


def window_field(edge: float, width: float, border: float, sigma: float, from_left: bool = True) -> Field:
    """The reproduction: a dark window with a thin bright border at both
    vertical edges, sliding under the box over light wallpaper. The border
    bands sit just outside the window's content."""
    if not from_left:
        edge = 1.0 - edge - width
    def field(x: float, y: float) -> float:
        content = WALLPAPER + (DARK - WALLPAPER) * (step(x, edge, sigma) - step(x, edge + width, sigma))
        left = step(x, edge - border, sigma) - step(x, edge, sigma)
        right = step(x, edge + width, sigma) - step(x, edge + width + border, sigma)
        return content + (BORDER - WALLPAPER) * (left + right)
    return field


class Strategy:
    def __init__(self, name: str, taps: Sequence[Tuple[float, float]], majority: int, mean: bool = False):
        self.name, self.taps, self.majority, self.mean = name, list(taps), majority, mean

    def decides_black(self, field: Field) -> bool:
        if self.mean:
            total = sum(field(x, y) for x, y in self.taps)
            return total / len(self.taps) > THRESHOLD
        votes = sum(field(x, y) > THRESHOLD for x, y in self.taps)
        return votes >= self.majority


STRATEGIES = [
    Strategy("five-point mean", [(0.5, 0.5), (0.2, 0.3), (0.8, 0.3), (0.2, 0.7), (0.8, 0.7)], 3, mean=True),
    Strategy("five-point median", [(0.5, 0.5), (0.2, 0.3), (0.8, 0.3), (0.2, 0.7), (0.8, 0.7)], 3),
    Strategy("3x3 median", [((i + 0.5) / 3.0, (j + 0.5) / 3.0) for i in range(3) for j in range(3)], 5),
    Strategy("5x3 median", [((i + 0.5) / 5.0, (j + 0.5) / 3.0) for i in range(5) for j in range(3)], 8),
]


def reference_black(field: Field) -> bool:
    """The dense area median's decision: a majority of the area above the
    threshold (exactly the median's comparison for an odd sample count)."""
    above = 0
    for j in range(DENSE):
        y = (j + 0.5) / DENSE
        for i in range(DENSE):
            if field((i + 0.5) / DENSE, y) > THRESHOLD:
                above += 1
    return above >= (DENSE * DENSE + 1) // 2


def phases(count: int) -> List[float]:
    return [(i + 0.5) / count for i in range(count)]


def corpus(sigma: float) -> Dict[str, List[Field]]:
    """One sweep of every feature family at one blur level."""
    out: Dict[str, List[Field]] = {}
    out["uniform"] = [
        band_field(True, -1, 2, g, g, sigma) for g in [i / 64 for i in range(65)]
    ]
    for name, vertical in (("thin vertical", True), ("thin horizontal", False)):
        out[name] = [
            band_field(vertical, c - w / 2, c + w / 2, BRIGHT, DARK, sigma)
            for w in (1 / 48, 1 / 16, 1 / 8) for c in phases(33)
        ]
    out["thin diagonal"] = [
        diagonal_band_field(c - 1 / 32, c + 1 / 32, BRIGHT, DARK, sigma) for c in phases(33)
    ]
    out["inverse thin"] = [
        band_field(vertical, c - 1 / 32, c + 1 / 32, DARK, BRIGHT, sigma)
        for vertical in (True, False) for c in phases(33)
    ]
    # A band pair: two bright borders one sixth apart (a window's two edges).
    def pair(c: float) -> Field:
        single = band_field(False, c - 1 / 96, c + 1 / 96, BRIGHT, DARK, sigma)
        other = band_field(False, c + 1 / 6 - 1 / 96, c + 1 / 6 + 1 / 96, BRIGHT, DARK, sigma)
        return lambda x, y: single(x, y) + other(x, y) - DARK
    out["band pair"] = [pair(c) for c in phases(33)]
    out["window edge"] = [
        band_field(True, x0, x0 + f, BRIGHT, DARK, sigma)
        for f in (0.4, 0.6) for x0 in [-0.3 + 0.5 * i / 16 for i in range(33)]
    ]
    out["window corner"] = [
        corner_field(x0, y0, BRIGHT, DARK, sigma)
        for x0 in phases(11) for y0 in phases(11)
    ]
    out["bordered window"] = [
        window_field(e, 0.7, 1 / 48, sigma, from_left=left)
        for left in (True, False) for e in [-0.2 + 0.9 * i / 32 for i in range(33)]
    ]
    return out


def main() -> None:
    blurs = {"sigma 0 (idealized)": 0.0, "sigma 0.125 (half)": 0.125, "sigma 0.25 (production)": 0.25}
    totals = {s.name: [0, 0] for s in STRATEGIES}  # cases, disagreements
    for blur_name, sigma in blurs.items():
        groups = corpus(sigma)
        print(f"\n=== {blur_name} of the box width: agreement with the dense area median ===")
        header = f"{'feature family':<18}" + "".join(f"{s.name:>20}" for s in STRATEGIES)
        print(header)
        for family, fields in groups.items():
            row = [family]
            for strategy in STRATEGIES:
                disagree = 0
                for field in fields:
                    if strategy.decides_black(field) != reference_black(field):
                        disagree += 1
                totals[strategy.name][0] += len(fields)
                totals[strategy.name][1] += disagree
                row.append(f"{100.0 * (len(fields) - disagree) / len(fields):>18.1f}%"
                           + (" *" if disagree else "  "))
            print(f"{row[0]:<18}" + "".join(f"{cell:>20}" for cell in row[1:]))
    print("\n=== overall agreement across all blur levels ===")
    for strategy in STRATEGIES:
        cases, disagree = totals[strategy.name]
        print(f"{strategy.name:>20}: {100.0 * (cases - disagree) / cases:6.2f}% "
              f"({disagree} disagreements of {cases})")


if __name__ == "__main__":
    main()
