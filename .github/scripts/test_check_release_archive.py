#!/usr/bin/env python3
"""Focused tests for release archive validation."""

import importlib.util
import io
import pathlib
import tarfile
import tempfile
import unittest


SCRIPT = pathlib.Path(__file__).with_name("check-release-archive.py")
SPEC = importlib.util.spec_from_file_location("check_release_archive", SCRIPT)
CHECK = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(CHECK)


class ReleaseArchiveTests(unittest.TestCase):
    def test_only_executable_files_count_as_release_binaries(self):
        with tempfile.TemporaryDirectory() as tmp:
            archive = pathlib.Path(tmp) / "release.tar.xz"
            with tarfile.open(archive, "w:xz") as tar:
                for name, mode in [
                    ("release/eb-pipeline", 0o755),
                    ("release/eb-junit", 0o644),
                ]:
                    member = tarfile.TarInfo(name)
                    member.mode = mode
                    member.size = 1
                    tar.addfile(member, io.BytesIO(b"x"))

            self.assertEqual(CHECK.archive_bins(archive), {"eb-pipeline"})

    def test_workspace_bins_matches_declared_release_binaries(self):
        declared = CHECK.read_declared(CHECK.REPO_ROOT / ".github" / "release-binaries.txt")
        self.assertEqual(CHECK.workspace_bins(), declared)

    def test_uninstalled_executables_are_not_release_binaries(self):
        with tempfile.TemporaryDirectory() as tmp:
            build_zig = pathlib.Path(tmp) / "build.zig"
            build_zig.write_text(
                'const app_exe = b.addExecutable(.{ .name = "app" });\n'
                "b.installArtifact(app_exe);\n"
                'const check_exe = b.addExecutable(.{ .name = "checker" });\n',
                encoding="utf-8",
            )
            self.assertEqual(CHECK.workspace_bins(build_zig), ["app"])


if __name__ == "__main__":
    unittest.main()
