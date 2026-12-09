#!/usr/bin/env python3
"""Tests for ci_scripts/sync_server_config.sh, which Xcode Cloud's post-clone
hook runs to name Influx Sync's server for a Release build. They run offline
and on Linux. Standard library only."""
from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "ci_scripts" / "sync_server_config.sh"


class SyncServerConfigTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.out = self.tmp / "Sync.local.xcconfig"

    def run_script(self, server: str | None) -> subprocess.CompletedProcess[str]:
        env = {k: v for k, v in os.environ.items() if k != "INFLUX_SYNC_SERVER"}
        if server is not None:
            env["INFLUX_SYNC_SERVER"] = server
        return subprocess.run([str(SCRIPT), str(self.out)], env=env,
                              capture_output=True, text=True, check=False)

    def test_unset_writes_nothing(self) -> None:
        for server in (None, ""):
            with self.subTest(server=server):
                result = self.run_script(server)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout, "ci_post_clone: Influx Sync server: unset\n")
                self.assertEqual(result.stderr, "")
                self.assertFalse(self.out.exists())

    def test_set_writes_a_release_only_setting(self) -> None:
        cases = {
            "https://sync.example.com": "https:/$()/sync.example.com",
            "https://sync.example.com:8443": "https:/$()/sync.example.com:8443",
        }
        for server, written in cases.items():
            with self.subTest(server=server):
                result = self.run_script(server)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout, "ci_post_clone: Influx Sync server: set\n")
                self.assertEqual(result.stderr, "")
                self.assertNotIn("example.com", result.stdout)
                self.assertEqual(
                    self.out.read_text(),
                    "// Written by ci_scripts/sync_server_config.sh on Xcode Cloud. Never commit it.\n"
                    f"INFLUX_SYNC_SERVER[config=Release] = {written}\n",
                )
                # No // left in the value, which an .xcconfig reads as a comment.
                self.assertNotIn("//", self.out.read_text().splitlines()[1])
                # Nothing left behind but the file itself.
                self.assertEqual(list(self.tmp.iterdir()), [self.out])

    def test_malformed_value_is_refused_without_echo(self) -> None:
        bad = [
            "http://sync.example.com",
            "https://sync.example.com/",
            "https://sync.example.com/v1",
            "https://sync.example.com?x=1",
            "https://user@sync.example.com",
            "https://localhost",
            "https://sync.example.com:",
            "sync.example.com",
            " https://sync.example.com",
            "https://sync.example.com ",
            "https://$(touch pwned).example.com",
            "https://sync.example.com\nINFLUX_SYNC_PRODUCT = sneaky.example.com",
            "https://sync.example.com\r",
            "https://-sync.example.com",
        ]
        for server in bad:
            with self.subTest(server=server):
                result = self.run_script(server)
                self.assertEqual(result.returncode, 2)
                self.assertEqual(result.stdout, "")
                self.assertEqual(
                    result.stderr,
                    "ci_post_clone: INFLUX_SYNC_SERVER must be an https origin with no path, "
                    "such as https://sync.example.com; stopping\n",
                )
                self.assertNotIn("sneaky", result.stderr)
                self.assertFalse(self.out.exists())
                self.assertEqual(list(self.tmp.iterdir()), [])

    def test_refusal_keeps_an_earlier_file(self) -> None:
        self.out.write_text("earlier\n")
        result = self.run_script("http://sync.example.com")
        self.assertEqual(result.returncode, 2)
        self.assertEqual(self.out.read_text(), "earlier\n")


if __name__ == "__main__":
    unittest.main()
