#!/usr/bin/env python3
"""Read a committed NoteGoose snapshot without Swift, a network or a running app."""

import argparse
import contextlib
import hashlib
import json
import math
import os
from pathlib import Path
import plistlib
import re
import shutil
import stat
import tempfile

EXPORT = b"NOTEGOOSE\x01"
BACKUP = b"NOTEGOOSELIBRARY\x01"
BLOCK = 1024 * 1024
MAX_HEADER = 16 * BLOCK
MAX_PAGE = 128 * BLOCK
MAX_INT = (1 << 63) - 1
MAX_VERSION = 16
CUSTOM_COLOR_VERSION = 13
AUDIO_CLOCK = "00000000-0000-0000-0000-00000000A0D0"
SYNC_FIELDS = ("inkClock", "pageInkClocks", "pageStructure")
COLOR_FIELDS = {"strokes": "inkColor", "textBoxes": "inkColor", "shapes": "color"}
INK_PRESETS = {"graphite.v1", "red.v1", "blue.v1", "green.v1", "yellow.v1"}
AUDIO = ("wav", "m4a", "aiff", "caf", "mp3", "aac")
SHA = re.compile(r"[0-9a-f]{64}")
UUID = re.compile(r"[0-9A-F]{8}(?:-[0-9A-F]{4}){3}-[0-9A-F]{12}")


def check(ok, message):
    if not ok:
        raise ValueError(message)


def integer(x, low=0, high=MAX_INT):
    return type(x) is int and low <= x <= high


def object_color(group, obj, version):
    """Validate one InkColor and return its canonical spelling without changing the input."""
    key = COLOR_FIELDS[group]
    check(group != "shapes" or key in obj, "missing shape color")
    color = obj.get(key, "graphite.v1")
    check(isinstance(color, str), "unsupported ink color")
    if color in INK_PRESETS:
        return color
    check(re.fullmatch(r"#[0-9A-Fa-f]{6}", color), "unsupported ink color")
    check(version >= CUSTOM_COLOR_VERSION, f"Custom color requires manifest v{CUSTOM_COLOR_VERSION} or later")
    return color.upper()


def digest(x):
    check(isinstance(x, str) and SHA.fullmatch(x), "Expected lower-case SHA-256")
    return x


def identity(x):
    check(isinstance(x, str) and UUID.fullmatch(x), "Expected canonical upper-case UUID")
    return x


def directory(path):
    info = path.lstat()
    check(stat.S_ISDIR(info.st_mode) and not getattr(info, "st_reparse_tag", 0),
          "Expected an ordinary directory, not a link")


@contextlib.contextmanager
def regular(path):
    info = path.lstat()
    check(stat.S_ISREG(info.st_mode) and not getattr(info, "st_reparse_tag", 0),
          "Expected a regular file, not a link")
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    with os.fdopen(os.open(path, flags | getattr(os, "O_BINARY", 0)), "rb") as stream:
        check(os.path.samestat(info, os.fstat(stream.fileno())), "Input file changed")
        yield stream


def bounded(path, limit):
    with regular(path) as stream:
        size = os.fstat(stream.fileno()).st_size
        check(0 < size <= limit, "Invalid input size")
        data = stream.read(size + 1)
        check(len(data) == size, "Input changed size")
        return data


def destination(source, target):
    check(not os.path.lexists(target), "Output already exists, choose a new name")
    check(not target.resolve().is_relative_to(source.resolve()), "Output inside input")
    directory(target.parent)


class UniqueDict(dict):
    def __setitem__(self, key, value):
        check(isinstance(key, str) and key not in self, "Invalid or duplicate plist key")
        super().__setitem__(key, value)


def plist(raw, *, working_manifest=False):
    check(raw.startswith(b"bplist00") and len(raw) >= 40, "Expected a binary property list")
    try:
        value = plistlib.loads(raw, fmt=plistlib.FMT_BINARY, dict_type=UniqueDict)
    except (plistlib.InvalidFileException, OverflowError, IndexError, RecursionError) as exc:
        raise ValueError("Unreadable binary property list") from exc
    # Count the expanded tree, including repeated references. Native records contain
    # no arbitrary objects or dates. Only a working header can carry inkClock bytes.
    budget = max(4096, 32 * len(raw))

    def visit(item, depth):
        nonlocal budget
        budget -= len(item) if isinstance(item, str) else 1
        check(depth <= 64 and budget >= 0, "Oversized or recursive property list")
        if isinstance(item, dict):
            for k, v in item.items():
                visit(k, depth + 1)
                if working_manifest and depth == 0 and k == "inkClock":
                    check(type(v) is bytes and len(v) <= 8 * BLOCK, "Invalid ink clock")
                    continue
                visit(v, depth + 1)
        elif isinstance(item, list):
            for child in item:
                visit(child, depth + 1)
        else:
            check(isinstance(item, (str, int)) or isinstance(item, float) and math.isfinite(item),
                  "Unsupported plist value")
    visit(value, 0)
    return value


