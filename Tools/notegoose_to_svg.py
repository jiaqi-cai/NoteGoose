#!/usr/bin/env python3
"""Write transparent ink overlays from a NoteGoose extraction. Python 3.9+."""
import argparse
import hashlib
import math
from pathlib import Path
import tempfile

if __package__:
    from . import notegoose_extract as source_format
else:
    import notegoose_extract as source_format

check = source_format.check
COLORS = {
    "graphite.v1": "rgb(10%,10%,10%)",  # DeviceGray 0.1, approximated in sRGB
    "red.v1": "#d62236", "blue.v1": "#2a4cbc", "green.v1": "#127c46",
    "yellow.v1": "rgb(100%,84%,0%)",
}
KINDS = {"ballpoint.v1", "fountain.v1", "brushPen.v1", "pencil.v1", "highlighter.v1"}
OBJECTS = (("image", "images"), ("shape", "shapes"), ("ink", "strokes"), ("text", "textBoxes"))


def read_page(path, entry):
    data = source_format.bounded(path, source_format.MAX_PAGE)
    check(len(data) == entry["size"] and hashlib.sha256(data).hexdigest() == entry["sha256"],
          "page size or SHA-256 mismatch")
    return source_format.plist(data)


def fields(obj, required, optional=""):
    keys = set(required.split())
    check(isinstance(obj, dict) and keys <= obj.keys(), "missing required fields: " + required)
    check(obj.keys() <= keys.union(optional.split()), "unsupported fields in record: " + required)


def array(items):
    check(isinstance(items, list), "expected an array")
    return items


def number(value):
    check(type(value) in (int, float) and math.isfinite(value), "expected a finite number")
    return float(value)


def fmt(value):
    return repr(float(value)).removesuffix(".0") if value else "0"


def point(obj):
    check(isinstance(obj, dict) and obj.keys() == {"x", "y"}, "invalid point")
    return number(obj["x"]), number(obj["y"])


def page_dimensions(page):
    fields(page, "id mapping",
           "originalMapping retainedCrop assetHash sourceIndex hasSourceAnnotations template bookmarks")
    mapping = page["mapping"]
    fields(mapping, "crop rotation")
    crop, rotation = mapping["crop"], mapping["rotation"]
    fields(crop, "x y width height")
    number(crop["x"])
    number(crop["y"])
    width, height = number(crop["width"]), number(crop["height"])
    check(width > 0 and height > 0, "invalid page size")
    check(type(rotation) is int and rotation in (0, 90, 180, 270), "invalid page rotation")
    return (height, width) if rotation in (90, 270) else (width, height)


def reference(ref):
    fields(ref, "kind id")
    check(ref["kind"] in ("image", "shape", "ink", "text"), "unknown layer kind")
    return ref["kind"], source_format.identity(ref["id"])


def layers(record, version, seen, counts):
    # Mirrors PageContent.objects. Deleted objects can leave slots for undo.
    live = {}
    for kind, name in OBJECTS:
        for obj in array(record[name]):
            check(isinstance(obj, dict) and "id" in obj, "invalid page object")
            uid = source_format.identity(obj["id"])
            check(uid not in seen, "duplicate object UUID")
            seen.add(uid)
            check(version >= 2 or "rotation" not in obj, "rotation requires manifest v2")
            check(version >= 5 or "link" not in obj, "link requires manifest v5")
            if kind in ("shape", "text"):
                source_format.object_color(name, obj, version)
            live[(kind, uid)] = obj
            counts[kind] += 1
    locks = [reference(ref) for ref in array(record.get("lockedRefs", []))]
    locked = set(locks)
    check(not locks or version >= 3, "locking requires manifest v3")
    check(len(locked) == len(locks) and locked <= live.keys(), "invalid layer locks")
    order = [reference(ref) for ref in array(record["layerOrder"])]
    check(len(set(order)) == len(order), "duplicate layer slot")
    ordered = [(ref, live.pop(ref)) for ref in order if ref in live]
    ordered.extend(live.items())
    for index, (ref, obj) in enumerate(ordered):
        if ref[0] == "ink":
            yield index, ref[1], ref in locked, obj


def brush_kind(brush):
    fields(brush, "version width smoothing velocity corner pressureCurve taper aspect angle",
           "kind markerAutoStraight")
    kind, version = brush.get("kind"), brush["version"]
    check(kind is None or isinstance(kind, str) and kind in KINDS, "unsupported brush")
    marker = brush.get("markerAutoStraight")
    check(marker is None or kind == "highlighter.v1" and type(marker) is bool, "invalid marker mode")
    check(type(version) is int and (
        version == 1 or (version == 2 and (kind is None or marker is True))
        or (kind == "fountain.v1" and 2 <= version <= 7)), "unsupported brush version")
    check(0.1 <= number(brush["width"]) <= 40 and 0.1 <= number(brush["aspect"]) <= 1
          and 0.1 <= number(brush["pressureCurve"]) <= 4
          and all(0 <= number(brush[key]) <= 1 for key in ("smoothing", "velocity", "corner", "taper")),
          "invalid brush settings")
    number(brush["angle"])
    return kind


