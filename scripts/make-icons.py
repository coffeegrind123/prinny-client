#!/usr/bin/env python3
"""Render every Prinny logo file from the one vector master.

    python3 scripts/make-icons.py [--site ../prinny.app]

Master: `src-tauri/icons/prinny.svg` (the full character, transparent, white
outline). Everything else is generated from it and committed, so this only
needs re-running when the master changes. Then run `scripts/make-nsis-art.py`,
which builds the installer art from the `icon.png` written here.

Writes:
  prinny-client  src-tauri/icons/  icon.png (512), 32x32, 128x128, 128x128@2x,
                 Square*Logo, StoreLogo, prinny-logo.png, icon.ico, icon.icns
                 src-tauri/gen/android/.../mipmap-*/ic_launcher{,_round,_foreground}.png
                 and the adaptive-icon background colour
  cinny          public/res/svg/prinny{,-unread,-highlight}.svg, public/favicon.ico,
                 public/res/android/android-chrome-*.png, public/res/apple/apple-touch-icon-*.png
  prinny.app     (with --site) assets/prinny.svg, prinny-logo.png, icon-128.png,
                 icon-256.png, favicon.ico. Its /app/ copy comes from cinny's CI deploy.

Needs Pillow and resvg (`pip install resvg_py`, a prebuilt wheel).

Two backgrounds, on purpose:
  * Transparent wherever the platform composes the icon itself (desktop icons,
    favicons, PWA icons, Android legacy launcher).
  * BACKDROP, the yellow of the source artwork, where the platform demands an
    opaque icon: Apple touch icons (iOS fills transparency with black) and the
    Android adaptive-icon background layer.
"""

import argparse
import io
import os
import re
import sys

from PIL import Image

try:
    import resvg_py
except ImportError:
    raise SystemExit("needs resvg: pip install resvg_py")

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ICONS = os.path.join(REPO, "src-tauri", "icons")
MASTER = os.path.join(ICONS, "prinny.svg")
ANDROID_RES = os.path.join(REPO, "src-tauri", "gen", "android", "app", "src", "main", "res")
CINNY = os.path.join(REPO, "cinny")

# The yellow behind the character in the source artwork.
BACKDROP = (252, 221, 1)

# Android launcher: density -> (legacy icon px, adaptive foreground px).
ANDROID = {
    "mdpi": (48, 108),
    "hdpi": (72, 162),
    "xhdpi": (96, 216),
    "xxhdpi": (144, 324),
    "xxxhdpi": (192, 432),
}
# The adaptive foreground is a 108dp canvas of which only the middle 66dp is
# guaranteed visible under every launcher mask (circle, squircle, teardrop).
ADAPTIVE_SAFE = 66 / 108

TAURI_PNGS = {
    "icon.png": 512,
    "32x32.png": 32,
    "128x128.png": 128,
    "128x128@2x.png": 256,
    "Square30x30Logo.png": 30,
    "Square44x44Logo.png": 44,
    "Square71x71Logo.png": 71,
    "Square89x89Logo.png": 89,
    "Square107x107Logo.png": 107,
    "Square142x142Logo.png": 142,
    "Square150x150Logo.png": 150,
    "Square284x284Logo.png": 284,
    "Square310x310Logo.png": 310,
    "StoreLogo.png": 50,
    "prinny-logo.png": 90,
}
ICO_SIZES = [16, 24, 32, 48, 64, 72, 96, 128, 256]
FAVICON_SIZES = [16, 24, 32, 48, 64]
PWA_SIZES = [36, 48, 72, 96, 144, 192, 256, 384, 512]
APPLE_SIZES = [57, 60, 72, 76, 114, 120, 144, 152, 167, 180]

# The unread / highlight favicon dots, unchanged from the old files (96-unit canvas).
DOTS = {
    "prinny-unread.svg": "#1245A8",
    "prinny-highlight.svg": "#9D0F0F",
}


def read_master():
    """The master's drawing and its width and height."""
    svg = open(MASTER, encoding="utf-8").read()
    m = re.search(r'<svg[^>]*viewBox="0 0 ([\d.]+) ([\d.]+)"[^>]*>', svg)
    if not m:
        raise SystemExit(f"{MASTER}: no viewBox")
    body = svg[m.end():svg.rindex("</svg>")]
    return body, float(m.group(1)), float(m.group(2))


def square_svg(body, w, h, size, pad=0.0):
    """The character centred on a square canvas of `size` units, `pad` (a
    fraction of the side) left clear on every edge."""
    inner = size * (1 - 2 * pad)
    scale = inner / max(w, h)
    dx = (size - w * scale) / 2
    dy = (size - h * scale) / 2
    return (
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {size:g} {size:g}" '
        f'width="{size:g}" height="{size:g}">'
        f'<g transform="translate({dx:.3f} {dy:.3f}) scale({scale:.6f})">{body}</g>'
    )