def media_path(kind, sha):
    digest(sha)
    if kind == "pdf":
        return Path("assets") / (sha + ".pdf")
    if kind == "image":
        return Path("images") / sha
    if kind == "audio":
        return Path("audio") / sha
    if kind in ("notes", "reading"):
        return Path(kind + ".sqlite")
    raise ValueError("Unknown entry kind")


def page_path(number):
    return Path("pages") / f"{number:06d}.plist"


def metadata_reference(ref):
    check(isinstance(ref, dict) and set(ref) == {"sha256", "size"}, "Invalid metadata reference")
    check(integer(ref["size"], 1, MAX_PAGE), "Invalid metadata size")
    return digest(ref["sha256"])


def records(header, backup=False):
    """Return paths derived from validated kinds, hashes and page numbers only."""
    if backup:
        entries = header
    else:
        check(isinstance(header, dict) and integer(header["version"], 1, MAX_VERSION),
              "Unsupported notebook version")
        check(integer(header["revision"], 0, MAX_INT - 1), "Invalid revision")
        entries = header["entries"]
        doc = header["document"]
        identity(doc["id"])
        check(isinstance(doc["title"], str) and doc["title"].strip(), "Empty title")
        check(isinstance(doc["pages"], list) and doc["pages"], "Missing pages")
        ids = [identity(p["id"]) for p in doc["pages"]]
        check(len(ids) == len(set(ids)), "Duplicate page ID")
        if "pageStructure" in header:
            check(header["version"] >= 16, "Page structure requires manifest v16")
            metadata_reference(header["pageStructure"])
        if "inkClock" in header:
            check(type(header["inkClock"]) is bytes, "Invalid ink clock")
        if "pageInkClocks" in header:
            check(header["version"] >= 14, "Per-page clock metadata requires manifest v14 or later")
            clocks = header["pageInkClocks"]
            check("inkClock" not in header and isinstance(clocks, dict)
                  and clocks.keys() <= set(ids) | {AUDIO_CLOCK}, "Invalid page clocks")
            check(len({metadata_reference(ref) for ref in clocks.values()}) == len(clocks),
                  "Duplicate page clock object")
    check(isinstance(entries, list), "Missing entry list")
    seen = set()
    result = []
    pages = []
    total = 0
    for entry in entries:
        kind = entry["kind"]
        sha = digest(entry["hash" if backup else "sha256"])
        size = entry["size"]
        check(integer(size, 1), "Invalid entry size")
        total += size
        if backup:
            name = media_path(kind, sha)
        elif kind == "page":
            check(size <= MAX_PAGE, "Page exceeds 128 MiB")
            pages.append(identity(entry["key"]))
            name = page_path(len(pages))
        else:
            check(kind in ("pdf", "image", "audio") and entry["key"] == sha, "Bad resource key")
            name = media_path(kind, sha)
        check(name not in seen, "Duplicate record")
        seen.add(name)
        result.append((entry, name, sha))
    if backup:
        check(total <= MAX_INT and {Path("notes.sqlite"), Path("reading.sqlite")} <= seen,
              "Both SQLite stores are required")
    else:
        check(total < 1 << 64 and pages == ids, "Wrong page count, order or UUID")
    return result, total


