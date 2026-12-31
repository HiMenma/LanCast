#!/usr/bin/env python3
"""Generate every LanCast icon artifact from the SVG sources in resources/.

Outputs:
  resources/icon.png, resources/icon-dev.png                 (1024x1024 masters)
  mac/LanCast/Assets.xcassets/AppIcon.appiconset/...         (10 macOS slots, 16..1024 px)
  mac/LanCast/Assets.xcassets/TrayIcon.imageset/...          (18/36/54 px template glyph)
  art/app.ico, art/app-dev.ico                               (16/24/32/48/64/128/256)
  art/tray.png, art/tray-dev.png                             (32x32 color tray for MyGo/Windows)
  cmd/lancast-win/assets/tray*.png                           (embedded by the MyGo app)
  cmd/receiver/rsrc_windows_amd64.syso                       (release exe resource)
  build/windows/rsrc_dev_windows_amd64.syso                  (dev exe resource, build-win-dev.sh)

Requires macOS (swift + CoreGraphics SVG rasterizer in scripts/render-svg.swift).
"""
import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
RENDER = os.path.join(ROOT, "scripts", "render-svg.swift")
ICON_SVG = os.path.join(ROOT, "resources", "icon.svg")
ICON_DEV_SVG = os.path.join(ROOT, "resources", "icon-dev.svg")
TRAY_SVG = os.path.join(ROOT, "resources", "tray-icon.svg")
TRAY_COLOR_SVG = os.path.join(ROOT, "resources", "tray-color.svg")
TRAY_COLOR_DEV_SVG = os.path.join(ROOT, "resources", "tray-color-dev.svg")
WINAPP_ASSETS = os.path.join(ROOT, "cmd", "lancast-win", "assets")
XCAssets = os.path.join(ROOT, "mac", "LanCast", "Assets.xcassets")

ICO_SIZES = [16, 24, 32, 48, 64, 128, 256]

APPICON_SLOTS = [
    ("16x16", "1x", 16, "icon_16x16.png"),
    ("16x16", "2x", 32, "icon_16x16@2x.png"),
    ("32x32", "1x", 32, "icon_32x32.png"),
    ("32x32", "2x", 64, "icon_32x32@2x.png"),
    ("128x128", "1x", 128, "icon_128x128.png"),
    ("128x128", "2x", 256, "icon_128x128@2x.png"),
    ("256x256", "1x", 256, "icon_256x256.png"),
    ("256x256", "2x", 512, "icon_256x256@2x.png"),
    ("512x512", "1x", 512, "icon_512x512.png"),
    ("512x512", "2x", 1024, "icon_512x512@2x.png"),
]

TRAY_SLOTS = [(1, 18, "tray_18.png"), (2, 36, "tray_36.png"), (3, 54, "tray_54.png")]

_cache = {}
_tmpdir = None


def render(svg, size, kind):
    """Rasterize svg at size px; kind is 'png' (returns path) or 'raw' (returns bytes)."""
    key = (svg, size, kind)
    if key in _cache:
        return _cache[key]
    base = os.path.splitext(os.path.basename(svg))[0]
    out = os.path.join(_tmpdir, f"{base}_{size}.{kind}")
    if not os.path.exists(out):
        subprocess.run(
            ["swift", RENDER, svg, out, str(size)],
            check=True, stdout=subprocess.DEVNULL,
        )
    val = out if kind == "png" else open(out, "rb").read()
    _cache[key] = val
    return val


def write_png(svg, size, dest):
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    shutil.copyfile(render(svg, size, "png"), dest)


