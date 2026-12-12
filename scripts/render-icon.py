"""Compile the vector source into opaque iOS and watchOS app icons (resvg-py and pypng)."""
from pathlib import Path

import png
import resvg_py

root = Path(__file__).resolve().parents[1]
for target in ("iOS", "watchOS"):
    source = "WristCards-Watch.svg" if target == "watchOS" else "WristCards.svg"
    svg = (root / "docs" / source).read_text(encoding="utf8")
    raw = resvg_py.svg_to_bytes(svg_string=svg)
    width, height, rows, info = png.Reader(bytes=raw).asRGBA8()
    assert (width, height) == (1024, 1024)
    pixels = []
    for row in rows:
        assert min(row[3::4]) == 255
        pixels.append(bytes(v for i, v in enumerate(row) if i % 4 != 3))
    folder = root / "apps" / target / "Assets.xcassets" / "AppIcon.appiconset"
    with (folder / "WristCards.png").open("wb") as out:
        png.Writer(width, height, greyscale=False, alpha=False).write(out, pixels)

    if target == "watchOS":
        svg = svg.replace("</defs>", """
          <clipPath id="screen"><circle cx="512" cy="512" r="512"/></clipPath>
        </defs><g clip-path="url(#screen)">""").replace("</svg>", "</g></svg>")
    (root / "docs" / ("Watch-preview.png" if target == "watchOS" else "iPhone-preview.png")).write_bytes(
        resvg_py.svg_to_bytes(svg_string=svg, width=160, height=160))
