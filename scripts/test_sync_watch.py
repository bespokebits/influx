"""Run the device watcher against timestamped timeline observations."""
import contextlib
from datetime import datetime, timezone
import importlib.util
import io
from pathlib import Path
import sys
import unittest
from unittest.mock import patch


spec = importlib.util.spec_from_file_location("sync_watch", Path(__file__).with_name("sync-watch.py"))
watch = importlib.util.module_from_spec(spec)
spec.loader.exec_module(watch)


class WatchTests(unittest.TestCase):
    def run_watch(self, phone_report, skew="0", mac_until=float("inf")):
        start = 1_000
        now = start

        def sleep(seconds):
            nonlocal now
            now += seconds

        def prefs(target, bundle):
            at, view, row = (min(now, mac_until), "all", "new") if target == "mac" else phone_report(now)
            timestamp = datetime.fromtimestamp(at, timezone.utc).isoformat()
            return {"InfluxTimelineProbe": {"at": timestamp, "view": view, "place": row, "placeDate": "move"}}

        output = io.StringIO()
        args = ["sync-watch", "--minutes", "0.5", "--interval", "5", "--budget", "10", "--skew", skew, "mac", "phone"]
        with patch.object(watch, "read_prefs", prefs), patch.object(sys, "argv", args), \
             patch.object(watch.time, "time", lambda: now), patch.object(watch.time, "sleep", sleep), \
             contextlib.redirect_stdout(output):
            status = watch.main()
        return status, output.getvalue()

    def test_a_silent_phone_cannot_confirm_or_disprove_delivery(self):
        status, report = self.run_watch(lambda _: (900, "all", "old"))
        self.assertEqual(status, 1)
        self.assertIn("waiting for fresh observations", report)
        self.assertIn("unconfirmed within this run", report)
        self.assertNotIn("missing from a reporting copy", report)
        self.assertNotIn("DIFFER", report)

    def test_fresh_observations_must_describe_the_same_view(self):
        status, report = self.run_watch(lambda now: (now, "bookmarks", "new"))
        self.assertEqual(status, 1)
        self.assertIn("different views", report)
        self.assertNotIn("reached all in", report)

    def test_a_fresh_disagreement_after_the_deadline_is_a_miss(self):
        status, report = self.run_watch(lambda now: (now, "all", "old"))
        self.assertEqual(status, 1)
        self.assertIn("DIFFER", report)
        self.assertIn("missing from a reporting copy after the deadline", report)

    def test_an_old_place_reported_before_the_deadline_is_not_a_miss(self):
        # Both copies went quiet 8 s after the move, before the deadline, or so
        # soon after it that their clocks may differ by as much. Neither can
        # say that it still lacked the other's place once the time was up.
        for quiet in (8, 10, 12):
            with self.subTest(quiet=quiet):
                status, report = self.run_watch(
                    lambda now: (min(now, 1_000 + quiet), "all", "old"), skew="2", mac_until=1_000 + quiet)
                self.assertEqual(status, 1)
                self.assertIn("unconfirmed within this run", report)
                self.assertNotIn("missing from a reporting copy", report)

    def test_a_disagreement_past_the_deadline_and_the_skew_is_a_miss(self):
        status, report = self.run_watch(lambda now: (min(now, 1_013), "all", "old"), skew="2", mac_until=1_013)
        self.assertEqual(status, 1)
        self.assertIn("missing from a reporting copy after the deadline", report)

    def test_a_matching_move_observed_in_time_passes(self):
        status, report = self.run_watch(lambda now: (now, "all", "new"))
        self.assertEqual(status, 0)
        self.assertIn("reached all in", report)


if __name__ == "__main__":
    unittest.main()
