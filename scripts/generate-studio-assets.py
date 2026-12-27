#!/usr/bin/env python3
"""Generate starter 3D .cube LUTs and 1920x1080 studio backdrop PNGs using pure Python stdlib."""

import math
import os
import struct
import zlib
from pathlib import Path


def clamp(v: float, lo: float = 0.0, hi: float = 1.0) -> float:
    return lo if v < lo else (hi if v > hi else v)


def s_curve(x: float, strength: float) -> float:
    centered = x - 0.5
    s = 0.5 + math.tanh(centered * (1.0 + strength * 2.2)) / (2.0 * math.tanh(0.5 * (1.0 + strength * 2.2)))
    return clamp(x * (1.0 - strength) + s * strength)


def write_cube_lut(path: Path, title: str, size: int, fn) -> None:
    lines = [
        f'TITLE "{title}"',
        f"LUT_3D_SIZE {size}",
        "DOMAIN_MIN 0.0 0.0 0.0",
        "DOMAIN_MAX 1.0 1.0 1.0",
        "",
    ]
    denom = float(size - 1)
    for bi in range(size):
        b = bi / denom
        for gi in range(size):
            g = gi / denom
            for ri in range(size):
                r = ri / denom
                or_, og, ob = fn(r, g, b)
                lines.append(f"{clamp(or_):.6f} {clamp(og):.6f} {clamp(ob):.6f}")
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def kodak2383_warm(r: float, g: float, b: float):
    # Warm film print emulation with deep slightly teal shadows and rich warm highlights
    r1 = s_curve(r, 0.35)
    g1 = s_curve(g, 0.32)
    b1 = s_curve(b, 0.28)
    luma = 0.2126 * r1 + 0.7152 * g1 + 0.0722 * b1
    shadow = max(0.0, 1.0 - luma * 2.0)
    high = max(0.0, luma * 1.6 - 0.6)
    r2 = r1 * 1.03 + 0.045 * high - 0.015 * shadow
    g2 = g1 * 1.00 + 0.018 * high + 0.004 * shadow
    b2 = b1 * 0.96 - 0.045 * high + 0.024 * shadow
    # Mild saturation boost
    l2 = 0.2126 * r2 + 0.7152 * g2 + 0.0722 * b2
    return (l2 + (r2 - l2) * 1.12, l2 + (g2 - l2) * 1.08, l2 + (b2 - l2) * 1.05)


def fuji400h_soft(r: float, g: float, b: float):
    # Soft pastel lifted blacks, clean skin tones, airy greens/cyans
    r1 = 0.028 + r * 0.955
    g1 = 0.032 + g * 0.952
    b1 = 0.036 + b * 0.945
    r2 = pow(clamp(r1), 0.96) + 0.010 * (1.0 - b1)
    g2 = pow(clamp(g1), 0.95) + 0.014 * g1
    b2 = pow(clamp(b1), 0.97) + 0.016 * (1.0 - r1)
    l2 = 0.2126 * r2 + 0.7152 * g2 + 0.0722 * b2
    return (l2 + (r2 - l2) * 0.96, l2 + (g2 - l2) * 0.98, l2 + (b2 - l2) * 0.97)


def crisp_broadcast_rec709(r: float, g: float, b: float):
    # Neutral punchy broadcast contrast keeping skin tones accurate
    r1 = s_curve(r, 0.26)
    g1 = s_curve(g, 0.26)
    b1 = s_curve(b, 0.26)
    l = 0.2126 * r1 + 0.7152 * g1 + 0.0722 * b1
    sat = 1.08
    return (l + (r1 - l) * sat, l + (g1 - l) * sat, l + (b1 - l) * sat)


def moody_slate_cinema(r: float, g: float, b: float):
    # Cool slate shadows, muted greens, sculpted warm mids/highlights
    r1 = s_curve(r, 0.42) * 0.97
    g1 = s_curve(g, 0.40) * 0.98
    b1 = s_curve(b, 0.38) * 1.01
    l = 0.2126 * r1 + 0.7152 * g1 + 0.0722 * b1
    shadow = max(0.0, 1.0 - l * 1.8)
    high = max(0.0, l * 1.5 - 0.5)
    r2 = r1 - 0.030 * shadow + 0.035 * high
    g2 = g1 - 0.008 * shadow + 0.012 * high
    b2 = b1 + 0.042 * shadow - 0.025 * high
    l2 = 0.2126 * r2 + 0.7152 * g2 + 0.0722 * b2
    return (l2 + (r2 - l2) * 0.90, l2 + (g2 - l2) * 0.90, l2 + (b2 - l2) * 0.94)


def write_png_rgb(path: Path, width: int, height: int, row_bytes_fn) -> None:
    def chunk(tag: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(tag + data) & 0xFFFFFFFF
        return struct.pack("!I", len(data)) + tag + data + struct.pack("!I", crc)

    raw = bytearray()
    for y in range(height):
        raw.append(0)  # filter type None
        raw.extend(row_bytes_fn(y, width, height))

    ihdr = struct.pack("!IIBBBBB", width, height, 8, 2, 0, 0, 0)
    idat = zlib.compress(bytes(raw), level=6)
    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b"")
    path.write_bytes(png)


