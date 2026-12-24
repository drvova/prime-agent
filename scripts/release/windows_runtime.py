#!/usr/bin/env python3
"""The Visual C++ runtime the Windows build ships beside prime-agent.exe.

The MSVC release links the C runtime dynamically (`/MD`): the binary imports
Windows' Universal CRT (`api-ms-win-crt-*.dll`, part of Windows 10 and later,
which every Rust MSVC target already requires) and the Visual C++ runtime
(`vcruntime140.dll`, and whatever else of that family the link pulled in),
which a stock Windows machine does not have. Microsoft allows the latter to
be deployed app-locally (in the folder holding the executable) from the
Visual Studio install's redist folder,
`VC\\Redist\\MSVC\\<version>\\x64\\Microsoft.VC143.CRT`, as Distributable Code
under the Visual Studio license terms. The DLL search order looks in the
executable's own folder before the system folders, so the copies beside the
binary are the ones a stock machine loads.

Which DLLs ship is read from the binary, never listed by hand: the import
tables of the executable, and of every runtime DLL it needs, name exactly
the files a process start loads.

Commands (the release workflows and the Windows install e2e run them):

    windows_runtime.py locate
        print the runner's Visual C++ redist folder (vswhere, then the
        install's VCRedistVersion.default.txt)
    windows_runtime.py stage <exe> --redist-dir <dir> --into <dir>
        copy the runtime DLLs <exe> needs from the redist folder into <dir>
    windows_runtime.py check <payload-dir> [--exe prime-agent.exe]
        fail when a PE in the payload imports a Visual C++ runtime DLL that is
        not beside it, or a debug runtime (never redistributable)
    windows_runtime.py stock-start <payload-dir> [--expect-version V]
        start the payload in a Windows container that has no Visual C++
        runtime: it must answer --version, and the same payload without its
        runtime DLLs must fail to start (0xC0000135), which proves the image
        really lacks the runtime

`assemble_artifacts.py` stages the runtime through `stage_runtime` for the
Windows target.
"""

from __future__ import annotations

import argparse
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

# The Visual C++ runtime family (redistributable, not part of Windows):
# vcruntime140.dll, vcruntime140_1.dll, msvcp140*.dll, concrt140.dll,
# vccorlib140.dll, vcomp140.dll, vcamp140.dll, mfc140*.dll.
VC_RUNTIME = re.compile(r"^(vcruntime|msvcp|concrt|vccorlib|vcomp|vcamp|mfcm?)\d+[a-z0-9_]*\.dll$")
# The debug runtimes are not redistributable at all (a /MDd link).
DEBUG_RUNTIME = re.compile(r"^(ucrtbased\.dll|(vcruntime|msvcp|concrt|vccorlib|vcomp|vcamp|mfcm?)\d+[a-z0-9_]*d\.dll)$")

# STATUS_DLL_NOT_FOUND as cmd's signed %ERRORLEVEL%: the loader could not
# resolve an imported DLL, so the process never ran.
STATUS_DLL_NOT_FOUND = -1073741515
# A Windows Server Core image: the full Win32 API set and no Visual C++
# runtime. The windows-2022 runner image caches it, and its build matches
# the host's, so it runs with process isolation.
STOCK_IMAGE = "mcr.microsoft.com/windows/servercore:ltsc2022"

NOTICE_HEADING = "Microsoft Visual C++ runtime"


class RuntimeContractError(Exception):
    """A payload or binary that breaks the runtime contract."""


def is_vc_runtime(name: str) -> bool:
    return VC_RUNTIME.match(name.lower()) is not None


