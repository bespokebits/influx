#!/usr/bin/env python3
"""Tests for the commands scripts/preview-testflight.sh and
scripts/influx-testflight.sh name (`--print`): which app, which build
number, which wrapper, and whether anything is uploaded. Nothing is built.
Each test runs the scripts in a small git repository of its own, with a
stand-in for scripts/testflight.mjs, so they run offline and on Linux.
Standard library only."""
from __future__ import annotations

import os
import shlex
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent
BUILD = "55.2612180317"
# Stands in for scripts/testflight.mjs: `next-build` answers as the real one
# does, with the number alone, or fails as it does when there is none.
STAND_IN = f"""#!/bin/sh
if [ "$1" = next-build ]; then
  if [ -n "${{NEXT_BUILD_FAILS:-}}" ]; then
    echo "testflight: the next build number would not be above the highest in TestFlight" >&2
    exit 1
  fi
  echo "{BUILD}"
fi
"""
VERSION = "0.2.0"
# Stands in for scripts/app-version.py, which the public copy doesn't have.
VERSION_STAND_IN = f"""import os, sys
if os.environ.get("NEXT_VERSION_FAILS"):
    sys.exit("app-version: the tags could not be read")
print("{VERSION}" if sys.argv[1:] == ["next"] else "wrong arguments")
"""


