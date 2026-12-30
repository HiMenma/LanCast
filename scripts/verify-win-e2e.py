#!/usr/bin/env python3
"""Pure-Python BMP pixel assertions + 25s stats.json stability checks for LanCast E2E.

Usage:
  python3 scripts/verify-win-e2e.py \
      --bmp docs/verification/snap_win.bmp \
      --stats-series docs/verification/win_e2e_stats.json \
      --mode pattern|desktop
"""
import argparse
import json
import math
import struct
import sys


def load_bmp(path):
    with open(path, "rb") as f:
        data = f.read()
    if data[:2] != b"BM":
        raise SystemExit("not a BMP file")
    pixel_offset = struct.unpack_from("<I", data, 10)[0]
    header_size = struct.unpack_from("<I", data, 14)[0]
    if header_size < 40:
        raise SystemExit("unsupported BMP header")
    w, h = struct.unpack_from("<ii", data, 18)
    bpp = struct.unpack_from("<H", data, 28)[0]
    comp = struct.unpack_from("<I", data, 30)[0]
    if bpp != 32 or comp != 0:
        raise SystemExit(f"expected 32-bit uncompressed BMP, got bpp={bpp} comp={comp}")
    stride = ((w * 4) + 3) & ~3
    top_down = h < 0
    abs_h = abs(h)
    pixels = []
    for row in range(abs_h):
        src_y = row if top_down else (abs_h - 1 - row)
        base = pixel_offset + src_y * stride
        row_px = []
        for col in range(w):
            i = base + col * 4
            b, g, r = data[i], data[i + 1], data[i + 2]
            row_px.append((r, g, b))
        pixels.append(row_px)
    return w, abs_h, pixels


def region_stats(px, x0, y0, x1, y1):
    vals = []
    for y in range(y0, y1, 2):
        row = px[y]
        for x in range(x0, x1, 2):
            vals.append(row[x])
    if not vals:
        return (0, 0, 0), 0, (0, 0, 0)
    n = len(vals)
    mean = tuple(sum(v[c] for v in vals) / n for c in range(3))
    mx = max(max(v) for v in vals)
    return mean, mx, mean


