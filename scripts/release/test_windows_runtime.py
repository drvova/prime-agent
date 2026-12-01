#!/usr/bin/env python3
"""Tests for windows_runtime.py: which Visual C++ runtime DLLs the Windows
payload ships, read from synthetic PE32+ import tables.

Run: python3 scripts/release/test_windows_runtime.py
"""

from __future__ import annotations

import struct
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from windows_runtime import (  # noqa: E402  (same release-scripts directory)
    RuntimeContractError,
    check_payload,
    pe_imports,
    stage_runtime,
)

SECTION_RVA = 0x1000
SECTION_RAW = 0x200
SECTION_SIZE = 0x1000


def synthetic_pe(imports: list[str], delay_imports: tuple[str, ...] = ()) -> bytes:
    """A minimal PE32+ image: one section holding an import table naming
    `imports` and a delay-load table naming `delay_imports`."""
    body = bytearray(SECTION_SIZE)
    import_table = 0
    delay_table = 20 * (len(imports) + 1)
    names_at = delay_table + 32 * (len(delay_imports) + 1)
    for index, name in enumerate(imports):
        struct.pack_into("<I", body, import_table + index * 20 + 12, SECTION_RVA + names_at)
        body[names_at:names_at + len(name) + 1] = name.encode() + b"\0"
        names_at += len(name) + 1
    for index, name in enumerate(delay_imports):
        struct.pack_into("<II", body, delay_table + index * 32, 1, SECTION_RVA + names_at)
        body[names_at:names_at + len(name) + 1] = name.encode() + b"\0"
        names_at += len(name) + 1
    image = bytearray(SECTION_RAW)
    image[0:2] = b"MZ"
    struct.pack_into("<I", image, 0x3C, 0x40)
    image[0x40:0x44] = b"PE\0\0"
    optional_size = 112 + 16 * 8
    struct.pack_into("<HHIIIHH", image, 0x44, 0x8664, 1, 0, 0, 0, optional_size, 0x22)
    optional = 0x58
    struct.pack_into("<H", image, optional, 0x20B)
    struct.pack_into("<Q", image, optional + 24, 0x140000000)
    struct.pack_into("<I", image, optional + 108, 16)
    struct.pack_into("<II", image, optional + 112 + 8, SECTION_RVA + import_table, 20 * len(imports))
    if delay_imports:
        struct.pack_into("<II", image, optional + 112 + 13 * 8, SECTION_RVA + delay_table, 32)
    section = optional + optional_size
    image[section:section + 8] = b".idata\0\0"
    struct.pack_into("<IIII", image, section + 8, SECTION_SIZE, SECTION_RVA, SECTION_SIZE, SECTION_RAW)
    return bytes(image + body)


class WindowsRuntimeTests(unittest.TestCase):
    def setUp(self) -> None:
        self.scratch = Path(tempfile.mkdtemp(prefix="windows-runtime-test-"))
        self.redist = self.scratch / "Microsoft.VC143.CRT"
        self.redist.mkdir()
        (self.redist / "vcruntime140.dll").write_bytes(synthetic_pe(["KERNEL32.dll"]))
        (self.redist / "vcruntime140_1.dll").write_bytes(
            synthetic_pe(["VCRUNTIME140.dll", "KERNEL32.dll"]))
        (self.redist / "msvcp140.dll").write_bytes(synthetic_pe(["VCRUNTIME140.dll"]))
        self.payload = self.scratch / "payload"
        self.payload.mkdir()

    def tearDown(self) -> None:
        import shutil
        shutil.rmtree(self.scratch, ignore_errors=True)

    def write_exe(self, imports: list[str], delay_imports: tuple[str, ...] = ()) -> Path:
        exe = self.payload / "prime-agent.exe"
        exe.write_bytes(synthetic_pe(imports, delay_imports))
        return exe

    def test_imports_read_both_tables(self) -> None:
        exe = self.write_exe(["KERNEL32.dll", "VCRUNTIME140.dll"], ("bcrypt.dll",))
        self.assertEqual(pe_imports(exe), ["KERNEL32.dll", "VCRUNTIME140.dll", "bcrypt.dll"])

    def test_stages_exactly_the_runtime_the_start_loads(self) -> None:
        # The executable needs vcruntime140_1, which needs vcruntime140; the
        # UCRT is Windows' own and msvcp140 is not imported, so neither ships.
        exe = self.write_exe(
            ["KERNEL32.dll", "VCRUNTIME140_1.dll", "api-ms-win-crt-runtime-l1-1-0.dll"])
        staged = stage_runtime(exe, self.redist, self.payload)
        self.assertEqual(staged, ["vcruntime140.dll", "vcruntime140_1.dll"])
        self.assertEqual(sorted(entry.name for entry in self.payload.iterdir()),
                         ["prime-agent.exe", "vcruntime140.dll", "vcruntime140_1.dll"])
        self.assertEqual(check_payload(self.payload, "prime-agent.exe"), staged)
        # A payload that lost a DLL a shipped DLL needs fails the check.
        (self.payload / "vcruntime140.dll").unlink()
        with self.assertRaisesRegex(RuntimeContractError,
                                    r"vcruntime140_1\.dll imports VCRUNTIME140\.dll, which is not beside it"):
            check_payload(self.payload, "prime-agent.exe")

    def test_a_dynamic_binary_needs_a_redist_folder_and_a_static_one_none(self) -> None:
        static = self.write_exe(["KERNEL32.dll", "ntdll.dll"])
        self.assertEqual(stage_runtime(static, None, self.payload), [])
        dynamic = self.write_exe(["KERNEL32.dll"], ("VCRUNTIME140.dll",))
        with self.assertRaisesRegex(RuntimeContractError, r"no redist folder was given"):
            stage_runtime(dynamic, None, self.payload)

    def test_a_debug_runtime_is_refused(self) -> None:
        exe = self.write_exe(["KERNEL32.dll", "VCRUNTIME140D.dll", "ucrtbased.dll"])
        with self.assertRaisesRegex(RuntimeContractError, r"debug runtime VCRUNTIME140D\.dll"):
            stage_runtime(exe, self.redist, self.payload)


if __name__ == "__main__":
    unittest.main()