def render(svg_text, px):
    data = resvg_py.svg_to_bytes(svg_string=svg_text, width=px, height=px)
    return Image.open(io.BytesIO(bytes(data))).convert("RGBA")


def on_backdrop(im):
    base = Image.new("RGBA", im.size, BACKDROP + (255,))
    base.alpha_composite(im)
    return base.convert("RGB")


def save(im, path, **kw):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    im.save(path, **kw)
    print(f"  {os.path.relpath(path, os.path.dirname(REPO))}  {im.size[0]}x{im.size[1]}")


def write_tauri(icon_svg):
    print("Tauri icons:")
    for name, px in TAURI_PNGS.items():
        save(render(icon_svg + "</svg>", px), os.path.join(ICONS, name))

    big = render(icon_svg + "</svg>", 256)
    save(big, os.path.join(ICONS, "icon.ico"), sizes=[(s, s) for s in ICO_SIZES])

    # Pillow writes every ICNS size it can derive from a 1024px source.
    save(render(icon_svg + "</svg>", 1024), os.path.join(ICONS, "icon.icns"))


def write_android(body, w, h):
    print("Android launcher:")
    legacy = square_svg(body, w, h, 108, pad=0.04) + "</svg>"
    adaptive = square_svg(body, w, h, 108, pad=(1 - ADAPTIVE_SAFE) / 2) + "</svg>"
    for density, (icon_px, fg_px) in ANDROID.items():
        folder = os.path.join(ANDROID_RES, f"mipmap-{density}")
        legacy_im = render(legacy, icon_px)
        save(legacy_im, os.path.join(folder, "ic_launcher.png"))
        save(legacy_im, os.path.join(folder, "ic_launcher_round.png"))
        save(render(adaptive, fg_px), os.path.join(folder, "ic_launcher_foreground.png"))

    colors = os.path.join(ANDROID_RES, "values", "colors.xml")
    xml = open(colors, encoding="utf-8").read()
    hexa = "#FF%02X%02X%02X" % BACKDROP
    new = re.sub(
        r'(<color name="ic_launcher_background">)[^<]*(</color>)', rf"\g<1>{hexa}\g<2>", xml
    )
    if new == xml and hexa not in xml:
        raise SystemExit(f"{colors}: no ic_launcher_background colour to set")
    open(colors, "w", encoding="utf-8").write(new)
    print(f"  ic_launcher_background = {hexa}")


def write_cinny(body, w, h):
    print("cinny:")
    icon96 = square_svg(body, w, h, 96)
    svgdir = os.path.join(CINNY, "public", "res", "svg")
    with open(os.path.join(svgdir, "prinny.svg"), "w", encoding="utf-8") as fh:
        fh.write(icon96 + "</svg>\n")
    print("  cinny/public/res/svg/prinny.svg")
    for name, fill in DOTS.items():
        dots = f'<circle cx="70" cy="70" r="26" fill="#FFFFFF"/><circle cx="70" cy="70" r="21" fill="{fill}"/>'
        with open(os.path.join(svgdir, name), "w", encoding="utf-8") as fh:
            fh.write(icon96 + dots + "</svg>\n")
        print(f"  cinny/public/res/svg/{name}")

    icon = square_svg(body, w, h, 512) + "</svg>"
    save(render(icon, 256), os.path.join(CINNY, "public", "favicon.ico"),
         sizes=[(s, s) for s in FAVICON_SIZES])
    for px in PWA_SIZES:
        save(render(icon, px), os.path.join(CINNY, "public", "res", "android", f"android-chrome-{px}x{px}.png"))
    padded = square_svg(body, w, h, 512, pad=0.08) + "</svg>"
    for px in APPLE_SIZES:
        save(on_backdrop(render(padded, px)),
             os.path.join(CINNY, "public", "res", "apple", f"apple-touch-icon-{px}x{px}.png"))


def write_site(site, body, w, h):
    print("prinny.app:")
    assets = os.path.join(site, "assets")
    with open(MASTER, encoding="utf-8") as src, open(os.path.join(assets, "prinny.svg"), "w", encoding="utf-8") as dst:
        dst.write(src.read())
    print("  prinny.app/assets/prinny.svg")
    icon = square_svg(body, w, h, 512) + "</svg>"
    for name, px in {"icon-128.png": 128, "icon-256.png": 256, "prinny-logo.png": 128}.items():
        save(render(icon, px), os.path.join(assets, name))
    save(render(icon, 256), os.path.join(assets, "favicon.ico"), sizes=[(s, s) for s in FAVICON_SIZES])


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--site", help="path to a prinny.app checkout to update too")
    args = parser.parse_args()

    body, w, h = read_master()
    write_tauri(square_svg(body, w, h, 512))
    write_android(body, w, h)
    write_cinny(body, w, h)
    if args.site:
        write_site(args.site, body, w, h)


if __name__ == "__main__":
    sys.exit(main())
