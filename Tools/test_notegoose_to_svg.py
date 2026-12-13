"""Run with python3 -B Tools/test_notegoose_to_svg.py."""
import hashlib
import math
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile
import unittest
from uuid import uuid4
from xml.etree import ElementTree as ET

if __package__:
    from . import notegoose_to_svg as svg
else:
    import notegoose_to_svg as svg


def uid():
    return str(uuid4()).upper()


def page(rotation=0):
    mapping = dict(rotation=rotation, crop=dict(x=-9, y=43, width=300, height=400))
    return dict(page=dict(id=uid(), mapping=mapping), layerOrder=[], strokes=[], images=[], shapes=[], textBoxes=[])


def stroke(**changes):
    brush = dict(version=2, width=3, smoothing=0.45, velocity=0.15, corner=0.9,
                 pressureCurve=0.75, taper=0.4, aspect=0.8, angle=-0.35)
    record = dict(id=uid(), brush=brush, raw=[dict(point=dict(x=99, y=98), seconds=0, pressure=0.5)],
                  center=[dict(x=99, y=98)], outline=[dict(x=1, y=2), dict(x=8, y=2), dict(x=1, y=8)])
    record.update(changes)
    return record


class InkSVGTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.src = self.root / "extracted"
        self.out = self.root / "new"
        self.pages = self.src / "pages"
        self.pages.mkdir(parents=True)

    def save(self, *records, version=12):
        entries = []
        for i, record in enumerate(records, 1):
            data = plistlib.dumps(record, fmt=plistlib.FMT_BINARY)
            (self.pages / f"{i:06}.plist").write_bytes(data)
            entries.append(dict(kind="page", key=record["page"]["id"], size=len(data),
                                sha256=hashlib.sha256(data).hexdigest()))
        manifest = dict(version=version, revision=5, entries=entries,
                        document=dict(id=uid(), pages=[record["page"] for record in records],
                                      title='../../sensitive<script>alert("file")</script>'))
        self.manifest(manifest)
        return manifest

    def manifest(self, value):
        (self.src / "manifest.plist").write_bytes(plistlib.dumps(value, fmt=plistlib.FMT_BINARY))

    def rejected(self):
        with self.assertRaises((ValueError, OSError)):
            svg.convert(self.src, self.out)
        self.assertFalse(self.out.exists())
        self.assertFalse(list(self.root.glob(".notegoose-svg-*")))

    def test_rotated_page_matrix_and_erasure_hole(self):
        p = page(90)
        hole = [dict(x=2, y=3), dict(x=2, y=4), dict(x=3, y=3)]
        p["strokes"] = [stroke(rotation=math.pi/2, uniformScale=2, translation=dict(x=31, y=22),
                               inkColor="red.v1", additionalContours=[hole], fragmentOf=uid())]
        self.save(p, page())
        counts = svg.convert(self.src, self.out)
        self.assertEqual(counts["pages"], 2)
        self.assertEqual(counts["ink"], 1)
        root = ET.parse(self.out / "000001.svg").getroot()
        self.assertEqual(root.get("viewBox"), "0 0 400 300")
        self.assertEqual((root.get("width"), root.get("height")), ("400pt", "300pt"))
        self.assertEqual(root.get("overflow"), "hidden")
        path, = root.findall("{*}path")
        self.assertEqual(path.get("transform"), "matrix(0 2 -2 0 31 22)")
        self.assertEqual(path.get("d"), "M1 2L8 2L1 8ZM2 3L2 4L3 3Z")
        self.assertEqual(path.get("fill"), "#d62236")
        self.assertEqual(path.get("fill-rule"), "nonzero")
        self.assertEqual(ET.parse(self.out / "000002.svg").findall("{*}path"), [])

    def test_swift_samples_match_point_for_point(self):
        examples = Path(__file__).resolve().parents[1] / "Examples"
        results = []
        for kind in ("ngexport", "notegoose"):
            extracted = self.root / kind
            output = self.root / (kind + "-ink")
            svg.source_format.extract(examples / ("Sample." + kind), extracted)
            self.assertEqual(svg.convert(extracted, output),
                             dict(pages=2, ink=1, image=1, shape=1, text=1))
            paths = sorted(output.glob("*.svg"))
            results.append([path.read_bytes() for path in paths])
            self.assertEqual(len(paths), 2)
            self.assertFalse(ET.parse(paths[1]).findall("{*}path"))
            page = ET.parse(paths[0]).getroot()
            self.assertEqual(page.get("viewBox"), "0 0 420 540")
            path, = page.findall("{*}path")
            stroke_record = plistlib.loads((extracted / "pages" / "000001.plist").read_bytes())["strokes"][0]
            self.assertEqual(path.get("id"), "ink-" + stroke_record["id"])
            self.assertEqual(path.get("fill"), "#2a4cbc")
            values = [float(v) for v in re.split("[MLZ ]", path.get("d")) if v]
            a, b, c, d, tx, ty = map(float, path.get("transform")[7:-1].split())
            angle = stroke_record["rotation"]
            offset = stroke_record["translation"]
            self.assertEqual(len(values), 2 * len(stroke_record["outline"]))
            for i, vertex in enumerate(stroke_record["outline"]):
                x, y = values[2*i:2*i+2]
                local = complex(vertex["x"], vertex["y"])
                expected = local * complex(math.cos(angle), math.sin(angle)) + complex(offset["x"], offset["y"])
                self.assertAlmostEqual(a*x + c*y + tx, expected.real, places=11)
                self.assertAlmostEqual(b*x + d*y + ty, expected.imag, places=11)
        self.assertEqual(*results)

    def test_layer_slots_locks_palette_and_highlight(self):
        p = page(270)
        pencil, ink, marker, green = (stroke(inkColor="blue.v1"), stroke(),
                                      stroke(inkColor="yellow.v1"), stroke(inkColor="green.v1"))
        pencil["brush"].update(kind="pencil.v1", version=1)
        marker["brush"].update(kind="highlighter.v1", markerAutoStraight=True)
        green["brush"].update(kind="fountain.v1", version=7)
        p.update(strokes=[pencil, ink, marker, green], images=[dict(id=uid())], textBoxes=[dict(id=uid())])
        p["layerOrder"] = [dict(kind="ink", id=marker["id"]), dict(kind="ink", id=uid()),
                           dict(kind="text", id=p["textBoxes"][0]["id"]), dict(kind="ink", id=ink["id"])]
        p["lockedRefs"] = p["layerOrder"][:1]
        self.save(p)
        counts = svg.convert(self.src, self.out)
        self.assertEqual((counts["image"], counts["text"]), (1, 1))
        paths = ET.parse(self.out / "000001.svg").findall("{*}path")
        self.assertEqual([path.get("id") for path in paths],
                         ["ink-" + obj["id"] for obj in (marker, ink, pencil, green)])
        self.assertEqual([path.get("data-layer-index") for path in paths], ["0", "2", "4", "5"])
        self.assertEqual([path.get("fill") for path in paths],
                         ["rgb(100%,84%,0%)", "rgb(10%,10%,10%)", "#2a4cbc", "#127c46"])
        self.assertEqual([path.get("fill-opacity") for path in paths], ["0.36", "1", "0.76", "1"])
        self.assertEqual(paths[0].get("data-locked"), "true")
        self.assertEqual(paths[0].get("style"), "mix-blend-mode:multiply")
        self.assertIsNone(paths[2].get("style"))

    def test_custom_srgb_and_presets_keep_brush_opacity(self):
        p = page()
        colors = ["#07eFa0", "#07efa0", "#07EFA0", "#000000", "#ffffff",
                  "graphite.v1", "red.v1", "blue.v1", "green.v1", "yellow.v1"]
        p["strokes"] = [stroke(inkColor=c) for c in colors]
        p["strokes"][0]["brush"].update(kind="highlighter.v1", version=1)
        p["strokes"][1]["brush"].update(kind="pencil.v1", version=1)
        p["shapes"] = [dict(id=uid(), color="#ace012")]
        p["textBoxes"] = [dict(id=uid(), inkColor="#FEDCBA")]
        self.save(p, version=13)
        counts = svg.convert(self.src, self.out)
        self.assertEqual((counts["shape"], counts["text"]), (1, 1))
        paths = ET.parse(self.out / "000001.svg").findall("{*}path")
        self.assertEqual([path.get("fill") for path in paths],
                         ["#07EFA0", "#07EFA0", "#07EFA0", "#000000", "#FFFFFF",
                          "rgb(10%,10%,10%)", "#d62236", "#2a4cbc", "#127c46", "rgb(100%,84%,0%)"])
        self.assertEqual([path.get("fill-opacity") for path in paths[:3]], ["0.36", "0.76", "1"])
        self.assertEqual(paths[0].get("style"), "mix-blend-mode:multiply")
        self.assertIsNone(paths[1].get("style"))

    def test_invalid_color_on_any_object_rejects_all_pages(self):
        for group, key in (("strokes", "inkColor"), ("shapes", "color"), ("textBoxes", "inkColor")):
            colors = ("#abc", "#12345600", "#12345G", "#１２３４５６", "#123456\n", " #abcdef",
                      "ABCDEF", "RED.V1", '#abcdef" onload="x', 0xAABBCC, ["#abcdef"])
            for index, color in enumerate(colors):
                with self.subTest(group=group, color=color):
                    destination = self.root / f"{group}-{index}"
                    p = page()
                    obj = stroke() if group == "strokes" else dict(id=uid())
                    obj[key] = color
                    p[group] = [obj]
                    self.save(page(), p, version=13)
                    with self.assertRaisesRegex(ValueError, "page 2: unsupported ink color"):
                        svg.convert(self.src, destination)
                    self.assertFalse(destination.exists())
                    self.assertFalse(list(self.root.glob(".notegoose-svg-*")))

    def test_custom_color_requires_v13_even_if_object_is_omitted(self):
        for group, key in (("strokes", "inkColor"), ("shapes", "color"), ("textBoxes", "inkColor")):
            with self.subTest(group=group):
                p = page()
                obj = stroke() if group == "strokes" else dict(id=uid())
                obj[key] = "#123ABC"
                p[group] = [obj]
                self.save(p, version=12)
                with self.assertRaisesRegex(ValueError, "requires manifest v13"):
                    svg.convert(self.src, self.root / group)
                self.assertFalse((self.root / group).exists())

    def test_no_active_content_from_title_highlight_or_link(self):
        p = page()
        p["strokes"] = [stroke(highlightedText='</path><script>danger</script>',
                               link={"url": "https://example.invalid/private"})]
        p["textBoxes"] = [dict(id=uid(), text="<image href='file:///private'/>")]
        self.save(p)
        args = [sys.executable, "-B", svg.__file__, self.src, self.out]
        proc = subprocess.run(args, capture_output=True, text=True)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("Ink only", proc.stdout)
        self.assertIn("text boxes (1)", proc.stdout)
        data = (self.out / "000001.svg").read_text()
        for token in ["script", "url(", "href", "sensitive", "private", "example.invalid"]:
            self.assertNotIn(token, data)
        self.assertNotEqual(subprocess.run(args, capture_output=True).returncode, 0)
        self.assertEqual((self.out / "000001.svg").read_text(), data)

    def test_all_valid_brush_versions_and_interleaved_records(self):
        p = page(180)
        for kind, versions in [(None, [1, 2]), ("ballpoint.v1", [1]), ("fountain.v1", range(1, 8)),
                               ("highlighter.v1", [1, 2]), ("pencil.v1", [1]), ("brushPen.v1", [1])]:
            for version in versions:
                ink = stroke()
                brush = ink["brush"]
                brush["version"] = version
                if kind:
                    brush["kind"] = kind
                if kind == "highlighter.v1" and version == 2:
                    brush["markerAutoStraight"] = True
                p["strokes"].append(ink)
        m = self.save(p, page())
        m["entries"].insert(1, dict(kind="pdf", key="a"*64, sha256="a"*64, size=128))
        m["document"]["sourceHash"] = "a"*64
        self.manifest(m)
        self.assertEqual(svg.convert(self.src, self.out)["ink"], 14)
        paths = ET.parse(self.out / "000001.svg").findall("{*}path")
        self.assertEqual([obj.get("id") for obj in paths], ["ink-" + obj["id"] for obj in p["strokes"]])
        self.assertEqual(sum(1 for obj in paths if obj.get("style")), 2)

    def test_invalid_layer_or_mapping_aborts(self):
        for bad_page in [dict(lockedRefs=[dict(kind="ink", id=uid())]), dict(hiddenRefs=[]),
                         dict(layerOrder=[dict(kind="ink", id=uid(), hidden=True)])]:
            p = page()
            p.update(bad_page)
            self.save(p)
            self.rejected()
        for rotation, width in [(45, 200), (0, 0), (90, -1), (0, math.inf)]:
            p = page(rotation)
            p["page"]["mapping"]["crop"]["width"] = width
            self.save(p)
            self.rejected()
        p, q = page(), page()
        p["strokes"] = q["strokes"] = [stroke()]
        self.save(p, q)
        self.rejected()

    def test_reject_unsafe_write_and_read_paths(self):
        self.save(page())
        existing = self.root / "existing"
        existing.mkdir()
        for path in (self.src, existing, self.src / "output"):
            with self.assertRaises(ValueError):
                svg.convert(self.src, path)
        self.out.symlink_to(existing)
        with self.assertRaises(ValueError):
            svg.convert(self.src, self.out)
        self.out.unlink()
        original = self.pages / "000001.plist"
        other = self.root / "unrelated"
        original.rename(other)
        original.symlink_to(other)
        self.rejected()
        original.unlink()
        other.rename(original)
        self.pages.rename(other)
        self.pages.symlink_to(other)
        self.rejected()

    def test_second_page_failure_leaves_no_result(self):
        self.save(page(), page())
        path = self.pages / "000002.plist"
        data = bytearray(path.read_bytes())
        data[16] ^= 1
        path.write_bytes(data)
        self.rejected()
        self.assertEqual(path.read_bytes(), data)
        path.unlink()
        self.rejected()

    def test_reject_unknown_features_and_invalid_ink(self):
        for bad in [dict(hidden=True), dict(inkColor="purple"), dict(uniformScale=0),
                    dict(id='"><image href="file:///private"/>'), dict(translation=dict(x=math.nan, y=0)),
                    dict(outline=[]), dict(additionalContours=[[]]), dict(rotation=math.inf),
                    dict(uniformScale=1e308), dict(raw=[dict(point=dict(x=1, y=2), seconds=-1)])]:
            with self.subTest(change=bad):
                p = page()
                p["strokes"] = [stroke(**bad)]
                self.save(p)
                self.rejected()
        for brush in [dict(kind="other.v1"), dict(kind="highlighter.v1"), dict(version=9)]:
            p = page()
            p["strokes"] = [stroke()]
            p["strokes"][0]["brush"].update(brush)
            self.save(p)
            self.rejected()

    def test_reject_mismatched_page_or_forged_metadata(self):
        m = self.save(page(), page())
        m["entries"].reverse()
        self.manifest(m)
        self.rejected()
        m = self.save(page())
        m["document"]["pages"][0]["mapping"]["rotation"] = 180
        self.manifest(m)
        self.rejected()
        p = page()
        p["layerOrder"] = [dict(kind="ink", id=uid())] * 2
        self.save(p)
        self.rejected()
        self.save(page(), version=15)
        self.rejected()
        p = page()
        p["strokes"] = [stroke(rotation=0.1)]
        self.save(p, version=1)
        self.rejected()
        (self.src / "manifest.plist").write_bytes(b'<?xml version="1.0"?><plist/>')
        self.rejected()


if __name__ == "__main__":
    unittest.main()