class TestFlightBuildTest(unittest.TestCase):
    def setUp(self) -> None:
        self.root = Path(tempfile.mkdtemp()).resolve()
        self.addCleanup(shutil.rmtree, self.root)
        self.repo = self.root / "repo"
        (self.repo / "scripts").mkdir(parents=True)
        for name in ("preview-testflight.sh", "influx-testflight.sh"):
            shutil.copy(SCRIPTS / name, self.repo / "scripts" / name)
        stand_in = self.repo / "scripts" / "testflight.mjs"
        stand_in.write_text(STAND_IN)
        stand_in.chmod(0o755)
        (self.repo / "scripts" / "app-version.py").write_text(VERSION_STAND_IN)
        self.git("init", "-q", "-b", "main")
        self.commit("fixture")
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        self.devices = self.root / "devices.conf"

    def git(self, *args: str) -> str:
        return subprocess.run(["git", "-C", str(self.repo), "-c", "user.name=Test", "-c", "user.email=test@example.com",
                               "-c", "commit.gpgsign=false", *args],
                              capture_output=True, text=True, check=True).stdout.strip()

    def commit(self, message: str) -> None:
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", "-m", message)

    def run_script(self, script: str, *args: str, **settings: str) -> subprocess.CompletedProcess[str]:
        # A home with no devices.conf, and none of the caller's settings.
        clean = {"PATH": os.environ["PATH"], "HOME": str(self.root), "TMPDIR": str(self.root),
                 "INFLUX_DEVICES_ENV": str(self.devices), **settings}
        return subprocess.run([str(self.repo / "scripts" / script), *args], env=clean,
                              capture_output=True, text=True, check=False)

    def commands(self, script: str, *args: str, **settings: str) -> list[list[str]]:
        result = self.run_script(script, *args, "--print", **settings)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "")
        return [shlex.split(line) for line in result.stdout.splitlines()]

    def test_preview_names_what_it_always_did(self) -> None:
        lines = self.commands("preview-testflight.sh", INFLUX_PREVIEW_OUT="/out")
        project = str(self.repo / "Influx.xcodeproj")
        build = next(word for word in lines[4] if word.startswith("CURRENT_PROJECT_VERSION=")).removeprefix("CURRENT_PROJECT_VERSION=")
        self.assertRegex(build, r"^\d{10}$")
        commit = self.git("rev-parse", "--short=7", "HEAD")
        archive = lambda scheme, platform: [
            "xcodebuild", "-project", project, "-scheme", scheme, "-destination", f"generic/platform={platform}",
            "-archivePath", f"/out/{scheme}.xcarchive", "-allowProvisioningUpdates",
            "-disableAutomaticPackageResolution", f"MARKETING_VERSION={VERSION}", f"CURRENT_PROJECT_VERSION={build}", f"INFLUX_COMMIT={commit}", "archive"]
        export = lambda scheme: [
            "xcodebuild", "-exportArchive", "-archivePath", f"/out/{scheme}.xcarchive", "-exportPath", f"/out/{scheme}",
            "-exportOptionsPlist", str(self.repo / "Configs/PreviewUpload.plist"), "-allowProvisioningUpdates"]
        mjs = str(self.repo / "scripts/testflight.mjs")
        self.assertEqual(lines[0], [mjs, "preview-setup"])
        self.assertEqual(lines[1], ["xcodegen", "generate", "--spec", str(self.repo / "project.yml")])
        # The same pins as Influx PROD's, so what is tried is what ships.
        swiftpm = str(self.repo / "Influx.xcodeproj/project.xcworkspace/xcshareddata/swiftpm")
        self.assertEqual(lines[2], ["mkdir", "-p", swiftpm])
        self.assertEqual(lines[3], ["cp", str(self.repo / "Package.resolved"), f"{swiftpm}/Package.resolved"])
        self.assertEqual(lines[4], archive("InfluxPreview-iOS", "iOS"))
        self.assertEqual(lines[5], archive("InfluxPreview-macOS", "macOS"))
        # The symbols are kept before anything is uploaded.
        self.assertEqual(lines[6], [str(self.repo / "scripts/keep-symbols.sh"), build,
                                    "/out/InfluxPreview-iOS.xcarchive", "/out/InfluxPreview-macOS.xcarchive"])
        # The exports run with the system's tools first on the PATH.
        for line, scheme in ((lines[7], "InfluxPreview-iOS"), (lines[8], "InfluxPreview-macOS")):
            self.assertEqual(line[0], "env")
            self.assertTrue(line[1].startswith("PATH=/usr/bin:/bin:/usr/sbin:/sbin:"), line[1])
            self.assertEqual(line[2:], export(scheme))
        self.assertEqual(lines[9], [mjs, "preview-wait", build])
        self.assertEqual(len(lines), 10)

    def test_preview_takes_a_build_number_already_chosen(self) -> None:
        lines = self.commands("preview-testflight.sh", INFLUX_PREVIEW_BUILD="2612231200")
        self.assertIn("CURRENT_PROJECT_VERSION=2612231200", lines[4])
        self.assertEqual(lines[-1][-2:], ["preview-wait", "2612231200"])
        result = self.run_script("preview-testflight.sh", "--print", INFLUX_PREVIEW_BUILD="12; echo")
        self.assertEqual((result.returncode, result.stdout), (2, ""))

    def test_influx_exports_here_and_uploads_nothing_unless_told(self) -> None:
        lines = self.commands("influx-testflight.sh", INFLUX_TESTFLIGHT_OUT="/out")
        swiftpm = str(self.repo / "Influx.xcodeproj/project.xcworkspace/xcshareddata/swiftpm")
        self.assertEqual(lines[0], ["xcodegen", "generate", "--spec", str(self.repo / "project.yml")])
        # The pins go into the generated project before anything is built.
        self.assertEqual(lines[1], ["mkdir", "-p", swiftpm])
        self.assertEqual(lines[2], ["cp", str(self.repo / "Package.resolved"), f"{swiftpm}/Package.resolved"])
        for line, scheme, platform in ((lines[3], "Influx-iOS", "iOS"), (lines[4], "Influx-macOS", "macOS")):
            self.assertEqual(line[0], "xcodebuild")
            self.assertEqual(line[line.index("-scheme") + 1], scheme)
            self.assertEqual(line[line.index("-destination") + 1], f"generic/platform={platform}")
            self.assertEqual(line[line.index("-archivePath") + 1], f"/out/{scheme}.xcarchive")
            self.assertIn("-disableAutomaticPackageResolution", line)
            self.assertIn(f"CURRENT_PROJECT_VERSION={BUILD}", line)
            self.assertIn(f"MARKETING_VERSION={VERSION}", line)
            self.assertEqual(line[-1], "archive")
        for line, scheme in ((lines[5], "Influx-iOS"), (lines[6], "Influx-macOS")):
            self.assertEqual(line[line.index("-exportPath") + 1], f"/out/{scheme}")
            self.assertEqual(line[line.index("-exportOptionsPlist") + 1], str(self.repo / "Configs/InfluxExport.plist"))
        # No upload, no wait for one, and nothing of Influx Preview's.
        self.assertEqual(len(lines), 7)
        printed = " ".join(word for line in lines for word in line)
        for absent in ("Upload.plist", "testflight.mjs", "InfluxPreview", "keep-symbols.sh", "app-version.py"):
            self.assertNotIn(absent, printed)

    def test_influx_uploads_with_the_switch_and_waits_for_its_build(self) -> None:
        lines = self.commands("influx-testflight.sh", "--upload", INFLUX_TESTFLIGHT_OUT="/out")
        self.assertEqual(lines[5], [str(self.repo / "scripts/keep-symbols.sh"), BUILD,
                                    "/out/Influx-iOS.xcarchive", "/out/Influx-macOS.xcarchive"])
        for line in lines[6:8]:
            self.assertEqual(line[line.index("-exportOptionsPlist") + 1], str(self.repo / "Configs/InfluxUpload.plist"))
        self.assertEqual(lines[8], [str(self.repo / "scripts/testflight.mjs"), "upload-wait", BUILD])
        # The version is recorded last, on the commit that was built.
        self.assertEqual(lines[9], ["python3", str(self.repo / "scripts/app-version.py"), "tag", "--version", VERSION,
                                    "--build", BUILD, "--ref", self.git("rev-parse", "--short=7", "HEAD")])
        self.assertEqual(len(lines), 10)
        # The shared script takes the app by name too, in any order.
        self.assertEqual(self.commands("preview-testflight.sh", "--upload", "--app", "influx", INFLUX_TESTFLIGHT_OUT="/out"), lines)

    def test_influx_is_uploaded_only_from_main(self) -> None:
        (self.repo / "change").write_text("not merged\n")
        self.commit("a commit that origin/main does not have")
        for args in (("--upload",), ("--upload", "--print")):
            with self.subTest(args=args):
                result = self.run_script("influx-testflight.sh", *args)
                self.assertEqual(result.returncode, 2)
                self.assertEqual(result.stdout, "")
                self.assertIn("only from a commit on origin/main", result.stderr)
        # Without the switch the same commit still exports here.
        self.assertEqual(len(self.commands("influx-testflight.sh")), 7)
        # A checkout that has no origin/main at all is refused as well.
        self.git("update-ref", "-d", "refs/remotes/origin/main")
        self.assertEqual(self.run_script("influx-testflight.sh", "--upload", "--print").returncode, 2)

    def test_nothing_is_named_without_a_build_number(self) -> None:
        for args in ((), ("--print",), ("--upload",)):
            with self.subTest(args=args):
                result = self.run_script("influx-testflight.sh", *args, NEXT_BUILD_FAILS="1")
                self.assertEqual(result.returncode, 1)
                self.assertEqual(result.stdout, "")
                self.assertIn("no build number for Influx, so nothing was built", result.stderr)

    def test_nothing_is_named_without_a_version(self) -> None:
        for script, args in (("influx-testflight.sh", ("--upload", "--print")), ("influx-testflight.sh", ()), ("preview-testflight.sh", ())):
            with self.subTest(script=script, args=args):
                result = self.run_script(script, *args, NEXT_VERSION_FAILS="1")
                self.assertEqual(result.returncode, 1)
                self.assertEqual(result.stdout, "")
                self.assertIn("so nothing was built", result.stderr)

    def test_the_public_copy_builds_without_the_version_script(self) -> None:
        (self.repo / "scripts" / "app-version.py").unlink()
        self.commit("the public copy")
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        for script, args in (("preview-testflight.sh", ()), ("influx-testflight.sh", ("--upload",))):
            with self.subTest(script=script):
                printed = " ".join(word for line in self.commands(script, *args) for word in line)
                self.assertIn("CURRENT_PROJECT_VERSION=", printed)
                self.assertNotIn("MARKETING_VERSION", printed)
                self.assertNotIn("app-version.py", printed)

    def test_the_wrapper_is_never_passed_over(self) -> None:
        def first_words(script: str, **settings: str) -> set[tuple[str, ...]]:
            lines = self.commands(script, **settings)
            builds = [line[2:] if line[0] == "env" else line for line in lines if "-project" in line or "-exportArchive" in line]
            self.assertEqual(len(builds), 4)
            return {tuple(line[: line.index("-project" if "-project" in line else "-exportArchive")]) for line in builds}

        for script in ("preview-testflight.sh", "influx-testflight.sh"):
            with self.subTest(script=script):
                self.devices.write_text("")
                self.assertEqual(first_words(script), {("xcodebuild",)})
                # A machine that names its wrapper only for local builds.
                self.devices.write_text('INFLUX_LOCAL_XCODEBUILD="wrap --owner local --"\n')
                self.assertEqual(first_words(script), {("wrap", "--owner", "local", "--")})
                # INFLUX_XCODEBUILD wins over it, and the environment over the file.
                self.devices.write_text('INFLUX_LOCAL_XCODEBUILD="wrap --owner local --"\nINFLUX_XCODEBUILD="wrap --owner file --"\n')
                self.assertEqual(first_words(script), {("wrap", "--owner", "file", "--")})
                self.assertEqual(first_words(script, INFLUX_XCODEBUILD="wrap --owner env --"), {("wrap", "--owner", "env", "--")})
                self.devices.write_text('INFLUX_LOCAL_XCODEBUILD="wrap --owner local --"\n')
                self.assertEqual(first_words(script, INFLUX_XCODEBUILD="wrap --owner env --"), {("wrap", "--owner", "env", "--")})

    def test_the_sync_server_reaches_both_archives_of_either_app(self) -> None:
        self.devices.write_text('INFLUX_SYNC_SERVER="https://sync.example.com"\n')
        for script in ("preview-testflight.sh", "influx-testflight.sh"):
            with self.subTest(script=script):
                archives = [line for line in self.commands(script) if line[-1] == "archive"]
                self.assertEqual(len(archives), 2)
                for line in archives:
                    self.assertIn("INFLUX_SYNC_SERVER=https://sync.example.com", line)
                result = self.run_script(script, "--print", INFLUX_SYNC_SERVER="https://sync.example.com/path")
                self.assertEqual(result.returncode, 2)
                self.assertEqual(result.stdout, "")

    def test_influx_can_be_built_without_premium(self) -> None:
        self.devices.write_text('INFLUX_SYNC_SERVER="https://sync.example.com"\nINFLUX_RELEASE_SYNC_PRODUCT="com.example.app.monthly"\n'
                                'INFLUX_SYNC_TERMS="https://example.com/terms"\nINFLUX_SYNC_PRIVACY="https://example.com/privacy"\n')
        printed = " ".join(word for line in self.commands("influx-testflight.sh", INFLUX_PREMIUM="off") for word in line)
        self.assertNotIn("INFLUX_SYNC_", printed)
        # Influx Preview has the switch in Settings, and a typo builds nothing.
        for script, value in (("preview-testflight.sh", "off"), ("influx-testflight.sh", "of")):
            with self.subTest(script=script, value=value):
                result = self.run_script(script, "--print", INFLUX_PREMIUM=value)
                self.assertEqual(result.returncode, 2)
                self.assertEqual(result.stdout, "")

    def test_each_app_sells_only_the_product_named_for_it(self) -> None:
        shared = ('INFLUX_SYNC_SERVER="https://sync.example.com"\nINFLUX_SYNC_TERMS="https://example.com/terms"\n'
                  'INFLUX_SYNC_PRIVACY="https://example.com/legal/privacy"\n')
        names = {"preview-testflight.sh": "INFLUX_PREVIEW_SYNC_PRODUCT", "influx-testflight.sh": "INFLUX_RELEASE_SYNC_PRODUCT"}

        def sold(script: str, **settings: str) -> list[list[str]]:
            keys = ("INFLUX_SYNC_PRODUCT=", "INFLUX_SYNC_TERMS=", "INFLUX_SYNC_PRIVACY=")
            return [[word for word in line if word.startswith(keys)] for line in self.commands(script, **settings) if line[-1] == "archive"]

        for script, name in names.items():
            with self.subTest(script=script):
                # The pages alone sell nothing, and neither does the other app's product.
                self.devices.write_text(shared)
                self.assertEqual(sold(script), [[], []])
                other = next(value for value in names.values() if value != name)
                self.devices.write_text(shared + f'{other}="com.example.other.monthly"\n')
                self.assertEqual(sold(script), [[], []])
                self.devices.write_text(shared + f'{name}="com.example.app.monthly"\n')
                expected = ["INFLUX_SYNC_PRODUCT=com.example.app.monthly", "INFLUX_SYNC_TERMS=https://example.com/terms",
                            "INFLUX_SYNC_PRIVACY=https://example.com/legal/privacy"]
                self.assertEqual(sold(script), [expected, expected])
                # The environment wins over the file.
                self.assertEqual(sold(script, **{name: "com.example.env"})[0][0], "INFLUX_SYNC_PRODUCT=com.example.env")

    def test_a_product_needs_its_server_and_both_pages(self) -> None:
        good = {"INFLUX_SYNC_SERVER": "https://sync.example.com", "INFLUX_SYNC_TERMS": "https://example.com/terms",
                "INFLUX_SYNC_PRIVACY": "https://example.com/privacy", "INFLUX_PREVIEW_SYNC_PRODUCT": "com.example.app.monthly"}
        self.assertEqual(self.run_script("preview-testflight.sh", "--print", **good).returncode, 0)
        for name, value in (("INFLUX_SYNC_SERVER", ""), ("INFLUX_SYNC_TERMS", ""), ("INFLUX_SYNC_PRIVACY", ""),
                            ("INFLUX_SYNC_TERMS", "http://example.com/terms"), ("INFLUX_SYNC_PRIVACY", "https://example.com"),
                            ("INFLUX_SYNC_PRIVACY", "https://example.com/privacy?draft=1"), ("INFLUX_PREVIEW_SYNC_PRODUCT", "two words")):
            with self.subTest(name=name, value=value):
                result = self.run_script("preview-testflight.sh", "--print", **{**good, name: value})
                self.assertEqual(result.returncode, 2)
                self.assertEqual(result.stdout, "")
                self.assertIn("INFLUX_", result.stderr)

    def test_what_is_refused(self) -> None:
        # The upload switch is Influx's; Influx Preview takes no other argument.
        for script, args in (("preview-testflight.sh", ("--upload",)), ("preview-testflight.sh", ("--app", "other")),
                             ("preview-testflight.sh", ("--app",)), ("influx-testflight.sh", ("--dry-run",))):
            with self.subTest(script=script, args=args):
                result = self.run_script(script, *args)
                self.assertEqual(result.returncode, 2)
                self.assertEqual(result.stdout, "")
                self.assertIn("usage:", result.stderr)
        # A build is its commit: a changed working tree stops either app.
        (self.repo / "change").write_text("not committed\n")
        for script in ("preview-testflight.sh", "influx-testflight.sh"):
            with self.subTest(script=script):
                result = self.run_script(script, "--print")
                self.assertEqual(result.returncode, 2)
                self.assertEqual(result.stdout, "")
                self.assertIn("the working tree has changes", result.stderr)


if __name__ == "__main__":
    unittest.main()