def validate_snapshot(manifest, read_page):
    """Check page and media relationships. Not an iOS layout or codec validator."""
    doc = manifest["document"]
    version = manifest["version"]

    def requires(condition, since, name):
        check(not condition or version >= since, f"{name} requires manifest v{since} or later")

    requires(manifest.get("cues") or manifest.get("audio"), 6, "Audio")
    requires("tags" in manifest, 7, "Tags")
    requires("contents" in doc or "coverPageID" in doc, 10, "Contents or cover")
    pages = doc["pages"]
    page_ids = {page["id"] for page in pages}
    used_ids = set(page_ids)
    needed = set()
    if "sourceHash" in doc:
        needed.add(("pdf", digest(doc["sourceHash"])))
    for n, page in enumerate(pages, 1):
        requires("originalMapping" in page, 4, "Original mapping")
        requires(page.get("bookmarks"), 8, "Bookmarks")
        requires("retainedCrop" in page, 9, "Retained crop")
        mapping = page["mapping"]
        crop = mapping["crop"]
        check(type(mapping["rotation"]) is int and mapping["rotation"] in (0, 90, 180, 270)
              and all(type(crop[k]) in (int, float) for k in ("x", "y", "width", "height"))
              and crop["width"] > 0 and crop["height"] > 0, f"Bad mapping on page {n}")
        if "sourceIndex" in page:
            check(integer(page["sourceIndex"]), "Bad PDF page index")
            needed.add(("pdf", digest(page.get("assetHash", doc.get("sourceHash")))))
        else:
            check("assetHash" not in page, "Source hash without page index")
        record = read_page(n)
        check(record["page"] == page, f"Page {n} does not match its descriptor")
        for key in ("strokes", "images", "textBoxes", "shapes", "layerOrder"):
            check(isinstance(record[key], list), f"Invalid {key} array on page {n}")
        requires(record.get("lockedRefs"), 3, "Object locks")
        for group in ("strokes", "images", "textBoxes", "shapes"):
            for obj in record[group]:
                requires("rotation" in obj, 2, "Object rotation")
                requires("link" in obj, 5, "Object link")
                if group in COLOR_FIELDS:
                    object_color(group, obj, version)
                uid = identity(obj["id"])
                check(uid not in used_ids, f"Repeated object ID on page {n}")
                used_ids.add(uid)
        for box in record["textBoxes"]:
            requires("styleRuns" in box, 11, "Styled text")
            requires(box["layoutVersion"] == 4, 12, "Natural line layout")
            check(integer(box["layoutVersion"], 1, 4) and isinstance(box["text"], str)
                  and box["text"].strip(), "Invalid text box")
        for image in record["images"]:
            needed.add(("image", digest(image["resource"]["hash"])))
    clips = {}
    for clip in manifest.get("audio", []):
        uid = identity(clip["id"])
        res = clip["resource"]
        check(uid not in clips and res["container"] in AUDIO and integer(res["durationMS"], 1),
              "Invalid recording")
        clips[uid] = res["durationMS"]
        needed.add(("audio", digest(res["hash"])))
    cues = set()
    for cue in manifest.get("cues", []):
        uid = identity(cue["id"])
        time = cue["time"]
        check(uid not in cues and cue["page"] in page_ids and time["clip"] in clips
              and integer(time["offsetMS"], 0, clips[time["clip"]]), "Invalid recording cue")
        cues.add(uid)
    stored = {(e["kind"], e["key"]) for e in manifest["entries"] if e["kind"] != "page"}
    # A v16 working package can retain PDF and image objects for deleted
    # pages. Only media referenced by the visible snapshot may be exported.
    if "pageStructure" in manifest:
        check(needed <= stored and all(kind in ("pdf", "image") for kind, _ in stored - needed),
              "Missing or unreferenced media")
        return [e for e in manifest["entries"] if e["kind"] == "page" or (e["kind"], e["key"]) in needed]
    check(needed == stored, "Missing or unreferenced media")
    return manifest["entries"]


def copy_record(stream, out, size, sha, separate=False):
    remaining = size
    actual = hashlib.sha256()
    while remaining:
        block = stream.read(min(remaining, BLOCK))
        check(block, "Truncated record")
        actual.update(block)
        if out is not None:
            out.write(block)
        remaining -= len(block)
    check(actual.hexdigest() == sha, "Record SHA-256 mismatch")
    if separate:
        check(not stream.read(1), "Trailing bytes in record")


def stream_header(stream):
    prefix = stream.read(len(EXPORT))
    if prefix == EXPORT:
        backup = False
    else:
        check(prefix + stream.read(len(BACKUP) - len(prefix)) == BACKUP,
              "Unknown stream signature or version")
        backup = True
    length = stream.read(8)
    check(len(length) == 8, "Truncated length")
    size = int.from_bytes(length, "big")
    check(0 < size <= MAX_HEADER, "Invalid header size")
    expected = stream.read(32)
    raw = stream.read(size)
    check(len(raw) == size and hashlib.sha256(raw).digest() == expected, "Header SHA-256 mismatch")
    return backup, raw


def package_header(folder):
    directory(folder)
    directory(folder / "Objects")
    rec = bounded(folder / "Manifest.ng", MAX_HEADER + 32)
    check(len(rec) > 32 and hashlib.sha256(rec[32:]).digest() == rec[:32],
          "Manifest SHA-256 mismatch")
    return rec[32:]