def write_stroke(write, index, uid, locked, stroke, version):
    fields(stroke, "id raw center outline brush",
           "inkColor highlightGlyphs highlightedText fragmentOf additionalContours rotation uniformScale translation link")
    kind = brush_kind(stroke["brush"])
    color = source_format.object_color("strokes", stroke, version)
    fill = color if color.startswith("#") else COLORS[color]
    last = 0.0
    for sample in array(stroke["raw"]):
        check(isinstance(sample, dict) and "point" in sample, "invalid sample")
        point(sample["point"])
        seconds = number(sample.get("seconds"))
        check(seconds >= last and 0 <= number(sample.get("pressure", 0)) <= 1, "invalid time or pressure")
        last = seconds
    for p in array(stroke["center"]):
        point(p)

    scale, angle = number(stroke.get("uniformScale", 1)), number(stroke.get("rotation", 0))
    check(scale > 0, "invalid ink scale")
    tx, ty = point(stroke["translation"]) if "translation" in stroke else (0.0, 0.0)
    cosine, sine = math.cos(angle), math.sin(angle)
    a = 0 if abs(cosine) < 1e-14 else cosine * scale
    b = 0 if abs(sine) < 1e-14 else sine * scale
    matrix = " ".join(map(fmt, (a, b, -b, a, tx, ty)))
    opacity = {"highlighter.v1": "0.36", "pencil.v1": "0.76"}.get(kind, "1")
    blend = ' style="mix-blend-mode:multiply"' if kind == "highlighter.v1" else ""
    write(f'  <path id="ink-{uid}" data-layer-index="{index}" data-locked="{str(locked).lower()}" '
          f'fill="{fill}" fill-opacity="{opacity}" fill-rule="nonzero"{blend} '
          f'transform="matrix({matrix})" d="')
    for ring in [stroke["outline"], *array(stroke.get("additionalContours", []))]:
        check(len(array(ring)) >= 3, "incomplete ink contour")
        for i, vertex in enumerate(ring):
            x, y = point(vertex)
            check(math.isfinite(a*x - b*y + tx) and math.isfinite(b*x + a*y + ty),
                  "ink placement overflow")
            write(("M" if i == 0 else "L") + fmt(x) + " " + fmt(y))
        write("Z")
    write('"/>\n')


def write_page(file, record, page, version, seen, counts):
    fields(record, "page strokes layerOrder shapes images textBoxes", "lockedRefs")
    check(record["page"] == page, "page does not match manifest")
    width, height = map(fmt, page_dimensions(page))
    write = file.write
    write(f'<svg xmlns="http://www.w3.org/2000/svg" width="{width}pt" height="{height}pt" '
          f'viewBox="0 0 {width} {height}" overflow="hidden" data-page-id="{source_format.identity(page["id"])}">\n'
          '  <desc>Ink only. No paper, PDF, text boxes, shapes, images or links.</desc>\n')
    for layer in layers(record, version, seen, counts):
        write_stroke(write, *layer, version)
    write("</svg>\n")


def convert(source, destination):
    """Publish one new directory on success. Return counts, including omitted objects."""
    source, destination = Path(source), Path(destination)
    source_format.directory(source)
    source_format.directory(source / "pages")
    source_format.destination(source, destination)
    manifest = source_format.plist(source_format.bounded(source / "manifest.plist", source_format.MAX_HEADER), working_manifest=True)
    fields(manifest, "version document revision entries",
           "audio tags cues fileWriter readingPosition inkClock pageInkClocks pageStructure")
    fields(manifest["document"], "id title pages", "sourceHash contents coverPageID")
    items, _ = source_format.records(manifest)
    pages = manifest["document"]["pages"]
    seen = {page["id"] for page in pages}
    counts = {"pages": len(pages), "ink": 0, "image": 0, "shape": 0, "text": 0}
    entries = ((entry, path) for entry, path, _ in items if entry["kind"] == "page")
    with tempfile.TemporaryDirectory(prefix=".notegoose-svg-", dir=destination.parent) as tmp:
        stage = Path(tmp) / "output"
        stage.mkdir(mode=0o700)
        for i, (entry, path) in enumerate(entries, 1):
            try:
                record = read_page(source / path, entry)
                with (stage / f"{i:06}.svg").open("x", encoding="ascii", newline="\n") as svg:
                    write_page(svg, record, pages[i-1], manifest["version"], seen, counts)
                del record
            except ValueError as exc:
                raise ValueError(f"page {i}: {exc}") from exc
        source_format.destination(source, destination)
        stage.rename(destination)
    return counts


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("input_dir")
    parser.add_argument("new_svg_dir")
    args = parser.parse_args()
    try:
        counts = convert(args.input_dir, args.new_svg_dir)
    except source_format.ERRORS as exc:
        parser.exit(1, f"SVG conversion failed: {exc}\n")
    print("Ink only. Pages={pages}, strokes={ink}. Excludes paper, PDF, links, audio, "
          "images ({image}), shapes ({shape}) and text boxes ({text}).".format(**counts))


if __name__ == "__main__":
    main()
