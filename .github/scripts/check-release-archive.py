#!/usr/bin/env python3
"""Fail when a release archive misses a declared binary.

The declaration file is also checked against the executables that build.zig
installs, so the release check fails when a new Zig binary is added without
updating .github/release-binaries.txt.
"""

from __future__ import annotations

import argparse
import pathlib
import re
import sys
import tarfile

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent.parent
ADD_EXE_NAME_RE = re.compile(
    r'const\s+(\w+)\s*=\s*b\.addExecutable\(\.\{[^}]*?\.name\s*=\s*"([^"]+)"',
    re.S,
)
INSTALL_ARTIFACT_RE = re.compile(r"b\.installArtifact\((\w+)\)")


def read_declared(path: pathlib.Path) -> list[str]:
    items: list[str] = []
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        items.append(line)
    declared = sorted(set(items))
    if declared != items:
        print(
            f"{path} must be sorted with no duplicate entries; expected order: "
            + ", ".join(declared),
            file=sys.stderr,
        )
        sys.exit(1)
    return declared


def workspace_bins(build_zig: pathlib.Path | None = None) -> list[str]:
    path = build_zig or (REPO_ROOT / "build.zig")
    text = path.read_text(encoding="utf-8")
    installed = set(INSTALL_ARTIFACT_RE.findall(text))
    bins = {name for var, name in ADD_EXE_NAME_RE.findall(text) if var in installed}
    if not bins:
        print(f"no executables declared in {path}", file=sys.stderr)
        sys.exit(1)
    return sorted(bins)


def archive_bins(path: pathlib.Path) -> set[str]:
    names: set[str] = set()
    with tarfile.open(path, mode="r:xz") as tar:
        for member in tar.getmembers():
            if not member.isfile() or member.mode & 0o111 == 0:
                continue
            parts = pathlib.PurePosixPath(member.name).parts
            if len(parts) != 2:
                continue
            names.add(parts[1])
    return names


def main() -> int:
    p = argparse.ArgumentParser()
    p.add_argument("--declared", required=True, type=pathlib.Path)
    p.add_argument("--archive", required=True, type=pathlib.Path)
    args = p.parse_args()

    declared = read_declared(args.declared)
    built = workspace_bins()
    if declared != built:
        print(
            "declared release binaries differ from build.zig executables",
            file=sys.stderr,
        )
        print("declared: " + ", ".join(declared), file=sys.stderr)
        print("build.zig: " + ", ".join(built), file=sys.stderr)
        return 1

    archived = archive_bins(args.archive)
    missing = [name for name in declared if name not in archived]
    if missing:
        print(
            f"{args.archive} is missing declared binaries: " + ", ".join(missing),
            file=sys.stderr,
        )
        print("archive files:", file=sys.stderr)
        for name in sorted(archived):
            print(f"  {name}", file=sys.stderr)
        return 1

    print(
        f"{args.archive} contains all declared binaries: " + ", ".join(declared),
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
