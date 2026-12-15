"""Renders Beam's 1024x1024 app icon (opaque RGB PNG) with no dependencies.

Usage: python3 tools/make_icon.py App/Assets.xcassets/AppIcon.appiconset/AppIcon.png

Shapes are signed-distance functions, so edges are anti-aliased analytically.
Design: indigo-to-violet background; a white TV outline; a white phone below it;
a warm cone of light projecting from the phone up into the TV's screen.
"""
import math
import struct
import sys
import zlib

S = 1024


def clamp(x, lo=0.0, hi=1.0):
    return lo if x < lo else hi if x > hi else x


def cover(d):
    """Coverage of a pixel whose centre is at signed distance d (negative = inside)."""
    return clamp(0.5 - d)


def sd_round_rect(x, y, cx, cy, hw, hh, r):
    qx = abs(x - cx) - (hw - r)
    qy = abs(y - cy) - (hh - r)
    outside = math.hypot(max(qx, 0.0), max(qy, 0.0))
    inside = min(max(qx, qy), 0.0)
    return outside + inside - r


def sd_convex(x, y, pts):
    """Approximate signed distance to a convex polygon (points clockwise on screen, y down)."""
    d = -1e9
    n = len(pts)
    for i in range(n):
        ax, ay = pts[i]
        bx, by = pts[(i + 1) % n]
        ex, ey = bx - ax, by - ay
        length = math.hypot(ex, ey)
        # outward normal for the point order used here (clockwise on screen, y down)
        nx, ny = -ey / length, ex / length
        d = max(d, (x - ax) * nx + (y - ay) * ny)
    return d


def mix(a, b, t):
    return tuple(a[i] + (b[i] - a[i]) * t for i in range(3))


def hexrgb(h):
    return tuple(int(h[i:i + 2], 16) / 255 for i in (1, 3, 5))


BG_A = hexrgb("#1F1868")      # top-left
BG_B = hexrgb("#7A3FE6")      # bottom-right
WHITE = (1.0, 1.0, 1.0)
LIGHT = hexrgb("#FFF3D1")     # warm beam
SCREEN = hexrgb("#2A1F86")    # phone screen

# TV: outline
TV = dict(cx=512, cy=312, hw=318, hh=196, r=58)
TV_STROKE = 38
# Phone
PH = dict(cx=512, cy=808, hw=80, hh=130, r=36)
PH_SCREEN_INSET = 14
# Beam: from the phone's top edge, widening up into the TV's screen
BEAM_BOTTOM_Y = PH["cy"] - PH["hh"] + 4
BEAM_TOP_Y = TV["cy"] - TV["hh"] + TV_STROKE + 24
BEAM = [(462, BEAM_BOTTOM_Y), (562, BEAM_BOTTOM_Y), (770, BEAM_TOP_Y), (254, BEAM_TOP_Y)]
# points: bottom-left, bottom-right, top-right, top-left (sd_convex's normals assume this order)
TV_INNER_CLIP = dict(cx=TV["cx"], cy=TV["cy"], hw=TV["hw"] - TV_STROKE, hh=TV["hh"] - TV_STROKE, r=TV["r"] - TV_STROKE)


def pixel(x, y):
    # background: diagonal gradient with a soft vignette
    t = clamp((x + y) / (2 * S))
    color = mix(BG_A, BG_B, t)
    vignette = 1.0 - 0.18 * (math.hypot(x - S / 2, y - S / 2) / (S * 0.72)) ** 2
    color = tuple(c * vignette for c in color)

    # glow inside the TV screen, brightest where the beam lands
    d_inner = sd_round_rect(x, y, **TV_INNER_CLIP)
    if d_inner < 0:
        dy = clamp((y - (TV["cy"] - TV["hh"])) / (2 * TV["hh"]))
        color = mix(color, LIGHT, 0.10 + 0.22 * dy)

    # beam: fades from strong at the phone to soft at the top
    d_beam = sd_convex(x, y, BEAM)
    a = cover(d_beam - 2) if d_beam < 30 else 0.0
    if a > 0:
        along = clamp((BEAM_BOTTOM_Y - y) / (BEAM_BOTTOM_Y - BEAM_TOP_Y))
        strength = 0.78 * (1 - along) ** 1.4 + 0.18
        # soften the beam's sides
        side = clamp(-d_beam / 60)
        color = mix(color, LIGHT, a * strength * (0.55 + 0.45 * side))

    # TV outline (stroke)
    d_tv = abs(sd_round_rect(x, y, **TV) + TV_STROKE / 2) - TV_STROKE / 2
    color = mix(color, WHITE, cover(d_tv))

    # phone body, then its screen
    d_ph = sd_round_rect(x, y, **PH)
    color = mix(color, WHITE, cover(d_ph))
    d_scr = sd_round_rect(x, y, PH["cx"], PH["cy"], PH["hw"] - PH_SCREEN_INSET,
                          PH["hh"] - PH_SCREEN_INSET, PH["r"] - PH_SCREEN_INSET)
    if d_scr < 1:
        sy = clamp((y - (PH["cy"] - PH["hh"])) / (2 * PH["hh"]))
        scr = mix(mix(SCREEN, LIGHT, 0.55), SCREEN, sy)   # lit from the top, where the beam leaves
        color = mix(color, scr, cover(d_scr))
    return color


def main(path):
    rows = []
    for y in range(S):
        row = bytearray([0])  # filter: none
        for x in range(S):
            r, g, b = pixel(x + 0.5, y + 0.5)
            row += bytes((int(clamp(r) * 255 + 0.5), int(clamp(g) * 255 + 0.5), int(clamp(b) * 255 + 0.5)))
        rows.append(bytes(row))
    raw = b"".join(rows)

    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)

    png = b"\x89PNG\r\n\x1a\n"
    png += chunk(b"IHDR", struct.pack(">IIBBBBB", S, S, 8, 2, 0, 0, 0))   # 8-bit RGB, no alpha
    png += chunk(b"IDAT", zlib.compress(raw, 9))
    png += chunk(b"IEND", b"")
    with open(path, "wb") as f:
        f.write(png)


if __name__ == "__main__":
    main(sys.argv[1])
