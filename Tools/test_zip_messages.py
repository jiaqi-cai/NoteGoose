#!/usr/bin/env python3
"""Check every stable ZIP result against its Swift localization key."""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class ZipMessages(unittest.TestCase):
    def test_every_c_error_has_a_swift_case_and_three_translations(self):
        archive = ROOT / "Packages/ZipArchive"
        header = (archive / "include/zip_archive.h").read_text()
        codes = dict(re.findall(r"(NG_ZIP_\w+)\s*=\s*(\d+)", header))
        self.assertGreater(len(codes), 30)
        self.assertEqual(len(set(codes.values())), len(codes))
        self.assertEqual(codes["NG_ZIP_OK"], "0")
        source = (archive / "zip_archive.c").read_text()
        self.assertEqual(set(codes), set(re.findall(r"\bNG_ZIP_\w+\b", source)))
        swift = (ROOT / "Packages/Persistence/ZipExtract.swift").read_text()
        keys = dict(re.findall(r'case (NG_ZIP_\w+): return "([^"]+)"', swift))
        self.assertEqual(set(keys), set(codes) - {"NG_ZIP_OK", "NG_ZIP_CANCELLED"})
        self.assertIn("result == NG_ZIP_CANCELLED", swift)
        self.assertNotIn("String(cString:", swift)

        for language in ("en", "zh-Hans", "zh-Hant"):
            strings = (ROOT / f"App/Resources/{language}.lproj/Errors.strings").read_text()
            for key in keys.values():
                self.assertIn(f'"{key}"', strings, (language, key))


if __name__ == "__main__":
    unittest.main()
