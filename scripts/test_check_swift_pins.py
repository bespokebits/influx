"""Exercise the client release decision without contacting the package host."""
import contextlib
from datetime import datetime, timezone
import importlib.util
import io
import json
from pathlib import Path
import sys
import unittest
from unittest.mock import patch


class SharedReleaseTests(unittest.TestCase):
    def check_pin(self, *, package="InfluxKit", url="https://github.com/bespokebits/SharedContracts.git",
                  version="1.0.0", sha="a2f19a5bca2b94bcf6447f68db0bfd83b48b1a71", tag=None,
                  at="2026-12-20T00:00:00Z", published=True, requirement="exact", days=14,
                  inherited=False, client_sha=None):
        spec = importlib.util.spec_from_file_location("pins", Path(__file__).with_name("check-swift-pins.py"))
        checker = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(checker)
        manifest = f'.package(url: "{url}", {requirement}: "{version}")'
        resolved = json.dumps({"version": 3, "pins": [{
            "identity": "sharedcontracts", "location": url, "kind": "remoteSourceControl",
            "state": {"version": version, "revision": sha},
        }]})
        def read(path):
            if path == "server/sync-server/Package.swift" and inherited:
                return '.package(path: "../../InfluxKit")'
            if path == "InfluxKit/Package.resolved" and client_sha:
                return resolved.replace(sha, client_sha)
            return manifest if path.endswith(".swift") else resolved

        release = (datetime(2026, 12, 19, tzinfo=timezone.utc), tag or sha) if published else None
        args = ["check-swift-pins.py", "--package", package, "--copy", "Package.resolved",
                "--at", at, "--days", str(days)]
        with patch.object(sys, "argv", args), contextlib.redirect_stdout(io.StringIO()), \
                patch.object(checker, "read", side_effect=read), \
                patch.object(checker, "release_pin", return_value=release) as lookup:
            result = checker.main()
            lookup.assert_called_once_with(url, version)
            return result

    def test_only_reviewed_client_release_can_shorten_the_wait(self):
        self.assertEqual(self.check_pin(), 0)
        for change in [
            dict(package="server/sync-server"), dict(url="https://github.com/other/SharedContracts.git"),
            dict(version="1.0.1"), dict(sha="a" * 40), dict(tag="b" * 40),
            dict(published=False), dict(requirement="from"), dict(days=30),
            dict(at="2026-12-18T12:00:00Z"), dict(at="2027-01-01T04:00:00Z"),
        ]:
            with self.subTest(change=change):
                self.assertEqual(self.check_pin(**change), 1)

    def test_sync_can_only_inherit_the_same_client_pin(self):
        args = dict(package="server/sync-server", inherited=True)
        self.assertEqual(self.check_pin(**args), 0)
        self.assertEqual(self.check_pin(**args, client_sha="c" * 40), 1)
        self.assertEqual(self.check_pin(**args, requirement="from"), 1)
        self.assertEqual(self.check_pin(**args, sha="d" * 40), 1)

    def test_normal_age_check_applies_after_expiration(self):
        self.assertEqual(self.check_pin(at="2027-01-02T00:00:00Z"), 0)
        self.assertEqual(self.check_pin(at="2027-01-02T00:00:00Z", tag="b" * 40), 1)


if __name__ == "__main__":
    unittest.main()
