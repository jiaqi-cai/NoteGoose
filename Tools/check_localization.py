#!/usr/bin/env python3
"""Check NoteGoose translations, including keys omitted by all languages."""
import argparse
import json
import plistlib
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LANGUAGES = ("en", "zh-Hans", "zh-Hant")
TABLES = ("Localizable", "Errors", "InfoPlist")
# SwiftUI also extracts punctuation, measurements, page counters and the app name.
NEUTRAL = {"", "/", "0", "1", "NoteGoose", "pt", "%@ pt", "%@ · %@ pt",
           "%@×", "%lld / %lld", "%lld pt", "%lld%%", "%lld°"}
TOKEN = re.compile(r'("(?:[^"\\]|\\.)*")\s*=\s*("(?:[^"\\]|\\.)*")\s*;')
FORMAT = re.compile(r"%%|%(?:(\d+)\$)?([-+ #0]*\d*(?:\.\d+)?(?:hh|ll|h|l|j|t|z|q|L)?[diuoxXfFeEgGaAcCsSp@])")
# Literal arguments sent to Bundle.localizedString(forKey:) at runtime won't
# appear in the compiler's .stringsdata. Interpolated String(localized:) calls do.
ERROR = re.compile(r'\b(NoteError\.invalid|SyncBlockedError)\s*\(\s*("(?:[^"\\\n]|\\["\\tnr])+")\s*[,)]')


def arguments(text):
    """Match each argument to its position. A translation may reorder via %n$."""
    result = []
    for match in FORMAT.finditer(text):
        index, specifier = match.groups()
        if specifier is not None:
            result.append((int(index) if index else len(result) + 1, specifier))
    return sorted(result)


def read_strings(path):
    # All three tables use one UTF-8 quoted pair per line. Collect duplicates
    # before converting to a dictionary, since plutil silently collapses them.
    values = {}
    for line_number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        line = line.strip()
        if not line or line.startswith("//"):
            continue
        where = f"{path}:{line_number}"
        match = TOKEN.fullmatch(line)
        if not match:
            raise ValueError(f"{where} expected a quoted key and value")
        key, value = map(json.loads, match.groups())
        if key in values:
            raise ValueError(f"{where} duplicate key {key!r}")
        if not value.strip():
            raise ValueError(f"{where} empty translation for {key!r}")
        if arguments(key) != arguments(value):
            raise ValueError(f"{where} format mismatch for {key!r} in {value!r}")
        if path.parent.name == "en.lproj" and re.search(r"[\u4e00-\u9fff]", value):
            raise ValueError(f"{where} untranslated Chinese text for {key!r}")
        values[key] = value
    return values


def read_tables(root, app=None):
    tables = {}
    for table in TABLES:
        keys = {}
        for language in LANGUAGES:
            relative = Path(f"{language}.lproj") / f"{table}.strings"
            values = read_strings(root / "App/Resources" / relative)
            if app is not None and plistlib.loads((app / relative).read_bytes()) != values:
                raise ValueError(f"The built app contains different translations in {relative}")
            keys[language] = set(values)
        all_keys = set.union(*keys.values())
        if not all_keys:
            raise ValueError(f"{table} has no translations")
        for language, actual in keys.items():
            if missing := all_keys - actual:
                raise ValueError(f"{language}.lproj/{table}.strings missing {sorted(missing)}")
        tables[table] = all_keys
    return tables


def check_runtime_keys(root, tables):
    info = plistlib.loads((root / "App/DocumentTypes.plist").read_bytes())
    required = {key for key in info if key.endswith("UsageDescription")}
    required.update(item["CFBundleTypeName"] for item in info["CFBundleDocumentTypes"])
    for item in info["UTExportedTypeDeclarations"]:
        required.update([item["UTTypeIdentifier"], item["UTTypeDescription"]])
    if missing := required - tables["InfoPlist"]:
        raise ValueError(f"InfoPlist.strings missing {sorted(missing)}")

    for folder in ("App", "Packages", "ThumbnailExtension"):
        for path in sorted((root / folder).rglob("*.swift")):
            source = path.read_text(encoding="utf-8")
            for match in ERROR.finditer(source):
                table = "Errors" if match[1] == "NoteError.invalid" else "Localizable"
                key = json.loads(match[2])
                if key not in tables[table]:
                    line = source.count("\n", 0, match.start()) + 1
                    raise ValueError(f"{path}:{line} {table}.strings missing {key!r}")


def check_extracted(intermediates, tables):
    sources = set()
    references = set()
    for path in sorted(intermediates.rglob("*.stringsdata")):
        if path.name == "ExtractedAppShortcutsMetadata.stringsdata":
            continue
        data = json.loads(path.read_bytes())
        source = Path(data["source"])
        for table, items in data["tables"].items():
            for item in items:
                key = item["key"]
                if table == "Localizable" and key in NEUTRAL:
                    continue
                if key not in tables.get(table, set()):
                    line = item["location"]["startingLine"]
                    raise ValueError(f"{source}:{line} {table}.strings missing {key!r}")
                sources.update(source.parts)
                references.add((table, key))
    if not {"App", "Packages"}.issubset(sources):
        raise ValueError("Missing app or package strings. Build with SWIFT_EMIT_LOC_STRINGS=YES.")
    return len(references)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, help="Release NoteGoose.app with compiled string tables")
    parser.add_argument("--intermediates", type=Path, help="Xcode Build/Intermediates.noindex")
    args = parser.parse_args()
    try:
        tables = read_tables(ROOT, args.app)
        check_runtime_keys(ROOT, tables)
        print("Checked all languages", {table: len(keys) for table, keys in tables.items()})
        if args.intermediates is not None:
            print("Checked compiler keys", check_extracted(args.intermediates, tables))
    except (OSError, ValueError, KeyError) as error:
        parser.exit(1, f"Localization check failed: {error}\n")
