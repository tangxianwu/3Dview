# SPDX-License-Identifier: AGPL-3.0-only
"""Convert locally saved SolidWorks graphics to SVG sheets or a binary STL."""

import argparse
import json
import os
from pathlib import Path, PureWindowsPath
import re
import struct
import subprocess
from tempfile import TemporaryDirectory
from unicodedata import normalize
from xml.etree import ElementTree

from sldprt.assembly import Assembly, AssemblyError, Composant, _faces, read_assembly, to_stl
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


def part_faces(part: Path, configuration: str, helpers: Path | None = None,
               scratch: Path | None = None) -> list:
    """Read a saved tessellation or rebuild a single saved configuration."""
    try:
        container = open_container(part)
        display = container.get("Contents/DisplayLists")
        features = container.get("swXmlContents/Features")
        if features is None:
            return []
        configs = ElementTree.fromstring(bytes(features.data)).findall(".//{*}swConfiguration")
        active = [item for item in configs if item.get("swMostRecentConfiguration") == "YES"]
        saved = active or configs
        if len(saved) != 1 or configuration != saved[0].get("swName"):
            return []
        if display is not None:
            faces = _faces(display.data, 0, len(display.data))
            if faces:
                return faces
        if len(configs) == 1 and helpers is not None and scratch is not None:
            return tessellate_part(part, helpers, scratch)
    except (ContainerError, OSError, ValueError, ElementTree.ParseError, struct.error):
        return []


def filename_key(name: str) -> str:
    return normalize("NFC", name).casefold()


def tessellate_part(part: Path, helpers: Path, scratch: Path) -> list:
    with TemporaryDirectory(dir=scratch) as directory:
        step = Path(directory) / "part.step"
        stl = step.with_suffix(".stl")
        for arguments in (
            [helpers / "cadmpeg", "convert", part, "-o", step, "--reject-empty"],
            [helpers / "step-to-stl", step, stl],
        ):
            try:
                subprocess.run(arguments, check=True, timeout=40, stdout=subprocess.DEVNULL,
                               stderr=subprocess.DEVNULL)
            except (OSError, subprocess.SubprocessError):
                return []
        data = stl.read_bytes()
        if len(data) < 84 or len(data) != 84 + 50 * struct.unpack_from("<I", data, 80)[0]:
            return []
        # Open CASCADE writes millimetres. OpenSW places part vertices in metres.
        points = [
            tuple(tuple(triangle[i + axis] / 1000 for axis in range(3)) for i in (3, 6, 9))
            for triangle in struct.iter_unpack("<12fH", memoryview(data)[84:])
        ]
        return [points] if points else []


def index_parts(root: Path, names: set[str]) -> dict[str, list[Path]]:
    parts: dict[str, list[Path]] = {}
    for directory, subdirectories, filenames in os.walk(root):
        subdirectories[:] = [name for name in subdirectories if not name.startswith(".")]
        for name in filenames:
            key = filename_key(name)
            if key in names:
                entry = Path(directory) / name
                if not entry.is_symlink() and entry.is_file():
                    parts.setdefault(key, []).append(entry)
    return parts


def choose_reference(name: str, reference_path: str, root: Path,
                     parts: dict[str, list[Path]]) -> Path | None:
    matches = parts.get(filename_key(name), [])
    if len(matches) <= 1:
        return next(iter(matches), None)

    reference = PureWindowsPath(reference_path)
    reference_tail = tuple(filename_key(p) for p in reference.parts if p != reference.anchor)
    def rank(path: Path) -> tuple[int, bool]:
        tail = tuple(filename_key(p) for p in path.relative_to(root).parts)
        length = 0
        for actual, expected in zip(reversed(tail), reversed(reference_tail)):
            if actual != expected:
                break
            length += 1
        return max(1, length), path.parent == root

    best = max(rank(path) for path in matches)
    selected = [path for path in matches if rank(path) == best]
    return selected[0] if len(selected) == 1 else None


def fill_missing_parts(visible: list[Composant], directory: Path,
                       reference_root: Path | None = None, helpers: Path | None = None,
                       scratch: Path | None = None) -> None:
    missing = [component for component in visible if not component.faces]
    names = {filename_key(c.fichier) for c in missing if Path(c.fichier).suffix.lower() == ".sldprt"}
    names.update(filename_key(PureWindowsPath(ref).name) for c in missing for ref in c.parent_references
                 if PureWindowsPath(ref).suffix.lower() == ".sldasm")
    if not names:
        return
    roots = dict.fromkeys(root for root in (reference_root, directory) if root is not None)
    indices = [(root, index_parts(root, names)) for root in roots]

    cache = {}
    for component in missing:
        for root, parts in indices:
            match = choose_reference(component.fichier, component.reference_path, root, parts)
            if match is None:
                continue
            key = (match, component.configuration)
            if key not in cache:
                cache[key] = part_faces(*key, helpers=helpers, scratch=scratch)
            component.faces = cache[key]
            if component.faces:
                break
    fill_from_subassemblies([component for component in missing if not component.faces], indices)


def fill_from_subassemblies(missing: list[Composant],
                            indices: list[tuple[Path, dict[str, list[Path]]]]) -> None:
    donors = {}
    for component in missing:
        if not component.reference_path:
            continue
        names = component.nom.split("/")
        for depth, reference in reversed(list(enumerate(component.parent_references))):
            name = PureWindowsPath(reference).name
            if not name.lower().endswith(".sldasm"):
                continue
            donor_key = ("/".join(names[depth + 1:]), filename_key(component.reference_path),
                         component.configuration)
            for root, parts in indices:
                path = choose_reference(name, reference, root, parts)
                if path is None:
                    continue
                if path not in donors:
                    try:
                        donor = read_assembly(path)
                        donors[path] = {
                            (part.nom, filename_key(part.reference_path), part.configuration): part.faces
                            for part in donor.composants if part.faces and not part.supprime
                        }
                    except (AssemblyError, ContainerError, OSError, ValueError, ElementTree.ParseError, struct.error):
                        donors[path] = {}
                if faces := donors[path].get(donor_key):
                    # Both records use part-local coordinates. Keep the target placement.
                    component.faces = faces
                    break
            if component.faces:
                break


def assembly(source: Path, output: Path, reference_root: Path | None = None,
             helpers: Path | None = None) -> None:
    model = read_assembly(source)
    visible = [item for item in model.composants if not (item.cache or item.supprime)]
    if any(not item.faces for item in visible):
        fill_missing_parts(visible, source.parent, reference_root, helpers, output)
    missing = [item for item in visible if not item.faces]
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
    (output / "missing.txt").write_text(str(len(missing)), encoding="ascii")
    names = sorted({item.fichier or item.nom for item in missing}, key=filename_key)
    (output / "missing-parts.json").write_text(json.dumps(names, ensure_ascii=False), encoding="utf-8")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("format", choices=("drawing", "assembly"))
    parser.add_argument("input", type=Path)
    parser.add_argument("output_directory", type=Path)
    parser.add_argument("--reference-folder", type=Path)
    parser.add_argument("--helpers", type=Path)
    args = parser.parse_args()
    if args.format == "drawing":
        drawing(args.input, args.output_directory)
    else:
        assembly(args.input, args.output_directory, args.reference_folder, args.helpers)


if __name__ == "__main__":
    main()