def write_json(path, value):
    with path.open("x", encoding="utf-8", newline="\n") as out:
        json.dump(value, out, ensure_ascii=False, allow_nan=False, indent=2)
        out.write("\n")


def unpack(source, stage, stream):
    if stream is None:
        backup, raw = False, package_header(source)
    else:
        backup, raw = stream_header(stream)
    header = plist(raw, working_manifest=stream is None)
    items, total = records(header, backup)
    structured = not backup and "pageStructure" in header
    if structured:
        check(stream is None, "Page structure requires a working package")
        ref = header["pageStructure"]
        with regular(source / "Objects" / ref["sha256"]) as obj:
            copy_record(obj, None, ref["size"], ref["sha256"], separate=True)
    if stream is not None:
        check(os.fstat(stream.fileno()).st_size - stream.tell() == total, "Incorrect payload size")
    check(shutil.disk_usage(stage).free >= total, "Insufficient space even before JSON output")
    stem = "archive" if backup else "manifest"
    (stage / (stem + ".plist")).write_bytes(raw)

    def extract_record(entry, name, sha):
        path = stage / name
        path.parent.mkdir(exist_ok=True)
        with path.open("xb") as out:
            if stream is None:
                with regular(source / "Objects" / sha) as obj:
                    copy_record(obj, out, entry["size"], sha, separate=True)
            else:
                copy_record(stream, out, entry["size"], sha)

    for entry, name, sha in items:
        if not structured or entry["kind"] == "page":
            extract_record(entry, name, sha)
    if stream is not None:
        check(not stream.read(1), "Trailing bytes in stream")
    if backup:
        write_json(stage / "archive.json", header)
        for db in ("notes.sqlite", "reading.sqlite"):
            with (stage / db).open("rb") as f:
                check(f.read(16) == b"SQLite format 3\0", "Invalid SQLite header")
        return "Backup: verified both database headers and all record hashes (SQL not executed)"

    def read_page(n):
        file = stage / page_path(n)
        page = plist(file.read_bytes())
        write_json(file.with_suffix(".json"), page)
        return page

    entries = validate_snapshot(header, read_page)
    if structured:
        visible = {(e["kind"], e["key"]) for e in entries}
        for entry, name, sha in items:
            if entry["kind"] == "page":
                continue
            if (entry["kind"], entry["key"]) in visible:
                extract_record(entry, name, sha)
            else:
                # Verify recovery-only media without writing its bytes to the extraction.
                with regular(source / "Objects" / sha) as obj:
                    copy_record(obj, None, entry["size"], sha, separate=True)
        items, _ = records(dict(header, entries=entries))
    if stream is None:
        check(package_header(source) == raw, "Manifest changed during extraction")
    # Retain the exact working manifest in the plist, never in editable JSON.
    view = {key: value for key, value in header.items() if key not in SYNC_FIELDS}
    view["entries"] = entries
    write_json(stage / "manifest.json", view)
    # Friendly extensions for media. Backup paths above follow the SQLite store layout.
    audio = {a["resource"]["hash"]: a["resource"]["container"] for a in header.get("audio", [])}
    for entry, name, sha in items:
        path = stage / name
        if entry["kind"] == "image":
            with path.open("rb") as image:
                prefix = image.read(8)
            check(prefix == b"\x89PNG\r\n\x1a\n" or prefix.startswith(b"\xff\xd8"),
                  "Expected a PNG or JPEG resource")
            path.rename(path.with_suffix(".png" if prefix[0] == 137 else ".jpg"))
        elif entry["kind"] == "audio":
            path.rename(path.with_suffix("." + audio[sha]))
    return f"Notebook: {len(header['document']['pages'])} pages, {len(items)} verified records"


def extract(source, target):
    source, target = Path(source), Path(target)
    destination(source, target)
    with tempfile.TemporaryDirectory(dir=target.parent) as tmp:
        stage = Path(tmp) / "output"
        stage.mkdir(mode=0o700)
        if source.is_dir():
            result = unpack(source, stage, None)
        else:
            with regular(source) as stream:
                result = unpack(source, stage, stream)
        destination(source, target)
        stage.rename(target)
    return result


ERRORS = (OSError, ValueError, TypeError, KeyError, IndexError, AttributeError,
          RecursionError, OverflowError, plistlib.InvalidFileException)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help=".notegoose directory, .ngexport or .ngbackup")
    parser.add_argument("output", type=Path, help="New directory outside the input")
    args = parser.parse_args()
    try:
        print(extract(args.source, args.output))
    except ERRORS as error:
        parser.exit(1, f"Extraction failed: {error}\n")


if __name__ == "__main__":
    main()