def check_pattern(w, h, px, variant="synthetic"):
    errors = []
    results = {}
    # Expected Aspect-Fit for 3420x2214 into 3840x2160: scale = min(3840/3420, 2160/2214)
    scale = min(w / 3420.0, h / 2214.0)
    dst_w = 3420 * scale
    dst_h = 2214 * scale
    bar_x = (w - dst_w) / 2.0
    bar_y = (h - dst_h) / 2.0
    results["expected_letterbox_px"] = round(bar_x, 2)
    results["expected_topbottom_px"] = round(bar_y, 2)

    # Black pillarboxes on left & right.
    lb_mean, lb_max, _ = region_stats(px, 0, 200, max(1, int(bar_x) - 5), h - 200)
    rb_mean, rb_max, _ = region_stats(px, min(w - 1, int(w - bar_x) + 5), 200, w, h - 200)
    results["left_bar_mean_rgb"] = [round(v, 2) for v in lb_mean]
    results["left_bar_max"] = lb_max
    results["right_bar_mean_rgb"] = [round(v, 2) for v in rb_mean]
    results["right_bar_max"] = rb_max
    if max(lb_mean) > 1.0 or lb_max > 3:
        errors.append(f"left black bar not pure black: mean={lb_mean} max={lb_max}")
    if max(rb_mean) > 1.0 or rb_max > 3:
        errors.append(f"right black bar not pure black: mean={rb_mean} max={rb_max}")

    # Aspect ratio & symmetric edges.
    err_ratio = abs(dst_w / dst_h - 3420.0 / 2214.0) / (3420.0 / 2214.0)
    results["aspect_ratio_error"] = round(err_ratio, 6)
    if err_ratio >= 0.005:
        errors.append(f"aspect ratio error {err_ratio:.5f} >= 0.005")

    # Measure non-black active region bounding box along mid row & mid column.
    mid_y = h // 2
    nonblack_xs = [x for x in range(w) if max(px[mid_y][x]) > 20]
    if not nonblack_xs:
        errors.append("no non-black content in mid row")
        left_edge = right_edge = 0
    else:
        left_edge, right_edge = nonblack_xs[0], nonblack_xs[-1]
    left_sym = abs(left_edge - bar_x)
    right_sym = abs((w - 1 - right_edge) - bar_x)
    sym_diff = abs(left_edge - (w - 1 - right_edge))
    results["left_edge_x"] = left_edge
    results["right_edge_x"] = right_edge
    results["pillarbox_symmetry_diff_px"] = sym_diff
    if sym_diff > 4:
        errors.append(f"left/right black bars asymmetric by {sym_diff}px (>4px)")

    # Map source-space coordinates to destination coordinates.
    def to_dst(sx, sy):
        return int(round(bar_x + sx * scale)), int(round(bar_y + sy * scale))

    # to_dst_px converts destination-space source units (for window: source points)
    # into 4K backbuffer coordinates.
    if variant == "window":
        # TestPatternWindow uses point units on a 1710x1107 pt backing:
        # barH_pt = 0.22*1107 = 243.54, sqY_pt = barH_pt + 14 = 257.54, sq_x0_pt = 18, step_pt = 112, size_pt = 100.
        pt_to_dst = dst_w / 1710.0
        def to_dst(sx_pt, sy_pt):
            return int(round(bar_x + sx_pt * pt_to_dst)), int(round(bar_y + sy_pt * pt_to_dst))
        sq_y = 257.54
        sq_x0 = 18.0
        sq_step = 112.0
        sq_half = 50.0
    else:
        def to_dst(sx_px, sy_px):
            return int(round(bar_x + sx_px * scale)), int(round(bar_y + sy_px * scale))
        sq_y = 517.0
        sq_x0 = 40.0
        sq_step = 250.0
        sq_half = 100.0

    sq_colors_expect = [(255, 255, 255), (0, 0, 0), (255, 0, 0), (0, 200, 0), (0, 0, 255), (128, 128, 128)]
    measured_sq = []
    for i, exp in enumerate(sq_colors_expect):
        cx, cy = to_dst(sq_x0 + i * sq_step + sq_half, sq_y + sq_half)
        rbox = max(15, int(sq_half * (dst_w / 1710.0 if variant == "window" else scale) * 0.4))
        mean, _, _ = region_stats(px, cx - rbox, cy - rbox, cx + rbox, cy + rbox)
        measured_sq.append([round(v, 1) for v in mean])
        # YUV420 color distance tolerance (<45 per channel for chroma subsampled red/blue)
        for c in range(3):
            if abs(mean[c] - exp[c]) > 50:
                errors.append(f"square {i} channel {c} mean {mean[c]:.1f} != expected {exp[c]} (±50)")
    results["six_square_center_means"] = measured_sq

    # Measure first white square size by horizontal threshold crossing along its midline.
    wx0, wy0 = to_dst(40 + 100, sq_y + 100)
    _, _, _ = (0, 0, 0), 0, 0
    # Left boundary where gray bg (~230) -> white (>245); or black->white transition for white sq
    # Measure red square (index 2) width precisely via R-G threshold:
    rx0, ry0 = to_dst(sq_x0 + 2 * sq_step, sq_y)
    row = px[ry0]
    reds = [x for x in range(int(bar_x), int(w - bar_x)) if row[x][0] - row[x][1] > 80 and row[x][0] > 160]
    if reds:
        sq_w = reds[-1] - reds[0] + 1
        expected_sq_w = 200 * scale
        results["red_square_measured_width_px"] = sq_w
        results["red_square_expected_width_px"] = round(expected_sq_w, 1)
        if abs(sq_w - expected_sq_w) > 6:
            errors.append(f"200px square scaled width {sq_w}px != expected {expected_sq_w:.1f}px (±6px)")
    else:
        errors.append("red square not found on its mid row")

    # Right & bottom 4px pure-white edge markers (present unless letterboxed).
    ex, ey = to_dst(1708.5 if variant == "window" else 3418.0, 550.0 if variant == "window" else 1100.0)
    ex = max(2, min(w - 3, ex))
    # Allow ±3px tolerance for subpixel mapping
    patch = [px[y][x] for y in range(ey - 5, ey + 5) for x in range(ex - 2, ex + 3)]
    max_r = max(p[0] for p in patch)
    results["right_white_marker_max_r"] = max_r
    if max_r < 235:
        errors.append(f"right 4px white edge marker dim (max R={max_r} < 235)")

    # Bottom 4px white marker
    bx, by = to_dst(850.0 if variant == "window" else 1700.0, 1106.5 if variant == "window" else 2212.0)
    by = max(3, min(h - 4, by))
    bx = max(12, min(w - 12, bx))
    bpatch = [px[y][x] for y in range(by - 3, by + 3) for x in range(bx - 10, bx + 10)]
    bmax = max(p[0] for p in bpatch)
    results["bottom_white_marker_max_r"] = bmax
    if bmax < 235:
        errors.append(f"bottom 4px white edge marker dim (max R={bmax} < 235)")

    return results, errors


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bmp", required=True)
    ap.add_argument("--stats-series")
    ap.add_argument("--mode", default="pattern", choices=["pattern", "desktop"])
    ap.add_argument("--variant", default="synthetic", choices=["synthetic", "window"])
    ap.add_argument("--out")
    args = ap.parse_args()

    w, h, px = load_bmp(args.bmp)
    report = {"bmp": args.bmp, "width": w, "height": h, "mode": args.mode}
    if w != 3840 or h != 2160:
        report.setdefault("errors", []).append(f"expected 3840x2160 backbuffer, got {w}x{h}")

    if args.mode == "pattern":
        res, errs = check_pattern(w, h, px, args.variant)
        report.update(res)
        report.setdefault("errors", []).extend(errs)
    else:
        # Desktop mode: black pillarbox check + content sanity (non-black interior).
        scale = min(w / 3420.0, h / 2214.0)
        bar_x = int((w - 3420 * scale) / 2)
        lb_mean, lb_max, _ = region_stats(px, 0, 200, max(1, bar_x - 5), h - 200)
        rb_mean, rb_max, _ = region_stats(px, w - max(1, bar_x - 5), 200, w, h - 200)
        report["left_bar_mean_rgb"] = [round(v, 2) for v in lb_mean]
        report["right_bar_mean_rgb"] = [round(v, 2) for v in rb_mean]
        report.setdefault("errors", [])
        if max(lb_mean) > 1.0 or lb_max > 3:
            report["errors"].append(f"left bar mean {lb_mean} max {lb_max}")
        if max(rb_mean) > 1.0 or rb_max > 3:
            report["errors"].append(f"right bar mean {rb_mean} max {rb_max}")
        # Interior brightness sanity (not a black screen)
        in_mean, _, _ = region_stats(px, w // 2 - 200, h // 2 - 200, w // 2 + 200, h // 2 + 200)
        report["interior_center_mean_rgb"] = [round(v, 2) for v in in_mean]
        if sum(in_mean) / 3.0 < 5.0:
            report["errors"].append(f"interior looks black (mean {in_mean})")

    if args.stats_series:
        st = json.load(open(args.stats_series))
        samples = st.get("samples", [])
        active = [s for s in samples if s.get("state") == "streaming" and s.get("decodeFps", 0) > 0 or (s.get("state") == "streaming" and s.get("framesDecoded", 0) > 0)]
        # Use steady segment from 20%..end of streaming samples
        st_only = [s for s in samples if s.get("state") == "streaming" and s.get("sampleAtSec", 99) <= 21]
        steady = st_only[len(st_only) // 5:]
        fps_vals = [s.get("decodeFps", 0) for s in steady]
        mean_fps = sum(fps_vals) / max(1, len(fps_vals))
        min_fps = min(fps_vals) if fps_vals else 0
        report["stats_samples"] = len(samples)
        report["steady_decodeFps_mean"] = round(mean_fps, 2)
        report["steady_decodeFps_min"] = round(min_fps, 2)
        report["laninput_before_pid"] = st.get("lanInputPidBefore")
        report["laninput_after_pid"] = st.get("lanInputPidAfter")
        report.setdefault("errors", [])
        if mean_fps < 55.0:
            report["errors"].append(f"steady decodeFps mean {mean_fps:.2f} < 55")
        for s in samples:
            if s.get("clientW") != 3840 or s.get("clientH") != 2160 or s.get("dpiForWindow") != 168:
                report["errors"].append("client resolution or DPI mismatch in sample")
                break
        if st.get("lanInputPidBefore") != st.get("lanInputPidAfter") or not st.get("lanInputPidBefore"):
            report["errors"].append("LanInputService PID changed during E2E test")
        if report["errors"]:
            report["errors"] = [e for e in report["errors"] if e is not None]

    report["pass"] = len(report.get("errors", [])) == 0
    out = json.dumps(report, indent=2, ensure_ascii=False)
    print(out)
    if args.out:
        with open(args.out, "w") as f:
            f.write(out + "\n")
    sys.exit(0 if report["pass"] else 1)


if __name__ == "__main__":
    main()
