#!/usr/bin/env python3
"""Tests for scripts/test-mac/install-builds.sh, with stand-ins for the macOS
tools it uses, so they run offline and on Linux. Standard library only.

A "zip" here is a text file naming a fixture app folder; the ditto stand-in
copies that folder out. A fixture app's Info.plist is just its build number,
and its `signer` file holds what the codesign stand-in accepts."""
from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "test-mac" / "install-builds.sh"
TEAM = "TEAMID1234"

STUBS = {
    # ditto -x -k <zip> <dest>
    "ditto": 'cp -R "$(cat "$3")" "$4/"',
    # codesign --verify --deep --strict -R=<requirement> <app>
    "codesign": 'req="${4#-R=}"; [[ "$req" == *"$(cat "$5/signer")"* ]]',
    # PlistBuddy -c "Print :CFBundleVersion" <app>/Contents/Info.plist
    "PlistBuddy": '[[ -f "$3" ]] && cat "$3"',
    # Running until something asks it to quit.
    "pgrep": '[[ -e "$RUNNING" ]]',
    "osascript": 'echo "osascript $*" >>"$CALLS"; rm -f "$RUNNING"',
    "pkill": 'rm -f "$RUNNING"',
    "open": 'echo "open $*" >>"$CALLS"',
    "xattr": "true",
    "scutil": 'echo test-mac',
}


class InstallBuildsTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        self.share = self.tmp / "share"
        self.apps = self.tmp / "apps"
        self.state = self.tmp / "state"
        bin_dir = self.tmp / "bin"
        for d in (self.share, self.apps, bin_dir):
            d.mkdir()
        for name, body in STUBS.items():
            stub = bin_dir / name
            stub.write_text(f"#!/usr/bin/env bash\n{body}\n")
            stub.chmod(0o755)
        self.running = self.tmp / "running"
        self.calls = self.tmp / "calls"
        self.environ = dict(
            os.environ,
            PATH=f"{bin_dir}:{os.environ['PATH']}",
            INFLUX_MAC_SHARE=str(self.share),
            INFLUX_MAC_TEAM=TEAM,
            INFLUX_MAC_APPS=str(self.apps),
            INFLUX_MAC_STATE=str(self.state),
            INFLUX_MAC_PLISTBUDDY=str(bin_dir / "PlistBuddy"),
            RUNNING=str(self.running),
            CALLS=str(self.calls),
        )
        self.age = 0

    def tearDown(self) -> None:
        subprocess.run(["rm", "-rf", str(self.tmp)], check=True)

    def build(self, zip_name: str, app: str, bundle: str, version: str, team: str = TEAM) -> None:
        """Leaves a zip in the share, each one newer than the one before."""
        fixture = self.tmp / "fixtures" / zip_name / f"{app}.app"
        (fixture / "Contents").mkdir(parents=True)
        (fixture / "Contents" / "Info.plist").write_text(version)
        (fixture / "signer").write_text(f'"{team}" and identifier "{bundle}"')
        zip_path = self.share / zip_name
        zip_path.write_text(str(fixture))
        self.age += 10
        os.utime(zip_path, (1_000_000 + self.age, 1_000_000 + self.age))

    def installed(self, app: str) -> str | None:
        plist = self.apps / f"{app}.app" / "Contents" / "Info.plist"
        return plist.read_text() if plist.exists() else None

    def log(self) -> list[str]:
        path = self.share / "influx-mac-install-status.log"
        if not path.exists():
            return []
        return [line.split(" ", 2)[2] for line in path.read_text().splitlines()]

    def run_installer(self) -> None:
        run = subprocess.run(["bash", str(SCRIPT)], env=self.environ, text=True,
                             capture_output=True, timeout=60)
        self.assertEqual(run.returncode, 0, run.stderr)

    def test_installs_the_newest_build_of_each_app(self) -> None:
        self.build("Influx-aaaaaaa.zip", "Influx", "dev.bespokebits.influx", "19.1")
        self.build("Influx-bbbbbbb.zip", "Influx", "dev.bespokebits.influx", "19.2")
        # Newest of all, but Influx Preview's: never taken for Influx.
        self.build("Influx-Preview-ccccccc.zip", "Influx Preview", "dev.bespokebits.influx.preview", "2611261800")
        self.run_installer()
        self.assertEqual(self.installed("Influx"), "19.2")
        self.assertEqual(self.installed("Influx Preview"), "2611261800")
        self.assertEqual(self.log(), [
            "installed Influx-bbbbbbb.zip build 19.2",
            "installed Influx-Preview-ccccccc.zip build 2611261800",
        ])
        self.assertTrue((self.share / "influx-mac-heartbeat").exists())

    def test_a_zip_is_acted_on_once(self) -> None:
        self.build("Influx-aaaaaaa.zip", "Influx", "dev.bespokebits.influx", "19.1")
        self.run_installer()
        self.run_installer()
        self.assertEqual(len(self.log()), 1)
        self.build("Influx-bbbbbbb.zip", "Influx", "dev.bespokebits.influx", "19.2")
        self.run_installer()
        self.assertEqual(self.installed("Influx"), "19.2")
        self.assertTrue((self.state / "previous" / "Influx.app").is_dir())

    def test_a_rebuild_at_the_same_commit_is_installed(self) -> None:
        self.build("Influx-aaaaaaa.zip", "Influx", "dev.bespokebits.influx", "19.1")
        self.run_installer()
        subprocess.run(["rm", "-rf", str(self.tmp / "fixtures" / "Influx-aaaaaaa.zip")], check=True)
        # Same name, written again later with a higher build number.
        self.build("Influx-aaaaaaa.zip", "Influx", "dev.bespokebits.influx", "19.2")
        self.run_installer()
        self.assertEqual(self.installed("Influx"), "19.2")
        self.assertEqual(self.log(), [
            "installed Influx-aaaaaaa.zip build 19.1",
            "installed Influx-aaaaaaa.zip build 19.2",
        ])

    def test_refuses_another_signer(self) -> None:
        self.build("Influx-aaaaaaa.zip", "Influx", "dev.bespokebits.influx", "19.1", team="OTHERTEAM9")
        self.run_installer()
        self.run_installer()
        self.assertIsNone(self.installed("Influx"))
        self.assertEqual(self.log(), [f"refused Influx-aaaaaaa.zip: not signed by team {TEAM} as dev.bespokebits.influx"])

    def test_refuses_another_apps_bundle_id(self) -> None:
        self.build("Influx-aaaaaaa.zip", "Influx", "dev.bespokebits.influx.preview", "19.1")
        self.run_installer()
        self.assertIsNone(self.installed("Influx"))

    def test_never_replaces_a_later_build(self) -> None:
        (self.apps / "Influx.app" / "Contents").mkdir(parents=True)
        (self.apps / "Influx.app" / "Contents" / "Info.plist").write_text("20")
        self.build("Influx-aaaaaaa.zip", "Influx", "dev.bespokebits.influx", "19.2611261810")
        self.run_installer()
        self.assertEqual(self.installed("Influx"), "20")
        self.assertEqual(self.log(), ["skipped Influx-aaaaaaa.zip: build 19.2611261810 is not above the installed 20"])

    def test_quits_a_running_app_and_opens_it_again(self) -> None:
        self.running.touch()
        self.build("Influx-aaaaaaa.zip", "Influx", "dev.bespokebits.influx", "19.1")
        self.run_installer()
        self.assertEqual(self.installed("Influx"), "19.1")
        calls = self.calls.read_text()
        self.assertIn('tell application id "dev.bespokebits.influx" to quit', calls)
        self.assertIn(f"open {self.apps}/Influx.app", calls)
        self.assertEqual(self.log(), ["installed Influx-aaaaaaa.zip build 19.1; app running"])

    def test_waits_quietly_without_the_share(self) -> None:
        self.environ["INFLUX_MAC_SHARE"] = str(self.tmp / "not-mounted")
        self.run_installer()
        self.run_installer()
        notes = (self.state / "installer.log").read_text().splitlines()
        self.assertEqual(len(notes), 1)
        self.assertIn("can't read", notes[0])


if __name__ == "__main__":
    unittest.main()
