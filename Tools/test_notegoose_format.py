"""Run offline with python3 -B -m unittest discover -s Tools -p 'test_notegoose*.py'."""
import copy
import hashlib
import json
from pathlib import Path
import plistlib
import shutil
import sqlite3
import tempfile
import unittest
from contextlib import closing
from xml.etree import ElementTree

if __package__:
    from . import notegoose_extract as ng, notegoose_pack as writer, notegoose_to_svg as svg
else:
    import notegoose_extract as ng
    import notegoose_pack as writer
    import notegoose_to_svg as svg


EXAMPLES = Path(__file__).resolve().parents[1] / "Examples"
STREAM = EXAMPLES / "Sample.ngexport"
WORK = EXAMPLES / "Sample.notegoose"
BACKUP = EXAMPLES / "Sample.ngbackup"


def read(path):
    return json.loads(path.read_text(encoding="utf-8"))


def save(path, value):
    path.write_text(json.dumps(value, ensure_ascii=False), encoding="utf-8")


def split(path, magic):
    data = path.read_bytes()
    start = len(magic)
    size = int.from_bytes(data[start:start+8], "big")
    end = start + 40 + size
    return plistlib.loads(data[start+40:end]), data[end:]


def assemble(magic, value, body):
    raw = plistlib.dumps(value, fmt=plistlib.FMT_BINARY)
    return magic + len(raw).to_bytes(8, "big") + hashlib.sha256(raw).digest() + raw + body


