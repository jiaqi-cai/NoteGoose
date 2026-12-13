#!/usr/bin/env python3
"""Keep the C archive reader's user-visible errors translated."""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class ZipMessages(unittest.TestCase):
    def test_every_c_error_has_a_swift_case_and_three_translations(self):
        source = (ROOT / "Packages/ZipArchive/zip_archive.c").read_text()
        messages = set()
        for call in re.findall(r"set_error\([^;\n]*\)", source):
            messages.update(re.findall(r'"([^"\n]*[\u4e00-\u9fff][^"\n]*)"', call))
        self.assertGreater(len(messages), 30)

        swift = (ROOT / "Packages/Persistence/ZipExtract.swift").read_text()
        for message in messages:
            self.assertIn(f'case "{message}":', swift)

        for language in ("en", "zh-Hans", "zh-Hant"):
            strings = (ROOT / f"App/Resources/{language}.lproj/Errors.strings").read_text()
            for message in messages:
                self.assertIn(f'"{message}"', strings, (language, message))


if __name__ == "__main__":
    unittest.main()
