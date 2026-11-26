#!/usr/bin/env python3
"""Tests for scripts/device-install-queue.sh, with a fake install command in
place of devicectl, so they run offline and on Linux. Standard library only."""
from __future__ import annotations

import os
import signal
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "device-install-queue.sh"
DEVICE = "test-iphone"
INFLUX = "dev.example.influx"
PREVIEW = "dev.example.influx.preview"

# The fake install: appends "<device> <label of the app's build>" to INSTALLS,
# then exits with the first line of OUTCOME (0 when there is none). A line
# "stage" queues another build first, as a build finishing mid-install would.
FAKE = """#!/usr/bin/env bash
set -u
outcome=0
if [[ -s "$OUTCOME" ]]; then
  outcome="$(head -n1 "$OUTCOME")"; sed -i.bak 1d "$OUTCOME"
fi
echo "$1 $(cat "$(dirname "$2")/label")" >>"$INSTALLS"
if [[ "$outcome" == stage ]]; then
  "$QUEUE" stage "$1" "$BUNDLE" "$LATE_APP" late >/dev/null
  outcome=1
fi
[[ "$outcome" == 0 ]] || echo "ERROR: The device is not connected." >&2
exit "$outcome"
"""


class QueueTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        self.state = self.tmp / "state"
        self.installs = self.tmp / "installs"
        self.outcome = self.tmp / "outcome"
        fake = self.tmp / "fake-install"
        fake.write_text(FAKE)
        fake.chmod(0o755)
        self.environ = dict(
            os.environ,
            INFLUX_LOCAL_BUILD_STATE=str(self.state),
            INFLUX_INSTALL_CMD=str(fake),
            # The phone is out of reach unless a test says otherwise.
            INFLUX_REACH_CMD="false",
            INFLUX_INSTALL_RETRY_SECONDS="1",
            INSTALLS=str(self.installs),
            OUTCOME=str(self.outcome),
            QUEUE=str(SCRIPT),
            BUNDLE=INFLUX,
            LATE_APP=str(self.app("late")),
        )

    def tearDown(self) -> None:
        subprocess.run(["rm", "-rf", str(self.tmp)], check=True)

    def app(self, name: str) -> Path:
        app = self.tmp / "built" / name / "Influx.app"
        app.mkdir(parents=True, exist_ok=True)
        (app / "Info.plist").write_text(name)
        return app

    def run_queue(self, *args: str, timeout: float = 30) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["bash", str(SCRIPT), *args], env=self.environ, text=True,
            capture_output=True, timeout=timeout,
        )

    def stage(self, name: str, bundle: str = INFLUX) -> str:
        run = self.run_queue("stage", DEVICE, bundle, str(self.app(name)), name)
        self.assertEqual(run.returncode, 0, run.stderr)
        return run.stdout.strip()

    def queue(self, bundle: str = INFLUX) -> Path:
        return self.state / "ios" / DEVICE / bundle

    def installed(self) -> list[str]:
        if not self.installs.exists():
            return []
        return [line.split(" ", 1)[1] for line in self.installs.read_text().splitlines()]

    def test_installs_the_queued_build_and_empties_the_queue(self) -> None:
        build = self.stage("a")
        run = self.run_queue("wait", DEVICE, INFLUX)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("done: a is on the iPhone", run.stdout)
        self.assertEqual(self.installed(), ["a"])
        self.assertFalse((self.queue() / "current").exists())
        self.assertFalse((self.queue() / "builds" / build).exists())

    def test_the_built_app_can_go_once_staged(self) -> None:
        self.stage("a")
        subprocess.run(["rm", "-rf", str(self.tmp / "built")], check=True)
        run = self.run_queue("wait", DEVICE, INFLUX)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(self.installed(), ["a"])

    def test_an_unreachable_phone_keeps_the_build(self) -> None:
        build = self.stage("a")
        self.outcome.write_text("1\n1\n")
        run = self.run_queue("wait", DEVICE, INFLUX, "--attempts", "2")
        self.assertEqual(run.returncode, 75, run.stderr)
        self.assertIn("not installed yet (try 2): ERROR: The device is not connected.", run.stdout)
        self.assertEqual((self.queue() / "current").read_text().strip(), build)
        self.assertTrue((self.queue() / "builds" / build / "Influx.app").is_dir())
        # The next waiter installs it.
        run = self.run_queue("wait", DEVICE, INFLUX)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(self.installed(), ["a", "a", "a"])

    def test_retries_until_the_phone_answers(self) -> None:
        self.stage("a")
        self.outcome.write_text("1\n1\n0\n")
        run = self.run_queue("wait", DEVICE, INFLUX)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(self.installed(), ["a", "a", "a"])
        self.assertIn("done: a is on the iPhone", run.stdout)

    def test_stops_when_the_phone_answers_but_refuses(self) -> None:
        build = self.stage("a")
        self.outcome.write_text("1\n")
        self.environ["INFLUX_REACH_CMD"] = "true"
        self.environ["INFLUX_INSTALL_RETRY_SECONDS"] = "600"
        run = self.run_queue("wait", DEVICE, INFLUX)
        self.assertEqual(run.returncode, 1, run.stderr)
        self.assertIn("answered but did not install a: ERROR: The device is not connected.", run.stdout)
        self.assertIn("stays queued", run.stderr)
        self.assertEqual(self.installed(), ["a"])
        self.assertEqual((self.queue() / "current").read_text().strip(), build)

    def test_a_newer_build_replaces_a_queued_one(self) -> None:
        old = self.stage("a")
        self.stage("b")
        self.assertFalse((self.queue() / "builds" / old).exists())
        run = self.run_queue("wait", DEVICE, INFLUX)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(self.installed(), ["b"])

    def test_a_build_queued_mid_install_is_tried_at_once(self) -> None:
        self.stage("a")
        self.outcome.write_text("stage\n0\n")
        self.environ["INFLUX_INSTALL_RETRY_SECONDS"] = "600"
        start = time.monotonic()
        run = self.run_queue("wait", DEVICE, INFLUX, timeout=60)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertLess(time.monotonic() - start, 30)
        self.assertEqual(self.installed(), ["a", "late"])
        self.assertFalse((self.queue() / "current").exists())

    def test_builds_staged_at_once_leave_one_whole_build(self) -> None:
        apps = [self.app(f"b{i}") for i in range(6)]
        runs = [
            subprocess.Popen(
                ["bash", str(SCRIPT), "stage", DEVICE, INFLUX, str(app), app.parent.name],
                env=self.environ, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            )
            for app in apps
        ]
        for run in runs:
            run.communicate(timeout=60)
            self.assertEqual(run.returncode, 0)
        current = (self.queue() / "current").read_text().strip()
        self.assertTrue((self.queue() / "builds" / current / "Influx.app").is_dir())
        self.assertEqual([p.name for p in (self.queue() / "builds").iterdir()], [current])

    def test_each_app_has_its_own_queue(self) -> None:
        self.stage("influx", INFLUX)
        self.stage("preview", PREVIEW)
        self.assertTrue((self.queue(INFLUX) / "current").exists())
        run = self.run_queue("wait", DEVICE, PREVIEW)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(self.installed(), ["preview"])
        self.assertTrue((self.queue(INFLUX) / "current").exists())

    def test_one_waiter_per_queue(self) -> None:
        self.stage("a")
        self.outcome.write_text("1\n" * 100)
        self.environ["INFLUX_INSTALL_RETRY_SECONDS"] = "600"
        first = subprocess.Popen(
            ["bash", str(SCRIPT), "wait", DEVICE, INFLUX], env=self.environ, text=True,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True,
        )
        try:
            deadline = time.monotonic() + 20
            while not self.installed() and time.monotonic() < deadline:
                time.sleep(0.1)
            run = self.run_queue("wait", DEVICE, INFLUX)
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertIn("already installing", run.stdout)
            self.assertEqual(self.installed(), ["a"])
        finally:
            os.killpg(first.pid, signal.SIGTERM)
            first.communicate(timeout=10)

    def test_waiters_started_at_once_install_once(self) -> None:
        self.stage("a")
        self.outcome.write_text("1\n" * 100)
        self.environ["INFLUX_INSTALL_RETRY_SECONDS"] = "600"
        waiters = [
            subprocess.Popen(
                ["bash", str(SCRIPT), "wait", DEVICE, INFLUX], env=self.environ, text=True,
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True,
            )
            for _ in range(6)
        ]
        try:
            time.sleep(5)
            self.assertEqual(self.installed(), ["a"])
            left = sum(1 for w in waiters if w.poll() is not None)
            self.assertEqual(left, 5)
        finally:
            for w in waiters:
                if w.poll() is None:
                    os.killpg(w.pid, signal.SIGTERM)
                w.communicate(timeout=10)

    def test_a_killed_waiter_leaves_no_lock(self) -> None:
        self.stage("a")
        self.outcome.write_text("1\n")
        self.environ["INFLUX_INSTALL_RETRY_SECONDS"] = "600"
        first = subprocess.Popen(
            ["bash", str(SCRIPT), "wait", DEVICE, INFLUX], env=self.environ, text=True,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True,
        )
        deadline = time.monotonic() + 20
        while not self.installed() and time.monotonic() < deadline:
            time.sleep(0.1)
        os.killpg(first.pid, signal.SIGKILL)
        first.communicate(timeout=10)
        run = self.run_queue("wait", DEVICE, INFLUX)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(self.installed(), ["a", "a"])
        self.assertIn("done: a is on the iPhone", run.stdout)

    def test_nothing_queued(self) -> None:
        run = self.run_queue("wait", DEVICE, INFLUX)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("nothing queued", run.stdout)
        self.assertEqual(self.installed(), [])

    def test_refuses_an_id_that_is_not_one_path_part(self) -> None:
        for bad in ("../x", "a/b", "", ".hidden"):
            run = self.run_queue("stage", bad, INFLUX, str(self.app("a")), "a")
            self.assertEqual(run.returncode, 2, bad)
        self.assertFalse((self.state / "x").exists())


if __name__ == "__main__":
    unittest.main()