class PortableFormat(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.src = self.root / "extracted"
        self.out = self.root / "new.ngexport"

    def reject(self, data):
        bad = self.root / "bad"
        bad.write_bytes(data)
        with self.assertRaises(ValueError):
            ng.extract(bad, self.src)
        self.assertFalse(self.src.exists())
        self.assertEqual(bad.read_bytes(), data)

    def test_cloud_metadata_stays_in_the_original_working_manifest(self):
        cloud = shutil.copytree(WORK, self.root / "Cloud.notegoose")
        manifest = cloud / "Manifest.ng"
        header = plistlib.loads(manifest.read_bytes()[32:])
        header["inkClock"] = plistlib.dumps([], fmt=plistlib.FMT_BINARY)
        raw = plistlib.dumps(header, fmt=plistlib.FMT_BINARY)
        manifest.write_bytes(hashlib.sha256(raw).digest() + raw)
        ng.extract(cloud, self.src)
        self.assertEqual((self.src / "manifest.plist").read_bytes(), raw)
        self.assertNotIn("inkClock", read(self.src / "manifest.json"))
        writer.pack(self.src, self.out)
        self.assertNotIn("inkClock", split(self.out, ng.EXPORT)[0])
        self.assertGreater(svg.convert(self.src, self.root / "svg")["ink"], 0)

    def test_per_page_clock_objects_are_ignored_by_editable_json_and_packing(self):
        cloud = shutil.copytree(WORK, self.root / "Clocks.notegoose")
        manifest = cloud / "Manifest.ng"
        header = plistlib.loads(manifest.read_bytes()[32:])
        page = header["document"]["pages"][0]["id"]
        clock = plistlib.dumps([], fmt=plistlib.FMT_BINARY)
        sha = hashlib.sha256(clock).hexdigest()
        (cloud / "Objects" / sha).write_bytes(clock)
        header["version"] = 14
        header["pageInkClocks"] = {page: {"sha256": sha, "size": len(clock)}}
        raw = plistlib.dumps(header, fmt=plistlib.FMT_BINARY)
        manifest.write_bytes(hashlib.sha256(raw).digest() + raw)
        ng.extract(cloud, self.src)
        self.assertEqual((self.src / "manifest.plist").read_bytes(), raw)
        self.assertNotIn("pageInkClocks", read(self.src / "manifest.json"))
        writer.pack(self.src, self.out)
        self.assertNotIn("pageInkClocks", split(self.out, ng.EXPORT)[0])

    def test_per_page_clock_references_require_v14_even_with_valid_checksums(self):
        cloud = shutil.copytree(WORK, self.root / "Clocks.notegoose")
        manifest = cloud / "Manifest.ng"
        header = plistlib.loads(manifest.read_bytes()[32:])
        page = header["document"]["pages"][0]["id"]
        clock = plistlib.dumps([], fmt=plistlib.FMT_BINARY)
        sha = hashlib.sha256(clock).hexdigest()
        (cloud / "Objects" / sha).write_bytes(clock)
        for version in (6, 12, 13):
            for refs in ({page: {"sha256": sha, "size": len(clock)}}, {}):
                with self.subTest(version=version, refs=refs):
                    raw = plistlib.dumps(dict(header, version=version, pageInkClocks=refs),
                                         fmt=plistlib.FMT_BINARY)
                    record = hashlib.sha256(raw).digest() + raw
                    manifest.write_bytes(record)
                    with self.assertRaisesRegex(ValueError, "requires manifest v14"):
                        ng.extract(cloud, self.src)
                    self.assertFalse(self.src.exists())
                    self.assertEqual(manifest.read_bytes(), record)

    def test_v16_exports_only_visible_records_and_accepts_the_audio_clock(self):
        cloud = shutil.copytree(WORK, self.root / "Working.notegoose")
        manifest = cloud / "Manifest.ng"
        header = plistlib.loads(manifest.read_bytes()[32:])
        original = list(header["entries"])

        def store(data):
            sha = hashlib.sha256(data).hexdigest()
            (cloud / "Objects" / sha).write_bytes(data)
            return {"sha256": sha, "size": len(data)}

        extra = []
        for kind, data in [("pdf", b"%PDF-deleted page"), ("image", b"\xff\xd8deleted image")]:
            ref = store(data)
            header["entries"].append(dict(ref, kind=kind, key=ref["sha256"]))
            extra.append({"kind": kind, "hash": ref["sha256"]})
        archive = {"format": 1, "document": header["document"]["id"],
                   "tombstones": [{"resources": extra, "recovery": "deleted note"}]}
        header["pageStructure"] = store(plistlib.dumps(archive, fmt=plistlib.FMT_BINARY))
        pages = [page["id"] for page in header["document"]["pages"]]
        header["pageInkClocks"] = {uid: store(uid.encode()) for uid in pages + [ng.AUDIO_CLOCK]}
        header["version"] = 16
        raw = plistlib.dumps(header, fmt=plistlib.FMT_BINARY)
        manifest.write_bytes(hashlib.sha256(raw).digest() + raw)

        ng.extract(cloud, self.src)
        self.assertEqual((self.src / "manifest.plist").read_bytes(), raw)
        view = read(self.src / "manifest.json")
        self.assertEqual(view["entries"], original)
        self.assertFalse(set(ng.SYNC_FIELDS).intersection(view))
        self.assertEqual(svg.convert(self.src, self.root / "svg")["ink"], 1)
        for ref in extra + [{"hash": header["pageStructure"]["sha256"]}]:
            self.assertFalse(any(ref["hash"] in p.name for p in self.src.rglob("*")))
        for mode in (False, True):
            out = self.root / f"visible-{mode}.ngexport"
            writer.pack(self.src, out, from_json=mode)
            packed, body = split(out, ng.EXPORT)
            self.assertFalse(set(ng.SYNC_FIELDS).intersection(packed))
            self.assertEqual([e["key"] for e in packed["entries"]], [e["key"] for e in original])
            self.assertNotIn(b"deleted", body)
            ng.extract(out, self.root / f"checked-{mode}")

    def test_structure_reference_is_bound_to_v16_working_packages_and_verified(self):
        header, body = split(STREAM, ng.EXPORT)
        cloud = shutil.copytree(WORK, self.root / "Working.notegoose")
        data = plistlib.dumps({"format": 1}, fmt=plistlib.FMT_BINARY)
        sha = hashlib.sha256(data).hexdigest()
        ref = {"size": len(data), "sha256": sha}
        self.reject(assemble(ng.EXPORT, dict(header, version=16, pageStructure=ref), body))
        obj = cloud / "Objects" / sha
        obj.write_bytes(data)

        def reject_working(version, reference):
            raw = plistlib.dumps(dict(header, version=version, pageStructure=reference), fmt=plistlib.FMT_BINARY)
            (cloud / "Manifest.ng").write_bytes(hashlib.sha256(raw).digest() + raw)
            with self.assertRaises((ValueError, OSError)):
                ng.extract(cloud, self.src)
            self.assertFalse(self.src.exists())

        reject_working(15, ref)
        for invalid in (dict(ref, size=True), dict(ref, size=ng.MAX_PAGE+1),
                        dict(ref, size=len(data)-1), dict(ref, sha256="../bad")):
            reject_working(16, invalid)
        obj.write_bytes(b"x" * len(data))
        reject_working(16, ref)
        obj.unlink()
        reject_working(16, ref)

    def test_real_swift_exchange_and_working_package(self):
        ng.extract(STREAM, self.src)
        work = self.root / "work"
        ng.extract(WORK, work)
        m = read(self.src / "manifest.json")
        self.assertEqual((m["version"], m["revision"], len(m["entries"])), (6, 6, 5))
        self.assertEqual(m["cues"][0]["time"]["offsetMS"], 125)
        self.assertNotIn("fileWriter", m)
        self.assertIn("fileWriter", read(work / "manifest.json"))
        for i in (1, 2):
            self.assertEqual(read(work / ng.page_path(i).with_suffix(".json")),
                             read(self.src / ng.page_path(i).with_suffix(".json")))
        ink = read(work / "pages/000001.json")["strokes"][0]
        self.assertEqual([len(ink[k]) for k in ("raw", "center", "outline")], [33, 65, 148])
        self.assertEqual(ink["raw"][0]["pressure"], 0.3)
        self.assertEqual(ink["id"], m["cues"][0]["stroke"])
        for i, source in enumerate([self.src, work]):
            out = self.root / f"{i}.ngexport"
            writer.pack(source, out)
            # Working manifests can have different dictionary order. Compare decoded values.
            self.assertEqual(split(out, ng.EXPORT)[0], m)
            if source == self.src:
                self.assertEqual(out.read_bytes(), STREAM.read_bytes())
        counts = svg.convert(work, self.root / "svg")
        self.assertEqual(counts["ink"], 1)
        path, = ElementTree.parse(self.root / "svg/000001.svg").findall("{*}path")
        self.assertEqual(path.get("id"), "ink-" + ink["id"])
        self.assertEqual(path.get("d").count("L"), 147)

    def test_real_backup_matches_pages_and_originals(self):
        ng.extract(BACKUP, self.src)
        single = self.root / "single"
        ng.extract(STREAM, single)
        manifest = read(single / "manifest.json")
        for name, version in [("notes", 32), ("reading", 3)]:
            uri = (self.src / (name + ".sqlite")).as_uri() + "?mode=ro&immutable=1"
            with closing(sqlite3.connect(uri, uri=True)) as db:
                self.assertEqual(db.execute("PRAGMA user_version").fetchone(), (version,))
                self.assertEqual(db.execute("PRAGMA quick_check").fetchone(), ("ok",))
                if name == "notes":
                    rev, meta = db.execute("SELECT revision,metadata FROM docs").fetchone()
                    self.assertEqual((rev, plistlib.loads(meta)), (manifest["revision"], manifest["document"]))
                    payload, = db.execute("SELECT payload FROM strokes").fetchone()
                    self.assertEqual(plistlib.loads(payload), read(single / "pages/000001.json")["strokes"][0])
        for folder, suffix in (("assets", ".pdf"), ("images", ".png"), ("audio", ".wav")):
            original, = (self.src / folder).iterdir()
            file, = (single / folder).iterdir()
            self.assertEqual(file.suffix, suffix)
            self.assertEqual(file.read_bytes(), original.read_bytes())
            self.assertEqual(file.stem, hashlib.sha256(original.read_bytes()).hexdigest())

    def test_author_new_book_with_no_binary_input(self):
        writer.pack(EXAMPLES / "Hello", self.out, from_json=True)
        ng.extract(self.out, self.src)
        page = read(self.src / "pages/000001.json")
        self.assertEqual(page["page"]["template"], "grid.v1")
        self.assertEqual(page["shapes"][0]["kind"], "rectangle")
        self.assertEqual(read(self.src / "manifest.json")["document"]["title"], "Hello NoteGoose")
        self.assertEqual(read(self.src / "manifest.json")["version"], 1)

    def test_custom_colors_require_v13_and_json_writer_canonicalizes_each_field(self):
        ng.extract(STREAM, self.src)
        for number, group, field in ((1, "strokes", "inkColor"), (1, "textBoxes", "inkColor"),
                                     (2, "shapes", "color")):
            with self.subTest(group=group):
                relative = ng.page_path(number).with_suffix(".json")
                page = read(self.src / relative)
                changed = copy.deepcopy(page)
                changed[group][0][field] = "#0aE0f7"
                save(self.src / relative, changed)
                output = self.root / (group + ".ngexport")
                writer.pack(self.src, output, from_json=True)
                self.assertEqual(read(self.src / relative), changed)
                save(self.src / relative, page)
                header, data = split(output, ng.EXPORT)
                self.assertEqual(header["version"], 13)
                extracted = self.root / group
                ng.extract(output, extracted)
                changed[group][0][field] = "#0AE0F7"
                self.assertEqual(read(extracted / relative), changed)
                overlay = self.root / (group + "-svg")
                svg.convert(extracted, overlay)
                path, = ElementTree.parse(overlay / "000001.svg").findall("{*}path")
                self.assertEqual(path.get("fill"), "#0AE0F7" if group == "strokes" else "#2a4cbc")
                rebuilt = self.root / (group + "-rebuilt.ngexport")
                writer.pack(extracted, rebuilt)
                self.assertEqual(rebuilt.read_bytes(), output.read_bytes())
                header["version"] = 12
                downgraded = self.root / "downgraded.ngexport"
                downgraded.write_bytes(assemble(ng.EXPORT, header, data))
                with self.assertRaisesRegex(ValueError, "requires manifest v13"):
                    ng.extract(downgraded, self.root / "invalid")
                self.assertFalse((self.root / "invalid").exists())

    def test_preserve_lowercase_binary_color_but_reject_invalid_or_unversioned_color(self):
        writer.pack(EXAMPLES / "Hello", self.out, from_json=True)
        header, body = split(self.out, ng.EXPORT)
        page = plistlib.loads(body)
        header["version"] = 13

        def stream_for(color):
            page["shapes"][0]["color"] = color
            body = plistlib.dumps(page, fmt=plistlib.FMT_BINARY)
            header["entries"][0].update(size=len(body), sha256=hashlib.sha256(body).hexdigest())
            return assemble(ng.EXPORT, header, body)

        for color in ("#abc", "#bbbbcc80", "red", "#12345Z", 123):
            with self.subTest(color=color):
                self.reject(stream_for(color))
        stream = stream_for("#d62236")
        self.out.write_bytes(stream)
        ng.extract(self.out, self.src)
        rebuilt = self.root / "rebuilt.ngexport"
        writer.pack(self.src, rebuilt)
        self.assertEqual(rebuilt.read_bytes(), stream)
        header["version"] = 12
        (self.src / "manifest.plist").write_bytes(plistlib.dumps(header, fmt=plistlib.FMT_BINARY))
        with self.assertRaisesRegex(ValueError, "requires manifest v13"):
            writer.pack(self.src, self.root / "bad.ngexport")
        self.assertFalse((self.root / "bad.ngexport").exists())

    def test_json_invalid_color_or_unknown_version_cannot_publish(self):
        shutil.copytree(EXAMPLES / "Hello", self.src)
        manifest = read(self.src / "manifest.json")
        page = read(self.src / "pages/000001.json")
        for version, color in ((1, "#11223344"), (13, "#112233\n"), (True, "#112233"),
                               (0, "#112233"), (17, "#112233")):
            with self.subTest(version=version, color=color):
                page["shapes"][0]["color"] = color
                save(self.src / "pages/000001.json", page)
                save(self.src / "manifest.json", {**manifest, "version": version})
                with self.assertRaises(ValueError):
                    writer.pack(self.src, self.out, from_json=True)
                self.assertFalse(self.out.exists())

    def test_rich_exchange_and_minimum_versions(self):
        ng.extract(EXAMPLES / "Rich.ngexport", self.src)
        header = read(self.src / "manifest.json")
        first = read(self.src / "pages/000001.json")
        self.assertEqual(header["version"], 11)
        self.assertEqual(first["textBoxes"][0]["styleRuns"][0]["style"]["rgba"], 0x2A4CBCFF)
        self.assertEqual(first["images"][0]["link"]["page"]["_0"], header["document"]["coverPageID"])
        self.assertEqual(first["page"]["bookmarks"][0]["zoom"], 1.35)
        self.assertEqual(first["lockedRefs"][0]["id"], first["strokes"][0]["id"])
        header["version"] = 10
        save(self.src / "manifest.json", header)
        with self.assertRaisesRegex(ValueError, "v11"):
            writer.pack(self.src, self.out, from_json=True)
        first["textBoxes"][0]["layoutVersion"] = 4
        save(self.src / "pages/000001.json", first)
        header["version"] = 11
        save(self.src / "manifest.json", header)
        with self.assertRaisesRegex(ValueError, "v12"):
            writer.pack(self.src, self.out, from_json=True)
        self.assertFalse(self.out.exists())

    def test_edit_json_without_old_plists(self):
        ng.extract(WORK, self.src)
        for file in self.src.rglob("*.plist"):
            file.unlink()
        page = self.src / "pages/000001.json"
        change = read(page)
        change["textBoxes"][0]["text"] = "新文本"
        save(page, change)
        writer.pack(self.src, self.out, from_json=True)
        dest = self.root / "edited"
        ng.extract(self.out, dest)
        self.assertEqual(read(dest / "pages/000001.json"), change)
        self.assertNotIn("fileWriter", read(dest / "manifest.json"))

    def test_broken_headers_payloads_and_extra_bytes(self):
        for path in (STREAM, BACKUP):
            data = path.read_bytes()
            for index in (0, 14, 27, -1):
                bad = bytearray(data)
                bad[index] ^= 1
                self.reject(bad)
            for bad in (data[:-1], data + b"\0", data[:20]):
                self.reject(bad)

    def test_backup_directory_rules(self):
        header, body = split(BACKUP, ng.BACKUP)
        for key, val in [("kind", "reading"), ("kind", "../../notes"),
                         ("hash", "A"*64), ("size", True), ("size", -1)]:
            changed = copy.deepcopy(header)
            changed[0][key] = val
            self.reject(assemble(ng.BACKUP, changed, body))
        self.reject(assemble(ng.BACKUP, header[1:], body[header[0]["size"]:]))

    def test_manifest_and_references(self):
        baseline, body = split(STREAM, ng.EXPORT)
        for key, val in [("version", 17), ("revision", True), ("revision", -1),
                         ("revision", 2**63 - 1), ("version", 0)]:
            self.reject(assemble(ng.EXPORT, {**baseline, key: val}, body))
        for key, val in [("size", True), ("size", ng.MAX_PAGE+1), ("key", "../bad"), ("kind", "external")]:
            changed = copy.deepcopy(baseline)
            changed["entries"][0][key] = val
            self.reject(assemble(ng.EXPORT, changed, body))
        for mutate in (
            lambda h: h["entries"].reverse(),
            lambda h: h["document"]["pages"][1].update(template="blank.v1"),
            lambda h: h["cues"][0]["time"].update(offsetMS=501),
            lambda h: h["document"].update(sourceHash="a"*64),
            lambda h: h.update(version=1),
        ):
            changed = copy.deepcopy(baseline)
            mutate(changed)
            self.reject(assemble(ng.EXPORT, changed, body))

    def test_unreferenced_files_are_never_copied(self):
        work = self.root / "working"
        shutil.copytree(WORK, work)
        extra = work / "Objects" / ("0"*64)
        extra.write_bytes(b"not part of this revision")
        ng.extract(work, self.src)
        self.assertTrue(extra.exists())
        self.assertFalse(any(extra.name in p.name for p in self.src.rglob("*")))
        writer.pack(self.src, self.out)
        self.assertNotIn(extra.read_bytes(), self.out.read_bytes())

    def test_package_changes_and_missing_or_oversize_objects(self):
        work = self.root / "working"
        shutil.copytree(WORK, work)
        rec = work / "Manifest.ng"
        old = rec.read_bytes()
        rec.write_bytes(old[1:])
        with self.assertRaises(ValueError):
            ng.extract(work, self.src)
        rec.write_bytes(old)
        item = next((work / "Objects").iterdir())
        item.write_bytes(item.read_bytes()+b"x")
        with self.assertRaises(ValueError):
            ng.extract(work, self.src)
        item.unlink()
        with self.assertRaises(OSError):
            ng.extract(work, self.src)
        self.assertFalse(self.src.exists())

    def test_symbolic_links_and_existing_output(self):
        work = self.root / "working"
        shutil.copytree(WORK, work)
        item = next((work / "Objects").iterdir())
        moved = self.root / "elsewhere"
        item.rename(moved)
        try:
            item.symlink_to(moved)
        except OSError:
            self.skipTest("Symbolic links unavailable here")
        with self.assertRaises((OSError, ValueError)):
            ng.extract(work, self.src)
        self.assertFalse(self.src.exists())
        self.assertTrue(moved.is_file())

    def test_never_overwrite_or_publish_partial_results(self):
        ng.extract(STREAM, self.src)
        with self.assertRaises(ValueError):
            ng.extract(BACKUP, self.src)
        self.out.write_bytes(b"pre-existing")
        with self.assertRaises(ValueError):
            writer.pack(self.src, self.out)
        self.assertEqual(self.out.read_bytes(), b"pre-existing")
        self.out.unlink()
        with self.assertRaises(ValueError):
            writer.pack(self.src, self.src / "inside.ngexport")
        next((self.src / "audio").iterdir()).write_bytes(b"bad")
        with self.assertRaises(ValueError):
            writer.pack(self.src, self.out)
        self.assertEqual(list(self.root.iterdir()), [self.src])

    def test_invalid_edit_and_duplicate_json_keys(self):
        shutil.copytree(EXAMPLES / "Hello", self.src)
        file = self.src / "pages/000001.json"
        original = read(file)
        original["page"]["template"] = "blank.v1"
        save(file, original)
        with self.assertRaises(ValueError):
            writer.pack(self.src, self.out, from_json=True)
        file.write_text('{"page":1,"page":2}', encoding="utf-8")
        with self.assertRaises(ValueError):
            writer.pack(self.src, self.out, from_json=True)
        self.assertFalse(self.out.exists())


if __name__ == "__main__":
    unittest.main()
