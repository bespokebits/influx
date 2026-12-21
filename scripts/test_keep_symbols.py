#!/usr/bin/env python3
"""Tests for scripts/keep-symbols.sh, on archives made of plain files, so
they run offline and on Linux. Standard library only."""
from __future__ import annotations

import os
import shutil
import subprocess
import tarfile
import tempfile
import time
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "keep-symbols.sh"
BUILD = "55.2612212155"
DAY = 86_400


class KeepSymbolsTest(unittest.TestCase):
    def setUp(self) -> None:
        self.root = Path(tempfile.mkdtemp()).resolve()
        self.addCleanup(shutil.rmtree, self.root)
        self.keep = self.root / "Library/Application Support/influx-testflight/symbols"

    def archive(self, scheme: str, dsyms: tuple[str, ...] = ("Influx.app.dSYM", "InfluxMetrics.framework.dSYM")) -> Path:
        path = self.root / "out folder" / f"{scheme}.xcarchive"
        (path / "dSYMs").mkdir(parents=True)
        (path / "Products").mkdir()
        (path / "Products" / "app").write_text("the app, which is not kept")
        for name in dsyms:
            (path / "dSYMs" / name).mkdir()
            (path / "dSYMs" / name / "Info.plist").write_text(f"{scheme} {name}")
        return path

    def kept(self, name: str, age_days: float) -> Path:
        folder = self.keep / name
        folder.mkdir(parents=True)
        (folder / "Influx-iOS.dSYMs.tar.gz").write_text("symbols")
        when = time.time() - age_days * DAY
        os.utime(folder, (when, when))
        return folder

    def run_script(self, *args: object, **settings: str) -> subprocess.CompletedProcess[str]:
        env = {"PATH": os.environ["PATH"], "HOME": str(self.root), **settings}
        return subprocess.run([str(SCRIPT), *map(str, args)], env=env, capture_output=True, text=True, check=False)

    def test_each_archives_dsyms_are_kept_and_nothing_else_of_it(self) -> None:
        ios, mac = self.archive("Influx-iOS"), self.archive("Influx-macOS")
        result = self.run_script(BUILD, ios, mac)
        self.assertEqual(result.returncode, 0, result.stderr)
        folder = self.keep / BUILD
        self.assertEqual(sorted(p.name for p in folder.iterdir()), ["Influx-iOS.dSYMs.tar.gz", "Influx-macOS.dSYMs.tar.gz"])
        for scheme in ("Influx-iOS", "Influx-macOS"):
            with tarfile.open(folder / f"{scheme}.dSYMs.tar.gz") as packed:
                self.assertEqual({name.split("/")[0] for name in packed.getnames()}, {"dSYMs"})
                info = packed.extractfile("dSYMs/Influx.app.dSYM/Info.plist")
                assert info is not None
                self.assertEqual(info.read().decode(), f"{scheme} Influx.app.dSYM")
                self.assertIn("dSYMs/InfluxMetrics.framework.dSYM/Info.plist", packed.getnames())
        # The archives are only read, and a second run is the same.
        self.assertTrue((ios / "dSYMs" / "Influx.app.dSYM" / "Info.plist").exists())
        self.assertEqual(self.run_script(BUILD, ios, mac).returncode, 0)
        self.assertEqual(len(list(folder.iterdir())), 2)

    def test_an_archive_without_dsyms_stops_the_build(self) -> None:
        ios, mac = self.archive("Influx-iOS"), self.archive("Influx-macOS", dsyms=())
        old = self.kept("55.2611010000", 45)
        for archives in ((ios, mac), (ios, self.root / "gone.xcarchive")):
            with self.subTest(archives=archives):
                result = self.run_script(BUILD, *archives)
                self.assertEqual(result.returncode, 1)
                self.assertIn("no dSYMs in", result.stderr)
                self.assertFalse((self.keep / BUILD).exists())
        self.assertTrue(old.exists())

    def test_a_copy_that_fails_leaves_no_file_that_looks_whole(self) -> None:
        tools = self.root / "tools"
        tools.mkdir()
        (tools / "tar").write_text('#!/bin/sh\necho half > "$2"\nexit 1\n')
        (tools / "tar").chmod(0o755)
        result = self.run_script(BUILD, self.archive("Influx-iOS"), PATH=f"{tools}:{os.environ['PATH']}")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(list((self.keep / BUILD).iterdir()), [])

    def test_only_builds_kept_for_30_days_are_deleted(self) -> None:
        gone = [self.kept("55.2611200900", 30.1), self.kept("2611010900", 60)]
        # Newer ones, and anything that is not named by a build number.
        stay = [self.kept("55.2611220900", 29.9), self.kept("2612210708", 1), self.kept("notes", 90), self.kept("55", 90)]
        elsewhere = self.root / "elsewhere"
        elsewhere.mkdir()
        (elsewhere / "file").write_text("not ours")
        link = self.keep / "2610010900"
        link.symlink_to(elsewhere)
        result = self.run_script(BUILD, self.archive("Influx-iOS"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([folder.exists() for folder in gone], [False, False])
        self.assertEqual([folder.exists() for folder in stay], [True] * 4)
        self.assertTrue(link.is_symlink())
        self.assertTrue((elsewhere / "file").exists())
        self.assertTrue((self.keep / BUILD).exists())
        self.assertEqual(result.stdout.count("deleted the symbols of build"), 2)

    def test_the_folder_can_be_named(self) -> None:
        other = self.root / "other"
        self.assertEqual(self.run_script(BUILD, self.archive("Influx-iOS"), INFLUX_SYMBOLS=str(other)).returncode, 0)
        self.assertTrue((other / BUILD / "Influx-iOS.dSYMs.tar.gz").exists())
        self.assertFalse(self.keep.exists())

    def test_what_is_refused(self) -> None:
        archive = self.archive("Influx-iOS")
        for args in ((), (BUILD,), (archive, archive), ("../55", archive), ("55", archive), ("", archive)):
            with self.subTest(args=args):
                result = self.run_script(*args)
                self.assertEqual(result.returncode, 2)
                self.assertIn("usage:", result.stderr)
        self.assertFalse(self.keep.exists())


if __name__ == "__main__":
    unittest.main()
