#!/usr/bin/env python3
"""Compile an extracted snapshot or an editable JSON source tree to a new .ngexport."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import tempfile

if __package__:
    from . import notegoose_extract as ng
else:
    import notegoose_extract as ng


def unique(pairs):
    fields = dict(pairs)
    ng.check(len(fields) == len(pairs), "Duplicate JSON key")
    return fields


def load_json(path, limit):
    raw = ng.bounded(path, limit)
    return json.loads(raw.decode("utf-8"), object_pairs_hook=unique)


def encode(value, limit):
    data = plistlib.dumps(value, fmt=plistlib.FMT_BINARY, sort_keys=False)
    ng.check(len(data) <= limit, "Encoded record too large")
    ng.plist(data)  # Reject nonfinite values, nulls and unsupported property types.
    return data


def compile_json(source, stage):
    # Authoring from plain JSON does not require a prior binary plist.
    header = load_json(source / "manifest.json", 8 * ng.MAX_HEADER)
    ng.check(ng.integer(header["version"], 1, ng.MAX_VERSION), "Unsupported notebook version")
    pages = header["document"]["pages"]
    ng.check(isinstance(pages, list) and pages, "Expected a nonempty page list")
    if "entries" not in header:
        header["entries"] = [{"kind": "page", "key": page["id"]} for page in pages]
    page_entries = [e for e in header["entries"] if e["kind"] == "page"]
    ng.check(len(page_entries) == len(pages), "Page count differs from manifest")
    (stage / "pages").mkdir()
    for n, entry in enumerate(page_entries, 1):
        path = ng.page_path(n)
        page = load_json(source / path.with_suffix(".json"), 8 * ng.MAX_PAGE)
        for group, key in ng.COLOR_FIELDS.items():
            for obj in page[group]:
                color = ng.object_color(group, obj, ng.MAX_VERSION)
                if color.startswith("#"):
                    obj[key] = color
                    header["version"] = max(header["version"], ng.CUSTOM_COLOR_VERSION)
        data = encode(page, ng.MAX_PAGE)
        entry.update(size=len(data), sha256=hashlib.sha256(data).hexdigest())
        (stage / path).write_bytes(data)
    return header


def media(source, path, kind, audio):
    ng.directory(source / path.parent)
    if kind == "image":
        choices = [(source / path).with_suffix(ext) for ext in (".png", ".jpg")]
        found = [file for file in choices if os.path.lexists(file)]
        ng.check(len(found) == 1, "Expected exactly one PNG or JPEG per image hash")
        return found[0]
    if kind == "audio":
        suffix = audio[path.name]
        ng.check(suffix in ng.AUDIO, "Invalid audio extension")
        return (source / path).with_suffix("." + suffix)
    return source / path


def pack(source, target, from_json=False):
    source, target = Path(source), Path(target)
    ng.directory(source)
    ng.directory(source / "pages")
    ng.destination(source, target)
    ng.check(target.suffix.lower() == ".ngexport", "Choose a new .ngexport file")
    with tempfile.TemporaryDirectory(dir=target.parent) as tmp:
        stage = Path(tmp)
        if from_json:
            header = compile_json(source, stage)
        else:
            raw = ng.bounded(source / "manifest.plist", ng.MAX_HEADER)
            header = ng.plist(raw, working_manifest=True)
        items, _ = ng.records(header)
        page_root = stage if from_json else source
        entries = ng.validate_snapshot(
            header, lambda n: ng.plist(ng.bounded(page_root / ng.page_path(n), ng.MAX_PAGE)))
        if len(entries) != len(items):
            header = dict(header, entries=entries)
            items, _ = ng.records(header)
        # Never impersonate the writer of a live working document.
        working_fields = ("fileWriter", "readingPosition", *ng.SYNC_FIELDS)
        if from_json or any(key in header for key in working_fields):
            for key in working_fields:
                header.pop(key, None)
            raw = encode(header, ng.MAX_HEADER)

        audio = {a["resource"]["hash"]: a["resource"]["container"] for a in header.get("audio", [])}
        complete = stage / "book.ngexport"
        with complete.open("xb") as out:
            if os.name == "posix":
                os.fchmod(out.fileno(), 0o600)
            out.write(ng.EXPORT)
            out.write(len(raw).to_bytes(8, "big"))
            out.write(hashlib.sha256(raw).digest())
            out.write(raw)
            for entry, path, sha in items:
                kind = entry["kind"]
                file = page_root / path if kind == "page" else media(source, path, kind, audio)
                with ng.regular(file) as stream:
                    ng.copy_record(stream, out, entry["size"], sha, separate=True)
            out.flush()
            os.fsync(out.fileno())
        # Same volume, no existing destination replaced, even if it appeared mid-build.
        os.link(complete, target)
    return len(header["document"]["pages"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--from-json", action="store_true",
                        help="Read manifest.json and numbered JSON pages. Recompute page sizes and hashes.")
    parser.add_argument("source", type=Path, help="Directory containing the manifest and pages")
    parser.add_argument("output", type=Path, help="New .ngexport outside the source tree")
    args = parser.parse_args()
    try:
        count = pack(args.source, args.output, args.from_json)
        print(f"New exchange file with {count} pages. Check layout and media in a separate library.")
    except ng.ERRORS as error:
        parser.exit(1, f"Assembly failed: {error}\n")


if __name__ == "__main__":
    main()
