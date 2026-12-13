"""Build sketchybar-app-font-local: the Homebrew sketchybar-app-font plus local glyphs.

Each <name>.svg in this folder becomes the ligature :<name>: in the new font.
An SVG must be a 1000x1000 viewBox, y-down, filled paths only.

The Homebrew font file is left alone, so `brew upgrade` keeps working. The
helpers makefile reruns this when the Homebrew font or an SVG changes.

usage: build.py <base.ttf> <out.ttf>
"""

import sys
from pathlib import Path

from fontTools.pens.cu2quPen import Cu2QuPen
from fontTools.pens.transformPen import TransformPen
from fontTools.pens.ttGlyphPen import TTGlyphPen
from fontTools.svgLib.path import SVGPath
from fontTools.ttLib import TTFont
from fontTools.ttLib.tables import otTables

BASE_FAMILY = "sketchybar-app-font"
LOCAL_FAMILY = "sketchybar-app-font-local"


def draw_svg(svg_path, glyph_set):
    pen = TTGlyphPen(glyph_set)
    # SVG is y-down; font units are y-up with the same 0..1000 box as the upstream icons.
    flipped = TransformPen(Cu2QuPen(pen, max_err=1.0, reverse_direction=True), (1, 0, 0, -1, 0, 1000))
    SVGPath(str(svg_path)).draw(flipped)
    return pen.glyph()


def ligature_subtable(font):
    gsub = font["GSUB"].table
    for record in gsub.FeatureList.FeatureRecord:
        if record.FeatureTag == "liga":
            lookup = gsub.LookupList.Lookup[record.Feature.LookupListIndex[0]]
            return lookup.SubTable[0]
    raise SystemExit("base font has no liga feature")


def main(base, out):
    font = TTFont(base)
    cmap = font.getBestCmap()
    liga = ligature_subtable(font)
    advance = font["hmtx"][":claude:"][0]

    for svg in sorted(Path(__file__).parent.glob("*.svg")):
        name = f":{svg.stem}:"
        if name in font.getGlyphOrder():
            print(f"{name} already in the base font, keeping upstream's")
            continue
        font.setGlyphOrder(font.getGlyphOrder() + [name])
        font["glyf"][name] = draw_svg(svg, font.getGlyphSet())
        font["glyf"][name].recalcBounds(font["glyf"])
        font["hmtx"][name] = (advance, font["glyf"][name].xMin)

        chars = [cmap[ord(c)] for c in name]
        lig = otTables.Ligature()
        lig.Component = chars[1:]
        lig.LigGlyph = name
        liga.ligatures.setdefault(chars[0], []).insert(0, lig)
        print(f"added {name}")

    for record in font["name"].names:
        text = record.toUnicode()
        if BASE_FAMILY in text and LOCAL_FAMILY not in text:
            record.string = text.replace(BASE_FAMILY, LOCAL_FAMILY)

    font.save(out)


if __name__ == "__main__":
    main(*sys.argv[1:])