def make_backdrop_row(mode: str):
    # Precompute bokeh circles per style
    if mode == "warm_office":
        base_top = (196, 174, 150)
        base_bot = (118, 96, 78)
        glows = [
            (0.18, 0.28, 0.24, (255, 224, 180), 0.36),
            (0.82, 0.22, 0.28, (255, 238, 210), 0.30),
            (0.50, 0.75, 0.36, (165, 132, 102), 0.22),
            (0.28, 0.62, 0.08, (255, 210, 150), 0.16),
            (0.74, 0.56, 0.10, (255, 228, 188), 0.18),
        ]
        accent_panel = (0.04, 0.34, 88, 70, 56, 0.25)
    elif mode == "dark_podcast":
        base_top = (22, 28, 38)
        base_bot = (10, 13, 18)
        glows = [
            (0.20, 0.34, 0.26, (0, 210, 128), 0.18),
            (0.82, 0.28, 0.28, (255, 152, 72), 0.20),
            (0.50, 0.52, 0.40, (48, 66, 92), 0.24),
            (0.14, 0.72, 0.07, (0, 220, 140), 0.14),
            (0.88, 0.68, 0.08, (255, 168, 96), 0.14),
        ]
        accent_panel = (0.62, 0.96, 36, 44, 58, 0.32)
    else:  # soft_daylight_loft
        base_top = (220, 228, 236)
        base_bot = (164, 172, 180)
        glows = [
            (0.26, 0.18, 0.34, (255, 250, 240), 0.48),
            (0.78, 0.32, 0.26, (214, 228, 242), 0.30),
            (0.52, 0.80, 0.38, (186, 174, 158), 0.22),
            (0.16, 0.52, 0.09, (240, 246, 255), 0.20),
        ]
        accent_panel = (0.06, 0.40, 198, 206, 212, 0.20)

    ax0, ax1, ar, ag, ab, a_alpha = accent_panel

    def row_fn(y: int, w: int, h: int) -> bytes:
        v = y / max(1, h - 1)
        br = base_top[0] + (base_bot[0] - base_top[0]) * v
        bg = base_top[1] + (base_bot[1] - base_top[1]) * v
        bb = base_top[2] + (base_bot[2] - base_top[2]) * v
        out = bytearray(w * 3)
        aspect = w / float(h)
        # Subtle acoustic slat modulation
        slat_phase = 0.0
        for x in range(w):
            u = x / max(1, w - 1)
            r, g, b = br, bg, bb
            if ax0 <= u <= ax1:
                slat = 0.5 + 0.5 * math.sin(u * w * 0.22)
                mix = a_alpha * (0.45 + 0.55 * slat)
                r = r * (1.0 - mix) + ar * mix
                g = g * (1.0 - mix) + ag * mix
                b = b * (1.0 - mix) + ab * mix
            for gx, gy, grad, (gr, gg, gb), strength in glows:
                dx = (u - gx) * aspect
                dy = v - gy
                d2 = dx * dx + dy * dy
                g2 = grad * grad
                if d2 < g2 * 3.0:
                    wgt = strength * math.exp(-d2 / (g2 * 0.55))
                    r = r + (gr - r) * wgt
                    g = g + (gg - g) * wgt
                    b = b + (gb - b) * wgt
            # Soft vignette
            vx = (u - 0.5) * 1.6
            vy = (v - 0.5) * 1.6
            vig = 1.0 - 0.16 * min(1.0, vx * vx + vy * vy)
            # Subtle film dithering prevents banding
            dither = (((x * 73 + y * 151) & 15) - 7.5) * 0.08
            idx = x * 3
            out[idx] = int(clamp(r * vig + dither, 0.0, 255.0))
            out[idx + 1] = int(clamp(g * vig + dither, 0.0, 255.0))
            out[idx + 2] = int(clamp(b * vig + dither, 0.0, 255.0))
        return bytes(out)

    return row_fn


def main() -> None:
    root = Path(os.path.expanduser("~/Pictures/Open360Link-Assets"))
    luts_dir = root / "LUTs"
    bgs_dir = root / "Backgrounds"
    luts_dir.mkdir(parents=True, exist_ok=True)
    bgs_dir.mkdir(parents=True, exist_ok=True)

    lut_specs = [
        ("Kodak2383_Warm.cube", "Kodak 2383 Warm", kodak2383_warm),
        ("Fuji400H_Soft.cube", "Fuji 400H Soft", fuji400h_soft),
        ("CrispBroadcast_Rec709.cube", "Crisp Broadcast Rec.709", crisp_broadcast_rec709),
        ("MoodySlate_Cinema.cube", "Moody Slate Cinema", moody_slate_cinema),
    ]
    for fname, title, fn in lut_specs:
        dest = luts_dir / fname
        write_cube_lut(dest, title, 17, fn)
        print(f"Wrote LUT: {dest} ({dest.stat().st_size} bytes)")

    bg_specs = [
        ("Warm_Minimal_Office.png", "warm_office"),
        ("Dark_Podcast_Studio.png", "dark_podcast"),
        ("Soft_Daylight_Loft.png", "soft_daylight_loft"),
    ]
    for fname, mode in bg_specs:
        dest = bgs_dir / fname
        write_png_rgb(dest, 1920, 1080, make_backdrop_row(mode))
        print(f"Wrote backdrop: {dest} ({dest.stat().st_size} bytes)")


if __name__ == "__main__":
    main()