def pe_imports(path: Path) -> list[str]:
    """The DLL names `path` imports: its import table, then its delay-load
    table, in table order (as the PE spells them)."""
    data = path.read_bytes()

    def u16(offset: int) -> int:
        return struct.unpack_from("<H", data, offset)[0]

    def u32(offset: int) -> int:
        return struct.unpack_from("<I", data, offset)[0]

    try:
        if data[:2] != b"MZ":
            raise RuntimeContractError(f"{path}: not a PE file (no MZ header)")
        pe = u32(0x3C)
        if data[pe:pe + 4] != b"PE\0\0":
            raise RuntimeContractError(f"{path}: not a PE file (no PE signature)")
        sections = u16(pe + 6)
        optional_size = u16(pe + 20)
        optional = pe + 24
        magic = u16(optional)
        if magic == 0x20B:
            image_base = struct.unpack_from("<Q", data, optional + 24)[0]
            directories = optional + 112
            directory_count = u32(optional + 108)
        elif magic == 0x10B:
            image_base = u32(optional + 28)
            directories = optional + 96
            directory_count = u32(optional + 92)
        else:
            raise RuntimeContractError(f"{path}: unknown optional header magic 0x{magic:04x}")
        table = optional + optional_size
        spans = [
            (u32(table + i * 40 + 12), max(u32(table + i * 40 + 8), u32(table + i * 40 + 16)),
             u32(table + i * 40 + 20))
            for i in range(sections)
        ]

        def file_offset(rva: int) -> int:
            for address, size, raw in spans:
                if address <= rva < address + size:
                    return rva - address + raw
            raise RuntimeContractError(f"{path}: RVA 0x{rva:x} lies outside every section")

        def name_at(rva: int) -> str:
            start = file_offset(rva)
            end = data.index(b"\0", start)
            return data[start:end].decode("ascii")

        names: list[str] = []
        if directory_count > 1 and u32(directories + 8):
            descriptor = file_offset(u32(directories + 8))
            while True:
                name_rva = u32(descriptor + 12)
                if name_rva == 0:
                    break
                names.append(name_at(name_rva))
                descriptor += 20
        if directory_count > 13 and u32(directories + 13 * 8):
            descriptor = file_offset(u32(directories + 13 * 8))
            while True:
                attributes, name_rva = struct.unpack_from("<II", data, descriptor)
                if name_rva == 0:
                    break
                # Attribute bit 0 clear: the old form, which holds addresses.
                names.append(name_at(name_rva if attributes & 1 else name_rva - image_base))
                descriptor += 32
        return names
    except (struct.error, ValueError, IndexError) as error:
        raise RuntimeContractError(f"{path}: malformed PE ({error})") from error


def runtime_closure(binary: Path, lookup) -> list[str]:
    """The Visual C++ runtime DLLs a start of `binary` loads, by lowercase
    name, sorted: its runtime imports and theirs. `lookup(name)` answers the
    file holding that DLL (or None); a missing one is an error."""
    needed: dict[str, Path] = {}
    pending = [binary]
    while pending:
        current = pending.pop()
        for name in pe_imports(current):
            lowered = name.lower()
            if DEBUG_RUNTIME.match(lowered):
                raise RuntimeContractError(
                    f"{current.name} imports the debug runtime {name}, which is not "
                    "redistributable: link with /MD, never /MDd")
            if not is_vc_runtime(lowered) or lowered in needed:
                continue
            found = lookup(lowered)
            if found is None:
                raise RuntimeContractError(
                    f"{current.name} imports {name}, which is not beside it")
            needed[lowered] = found
            pending.append(found)
    return sorted(needed)


def directory_lookup(directory: Path):
    files = {entry.name.lower(): entry for entry in directory.iterdir() if entry.is_file()}
    return files.get


def stage_runtime(binary: Path, redist_dir: Path | None, into: Path) -> list[str]:
    """Copy the runtime DLLs `binary` needs from `redist_dir` into `into` and
    answer their names (sorted). A binary that needs none (a static-CRT
    link) stages nothing and needs no redist folder."""
    if redist_dir is None:
        def unavailable(name: str) -> None:
            raise RuntimeContractError(
                f"{binary.name} imports the Visual C++ runtime ({name}) and no "
                "redist folder was given to ship it from")
        return runtime_closure(binary, unavailable)
    if not redist_dir.is_dir():
        raise RuntimeContractError(f"the redist folder {redist_dir} does not exist")
    lookup = directory_lookup(redist_dir)
    names = runtime_closure(binary, lookup)
    for name in names:
        shutil.copy2(lookup(name), into / name)
    return names


def check_payload(payload: Path, exe: str) -> list[str]:
    """Fail when the payload's executable, or a runtime DLL it ships, needs a
    Visual C++ runtime DLL that is not in the payload, or a debug runtime.
    Answers the runtime DLLs the start loads from the payload."""
    binary = payload / exe
    if not binary.is_file():
        raise RuntimeContractError(f"{binary} does not exist")
    return runtime_closure(binary, directory_lookup(payload))


def notice_text(names: list[str]) -> str:
    """The third-party notice for the shipped runtime DLLs."""
    listed = "\n".join(f"  {name}" for name in names)
    return (
        "\n================================================================================\n"
        f"{NOTICE_HEADING}\n\n"
        "The Windows build ships these files beside prime-agent.exe:\n\n"
        f"{listed}\n\n"
        "They are Microsoft Visual C++ Redistributable files, Copyright (c) Microsoft\n"
        "Corporation, distributed as Distributable Code under the Microsoft Visual\n"
        "Studio license terms (https://visualstudio.microsoft.com/license-terms/).\n"
        "They are not covered by the LICENSE file or by any license above. If you\n"
        "distribute them further, you must comply with Microsoft's restrictions on\n"
        "distribution, including that they may not be made subject to an Excluded\n"
        "License (a license that requires source code to be disclosed or distributed).\n"
    )


