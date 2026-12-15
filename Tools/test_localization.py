"""Run with python3 -B -m unittest discover -s Tools -p 'test_*.py'."""
import json
import shutil
import tempfile
import unittest
from pathlib import Path

import check_localization as checks


class LocalizationTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)

    def test_all_languages_and_runtime_keys(self):
        tables = checks.read_tables(checks.ROOT)
        checks.check_runtime_keys(checks.ROOT, tables)
        self.assertIn("最近备份：%@", tables["Localizable"])
        self.assertIn("可在本机继续书写，同步已暂停", tables["Localizable"])
        self.assertIn("打开冲突副本", tables["Localizable"])
        self.assertIn("书写已暂停，保存后自动恢复", tables["Localizable"])

    def test_a_key_missing_from_one_language(self):
        shutil.copytree(checks.ROOT / "App/Resources", self.root / "App/Resources")
        path = self.root / "App/Resources/en.lproj/Localizable.strings"
        lines = path.read_text().splitlines()
        path.write_text("\n".join(line for line in lines if not line.startswith('"保存与同步"')))
        with self.assertRaisesRegex(ValueError, "en.lproj.*保存与同步"):
            checks.read_tables(self.root)

    def test_malformed_translations(self):
        path = self.root / "Localizable.strings"
        for error, source in [
            ("duplicate", '"页" = "Page";\n"页" = "Pages";'),
            ("empty", '"页" = " ";'),
            ("format", '"页 %lld" = "Page %@";'),
            ("format", '"%@ %lld" = "%lld %@";'),
            ("format", '"最近备份：%@" = "Latest backup";'),
        ]:
            with self.subTest(source=source):
                path.write_text(source)
                with self.assertRaisesRegex(ValueError, error):
                    checks.read_strings(path)
        self.assertEqual(checks.arguments("%@ %lld%%"), checks.arguments("%2$lld%% %1$@"))

    def test_dynamic_errors_missing_from_every_language(self):
        tables = checks.read_tables(checks.ROOT)
        app = self.root / "App"
        app.mkdir()
        shutil.copyfile(checks.ROOT / "App/DocumentTypes.plist", app / "DocumentTypes.plist")
        (app / "Errors.swift").write_text('''
            throw SyncBlockedError("页面同步历史所属文稿不一致", preservesBranch: true)
            throw NoteError.invalid("工作文稿暂时不可写")
        ''')
        checks.check_runtime_keys(self.root, tables)
        for table, key in [("Localizable", "页面同步历史所属文稿不一致"), ("Errors", "工作文稿暂时不可写")]:
            with self.subTest(table=table):
                missing = {**tables, table: tables[table] - {key}}
                with self.assertRaisesRegex(ValueError, f"{table}.strings missing .*{key}"):
                    checks.check_runtime_keys(self.root, missing)

    def test_compiler_keys_missing_from_every_language(self):
        tables = checks.read_tables(checks.ROOT)
        with self.assertRaisesRegex(ValueError, "SWIFT_EMIT_LOC_STRINGS"):
            checks.check_extracted(self.root, tables)
        for folder, key in [("App", "最近备份：%@"), ("Packages", "保存与同步")]:
            item = {"key": key, "location": {"startingLine": 2}}
            record = {"source": f"{folder}/Test.swift", "tables": {"Localizable": [item]}}
            (self.root / f"{folder}.stringsdata").write_text(json.dumps(record))
        self.assertEqual(checks.check_extracted(self.root, tables), 2)
        tables["Localizable"].remove("最近备份：%@")
        with self.assertRaisesRegex(ValueError, "最近备份：%@"):
            checks.check_extracted(self.root, tables)


if __name__ == "__main__":
    unittest.main()
