#!/usr/bin/env python3
"""Stress the production C entry points without serializing reads through Files."""
import concurrent.futures
from collections import Counter
import ctypes as c
import hashlib
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import zipfile

SOURCE = Path(__file__).resolve().parents[1] / "Packages/ZipArchive"
CANCEL = c.CFUNCTYPE(c.c_int, c.c_void_p)
LIMIT = 128 * 1024 * 1024
WORKERS = 8
# ABI values published by zip_archive.h, independent of diagnostic wording.
CANCELLED, UNSAFE_PATH, CRC, TOTAL_LIMIT = 1, 6, 21, 24


def check_parallel(api, root):
    """Call the original C ABI directly, including when testing a pre-fix tree."""
    libc = c.CDLL(None)
    libc.free.argtypes = [c.c_void_p]
    libc.free.restype = None

    def extract(case, barrier=None):
        source, expected = case
        with tempfile.TemporaryDirectory(dir=root) as dest:
            error = c.c_void_p()
            if barrier is not None:
                barrier.wait()
            rc = api.ng_unzip(bytes(source), dest.encode(), LIMIT, c.byref(error))
            if rc:
                try:
                    message = c.string_at(error).decode() if error.value else "missing error"
                    return "CRC" if rc == CRC else "error: " + message
                finally:
                    libc.free(error)
            item = Path(dest) / "data.bin"
            if (list(Path(dest).iterdir()) != [item] or not item.is_file()
                    or hashlib.sha256(item.read_bytes()).digest() != expected):
                return "wrong output on success"
            return "ok"

    failed = False
    for method, label in [(zipfile.ZIP_STORED, "Stored"), (zipfile.ZIP_DEFLATED, "Deflate")]:
        cases = []
        for index in range(WORKERS):
            source = root / f"{label}-{index}.zip"
            data = hashlib.shake_256(source.name.encode()).digest(16384) * 512
            with zipfile.ZipFile(source, "w", compression=method) as archive:
                archive.writestr("data.bin", data)
            # Reading the complete entry with zipfile checks its CRC independently.
            with zipfile.ZipFile(source) as archive:
                if archive.read("data.bin") != data:
                    raise SystemExit("Invalid test input")
            cases.append((source, hashlib.sha256(data).digest()))

        serial = Counter(map(extract, cases))
        parallel = Counter()
        with concurrent.futures.ThreadPoolExecutor(max_workers=WORKERS) as pool:
            for _ in range(2):
                barrier = threading.Barrier(WORKERS, timeout=60)
                parallel.update(pool.map(extract, cases, [barrier] * WORKERS))
        for mode, counts in [("serial", serial), ("parallel", parallel)]:
            print(label, mode, f"{counts['ok']}/{sum(counts.values())} OK",
                  "CRC failures", counts["CRC"], "wrong output on success",
                  counts["wrong output on success"])
            for reason, count in counts.items():
                if reason.startswith("error:"):
                    print(reason, count)
            failed |= counts["ok"] != sum(counts.values())
    if failed:
        raise SystemExit(1)


def main(root):
    mac = sys.platform == "darwin"
    library = root / ("unzip.dylib" if mac else "unzip.so")
    flags = ["-dynamiclib"] if mac else ["-shared", "-fPIC"]
    subprocess.run(["cc", "-O2", *flags, "-I", str(SOURCE / "include"),
                    str(SOURCE / "zip_archive.c"), "-lz", "-o", str(library)], check=True)
    api = c.CDLL(str(library))
    args = [c.c_char_p, c.c_char_p, c.c_uint64]
    api.ng_unzip.argtypes = args + [c.c_void_p]
    check_parallel(api, root)
    api.ng_unzip_status.argtypes = args + [CANCEL, c.c_void_p]
    barrier = threading.Barrier(2, timeout=60)

    def run(value):
        source = root / (value + ".zip")
        hashes = {}
        with zipfile.ZipFile(source, "w") as archive:
            for i in range(4):
                data = (value + str(i)).encode() * 2097152
                name = "item" + str(i)
                archive.writestr(name, data, compress_type=(zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED)[i % 2])
                hashes[name] = hashlib.sha256(data).digest()
        results = []
        for _ in range(12):
            with tempfile.TemporaryDirectory(dir=root) as dest:
                barrier.wait()
                rc = api.ng_unzip(bytes(source), dest.encode(), LIMIT, None)
                actual = {p.name: hashlib.sha256(p.read_bytes()).digest() for p in Path(dest).iterdir()}
                results.append((rc == 0, actual == hashes))
        return results

    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        results = sum(list(pool.map(run, ["A", "Z"])), [])
    print("24 extractions, 4 entries each, stored/deflated, CRC or extraction failures",
          sum(not a for a, b in results), "file-set or SHA256 failures", sum(not b for a, b in results))
    if not all(a and b for a, b in results):
        raise SystemExit(1)

    for failure, expected in (("path", UNSAFE_PATH), ("capacity", TOTAL_LIMIT), ("CRC", CRC)):
        source = root / "bad.zip"
        data = b"check-integrity"
        with zipfile.ZipFile(source, "w") as archive:
            archive.writestr("../escape" if failure == "path" else "entry", data)
        if failure == "CRC":
            payload = bytearray(source.read_bytes())
            payload[payload.index(data)] ^= 1
            source.write_bytes(payload)
        with tempfile.TemporaryDirectory(dir=root) as dest:
            limit = len(data) - 1 if failure == "capacity" else LIMIT
            rc = api.ng_unzip(bytes(source), dest.encode(), limit, None)
            if rc != expected or list(Path(dest).iterdir()) or (root / "escape").exists():
                raise SystemExit(f"{failure} validation failed")
    print("Rejected traversal, insufficient budget and bad CRC")

    for method in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED):
        source = root / "cancel.zip"
        with zipfile.ZipFile(source, "w") as archive:
            archive.writestr("partial", b"x" * 4194304, compress_type=method)
        with tempfile.TemporaryDirectory(dir=root) as dest:
            partial = Path(dest) / "partial"
            sentinel = Path(dest) / "keep"
            sentinel.write_bytes(b"untouched")
            observed = []

            @CANCEL
            def cancel(_):
                if partial.exists() and partial.stat().st_size:
                    observed.append(partial.stat().st_size)
                    return 1
                return 0

            rc = api.ng_unzip_status(bytes(source), dest.encode(), LIMIT, cancel, None)
            if not (rc == CANCELLED and observed and observed[0] < 4194304 and not partial.exists()
                    and sentinel.read_bytes() == b"untouched"):
                raise SystemExit("Cancellation did not stop the active entry safely")
            print("method", method, "cancelled after", observed[0], "bytes, sibling intact")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as folder:
        main(Path(folder))