def locate_redist() -> Path:
    """The Visual Studio install's x64 CRT redist folder, the one matching
    its default toolset (a runtime at least as new as the toolset that
    linked the binary)."""
    program_files = os.environ.get("ProgramFiles(x86)", r"C:\Program Files (x86)")
    vswhere = Path(program_files) / "Microsoft Visual Studio" / "Installer" / "vswhere.exe"
    if not vswhere.is_file():
        raise RuntimeContractError(f"vswhere is not installed at {vswhere}")
    result = subprocess.run(
        [str(vswhere), "-latest", "-products", "*",
         "-requires", "Microsoft.VisualStudio.Component.VC.Tools.x86.x64",
         "-property", "installationPath"],
        capture_output=True, text=True, check=False)
    install = result.stdout.strip().splitlines()
    if result.returncode != 0 or not install:
        raise RuntimeContractError(f"vswhere found no Visual Studio with the C++ tools: {result.stderr.strip()}")
    vc = Path(install[0]) / "VC"
    version_file = vc / "Auxiliary" / "Build" / "Microsoft.VCRedistVersion.default.txt"
    version = version_file.read_text().strip()
    redist = vc / "Redist" / "MSVC" / version / "x64"
    candidates = sorted(redist.glob("Microsoft.VC*.CRT"))
    if len(candidates) != 1:
        raise RuntimeContractError(f"expected one Microsoft.VC*.CRT folder under {redist}, found {candidates}")
    return candidates[0]


def container_run(payload: Path, image: str, exe: str) -> tuple[int, str]:
    """Run `<exe> --version` from `payload` in a process-isolated container;
    answer the exit code cmd saw and the output before it."""
    command = (
        f"C:\\payload\\{exe} --version & echo prime-agent-exit=!ERRORLEVEL!"
    )
    result = subprocess.run(
        ["docker", "run", "--rm", "--isolation=process",
         "-v", f"{payload.resolve()}:C:\\payload:ro",
         image, "cmd", "/v:on", "/c", command],
        capture_output=True, text=True, check=False)
    output = (result.stdout + result.stderr).replace("\r", "")
    match = re.search(r"prime-agent-exit=(-?\d+)", output)
    if result.returncode != 0 or match is None:
        raise RuntimeContractError(f"the container did not run (docker exit {result.returncode}):\n{output}")
    return int(match.group(1)), output[:match.start()].strip()


def stock_start(payload: Path, exe: str, image: str, expect_version: str | None) -> None:
    names = check_payload(payload, exe)
    code, output = container_run(payload, image, exe)
    if code != 0:
        raise RuntimeContractError(
            f"{exe} did not start in {image} (exit {code}; {STATUS_DLL_NOT_FOUND} is "
            f"STATUS_DLL_NOT_FOUND):\n{output}")
    if expect_version is not None and output.splitlines()[-1:] != [expect_version]:
        raise RuntimeContractError(f"{exe} answered {output!r} in {image}, expected {expect_version!r}")
    print(f"{image}: {exe} --version -> {output}")
    # The control: without its runtime DLLs the payload must not start,
    # or the image has the runtime and the run above proved nothing.
    with tempfile.TemporaryDirectory(prefix="stock-control-", dir=payload.resolve().parent) as tmp:
        control = Path(tmp) / "payload"
        shutil.copytree(payload, control)
        for name in names:
            (control / name).unlink()
        code, output = container_run(control, image, exe)
    if not names:
        print(f"{exe} imports no Visual C++ runtime DLL; the control ran with exit {code}")
        return
    if code != STATUS_DLL_NOT_FOUND:
        raise RuntimeContractError(
            f"without {', '.join(names)} the payload still ran in {image} (exit {code}): "
            "the image carries the Visual C++ runtime, so it cannot stand for a stock machine")
    print(f"control: without {', '.join(names)} the start fails with STATUS_DLL_NOT_FOUND, as on a stock machine")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("locate")
    stage = commands.add_parser("stage")
    stage.add_argument("exe", type=Path)
    stage.add_argument("--redist-dir", type=Path, required=True)
    stage.add_argument("--into", type=Path, required=True)
    check = commands.add_parser("check")
    check.add_argument("payload", type=Path)
    check.add_argument("--exe", default="prime-agent.exe")
    start = commands.add_parser("stock-start")
    start.add_argument("payload", type=Path)
    start.add_argument("--exe", default="prime-agent.exe")
    start.add_argument("--image", default=STOCK_IMAGE)
    start.add_argument("--expect-version", default=None)
    args = parser.parse_args(argv)
    try:
        if args.command == "locate":
            print(locate_redist())
        elif args.command == "stage":
            names = stage_runtime(args.exe, args.redist_dir, args.into)
            print(f"staged: {', '.join(names) or 'none (no runtime import)'}")
        elif args.command == "check":
            names = check_payload(args.payload, args.exe)
            imports = ", ".join(pe_imports(args.payload / args.exe))
            print(f"{args.exe} imports: {imports}")
            print(f"runtime DLLs beside it: {', '.join(names) or 'none'}")
        else:
            stock_start(args.payload, args.exe, args.image, args.expect_version)
    except (RuntimeContractError, OSError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