def make_dib(raw, w):
    """32bpp bottom-up DIB + 1bpp AND mask for an ICO image entry."""
    h = w
    hdr = struct.pack("<IiiHHIIiiII", 40, w, h * 2, 1, 32, 0, w * h * 4, 0, 0, 0, 0)
    px = bytearray()
    for y in range(h - 1, -1, -1):
        row = raw[y * w * 4:(y + 1) * w * 4]
        for x in range(w):
            r, g, b, a = row[x * 4:x * 4 + 4]
            px += bytes((b, g, r, a))
    stride = ((w + 31) // 32) * 4
    mask = bytearray()
    for y in range(h - 1, -1, -1):
        bits = bytearray(stride)
        row = raw[y * w * 4:(y + 1) * w * 4]
        for x in range(w):
            if row[x * 4 + 3] < 128:
                bits[x // 8] |= 0x80 >> (x % 8)
        mask += bits
    return hdr + bytes(px) + bytes(mask)


def build_ico(svg, dest):
    entries = []
    for s in ICO_SIZES:
        if s == 256:
            blob = open(render(svg, s, "png"), "rb").read()
        else:
            blob = make_dib(render(svg, s, "raw"), s)
        entries.append((s, blob))
    count = len(entries)
    offset = 6 + 16 * count
    dir_bytes = b""
    blobs = b""
    for s, blob in entries:
        w = 0 if s >= 256 else s
        dir_bytes += struct.pack("<BBBBHHII", w, w, 0, 0, 1, 32, len(blob), offset)
        blobs += blob
        offset += len(blob)
    ico = struct.pack("<HHH", 0, 1, count) + dir_bytes + blobs
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    with open(dest, "wb") as f:
        f.write(ico)
    return len(ico), [(s, len(b)) for s, b in entries]


def write_json(path, obj):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        json.dump(obj, f, indent=2, ensure_ascii=False)
        f.write("\n")


def main():
    global _tmpdir
    for p in (ICON_SVG, ICON_DEV_SVG, TRAY_SVG, TRAY_COLOR_SVG, TRAY_COLOR_DEV_SVG, RENDER):
        if not os.path.exists(p):
            raise SystemExit(f"missing input: {p}")
    _tmpdir = tempfile.mkdtemp(prefix="lancast-icons-")
    try:
        # 1. 1024 masters
        write_png(ICON_SVG, 1024, os.path.join(ROOT, "resources", "icon.png"))
        write_png(ICON_DEV_SVG, 1024, os.path.join(ROOT, "resources", "icon-dev.png"))

        # 2. macOS asset catalog
        write_json(os.path.join(XCAssets, "Contents.json"),
                   {"info": {"author": "xcode", "version": 1}})
        appicon_dir = os.path.join(XCAssets, "AppIcon.appiconset")
        images = []
        for size_name, scale, px, filename in APPICON_SLOTS:
            write_png(ICON_SVG, px, os.path.join(appicon_dir, filename))
            images.append({"filename": filename, "idiom": "mac", "scale": scale, "size": size_name})
        write_json(os.path.join(appicon_dir, "Contents.json"),
                   {"images": images, "info": {"author": "xcode", "version": 1}})

        tray_dir = os.path.join(XCAssets, "TrayIcon.imageset")
        tray_images = []
        for scale, px, filename in TRAY_SLOTS:
            write_png(TRAY_SVG, px, os.path.join(tray_dir, filename))
            tray_images.append({"filename": filename, "idiom": "universal", "scale": f"{scale}x"})
        write_json(os.path.join(tray_dir, "Contents.json"), {
            "images": tray_images,
            "info": {"author": "xcode", "version": 1},
            "properties": {"template-rendering-intent": "template"},
        })

        # 3. Windows ICOs
        app_ico = os.path.join(ROOT, "art", "app.ico")
        dev_ico = os.path.join(ROOT, "art", "app-dev.ico")
        n1, e1 = build_ico(ICON_SVG, app_ico)
        n2, e2 = build_ico(ICON_DEV_SVG, dev_ico)
        print(f"wrote art/app.ico ({n1} bytes): " + " ".join(f"{s}px={b}B" for s, b in e1))
        print(f"wrote art/app-dev.ico ({n2} bytes): " + " ".join(f"{s}px={b}B" for s, b in e2))

        # 3b. Colored tray PNGs for MyGo (Windows notification area, 16 pt @2x)
        for svg, name in ((TRAY_COLOR_SVG, "tray.png"), (TRAY_COLOR_DEV_SVG, "tray-dev.png")):
            write_png(svg, 32, os.path.join(ROOT, "art", name))
            write_png(svg, 32, os.path.join(WINAPP_ASSETS, name))
        print("wrote art/tray.png, art/tray-dev.png (32x32) and cmd/lancast-win/assets/")

        # 4. Windows .syso resources
        syso_py = os.path.join(ROOT, "scripts", "make-win-syso.py")
        rel_syso = os.path.join(ROOT, "cmd", "receiver", "rsrc_windows_amd64.syso")
        dev_syso = os.path.join(ROOT, "build", "windows", "rsrc_dev_windows_amd64.syso")
        os.makedirs(os.path.dirname(dev_syso), exist_ok=True)
        subprocess.run([sys.executable, syso_py, app_ico, rel_syso], check=True)
        subprocess.run([sys.executable, syso_py, dev_ico, dev_syso], check=True)

        print("icons generated:")
        print("  resources/icon.png, resources/icon-dev.png (1024x1024)")
        print("  mac/LanCast/Assets.xcassets/AppIcon.appiconset/ (10 slots, 16..1024 px)")
        print("  mac/LanCast/Assets.xcassets/TrayIcon.imageset/ (18/36/54 px template)")
        print("  art/app.ico, art/app-dev.ico (16/24/32/48/64/128/256)")
        print("  cmd/receiver/rsrc_windows_amd64.syso (release), build/windows/rsrc_dev_windows_amd64.syso (dev)")
    finally:
        shutil.rmtree(_tmpdir, ignore_errors=True)


if __name__ == "__main__":
    main()
