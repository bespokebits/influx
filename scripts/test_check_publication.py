#!/usr/bin/env python3
"""Tests for scripts/check-publication.py: python3 scripts/test_check_publication.py

This file is scanned by the check too, so every sample that should match is
built from pieces at run time and never appears whole in the source.
"""
from __future__ import annotations

import importlib.util
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import textwrap
import unittest
import zlib
from pathlib import Path
from random import Random

HERE = Path(__file__).resolve().parent
SCRIPT = HERE / "check-publication.py"

spec = importlib.util.spec_from_file_location("check_publication", SCRIPT)
cp = importlib.util.module_from_spec(spec)
sys.modules["check_publication"] = cp
spec.loader.exec_module(cp)

AT = "@"
DOT = "."
# A personal term for the tests; the real list is never read (HOME is moved).
TERM = "Zed" + "quist"


def hits(text: str) -> list[str]:
    return [name for name, regex in cp.PATTERNS if regex.search(text)]


class PatternTests(unittest.TestCase):
    def test_matches(self) -> None:
        cases = {
            "private-network-name": [
                "ssh build" + DOT + "tail1234" + DOT + "ts" + DOT + "net",
                "the " + "tail" + "net",
                "http://printer" + DOT + "local/",
                "nas" + DOT + "home" + DOT + "arpa",
                "db" + DOT + "internal:5432",
            ],
            "home-directory-path": [
                "/" + "Users/alex/code",
                "cd /" + "Users/alex",
                "HOME=/" + "home/alex\n",
                "/" + "home/alex/.ssh",
                "see " + "~" + "alex/notes",
            ],
            "private-ipv4": ["10" + ".1.2.3", "192" + ".168.0.10", "172" + ".20.0.1", "100" + ".100.1.1"],
            "ipv6-ula": ["fd" + "12:3456:789a::1"],
            "secret-store-reference": [
                "op" + ":/" + "/Private/Item/field",
                "1Pass" + "word item",
                "tool " + "--" + "item \"Thing\"",
                "vault" + " > Some Item",
                "private" + " > Signing Key",
            ],
            "email-address": [
                "alex" + AT + "gmail" + DOT + "com", "a.b+c" + AT + "corp" + DOT + "io",
                # A real domain that only starts like a reserved one.
                "jane" + AT + "test-corp" + DOT + "com",
                "jane" + AT + "example-hosting" + DOT + "net",
                "jane" + AT + "dev" + DOT + "test" + DOT + "realcorp" + DOT + "com",
            ],
            "sammy-host": ["https://staging" + DOT + "heysammy" + DOT + "app/v1"],
            "device-identifier": ["0000" + "8130-001A2B3C4D5E6F70"],
            "ask-code": ["per " + "K" + "339"],
        }
        for name, samples in cases.items():
            for sample in samples:
                with self.subTest(name=name, sample=sample):
                    self.assertIn(name, hits(sample))

    def test_leaves_alone(self) -> None:
        for sample in [
            "Configs/Debug" + DOT + "local" + DOT + "xcconfig",
            ".cache" + DOT + "local",
            "let ch = (e & f) ^ (~e & g)",
            "b" + DOT + "internal}",
            "~/" + ".config/influx/devices.conf",
            "/" + "Users/runner/work",
            "/" + "Users/Shared/x",
            "/" + "Users/runner",
            "10.15.7",
            "v1." + "10" + ".0.1.2",
            "8.8.8.8",
            "alex" + AT + "example" + DOT + "com",
            "me" + AT + "example" + DOT + "social",
            "me" + AT + "mail" + DOT + "example" + DOT + "co" + DOT + "uk",
            "me" + AT + "host" + DOT + "test",
            "me" + AT + "host" + DOT + "invalid.",
            "Write to alex" + AT + "example" + DOT + "com.",
            "12+bot" + AT + "users.noreply.github" + DOT + "com",
            "noreply" + AT + "github" + DOT + "com",
            "git" + AT + "github" + DOT + "com:org/repo",
            "icon" + AT + "2x" + DOT + "png",
            "System Settings > Privacy & Security > Files & Folders > bash > Network Volumes",
            "if count > limit { return }",
            "4K video at 60fps",
            "https://api" + DOT + "heysammy" + DOT + "app",
            "A1B2C3D4-0000-1111-2222-333344445555",
        ]:
            with self.subTest(sample=sample):
                self.assertEqual(hits(sample), [])

    def test_terms_whole_word_and_edges(self) -> None:
        terms = cp.Terms([("t1", "alpha"), ("t2", "beta#")])
        self.assertEqual(terms.search("ALPHA-host"), ["t1"])
        self.assertEqual(terms.search("alphabet"), [])
        self.assertEqual(terms.search("see beta#12"), ["t2"])


class RepoTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name) / "repo"
        self.home = Path(self.tmp.name) / "home"
        self.root.mkdir()
        self.home.mkdir()
        self.git("init", "-q", "-b", "main")
        (self.root / "README.md").write_text("hello\n")
        self.commit("first")

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def git(self, *args: str) -> str:
        return subprocess.run(
            ["git", "-c", "user.name=t", "-c", "user.email=t" + AT + "example.com",
             "-c", "commit.gpgsign=false", *args],
            cwd=self.root, check=True, capture_output=True, text=True,
        ).stdout

    def commit(self, message: str) -> None:
        self.git("add", "-A")
        self.git("commit", "-q", "-m", message)

    def child_env(self, terms: str | None = TERM) -> dict[str, str]:
        """The check's environment: a moved HOME, and only the test's terms."""
        env = {k: v for k, v in os.environ.items() if not k.startswith("INFLUX_PUBLICATION")}
        env["HOME"] = str(self.home)
        if terms is not None:
            env["INFLUX_PUBLICATION_TERMS"] = terms
        return env

    def run_check(self, *args: str, terms: str | None = TERM) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(SCRIPT), "--root", str(self.root), *args],
            capture_output=True, text=True, env=self.child_env(terms),
        )

    def test_clean_tree_passes(self) -> None:
        result = self.run_check()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("layers 1 and 2", result.stdout)

    @unittest.skipUnless((cp.ROOT / cp.PRIVATE_LIST).is_file(), "the public copy has no private runners")
    def test_runner_names_stay_out_of_public_ci_even_without_personal_terms(self) -> None:
        self.assertTrue(cp.RUNNER_NAMES)
        path = self.root / ".github/workflows/ci.yml"
        path.parent.mkdir(parents=True)
        for name in cp.RUNNER_NAMES:
            path.write_text(f"runs-on: {name}\n")
            self.git("add", ".github/workflows/ci.yml")
            result = self.run_check(terms=None)
            self.assertEqual(result.returncode, 1)
            self.assertIn("ci.yml:1: layer 1 private-runner", result.stdout)
            self.assertNotIn(name, result.stdout + result.stderr)

    def test_no_list_says_so_once_and_runs_layer_one(self) -> None:
        result = self.run_check(terms=None)
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stderr.count("no personal list"), 1)
        self.assertIn("(layer 1)", result.stdout)

    def test_personal_term_fails_without_printing_it(self) -> None:
        (self.root / "notes.md").write_text("one\nask " + TERM.lower() + " later\n")
        self.git("add", "notes.md")
        result = self.run_check()
        self.assertEqual(result.returncode, 1)
        self.assertIn("notes.md:2: layer 2 personal-term:env1", result.stdout)
        self.assertNotIn(TERM.lower(), (result.stdout + result.stderr).lower())

    def test_term_file_line_number(self) -> None:
        (self.home / ".config" / "influx").mkdir(parents=True)
        (self.home / ".config" / "influx" / "publication-terms").write_text("# comment\n\n" + TERM + "\n")
        (self.root / "a.txt").write_text(TERM + "\n")
        self.git("add", "a.txt")
        result = self.run_check(terms=None)
        self.assertEqual(result.returncode, 1)
        self.assertIn("a.txt:1: layer 2 personal-term:3", result.stdout)

    def test_layer_one_names_pattern_not_text(self) -> None:
        address = "192" + ".168.4.4"
        (self.root / "cfg.txt").write_text("host " + address + "\n")
        self.git("add", "cfg.txt")
        result = self.run_check()
        self.assertEqual(result.returncode, 1)
        self.assertIn("cfg.txt:1: layer 1 private-ipv4", result.stdout)
        self.assertNotIn(address, result.stdout + result.stderr)

    def test_allowlist_is_exact_and_unused_entries_are_noted(self) -> None:
        address = "10" + ".0.0.1"
        (self.root / "t.swift").write_text('let a = "' + address + '"\nlet b = "10' + '.0.0.2"\n')
        (self.root / "scripts").mkdir()
        allow = self.root / cp.ALLOWLIST
        # The defanged form, as the committed list writes it.
        allow.write_text("t.swift | private-ipv4 | " + address.replace(".", "[.]") + "\n")
        self.git("add", "-A")
        result = self.run_check()
        self.assertEqual(result.returncode, 1)
        self.assertNotIn("t.swift:1:", result.stdout)
        self.assertIn("t.swift:2: layer 1 private-ipv4", result.stdout)

        (self.root / "t.swift").write_text("let a = 1\n")
        fanged = address.replace(".", "[.]")
        allow.write_text(
            "t.swift | private-ipv4 | " + fanged + "\n"
            # A file this copy does not track is not stale.
            "gone.swift | private-ipv4 | " + fanged + "\n"
        )
        result = self.run_check()
        # Unused: noted, not failed, so an exception can land before its code.
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("note: " + cp.ALLOWLIST + ":1: allows nothing", result.stderr)
        self.assertNotIn(":2: allows nothing", result.stderr)

    def test_allowlist_file_is_scanned_like_any_other(self) -> None:
        (self.root / "scripts").mkdir()
        allow = self.root / cp.ALLOWLIST
        # Written plainly, an entry's text is itself a finding.
        allow.write_text("README.md | private-ipv4 | 10" + ".0.0.9\n")
        self.git("add", "-A")
        result = self.run_check()
        self.assertIn(cp.ALLOWLIST + ":1: layer 1 private-ipv4", result.stdout)
        allow.write_text("README.md | ipv6-ula | fd00[:][:]1\n")
        result = self.run_check()
        self.assertNotIn("layer 1", result.stdout)

    def test_every_pattern_can_be_allowed_without_tripping_the_list(self) -> None:
        samples = {
            "ask-code": "K" + "339",
            "device-identifier": "0000" + "8130-001A2B3C4D5E6F70",
            "home-directory-path": "/" + "Users/alex",
            "secret-store-reference": "op" + ":/" + "/x",
        }
        (self.root / "scripts").mkdir()
        (self.root / "x.txt").write_text("\n".join(samples.values()) + "\n")
        patterns = dict(cp.PATTERNS)
        lines = []
        for name, sample in samples.items():
            text = patterns[name].search(sample).group(0)
            # Bracket the second character: enough to break each pattern.
            lines.append(f"x.txt | {name} | {text[0]}[{text[1]}]{text[2:]}")
        (self.root / cp.ALLOWLIST).write_text("\n".join(lines) + "\n")
        self.git("add", "-A")
        result = self.run_check()
        self.assertEqual(result.returncode, 0, result.stdout)

    def test_external_allowlist_replaces_the_scanned_trees_own(self) -> None:
        address = "192" + ".168.7.7"
        (self.root / "scripts").mkdir()
        (self.root / "f.txt").write_text(address + "\n")
        # The scanned tree's own list would allow it; an external list wins.
        (self.root / cp.ALLOWLIST).write_text("f.txt | private-ipv4 | " + address.replace(".", "[.]") + "\n")
        self.git("add", "-A")
        self.assertEqual(self.run_check().returncode, 0)
        main_list = Path(self.tmp.name) / "main-allowlist.txt"
        main_list.write_text("README.md | private-ipv4 | 10[.]1[.]1[.]1\n")
        result = self.run_check("--allowlist", str(main_list))
        self.assertEqual(result.returncode, 1)
        self.assertIn("f.txt:1: layer 1 private-ipv4", result.stdout)
        # An entry the tree no longer needs is a note, not a failure.
        (self.root / "f.txt").write_text("fine\n")
        result = self.run_check("--allowlist", str(main_list))
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("note: " + cp.ALLOWLIST + ":1: allows nothing", result.stderr)

    def test_layer1_only_ignores_any_list_and_says_why_once(self) -> None:
        (self.root / "n.md").write_text(TERM + "\n")
        self.git("add", "-A")
        result = self.run_check("--layer1-only=a fork's pull request gets no secrets")
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(result.stderr.strip().splitlines(), [
            "check-publication: layer 1 only: a fork's pull request gets no secrets"])

    def test_allowlist_rejects_globs(self) -> None:
        (self.root / "scripts").mkdir()
        (self.root / cp.ALLOWLIST).write_text("Tests/* | private-ipv4 | x\n")
        result = self.run_check()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("a path, not a glob", result.stderr)

    def test_messages_title_and_body(self) -> None:
        base = self.git("rev-parse", "HEAD").strip()
        (self.root / "b.txt").write_text("x\n")
        self.commit("Fix it\n\nThanks " + TERM)
        # A body that starts with a list item: CI passes --pr-body=TEXT.
        result = self.run_check("--messages", base + "..HEAD", "--pr-title=fine",
                                "--pr-body=- line\nmail " + "a" + AT + "gmail" + DOT + "com")
        self.assertEqual(result.returncode, 1)
        self.assertRegex(result.stdout, r"commit [0-9a-f]{10} message line:3: layer 2 personal-term:env1")
        self.assertIn("pull request body line:2: layer 1 email-address", result.stdout)
        self.assertNotIn("title", result.stdout)

    def test_staged_reads_the_index(self) -> None:
        (self.root / "README.md").write_text("hello " + TERM + "\n")
        self.assertEqual(self.run_check("--staged").returncode, 0)
        self.git("add", "README.md")
        result = self.run_check("--staged")
        self.assertEqual(result.returncode, 1)
        self.assertIn("README.md:1: layer 2", result.stdout)

    def test_binary_and_path(self) -> None:
        (self.root / "img.bin").write_bytes(b"\x89PNG\0\0" + TERM.encode() + b"\0")
        (self.root / (TERM + "-notes.md")).write_text("ok\nmail " + "a" + AT + "gmail" + DOT + "com\n")
        self.git("add", "-A")
        result = self.run_check()
        self.assertIn("img.bin (binary): layer 2 personal-term:env1", result.stdout)
        self.assertIn("(path): layer 2 personal-term:env1", result.stdout)
        # The term is in the path, and output never shows a term: the path is
        # shown with it cut out, on the path's finding and on one inside the file.
        self.assertIn("[…]-notes.md (path): layer 2 personal-term:env1", result.stdout)
        self.assertIn("[…]-notes.md:2: layer 1 email-address", result.stdout)
        self.assertNotIn(TERM.lower(), (result.stdout + result.stderr).lower())

    def test_a_path_that_layer_one_blocks_is_not_printed(self) -> None:
        address, name = "10" + ".1.2.3", "alex"
        mail = "jane" + AT + "nas" + DOT + "home" + DOT + "arpa"
        home = "/" + "home" + "/" + name
        for path in (f"docs/{address}-notes.md", f"copies{home}/plan.md", f"docs/{mail}/a.md"):
            (self.root / path).parent.mkdir(parents=True, exist_ok=True)
            (self.root / path).write_text("see " + "K" + "339\n")
        before = self.git("rev-parse", "HEAD").strip()
        self.commit("add")
        for option in ([], ["--staged"], ["--since", before], ["--history"]):
            with self.subTest(option=option):
                result = self.run_check(*option)
                output = result.stdout + result.stderr
                self.assertEqual(result.returncode, 1)
                self.assertIn("docs/[…]", output)
                self.assertIn("/[…]/plan.md", output)
                self.assertIn("docs/[…]/a.md", output)
                for private in (address, name, "jane", "nas" + DOT):
                    self.assertNotIn(private, output)

    def test_an_allowed_path_is_shown_whole(self) -> None:
        address = "10" + ".1.2.3"
        (self.root / "scripts").mkdir()
        (self.root / cp.ALLOWLIST).write_text(
            f"{address}.md | private-ipv4 | {address}\n".replace(f"| {address}", "| " + address.replace(".", "[.]")))
        (self.root / f"{address}.md").write_text("see " + "K" + "339\n")
        self.git("add", f"{address}.md")
        self.assertIn(f"{address}.md:1: layer 1 ask-code", self.run_check().stdout)

    def test_text_is_scanned_whatever_its_encoding(self) -> None:
        home = "/" + "Users/alex/code"
        # One NUL does not make a text file binary, nor hide what it splits.
        (self.root / "nul.txt").write_bytes(b"line one\0\n" + home.encode() + b"\n" + TERM[:2].encode() + b"\0" + TERM[2:].encode() + b"\n")
        # UTF-16, with a byte-order mark and without one.
        (self.root / "bom.txt").write_bytes(("ok\n" + home + "\n" + TERM + "\n").encode("utf-16"))
        (self.root / "le.txt").write_bytes(("ok\n" + home + "\n" + TERM + "\n").encode("utf-16-le"))
        (self.root / "be.txt").write_bytes(("ok\n" + home + "\n" + TERM + "\n").encode("utf-16-be"))
        # JSON that writes its slashes escaped.
        (self.root / "escaped.json").write_text('{"path": "' + home.replace("/", "\\/") + '"}\n')
        self.git("add", "-A")
        result = self.run_check()
        self.assertEqual(result.returncode, 1)
        for name in ("nul.txt", "bom.txt", "le.txt", "be.txt"):
            with self.subTest(name=name):
                self.assertIn(name + ":2: layer 1 home-directory-path", result.stdout)
                self.assertIn(name + ":3: layer 2 personal-term:env1", result.stdout)
        self.assertIn("escaped.json:1: layer 1 home-directory-path", result.stdout)

    def test_a_wide_script_does_not_hide_a_word_in_utf16(self) -> None:
        home = "/" + "Users/alex/code"
        # Chinese text has no NUL in its first bytes, so its start does not look like UTF-16.
        words = ("\u6f22" * 5000 + "\n" + TERM + "\n" + home + "\n")
        for codec in ("utf-16-le", "utf-16-be"):
            (self.root / f"{codec}.txt").write_bytes(words.encode(codec))
            # The same with enough plain text at the start to put a NUL there.
            (self.root / f"{codec}-mixed.txt").write_bytes(("ok\n" + words).encode(codec))
        self.git("add", "-A")
        result = self.run_check()
        self.assertEqual(result.returncode, 1)
        for codec in ("utf-16-le", "utf-16-be"):
            with self.subTest(codec=codec):
                self.assertIn(f"{codec}.txt:2: layer 2 personal-term:env1", result.stdout)
                self.assertIn(f"{codec}.txt:3: layer 1 home-directory-path", result.stdout)
                self.assertIn(f"{codec}-mixed.txt", result.stdout)
                self.assertRegex(result.stdout, f"{codec}-mixed.txt.*: layer 2 personal-term:env1")

    def test_a_wrong_guess_at_the_encoding_hides_nothing(self) -> None:
        address = "10" + ".1.2.3"
        words = "see " + TERM + "\nhost " + address + "\n"
        files = {
            "appended.txt": ("hello\n" * 40).encode("utf-16") + words.encode(),
            "appended-no-mark.txt": ("hello\n" * 40).encode("utf-16-le") + words.encode(),
            "lying-mark.txt": b"\xff\xfe" + words.encode(),
            "utf-32.txt": words.encode("utf-32"),
            "fields.txt": b"owner\0" + TERM.encode() + b"\0mode0644\0" + address.encode() + b"\0",
        }
        for name, data in files.items():
            (self.root / name).write_bytes(data)
        self.git("add", "-A")
        output = self.run_check().stdout
        for name in files:
            with self.subTest(name=name):
                self.assertRegex(output, f"{name}:.*: layer 2 personal-term:env1")
                self.assertRegex(output, f"{name}:.*: layer 1 private-ipv4")

    def test_an_accented_term_is_found_in_an_older_encoding(self) -> None:
        for codec in ("utf-8", "cp1252", "mac_roman"):
            (self.root / f"{codec}.txt").write_bytes("see Zo\u00eb Quuxly\n".encode(codec))
        self.git("add", "-A")
        output = self.run_check(terms="Zo\u00eb Quuxly").stdout
        for codec in ("utf-8", "cp1252", "mac_roman"):
            self.assertIn(f"{codec}.txt:1: layer 2", output)

    def test_a_compressed_file_stays_binary(self) -> None:
        # Compressed bytes have few NULs and are not UTF-8: layer 1 must not
        # read patterns into them, only say that it can't see inside.
        packed = zlib.compress(os.urandom(4096) + ("K" + "339 " + "/" + "Users/alex").encode() * 50)
        (self.root / "blob.z").write_bytes(b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR" + packed)
        self.git("add", "-A")
        self.assertEqual(self.run_check().stdout.splitlines(), ["blob.z (binary): layer 1 unreadable-file"])

    def lists(self, public: str = "README.md\nscripts/public-paths.txt\n", private: str = "private/\n") -> None:
        (self.root / "scripts").mkdir(exist_ok=True)
        (self.root / "scripts" / "public-paths.txt").write_text(public)
        (self.root / ".mirror-private-paths").write_text(".mirror-private-paths\n" + private)

    def test_a_new_file_fails_until_a_list_names_it(self) -> None:
        self.lists()
        (self.root / "plan.md").write_text("fine words\n")
        (self.root / "private").mkdir()
        (self.root / "private" / "plan.md").write_text("fine words\n")
        (self.root / "private" / "round.pdf").write_bytes(b"%PDF\xff\xfe\0\0")
        self.git("add", "-A")
        result = self.run_check()
        self.assertEqual(result.stdout.splitlines(), ["plan.md (path): layer 1 not-on-either-list"])
        self.assertIn("scripts/public-paths.txt", result.stderr)
        self.lists(public="README.md\nscripts/public-paths.txt\nplan.md\n")
        self.assertEqual(self.run_check().returncode, 0)

    def test_a_private_file_is_still_scanned_for_words(self) -> None:
        self.lists()
        (self.root / "private").mkdir()
        (self.root / "private" / "plan.md").write_text(TERM + "\n")
        self.git("add", "-A")
        self.assertIn("private/plan.md:1: layer 2", self.run_check().stdout)

    def test_a_folder_line_covers_one_kind_of_file(self) -> None:
        self.lists(public="README.md\nscripts/public-paths.txt\nApp/**.swift\n")
        (self.root / "App" / "Deep").mkdir(parents=True)
        (self.root / "App" / "Deep" / "A.swift").write_text("a\n")
        (self.root / "App" / "Deep" / "launch.md").write_text("a\n")
        (self.root / "App.swift").write_text("a\n")
        self.git("add", "-A")
        self.assertEqual(self.run_check().stdout.splitlines(),
                         ["App.swift (path): layer 1 not-on-either-list",
                          "App/Deep/launch.md (path): layer 1 not-on-either-list"])

    def test_wide_lines_are_refused(self) -> None:
        for line in ("docs/", "docs/*", "**.md", "docs/**", "docs/**.webp", "docs/**.md", "*/**.swift"):
            with self.subTest(line=line):
                self.lists(public=line + "\n")
                result = self.run_check()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("public-paths.txt:1: expected", result.stderr)

    def test_the_source_repository_must_have_both_lists(self) -> None:
        main = Path(self.tmp.name) / "main"
        main.mkdir()
        self.assertEqual(self.run_check().returncode, 0)  # the public copy has neither
        missing = self.run_check("--source-main", str(main))
        self.assertNotEqual(missing.returncode, 0)
        self.assertIn("public-paths.txt is missing", missing.stderr)
        # A branch older than the lists is judged by main's.
        (main / "scripts").mkdir()
        (main / "scripts" / "public-paths.txt").write_text("README.md\n")
        (main / ".mirror-private-paths").write_text("private/\n")
        self.assertEqual(self.run_check("--source-main", str(main)).returncode, 0)

    def test_pictures_carry_nothing_but_the_picture(self) -> None:
        plain = cp.planted_picture()
        def png(name: bytes, body: bytes) -> bytes:
            part = struct.pack(">I", len(body)) + name + body + struct.pack(">I", zlib.crc32(name + body))
            return plain[:33] + part + plain[33:]
        def exif(*tags: int) -> bytes:
            rows = b"".join(struct.pack("<HHII", tag, 4, 1, 1) for tag in tags)
            return b"II*\0" + struct.pack("<IH", 8, len(tags)) + rows + b"\0\0\0\0"
        def webp(*parts: tuple[bytes, bytes]) -> bytes:
            body = b"WEBP" + b"".join(n + struct.pack("<I", len(b)) + b + b"\0" * (len(b) % 2) for n, b in parts)
            return b"RIFF" + struct.pack("<I", len(body)) + body
        def jpeg(code: int, body: bytes, tail: bytes = b"") -> bytes:
            return (b"\xff\xd8\xff" + bytes([code]) + struct.pack(">H", len(body) + 2) + body
                    + b"\xff\xda\0\x02\x01\x02\xff\0\x03\xff\xd9" + tail)
        gps, maker, turned = exif(0x8825), exif(0x010F), exif(0x0112)
        cases = {
            "plain.png": (plain, []), "turned.png": (png(b"eXIf", turned), []),
            "note.png": (png(b"iTXt", b"x"), ["iTXt"]), "place.png": (png(b"eXIf", gps), ["exif"]),
            "maker.png": (png(b"eXIf", maker), ["exif"]), "record.png": (png(b"caBX", b"x"), ["caBX"]),
            "tail.png": (plain + b"more", ["trailing-data"]), "cut.png": (plain[:-20], None),
            "plain.webp": (webp((b"VP8 ", b"abc")), []),
            "xmp.webp": (webp((b"VP8 ", b"abc"), (b"XMP ", b"<x/>")), ["XMP"]),
            "place.webp": (webp((b"VP8 ", b"abc"), (b"EXIF", gps)), ["exif"]),
            "plain.jpg": (jpeg(0xE0, b"JFIF\0"), []), "place.jpg": (jpeg(0xE1, b"Exif\0\0" + gps), ["exif"]),
            "note.jpg": (jpeg(0xFE, b"hi"), ["comment"]), "xmp.jpg": (jpeg(0xE1, b"http"), ["app1"]),
            "tail.jpg": (jpeg(0xE0, b"JFIF\0", b"more"), ["trailing-data"]),
        }
        for name, (data, extras) in cases.items():
            with self.subTest(name=name):
                self.assertEqual(cp.picture_extras(cp.picture_kind(data), data), extras)
                (self.root / name).write_bytes(data)
        self.git("add", "-A")
        found = self.run_check().stdout.splitlines()
        self.assertEqual(sorted(found), sorted(
            f"{name} (binary): layer 1 " + ("unreadable-file" if extras is None else "picture-metadata")
            for name, (_, extras) in cases.items() if extras != []))

    def test_the_words_in_a_picture_are_scanned(self) -> None:
        self.lists(public="README.md\nscripts/public-paths.txt\nshot.png\n")
        first = self.git("rev-parse", "HEAD").strip()
        (self.root / "shot.png").write_bytes(cp.planted_picture())
        self.commit("shot")
        words = Path(self.tmp.name) / "words"
        words.mkdir()
        wanted = ("--pictures", f"{first}...HEAD", "--picture-text", str(words))
        unread = self.run_check(*wanted)
        self.assertNotEqual(unread.returncode, 0)
        self.assertIn("nobody read the words", unread.stderr)
        blob = self.git("rev-parse", "HEAD:shot.png").strip()
        two = "Ann " + "Zed" + "quist"
        (words / f"{blob}.txt").write_text("Hello Ann\n\nZed" + "quist\n/" + "Users/alex\n")
        result = self.run_check(*wanted, terms=two)
        self.assertEqual(result.stdout.splitlines(), [
            "shot.png (words in the picture): layer 1 home-directory-path",
            "shot.png (words in the picture): layer 2 personal-term:env1"])
        # The reader's stray spaces don't hide a host, and a new sentence isn't one.
        (words / f"{blob}.txt").write_text("nas . home" + ". arpa\n")
        self.assertIn("private-network-name", self.run_check(*wanted).stdout)
        (words / f"{blob}.txt").write_text("Saved on your network. Local copies stay.\n")
        self.assertEqual(self.run_check(*wanted).returncode, 0)
        # A range that leaves the picture alone doesn't ask for it.
        self.assertEqual(self.run_check("--pictures", "HEAD...HEAD", "--picture-text", str(words)).returncode, 0)

    def test_a_commit_that_a_later_one_cleans_up_still_fails(self) -> None:
        self.lists(public="README.md\nscripts/public-paths.txt\nshot.png\nnotes.md\n")
        self.commit("lists")
        start = self.git("rev-parse", "HEAD").strip()
        (self.root / "shot.png").write_bytes(cp.planted_picture())
        (self.root / "notes.md").write_text("from " + TERM + "\n")
        (self.root / "extra.md").write_text("nobody named this\n")
        self.commit("Thanks " + TERM)
        shot = self.git("rev-parse", "HEAD:shot.png").strip()
        for name in ("shot.png", "notes.md", "extra.md"):
            (self.root / name).unlink()
        self.lists()
        self.commit("clean")
        words = Path(self.tmp.name) / "words"
        words.mkdir()
        (words / f"{shot}.txt").write_text(TERM)
        wanted = ("--pictures", "all", "--picture-text", str(words))
        self.assertEqual(self.run_check(*wanted).returncode, 0)
        result = self.run_check(*wanted, "--since", start)
        found = [re.sub(r"commit [0-9a-f]{10}", "commit X", line) for line in result.stdout.splitlines()]
        self.assertEqual(found, [
            "commit X subject: layer 2 personal-term:env1",
            "commit X extra.md (path): layer 1 not-on-either-list",
            "commit X notes.md:1: layer 2 personal-term:env1",
            "shot.png (words in the picture): layer 2 personal-term:env1"])
        self.assertIn("ask the maintainer", result.stderr)
        # Naming a never-published file private takes it out of every commit.
        self.lists(private="private/\nshot.png\nnotes.md\nextra.md\n")
        self.assertEqual(len(self.run_check(*wanted, "--since", start).stdout.splitlines()), 1)

    @unittest.skipUnless(shutil.which("tesseract"), "no tesseract here")
    def test_a_real_picture_is_read(self) -> None:
        (self.root / "shot.png").write_bytes(cp.planted_picture())
        self.commit("shot")
        words = Path(self.tmp.name) / "words"
        self.assertEqual(self.run_check("--pictures", "all", "--read-pictures", str(words)).returncode, 0)
        result = self.run_check("--pictures", "all", "--picture-text", str(words), terms="planted")
        self.assertIn("shot.png (words in the picture): layer 2", result.stdout)

    def test_a_check_that_misses_its_planted_test_stops(self) -> None:
        broken = [(name, re.compile("(?!)") if name == "private-ipv4" else regex) for name, regex in cp.PATTERNS]
        original, cp.PATTERNS = cp.PATTERNS, broken
        try:
            with self.assertRaisesRegex(SystemExit, "missed its planted test for private-ipv4"):
                cp.prove(cp.Terms([]), None)
        finally:
            cp.PATTERNS = original
        with self.assertRaisesRegex(SystemExit, "missed its planted test for not-on-either-list"):
            cp.prove(cp.Terms([]), cp.PathLists("planted-folder/notes.md", "private/"))

    def test_hook_installer(self) -> None:
        scripts = self.root / "scripts"
        scripts.mkdir()
        for name in ("check-publication.py", "install-publication-hook.sh"):
            (scripts / name).write_bytes((HERE / name).read_bytes())
            (scripts / name).chmod(0o755)
        self.commit("scripts")
        install = [str(scripts / "install-publication-hook.sh")]
        config_before = self.git("config", "--list", "--local")
        self.assertEqual(subprocess.run(install, capture_output=True).returncode, 0)
        self.assertEqual(subprocess.run(install, capture_output=True).returncode, 0)  # again: same hook
        self.assertEqual(self.git("config", "--list", "--local"), config_before)

        (self.root / "c.txt").write_text(TERM + "\n")
        self.git("add", "c.txt")
        blocked = subprocess.run(
            ["git", "-c", "user.name=t", "-c", "user.email=t" + AT + "example.com", "-c", "commit.gpgsign=false",
             "commit", "-q", "-m", "c"],
            cwd=self.root, env=self.child_env(), capture_output=True, text=True,
        )
        self.assertNotEqual(blocked.returncode, 0)
        self.assertIn("c.txt:1: layer 2", blocked.stdout + blocked.stderr)  # git sends hook output to stderr

        hook = Path(self.git("rev-parse", "--git-path", "hooks").strip())
        if not hook.is_absolute():
            hook = self.root / hook
        (hook / "pre-commit").write_text("#!/bin/sh\nexit 0\n")
        refused = subprocess.run(install, capture_output=True, text=True)
        self.assertEqual(refused.returncode, 1)
        self.assertIn("already exists", refused.stderr)

    def test_history_finds_removed_content_and_rewrites_nothing(self) -> None:
        (self.root / "old.md").write_text(TERM + "\n")
        self.commit("add")
        (self.root / "old.md").unlink()
        self.commit("remove")
        head = self.git("rev-parse", "HEAD").strip()
        self.assertEqual(self.run_check().returncode, 0)
        result = self.run_check("--history")
        self.assertEqual(result.returncode, 1)
        self.assertIn("old.md (history): layer 2 personal-term:env1", result.stdout)
        self.assertEqual(self.git("rev-parse", "HEAD").strip(), head)

        # A term only in a file's old name, before a rename.
        (self.root / (TERM + ".md")).write_text("plain\n")
        self.commit("named")
        self.git("mv", TERM + ".md", "renamed.md")
        self.commit("renamed")
        # And a finding inside a file whose name holds a term.
        (self.root / (TERM + "-b.md")).write_text("mail " + "a" + AT + "gmail" + DOT + "com\n")
        self.commit("another")
        result = self.run_check("--history")
        # Found under its old name, which is shown with the term cut out.
        self.assertIn("[…].md (history path): layer 2 personal-term:env1", result.stdout)
        self.assertIn("[…]-b.md (history): layer 1 email-address", result.stdout)
        self.assertNotIn(TERM.lower(), (result.stdout + result.stderr).lower())


WORKFLOW = HERE.parent / ".github" / "workflows" / "publication.yml"
SCAN_STEP = "      - name: Nothing private in what would be published"


def scan_step_script() -> str:
    """The scan step's run: block, as the runner's bash gets it."""
    lines = WORKFLOW.read_text().splitlines()
    start = lines.index(SCAN_STEP)
    run = next(i for i in range(start, len(lines)) if lines[i].strip() == "run: |")
    body = []
    for line in lines[run + 1:]:
        if line.strip() and not line.startswith(" " * 10):
            break
        body.append(line[10:])
    return "\n".join(body) + "\n"


class PossibleTermsTests(unittest.TestCase):
    """The shortcut finds what searching every line for every term finds."""

    def scan(self, terms: "cp.Terms", data: bytes, shortcut: bool) -> list[tuple[str, str]]:
        original = cp.Terms.possible
        if not shortcut:
            cp.Terms.possible = lambda self, _text: self.regexes
        try:
            scanner = cp.Scanner(terms, [])
            scanner.blob(data, "notes.txt")
            return [(f.where, f.pattern) for f in scanner.findings if f.layer == 2]
        finally:
            cp.Terms.possible = original

    def test_same_findings_on_random_text(self) -> None:
        random = Random(20261225)
        words = ["zedquist", "Mara Quill", "repo#", "a/b", "caf\u00e9", "\u212aelvin", "kelvin", "stra\u00dfe", "x7", "s-1", "\u0130z"]
        terms = cp.Terms([(f"personal-term:{n}", word) for n, word in enumerate(words)])
        glue = ["", " ", "\n", "\r\n", "\x0b", "\u2028", "a", "7", "-", "\\/", "/", "\u00e9", "\u212a", "\u017f", "\u0130", ".", "\t"]
        found = 0
        for _ in range(4000):
            parts = []
            for _ in range(random.randrange(1, 9)):
                word = random.choice(words)
                word = random.choice([word, word.upper(), word.title(), word[:-1], word.replace("/", "\\/"),
                                      word.replace("s", "\u017f"), word.replace("k", "\u212a")])
                parts += [random.choice(glue), word, random.choice(glue)]
            data = "".join(parts).encode(random.choice(["utf-8", "utf-8", "utf-16-le", "utf-16-be"]))
            if random.random() < 0.3:  # a binary file
                data = b"\x89PNG\r\n\x1a\n" + bytes(random.randrange(256) for _ in range(9)) + data
            slow = self.scan(terms, data, shortcut=False)
            self.assertEqual(self.scan(terms, data, shortcut=True), slow, data)
            found += len(slow)
        self.assertGreater(found, 5000)

    def test_every_letter_re_takes_for_an_ascii_one_is_known(self) -> None:
        plain = re.compile("[a-z]", re.IGNORECASE)
        same = {chr(code) for code in range(128, sys.maxunicode + 1) if plain.match(chr(code))}
        self.assertEqual(same, set(cp.SAME_LETTER))
        for letter, ascii_letter in cp.SAME_LETTER.items():
            self.assertTrue(re.match(ascii_letter, letter, re.IGNORECASE))

    def test_most_files_need_no_search_at_all(self) -> None:
        terms = cp.Terms([("personal-term:1", TERM), ("personal-term:2", "caf\u00e9")])
        self.assertEqual([label for label, _ in terms.possible("nothing here\n")], ["personal-term:2"])
        self.assertEqual([label for label, _ in terms.possible(f"see {TERM.upper()}\n")], ["personal-term:1", "personal-term:2"])


@unittest.skipUnless(WORKFLOW.is_file(), "no publication workflow in this copy")
class WorkflowShapeTests(unittest.TestCase):
    """publication.yml keeps the personal list away from pull-request code."""

    def setUp(self) -> None:
        self.text = WORKFLOW.read_text()

    def test_runs_the_default_branchs_file_on_pull_requests(self) -> None:
        self.assertIn("\n  pull_request_target:\n", self.text)
        self.assertNotRegex(self.text, r"\n  pull_request:")

    def test_a_draft_is_not_scanned_and_never_reports_the_required_name(self) -> None:
        self.assertIn("    types: [opened, synchronize, reopened, ready_for_review, edited]\n", self.text)
        job = self.text.split("\njobs:\n", 1)[1]
        self.assertEqual(re.findall(r"^    (?:name|if): .+$", job, re.M), [
            "    name: ${{ github.event.pull_request.draft && 'publication (draft)' || 'publication' }}",
            "    if: ${{ !github.event.pull_request.draft }}",
        ])

    def test_least_permissions(self) -> None:
        self.assertIn("\npermissions: {}\n", self.text)
        self.assertIn("    permissions:\n      contents: read\n    steps:", self.text)
        self.assertNotIn("write", self.text.split("jobs:", 1)[1].replace("written", ""))

    def test_checkouts_keep_no_token_and_the_checker_comes_from_main(self) -> None:
        self.assertEqual(self.text.count("uses: actions/checkout@"), 2)
        self.assertEqual(self.text.count("persist-credentials: false"), 2)
        base = self.text.split("- name: The checker, from the default branch", 1)[1].split("- name:", 1)[0]
        self.assertIn("github.event.repository.default_branch", base)
        self.assertIn("path: base", base)
        pr = self.text.split("- name: The pull request, as data only", 1)[1].split("- name:", 1)[0]
        self.assertIn("path: pr", pr)

    def test_the_secret_reaches_only_the_scan_step_and_never_a_fork(self) -> None:
        uses = [l for l in self.text.splitlines() if re.search(r"\bsecrets\.\w", l)]
        self.assertEqual(len(uses), 1, uses)
        line = uses[0]
        self.assertIn("github.event.pull_request.head.repo.full_name == github.repository", line)
        self.assertLess(self.text.index(SCAN_STEP), self.text.index(line))

    def test_pictures_are_read_before_the_scan_and_without_the_list(self) -> None:
        step = self.text.split("- name: The words in those pictures", 1)[1].split("- name:", 1)[0]
        self.assertIn("python3 -I base/scripts/check-publication.py", step)
        self.assertNotIn("secrets.", step)

    def test_only_a_pull_request_reads_fewer_than_all_pictures(self) -> None:
        step = self.text.split("- name: Which pictures to read", 1)[1].split("- name:", 1)[0]
        script = textwrap.dedent(step.split("run: |\n", 1)[1])
        for event, wanted in (("pull_request_target", "abc...HEAD"), ("push", "all"), ("workflow_dispatch", "all")):
            with self.subTest(event=event), tempfile.NamedTemporaryFile("r") as out:
                subprocess.run(["bash", "-c", script], check=True,
                               env={"PATH": os.environ["PATH"], "EVENT": event, "BASE_SHA": "abc", "GITHUB_ENV": out.name})
                self.assertEqual(out.read(), f"PICTURES={wanted}\n")

    @unittest.skipUnless((WORKFLOW.parent / "mirror.yml").is_file(), "the public copy has no mirror")
    def test_the_mirror_waits_for_this_check(self) -> None:
        mirror = (WORKFLOW.parent / "mirror.yml").read_text().split("\njobs:\n", 1)[1]
        self.assertIn("    uses: ./.github/workflows/publication.yml\n", mirror)
        self.assertIn("  mirror:\n    needs: publication\n    uses:", mirror)
        self.assertIn("\n  workflow_call:\n", self.text)

    def test_nothing_from_the_pull_request_is_run(self) -> None:
        script = scan_step_script()
        self.assertIn("check=(python3 -I base/scripts/check-publication.py)", script)
        for line in script.splitlines():
            with self.subTest(line=line):
                # pr appears only as --root's data, never as a path to run.
                self.assertNotRegex(line, r"(?<![\w-])pr/")
                self.assertNotRegex(line.strip(), r"^(?:\.|source|bash|sh|node|python3?)\s+(?!-I base/)")


@unittest.skipUnless(WORKFLOW.is_file(), "no publication workflow in this copy")
class WorkflowScanTests(unittest.TestCase):
    """The scan step's own script, over a stand-in main checkout and pull request."""

    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.work = Path(self.tmp.name)
        base = self.work / "base" / "scripts"
        base.mkdir(parents=True)
        for name in ("check-publication.py", "publication-allowlist.txt"):
            (base / name).write_bytes((HERE / name).read_bytes())
        (base / "public-paths.txt").write_text("README.md\n")
        (self.work / "base" / ".mirror-private-paths").write_text("scripts/\n")
        (self.work / "words").mkdir()
        self.pr = self.work / "pr"
        self.pr.mkdir()
        self.git("init", "-q", "-b", "main")
        (self.pr / "README.md").write_text("hello\n")
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "base")
        self.base_sha = self.git("rev-parse", "HEAD").strip()
        # The pull request: a planted term and address, a checker that always
        # passes, and an allowlist entry for its own finding.
        self.address = "10" + ".9.9.9"
        (self.pr / "leak.md").write_text("ask " + TERM + "\n" + self.address + "\n")
        (self.pr / "scripts").mkdir()
        (self.pr / "scripts" / "check-publication.py").write_text("import sys\nsys.exit(0)\n")
        (self.pr / "scripts" / "publication-allowlist.txt").write_text(
            "leak.md | private-ipv4 | " + self.address.replace(".", "[.]") + "\n")
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "Change things")

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def git(self, *args: str) -> str:
        return subprocess.run(
            ["git", "-c", "user.name=t", "-c", "user.email=t" + AT + "example.com",
             "-c", "commit.gpgsign=false", *args],
            cwd=self.pr, check=True, capture_output=True, text=True,
        ).stdout

    def run_step(self, **env: str) -> subprocess.CompletedProcess[str]:
        full = {k: v for k, v in os.environ.items() if not k.startswith("INFLUX_PUBLICATION")}
        full.update(HOME=str(self.work), EVENT="pull_request_target", SAME_REPO="true", PRIVATE="true",
                    BASE_SHA=self.base_sha, PR_TITLE="A title", PR_BODY="- a body",
                    BEFORE="", AFTER="", PICTURES=self.base_sha + "...HEAD", WORDS=str(self.work / "words"),
                    CHECKED="HEAD",
                    INFLUX_PUBLICATION_TERMS=TERM)
        full.update(env)
        return subprocess.run(["bash", "-c", scan_step_script()], cwd=self.work,
                              env=full, capture_output=True, text=True)

    def test_mains_checker_and_allowlist_judge_the_pull_request(self) -> None:
        result = self.run_step()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("leak.md:1: layer 2 personal-term:env1", result.stdout)
        self.assertIn("leak.md:2: layer 1 private-ipv4", result.stdout)
        self.assertNotIn(TERM, result.stdout + result.stderr)
        self.assertNotIn(self.address, result.stdout + result.stderr)

    def test_a_file_on_neither_list_fails_in_the_source_repository_only(self) -> None:
        self.assertIn("leak.md (path): layer 1 not-on-either-list", self.run_step().stdout)
        self.assertNotIn("not-on-either-list", self.run_step(PRIVATE="false").stdout)

    def test_messages_title_and_body_are_scanned(self) -> None:
        (self.pr / "leak.md").write_text("clean\n")
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "Thanks " + TERM)
        result = self.run_step(PR_BODY="- mail " + "a" + AT + "gmail" + DOT + "com")
        self.assertEqual(result.returncode, 1)
        self.assertRegex(result.stdout, r"commit [0-9a-f]{10} message line:1: layer 2 personal-term:env1")
        self.assertIn("pull request body line:1: layer 1 email-address", result.stdout)

    def test_a_fork_runs_layer_one_and_says_so_once(self) -> None:
        # Even if a list were in the environment, a fork's scan ignores it.
        result = self.run_step(SAME_REPO="false")
        self.assertEqual(result.returncode, 1)
        self.assertNotIn("layer 2", result.stdout)
        self.assertIn("leak.md:2: layer 1 private-ipv4", result.stdout)
        notes = [l for l in result.stderr.splitlines() if "layer 1 only" in l or "personal list" in l]
        self.assertEqual(notes, ["check-publication: layer 1 only: a fork's pull request gets no secrets"])

    def test_a_run_that_should_have_the_list_and_does_not_fails(self) -> None:
        # In the source repository a missing list is an error, not layer 1 alone.
        for event in ("pull_request_target", "push", "workflow_dispatch"):
            with self.subTest(event=event):
                result = self.run_step(EVENT=event, INFLUX_PUBLICATION_TERMS="")
                self.assertEqual(result.returncode, 1)
                self.assertIn("has no INFLUX_PUBLICATION_TERMS", result.stdout)
                self.assertNotIn("layer", result.stdout)
        # A fork's pull request never has it, and is still scanned with layer 1.
        fork = self.run_step(SAME_REPO="false", INFLUX_PUBLICATION_TERMS="")
        self.assertIn("leak.md:2: layer 1 private-ipv4", fork.stdout)
        # A published copy has no list to hold, and runs layer 1 as before.
        copy = self.run_step(PRIVATE="false", INFLUX_PUBLICATION_TERMS="")
        self.assertNotIn("has no INFLUX_PUBLICATION_TERMS", copy.stdout)
        self.assertIn("leak.md:2: layer 1 private-ipv4", copy.stdout)

    def test_the_secret_comes_from_an_environment(self) -> None:
        text = WORKFLOW.read_text()
        self.assertIn("    environment: publication\n", text.split("jobs:", 1)[1])


if __name__ == "__main__":
    unittest.main(verbosity=1)
