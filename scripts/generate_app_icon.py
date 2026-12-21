#!/usr/bin/env python3
"""Regenerates the Skydeck app icon assets from the editable SVG.

    scripts/generate_app_icon.py

Outputs:
    Resources/Skydeck.icns                       macOS app icon
    Resources/AppIcon/Skydeck.ico                Windows icon (for a future build)
    Resources/AppIcon/Skydeck-AppIcon-1024.png   branding / GitHub asset
    Resources/AppIcon/preview.png                size preview sheet

Requires Google Chrome (headless SVG rendering), Pillow and Xcode's iconutil.
The SVG is the single source of truth; edit it, then rerun this script.
"""

import os
import shutil
import subprocess
import tempfile

from PIL import Image, ImageDraw

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SVG = os.path.join(ROOT, "Resources", "AppIcon", "Skydeck-AppIcon.svg")
ASSET_DIR = os.path.join(ROOT, "Resources", "AppIcon")
CHROME = os.environ.get(
    "CHROME", "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
)


def render_1024() -> Image.Image:
    if not os.path.exists(CHROME):
        raise SystemExit(f"Chrome not found at {CHROME}; set CHROME=/path/to/chrome")
    with tempfile.TemporaryDirectory() as tmp:
        output = os.path.join(tmp, "icon.png")
        profile = os.path.join(tmp, "chrome-profile")
        subprocess.run(
            [
                CHROME,
                "--headless=new",
                "--disable-gpu",
                "--hide-scrollbars",
                "--no-first-run",
                f"--user-data-dir={profile}",
                f"--screenshot={output}",
                "--window-size=1024,1024",
                "--default-background-color=00000000",
                f"file://{SVG}",
            ],
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        image = Image.open(output).convert("RGBA")
        image.load()
        return image


def main() -> None:
    base = render_1024()
    if base.size != (1024, 1024):
        raise SystemExit(f"unexpected render size {base.size}")

    os.makedirs(ASSET_DIR, exist_ok=True)

    # macOS .icns
    iconset = os.path.join(ASSET_DIR, "Skydeck.iconset")
    shutil.rmtree(iconset, ignore_errors=True)
    os.makedirs(iconset)
    for size in (16, 32, 128, 256, 512):
        for scale in (1, 2):
            pixels = size * scale
            name = f"icon_{size}x{size}" + ("@2x" if scale == 2 else "") + ".png"
            base.resize((pixels, pixels), Image.LANCZOS).save(os.path.join(iconset, name))
    subprocess.run(
        ["iconutil", "-c", "icns", iconset, "-o", os.path.join(ROOT, "Resources", "Skydeck.icns")],
        check=True,
    )
    shutil.rmtree(iconset, ignore_errors=True)

    # Windows .ico (multi-resolution)
    base.save(
        os.path.join(ASSET_DIR, "Skydeck.ico"),
        sizes=[(16, 16), (32, 32), (48, 48), (64, 64), (128, 128), (256, 256)],
    )

    # Branding asset
    base.save(os.path.join(ASSET_DIR, "Skydeck-AppIcon-1024.png"))

    # Preview sheet: the icon at real sizes on a neutral background.
    sizes = [512, 256, 128, 64, 32, 16]
    margin, gap, height = 24, 24, 560
    width = margin * 2 + sum(sizes) + gap * (len(sizes) - 1)
    sheet = Image.new("RGBA", (width, height), (22, 24, 29, 255))
    draw = ImageDraw.Draw(sheet)
    x = margin
    for size in sizes:
        icon = base.resize((size, size), Image.LANCZOS)
        y = margin + (512 - size) // 2
        sheet.alpha_composite(icon, (x, y))
        draw.text((x, height - 20), f"{size}px", fill=(160, 168, 180, 255))
        x += size + gap
    sheet.save(os.path.join(ASSET_DIR, "preview.png"))

    print("icon assets regenerated:")
    for path in (
        os.path.join(ROOT, "Resources", "Skydeck.icns"),
        os.path.join(ASSET_DIR, "Skydeck.ico"),
        os.path.join(ASSET_DIR, "Skydeck-AppIcon-1024.png"),
        os.path.join(ASSET_DIR, "preview.png"),
    ):
        print(f"  {os.path.relpath(path, ROOT)} ({os.path.getsize(path)} bytes)")


if __name__ == "__main__":
    main()
