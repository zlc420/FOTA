#!/usr/bin/env python3
"""Generate crisp FOTA launcher icons for Android (mipmap PNGs) and Windows (.ico).

Uses only Python standard library (math, os, struct, zlib).
Run from repository root or app/:
    python3 app/tool/gen_icons.py
"""

from __future__ import annotations

import math
import os
import struct
import zlib

ANDROID_SIZES = {
    "mipmap-mdpi": 48,
    "mipmap-hdpi": 72,
    "mipmap-xhdpi": 96,
    "mipmap-xxhdpi": 144,
    "mipmap-xxxhdpi": 192,
}

WINDOWS_SIZES = [16, 32, 48, 256]


def clamp(v: float, lo: float = 0.0, hi: float = 1.0) -> float:
    return lo if v < lo else (hi if v > hi else v)


def smoothstep(edge0: float, edge1: float, x: float) -> float:
    t = clamp((x - edge0) / (edge1 - edge0))
    return t * t * (3.0 - 2.0 * t)


def sd_rounded_box(px: float, py: float, bx: float, by: float, r: float) -> float:
    qx = abs(px) - bx + r
    qy = abs(py) - by + r
    outside = math.hypot(max(qx, 0.0), max(qy, 0.0))
    inside = min(max(qx, qy), 0.0)
    return outside + inside - r


def sd_segment(
    px: float, py: float, ax: float, ay: float, bx: float, by: float
) -> float:
    pax, pay = px - ax, py - ay
    bax, bay = bx - ax, by - ay
    denom = bax * bax + bay * bay
    h = clamp((pax * bax + pay * bay) / denom) if denom > 1e-12 else 0.0
    return math.hypot(pax - bax * h, pay - bay * h)


def blend_over(
    dst: tuple[float, float, float, float], src: tuple[float, float, float, float]
) -> tuple[float, float, float, float]:
    sr, sg, sb, sa = src
    dr, dg, db, da = dst
    out_a = sa + da * (1.0 - sa)
    if out_a <= 1e-6:
        return (0.0, 0.0, 0.0, 0.0)
    out_r = (sr * sa + dr * da * (1.0 - sa)) / out_a
    out_g = (sg * sa + dg * da * (1.0 - sa)) / out_a
    out_b = (sb * sa + db * da * (1.0 - sa)) / out_a
    return (out_r, out_g, out_b, out_a)


def sample_icon(u: float, v: float, px_size: float) -> tuple[float, float, float, float]:
    """Sample RGBA in [0, 1] at normalized coordinates (u, v) in [-1, 1]."""
    aa = max(px_size * 1.15, 0.004)

    # Outer rounded-square squircle
    d_bg = sd_rounded_box(u, v, 0.88, 0.88, 0.42)
    bg_alpha = 1.0 - smoothstep(-aa, aa, d_bg)
    if bg_alpha <= 1e-4:
        return (0.0, 0.0, 0.0, 0.0)

    # Fresh sky-blue (#38BDF8) -> FOTA primary blue (#1677FF) diagonal gradient
    t = clamp((u * 0.48 + v * 0.52 + 0.88) / 1.76)
    r = (0x38 / 255.0) * (1.0 - t) + (0x16 / 255.0) * t
    g = (0xBD / 255.0) * (1.0 - t) + (0x77 / 255.0) * t
    b = (0xF8 / 255.0) * (1.0 - t) + (0xFF / 255.0) * t

    # Soft top-left glass sheen
    sheen_dist = math.hypot(u + 0.45, v + 0.55)
    sheen = (1.0 - smoothstep(0.0, 1.05, sheen_dist)) * 0.22
    r = clamp(r + sheen)
    g = clamp(g + sheen)
    b = clamp(b + sheen)

    color = (r, g, b, bg_alpha)

    # Subtle inner glass ring
    d_ring = abs(d_bg + 0.055) - 0.014
    ring_alpha = (1.0 - smoothstep(-aa, aa, d_ring)) * 0.22 * bg_alpha
    if ring_alpha > 1e-4:
        color = blend_over(color, (1.0, 1.0, 1.0, ring_alpha))

    # Crisp white bidirectional air-transfer arrows (top -> right, bottom -> left)
    stroke = 0.088
    # Top arrow: shaft (-0.42, -0.18) -> (0.38, -0.18), head at (0.38, -0.18)
    d_top = min(
        sd_segment(u, v, -0.40, -0.18, 0.36, -0.18),
        sd_segment(u, v, 0.14, -0.42, 0.38, -0.18),
        sd_segment(u, v, 0.14, 0.06, 0.38, -0.18),
    ) - stroke

    # Bottom arrow: shaft (0.40, 0.20) -> (-0.36, 0.20), head at (-0.38, 0.20)
    d_bot = min(
        sd_segment(u, v, 0.40, 0.20, -0.36, 0.20),
        sd_segment(u, v, -0.14, -0.04, -0.38, 0.20),
        sd_segment(u, v, -0.14, 0.44, -0.38, 0.20),
    ) - stroke

    d_sym = min(d_top, d_bot)

    # Subtle soft drop shadow behind symbol for depth
    d_shadow = min(
        min(
            sd_segment(u, v - 0.04, -0.40, -0.18, 0.36, -0.18),
            sd_segment(u, v - 0.04, 0.14, -0.42, 0.38, -0.18),
            sd_segment(u, v - 0.04, 0.14, 0.06, 0.38, -0.18),
        ),
        min(
            sd_segment(u, v - 0.04, 0.40, 0.20, -0.36, 0.20),
            sd_segment(u, v - 0.04, -0.14, -0.04, -0.38, 0.20),
            sd_segment(u, v - 0.04, -0.14, 0.44, -0.38, 0.20),
        ),
    ) - stroke
    shadow_alpha = (1.0 - smoothstep(-0.04, 0.09, d_shadow)) * 0.18 * bg_alpha
    if shadow_alpha > 1e-4:
        color = blend_over(color, (0.04, 0.20, 0.55, shadow_alpha))

    sym_alpha = (1.0 - smoothstep(-aa, aa, d_sym)) * bg_alpha
    if sym_alpha > 1e-4:
        color = blend_over(color, (1.0, 1.0, 1.0, sym_alpha))

    return color


