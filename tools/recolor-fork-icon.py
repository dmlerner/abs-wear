#!/usr/bin/env python3
"""Recolor the abs_wear fork's launcher icons so "ABS Wear bs" doesn't look like the stock app.

The stock ABS Wear icon is the headphones/books art on a cream disc. The fork gets the same art on a
blue disc: every cream pixel (and the antialiased edge around it) is blended toward BLUE by how close
it is to cream. Idempotent: once recolored there is no cream left to change.

Usage: tools/recolor-fork-icon.py   (edits android/app/src/main/res/mipmap-*/ic_launcher*.png)
If upstream icons are ever regenerated (flutter_launcher_icons), run this again.
"""
from pathlib import Path

from PIL import Image

CREAM = (247, 241, 217)
BLUE = (30, 111, 217)  # #1E6FD9
RADIUS = 70.0  # RGB distance from cream at which the blend fades to 0

RES = Path(__file__).resolve().parent.parent / "android/app/src/main/res"


def recolor(path: Path) -> int:
    im = Image.open(path).convert("RGBA")
    px = im.load()
    changed = 0
    for y in range(im.height):
        for x in range(im.width):
            r, g, b, a = px[x, y]
            if a == 0:
                continue
            d = ((r - CREAM[0]) ** 2 + (g - CREAM[1]) ** 2 + (b - CREAM[2]) ** 2) ** 0.5
            w = max(0.0, 1.0 - d / RADIUS)
            if w <= 0:
                continue
            # Keep the pixel's offset from cream (shading/antialiasing), move its base to blue.
            nr, ng, nb = (
                round(min(255, max(0, c + (t - k) * w)))
                for c, t, k in zip((r, g, b), BLUE, CREAM)
            )
            px[x, y] = (nr, ng, nb, a)
            changed += 1
    im.save(path)
    return changed


def main() -> None:
    files = sorted(RES.glob("mipmap-*/ic_launcher*.png"))
    if not files:
        raise SystemExit(f"no launcher icons under {RES}")
    for f in files:
        print(f"{f.relative_to(RES)}: {recolor(f)} px")


if __name__ == "__main__":
    main()
