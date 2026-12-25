# SPDX-License-Identifier: AGPL-3.0-only
"""Convert locally saved SolidWorks graphics to SVG sheets or a binary STL."""

import argparse
from pathlib import Path
import re
import struct
from unicodedata import normalize
from xml.etree import ElementTree

from sldprt.assembly import Assembly, AssemblyError, _faces, read_assembly, to_stl
from sldprt.container import ContainerError, open_container
from sldprt.drawing import read_drawing, to_svg
from sldprt.properties import sheets as saved_sheet_previews


def drawing(source: Path, output: Path) -> None:
    container = open_container(source)
    sheets = read_drawing(container).feuilles
    previews = {entry["nom"]: entry["png"] for entry in saved_sheet_previews(container)}
    for number, sheet in enumerate(sheets, start=1):
        svg = to_svg(sheet)
        # An empty paper rectangle or a raster-only sheet is not a vector result.
        if re.search(r"<(?:line|polyline|path|circle|polygon|text)\s", svg):
            (output / f"{number}.svg").write_text(svg, encoding="utf-8")
        if preview := previews.get(sheet.nom):
            (output / f"{number}.png").write_bytes(preview)
    (output / "sheet-count.txt").write_text(str(len(sheets)), encoding="ascii")


def part_faces(part: Path, configuration: str) -> list:
    """Use the part's own tessellation only for its saved configuration."""
    try:
        container = open_container(part)
        display = container.get("Contents/DisplayLists")
        features = container.get("swXmlContents/Features")
        if display is None or features is None:
            return []
        configs = ElementTree.fromstring(bytes(features.data)).findall(".//{*}swConfiguration")
        active = [item for item in configs if item.get("swMostRecentConfiguration") == "YES"]
        saved = active or configs
        if len(saved) != 1 or configuration != saved[0].get("swName"):
            return []
        return _faces(display.data, 0, len(display.data))
    except (ContainerError, OSError, ValueError, ElementTree.ParseError, struct.error):
        return []


def filename_key(name: str) -> str:
    return normalize("NFC", name).casefold()


def fill_missing_parts(visible: list, directory: Path) -> None:
    parts = {}
    try:
        siblings = list(directory.iterdir())
    except OSError:
        return
    for entry in siblings:
        if entry.suffix.lower() == ".sldprt" and not entry.is_symlink() and entry.is_file():
            parts.setdefault(filename_key(entry.name), []).append(entry)

    cache = {}
    for component in visible:
        if component.faces:
            continue
        matches = parts.get(filename_key(component.fichier), [])
        if len(matches) == 1:
            key = (matches[0], component.configuration)
            if key not in cache:
                cache[key] = part_faces(*key)
            component.faces = cache[key]


def assembly(source: Path, output: Path) -> None:
    model = read_assembly(source)
    visible = [item for item in model.composants if not (item.cache or item.supprime)]
    if any(not item.faces for item in visible):
        fill_missing_parts(visible, source.parent)
    missing = sum(not item.faces for item in visible)
    triangle_count = sum(len(face) for item in visible for face in item.faces)
    if not triangle_count:
        raise AssemblyError("no visible component has a mesh")

    with (output / "assembly.stl").open("wb") as stl:
        stl.write(b"openSW: SolidWorks display mesh, mm".ljust(80, b" "))
        stl.write(struct.pack("<I", triangle_count))
        for item in visible:
            if item.faces:
                # Drop each component export's header and keep its placed triangles.
                stl.write(memoryview(to_stl(Assembly([item])))[84:])
    (output / "missing.txt").write_text(str(missing), encoding="ascii")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("format", choices=("drawing", "assembly"))
    parser.add_argument("input", type=Path)
    parser.add_argument("output_directory", type=Path)
    args = parser.parse_args()
    convert = drawing if args.format == "drawing" else assembly
    convert(args.input, args.output_directory)


if __name__ == "__main__":
    main()