def render_rgba(size: int) -> bytearray:
    """Render size x size RGBA8 image with 2x2 supersampling."""
    buf = bytearray(size * size * 4)
    px_size = 2.0 / size
    offsets = (-0.25, 0.25)
    idx = 0
    for y in range(size):
        for x in range(size):
            ar = ag = ab = aa = 0.0
            for oy in offsets:
                v = ((y + 0.5 + oy) / size) * 2.0 - 1.0
                for ox in offsets:
                    u = ((x + 0.5 + ox) / size) * 2.0 - 1.0
                    r, g, b, a = sample_icon(u, v, px_size)
                    ar += r * a
                    ag += g * a
                    ab += b * a
                    aa += a
            aa *= 0.25
            if aa > 1e-6:
                r = clamp(ar / (4.0 * aa))
                g = clamp(ag / (4.0 * aa))
                b = clamp(ab / (4.0 * aa))
            else:
                r = g = b = 0.0
            buf[idx] = int(round(r * 255.0))
            buf[idx + 1] = int(round(g * 255.0))
            buf[idx + 2] = int(round(b * 255.0))
            buf[idx + 3] = int(round(clamp(aa) * 255.0))
            idx += 4
    return buf


def encode_png(size: int, rgba: bytearray) -> bytes:
    def chunk(tag: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(tag + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)

    raw = bytearray()
    stride = size * 4
    for y in range(size):
        raw.append(0)  # Filter type 0 (None)
        row_start = y * stride
        raw.extend(rgba[row_start : row_start + stride])

    ihdr = struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0)
    idat = zlib.compress(bytes(raw), level=9)
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", idat)
        + chunk(b"IEND", b"")
    )


def encode_dib_32(size: int, rgba: bytearray) -> bytes:
    """Encode 32-bit BGRA DIB + 1-bit AND mask for Windows ICO compatibility."""
    header = struct.pack(
        "<IIIHHIIIIII",
        40,  # biSize
        size,  # biWidth
        size * 2,  # biHeight (XOR + AND)
        1,  # biPlanes
        32,  # biBitCount
        0,  # biCompression (BI_RGB)
        size * size * 4,  # biSizeImage
        0,
        0,
        0,
        0,
    )
    xor_data = bytearray(size * size * 4)
    dst = 0
    for y in range(size - 1, -1, -1):
        row = y * size * 4
        for x in range(size):
            src = row + x * 4
            xor_data[dst] = rgba[src + 2]  # B
            xor_data[dst + 1] = rgba[src + 1]  # G
            xor_data[dst + 2] = rgba[src]  # R
            xor_data[dst + 3] = rgba[src + 3]  # A
            dst += 4

    and_row_bytes = ((size + 31) // 32) * 4
    and_data = bytes(and_row_bytes * size)
    return header + bytes(xor_data) + and_data


def encode_ico(entries: list[tuple[int, bytes]]) -> bytes:
    count = len(entries)
    out = bytearray(struct.pack("<HHH", 0, 1, count))
    offset = 6 + 16 * count
    for size, payload in entries:
        w = 0 if size >= 256 else size
        h = 0 if size >= 256 else size
        out.extend(
            struct.pack("<BBBBHHII", w, h, 0, 0, 1, 32, len(payload), offset)
        )
        offset += len(payload)
    for _, payload in entries:
        out.extend(payload)
    return bytes(out)


def main() -> None:
    script_dir = os.path.dirname(os.path.abspath(__file__))
    app_dir = os.path.dirname(script_dir)

    for folder, size in ANDROID_SIZES.items():
        rgba = render_rgba(size)
        png = encode_png(size, rgba)
        out_path = os.path.join(
            app_dir, "android", "app", "src", "main", "res", folder, "ic_launcher.png"
        )
        os.makedirs(os.path.dirname(out_path), exist_ok=True)
        with open(out_path, "wb") as f:
            f.write(png)
        print(f"Wrote {out_path} ({size}x{size}, {len(png)} bytes)")

    ico_entries: list[tuple[int, bytes]] = []
    for size in WINDOWS_SIZES:
        rgba = render_rgba(size)
        if size >= 256:
            ico_entries.append((size, encode_png(size, rgba)))
        else:
            ico_entries.append((size, encode_dib_32(size, rgba)))

    ico_bytes = encode_ico(ico_entries)
    ico_path = os.path.join(
        app_dir, "windows", "runner", "resources", "app_icon.ico"
    )
    os.makedirs(os.path.dirname(ico_path), exist_ok=True)
    with open(ico_path, "wb") as f:
        f.write(ico_bytes)
    print(f"Wrote {ico_path} ({WINDOWS_SIZES}, {len(ico_bytes)} bytes)")


if __name__ == "__main__":
    main()
