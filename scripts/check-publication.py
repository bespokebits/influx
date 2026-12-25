#!/usr/bin/env python3
"""Fail when something private would be published.

AGENTS.md says nothing here may name a person, a device, a home directory, a
private host, a secret-store item or an internal process code. This check
makes that rule fail instead of relying on review. It has two layers:

1. Generic patterns, committed below (PATTERNS). They know nothing private:
   private network names, home-directory paths, private and carrier-grade NAT
   IPv4 literals, IPv6 unique local addresses, secret-store references,
   email addresses other than the example and no-reply forms, Sammy hosts
   other than api.heysammy.app, Apple device identifiers and ask codes. A
   reviewed occurrence that must stay (a test
   fixture of the address guard, say) is listed exactly in
   scripts/publication-allowlist.txt: one file, one pattern, one matched
   text per line. An entry that allows nothing is noted, not failed: a new
   exception lands before the code it covers (see the list's header).
2. A personal list that is never committed: one term per line in
   ~/.config/influx/publication-terms (INFLUX_PUBLICATION_TERMS_FILE names
   another file), and also each line of the INFLUX_PUBLICATION_TERMS
   environment variable, for CI. Blank lines and lines starting with # are
   skipped. A term matches literally, ignoring case, as a whole word: not
   inside a longer run of letters and digits. Nothing allows a personal
   term. With no list the check says so in one line and runs layer 1 only.

Other publication checks:

- The source repository lists its private runner names in private/runner-names.txt.
  They may appear only in files the mirror leaves out.
- Nothing is public until someone says so. The private source repository names
  every published file in scripts/public-paths.txt and every private one in
  .mirror-private-paths; a file that is on neither fails. (The public copy has
  neither file, and skips this.)
- A binary file that is not a PNG, WebP or JPEG fails as unreadable-file: this
  check can't see inside it.
- A picture fails as picture-metadata when it carries more than pixels, size
  and colour: a comment, a place, a device, a maker, an attached record.
  --read-pictures and --picture-text also read the words a picture shows.

Before each scan the check plants a made-up sample of everything it looks for,
and fails if it misses one: a check that finds nothing must be
one that can.

Output names the file, the line, the layer and the pattern; a personal term
is named by its line number in the list, never by its text, so CI logs stay
clean. Matched text is never printed.

What it scans:
  (default)            every tracked file in the working tree, and its path
  --staged             every tracked file as staged in the index (the
                       pre-commit hook; scripts/install-publication-hook.sh)
  --messages RANGE     also the commit messages of a git range (a..b)
  --pr-title=TEXT      also a pull request's title (a squash merge writes
  --pr-body=TEXT       the title and body into main); use the = form, since
                       a body often starts with "-"
  --root DIR           scan another checkout, read only as data; with
  --allowlist FILE     apply this allowlist instead of DIR's own. The
                       pull-request scan runs main's copy of this script
                       over the pull request's checkout with main's
                       allowlist, so a pull request cannot loosen either
                       (.github/workflows/publication.yml says why).
  --layer1-only=WHY    skip the personal list, saying why in one line (a
                       fork's pull request, which gets no secrets)
  --source-main DIR    this is the private source repository, so both path
                       lists must be there; DIR (main's checkout) adds main's
                       lists to the scanned tree's own, for a branch that is
                       older than a line on main
  --read-pictures DIR  only read the words in the pictures of --pictures into
                       DIR, with tesseract, and scan nothing: a step of its
                       own, because it needs no personal list
  --pictures RANGE     which pictures: those a git range (a...b) adds or
                       changes, or "all"
  --picture-text DIR   also scan the words --read-pictures left in DIR; a
                       picture of --pictures with none there is an error
  --since COMMIT       also every file version, path and subject line of each
                       commit after COMMIT, with its pictures. The mirror
                       publishes each commit, so what a later one deletes or
                       rewords goes out all the same. Each commit is judged by
                       its own lists as well as today's.
  --history            every blob, path, commit message, author and committer
                       of every commit reachable from any ref, instead of the
                       tree; reports each finding once per path. It reads
                       history and rewrites nothing.

A personal term in a file's path is cut out of the path wherever it is
shown, and so is each folder or file name that a layer-1 pattern matches. A file is binary when its start, NUL bytes aside, is not UTF-8 (so
UTF-16 text, and text with a stray NUL, are scanned as text); a file with a
NUL anywhere is also scanned as UTF-16 in both byte orders and as plain text,
whatever its start looks like. Binary files are scanned for personal terms, and as above. Exit status: 0 clean,
1 findings or a check that can't vouch for its answer, 2 usage error, 3 (only
--read-pictures) tesseract is needed and missing. Standard library only.
"""
from __future__ import annotations

import argparse
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import zlib
from collections import defaultdict
from dataclasses import dataclass
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ALLOWLIST = "scripts/publication-allowlist.txt"
PUBLIC_LIST = "scripts/public-paths.txt"
PRIVATE_LIST = ".mirror-private-paths"
# A line may cover a whole folder of these; every other file is named itself.
SOURCE_KINDS = (".swift", ".ts", ".json")
DEFAULT_TERMS = Path.home() / ".config" / "influx" / "publication-terms"
# Runner names come from the checker's own checkout, never from the tree
# supplied by a pull request. The public copy has no list and no such runners.
RUNNER_LIST = ROOT / "private" / "runner-names.txt"
# History only: a larger blob is left out of the report. The tree and the
# index are read whatever the size, so a large file cannot hide a term.
HISTORY_MAX_BYTES = 8 * 1024 * 1024

# Octets 0-255, for the address patterns.
_O = r"(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)"
# Not part of a longer dotted number (a version string, another address).
_NB = r"(?<![\d.])"
_NA = r"(?![\d]|\.\d)"

# Layer 1. Each name is what the output prints; keep names stable, the
# allowlist refers to them.
PATTERNS: list[tuple[str, re.Pattern[str]]] = [
    (
        "private-network-name",
        re.compile(
            r"\btailnet\b"
            # A dotfile's name (.env.local) is not a host.
            # Two characters or more first, so a one-letter property in code
            # is not a host.
            r"|(?<![\w.-])[a-z0-9][a-z0-9-]+(?:\.[a-z0-9-]+)*"
            r"\.(?:ts\.net|home\.arpa|local|lan|internal|localdomain|intranet|corp)"
            r"(?![\w-]|\.\w)",
            re.IGNORECASE,
        ),
    ),
    (
        "home-directory-path",
        re.compile(
            # Placeholder and CI-runner names are not anyone's home.
            # The home itself counts too, with or without a slash after it.
            r"/Users/(?!(?:Shared|runner|you|username|user|name|me|example)(?![\w.-]))[A-Za-z0-9._-]+"
            r"|/home/(?!(?:runner|user|ubuntu|you|username|name|example)(?![\w.-]))[a-z_][a-z0-9._-]*"
            # A tilde, a name and a slash: a bare tilde before a letter is
            # bitwise not in code.
            r"|(?<![\w~/])~[a-z_][a-z0-9._-]*/"
        ),
    ),
    (
        "private-ipv4",
        re.compile(
            _NB
            + r"(?:10\.%(o)s|172\.(?:1[6-9]|2\d|3[01])|192\.168|100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7]))"
            % {"o": _O}
            + r"\.%(o)s\.%(o)s" % {"o": _O}
            + _NA
        ),
    ),
    (
        "ipv6-ula",
        re.compile(r"(?<![\w:])f[cd][0-9a-f]{2}:(?:[0-9a-f]{0,4}:){1,6}[0-9a-f]{0,4}(?![\w:])", re.IGNORECASE),
    ),
    (
        "secret-store-reference",
        re.compile(
            r"\bop:/{2}"
            r"|\b1Password\b\s*(?::|>|\bitems?\b|\bvaults?\b)"
            r"|--(?:source-)?item\s+[\"'A-Za-z]"
            # A lower-case vault, " > ", then a title-case item of two or
            # more words. A settings path starts upper-case and chains more
            # steps, and code never compares a value with two capitalised
            # words.
            r"|(?<![\w.])(?<!> )(?-i:[a-z][\w-]*) > (?-i:[A-Z][\w.()-]*(?: [A-Z\d][\w.()-]*)+)"
            r"|\bvault\s*>\s*\w",
            re.IGNORECASE,
        ),
    ),
    (
        "email-address",
        re.compile(
            r"(?<![\w.+-])"
            # Example, reserved and no-reply forms are fine.
            r"(?!(?:no-?reply|git)@)"
            r"(?![\w.+-]*\+[\w.-]*@users\.noreply\.github\.com)"
            r"[A-Za-z0-9._%+-]+@"
            # ...when the whole domain ends there: a name that only starts
            # like a reserved one (test-corp, example-hosting) is a real one.
            # A full stop that ends a sentence is not part of the domain.
            r"(?!(?:[\w-]+\.)*(?:example(?:\.[a-z]+)*|invalid|test|localhost)(?![\w-]|\.[\w-]))"
            r"(?!users\.noreply\.github\.com\b)"
            r"(?!\d+x\.)"
            r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}\b",
            re.IGNORECASE,
        ),
    ),
    (
        "sammy-host",
        # AGENTS.md: api.heysammy.app is the one Sammy host the repo may name.
        re.compile(r"(?<![\w.-])(?!api\.heysammy\.app\b)(?:[\w-]+\.)+heysammy\.app\b", re.IGNORECASE),
    ),
    (
        "device-identifier",
        # An Apple device's UDID (iPhone XS and later). Simulator and other
        # UUIDs are not covered: they are everywhere and name nothing.
        re.compile(r"\b0000[0-9]{4}-[0-9A-F]{16}\b"),
    ),
    (
        "ask-code",
        re.compile(r"\bK\d{1,4}\b"),
    ),
]

# Findings with no regex: the allowlist can name them too, with the file's kind
# (unreadable-file) or what was found (picture-metadata) as the matched text.
UNREADABLE = "unreadable-file"
METADATA = "picture-metadata"
UNLISTED = "not-on-either-list"  # never allowed: list the file instead


@dataclass(frozen=True)
class Finding:
    where: str  # "path:line", "path", "commit abc1234 message line 3", ...
    layer: int
    pattern: str  # layer-1 name, or "personal-term:N"

    def __str__(self) -> str:
        return f"{self.where}: layer {self.layer} {self.pattern}"


# The dotted capital I, the dotless i, the long s and the Kelvin sign.
SAME_LETTER = {"\u0130": "i", "\u0131": "i", "\u017f": "s", "\u212a": "k"}


class Terms:
    """The personal list: literal, case-insensitive, whole-word."""

    def __init__(self, entries: list[tuple[str, str]]):
        self.entries = entries  # (label, term)
        self.regexes = [(label, self.compile(term)) for label, term in entries]

    @staticmethod
    def compile(term: str) -> re.Pattern[str]:
        # A word edge only where the term itself starts or ends with a letter
        # or digit: a term "repo#" must still match "repo#12".
        before = r"(?<![A-Za-z0-9])" if term[0].isalnum() else ""
        after = r"(?![A-Za-z0-9])" if term[-1].isalnum() else ""
        return re.compile(before + re.escape(term) + after, re.IGNORECASE)

    @classmethod
    def load(cls, env: dict[str, str]) -> tuple["Terms", str | None]:
        entries: list[tuple[str, str]] = []
        notes: list[str] = []
        path = Path(env["INFLUX_PUBLICATION_TERMS_FILE"]) if env.get("INFLUX_PUBLICATION_TERMS_FILE") else DEFAULT_TERMS
        if path.is_file():
            for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
                term = line.strip()
                if term and not term.startswith("#"):
                    entries.append((f"personal-term:{number}", term))
        elif env.get("INFLUX_PUBLICATION_TERMS_FILE"):
            raise SystemExit(f"check-publication: no personal list at {path}")
        for number, line in enumerate(env.get("INFLUX_PUBLICATION_TERMS", "").splitlines(), 1):
            term = line.strip()
            if term and not term.startswith("#"):
                entries.append((f"personal-term:env{number}", term))
        if not entries:
            notes.append(f"no personal list ({_tilde(path)} or INFLUX_PUBLICATION_TERMS); layer 1 only")
        return cls(entries), (notes[0] if notes else None)

    def search(self, text: str, among: list[tuple[str, re.Pattern[str]]] | None = None) -> list[str]:
        """The terms in `text`; `among` leaves out terms already known not to be in it."""
        return [label for label, regex in (self.regexes if among is None else among) if regex.search(text)]

    def possible(self, text: str) -> list[tuple[str, re.Pattern[str]]]:
        """The terms worth looking for in `text`, for search()'s `among`.

        Looking for every term on every line took most of a scan's time, and almost
        no file holds one. This compares lower case over the whole text, so it may
        name a term that search() then does not find, and never the other way round:
        SAME_LETTER holds every letter outside ASCII that re takes for an ASCII one
        when it ignores case (a test tries them all), and a term that has a letter
        outside ASCII is always named.
        """
        for letter, plain in SAME_LETTER.items():
            text = text.replace(letter, plain)
        lower = text.lower()
        return [regex for regex, (_label, term) in zip(self.regexes, self.entries)
                if not term.isascii() or term.lower() in lower]


RUNNER_NAMES = RUNNER_LIST.read_text(encoding="utf-8").split() if RUNNER_LIST.is_file() else []
RUNNER_PATTERNS = [Terms.compile(name) for name in RUNNER_NAMES]


def _tilde(path: Path) -> str:
    home = str(Path.home())
    text = str(path)
    return "~" + text[len(home):] if text.startswith(home + os.sep) else text


@dataclass
class AllowEntry:
    number: int
    path: str
    pattern: str
    text: str
    used: bool = False


def load_allowlist(file: Path) -> list[AllowEntry]:
    return parse_allowlist(file.read_text(encoding="utf-8")) if file.is_file() else []


def parse_allowlist(content: str) -> list[AllowEntry]:
    names = {name for name, _ in PATTERNS} | {UNREADABLE, METADATA}
    entries = []
    for number, raw in enumerate(content.splitlines(), 1):
        if not raw.strip() or raw.lstrip().startswith("#"):
            continue
        parts = raw.split(" | ", 2)
        if len(parts) != 3 or not all(parts):
            raise SystemExit(f"{ALLOWLIST}:{number}: expected 'path | pattern | exact matched text'")
        path, pattern, text = parts
        if pattern not in names:
            raise SystemExit(f"{ALLOWLIST}:{number}: unknown pattern {pattern!r}")
        if any(ch in path for ch in "*?["):
            raise SystemExit(f"{ALLOWLIST}:{number}: a path, not a glob")
        # Any one character may be written in brackets ([.], [@], [:],
        # K[3]39, a literal bracket as [[]), so an entry matches neither its
        # own pattern (the list is scanned like any other file) nor other
        # scanners (the org's publish-safety gate).
        text = re.sub(r"\[(.)\]", r"\1", text)
        entries.append(AllowEntry(number, path, pattern, text))
    return entries


class Scanner:
    def __init__(self, terms: Terms, allow: list[AllowEntry], paths: "PathLists | None" = None):
        self.terms = terms
        self.allow = allow
        self.paths = paths
        self.findings: list[Finding] = []

    def _allowed(self, path: str | None, pattern: str, matched: str) -> bool:
        if path is None:
            return False
        hit = False
        for entry in self.allow:
            if entry.path == path and entry.pattern == pattern and entry.text == matched:
                entry.used = True
                hit = True
        return hit

    def shown(self, path: str) -> str:
        """`path` with everything it may not say cut out, for output."""
        # Read as `line` reads it.
        path = path.replace("\\/", "/")
        cuts = [match.span() for _label, regex in self.terms.regexes for match in regex.finditer(path)]
        # A pattern may match only the start of what it found, so its cut takes
        # in the whole of each folder or file name that it touches.
        for name, regex in [*PATTERNS, *(("private-runner", runner) for runner in RUNNER_PATTERNS)]:
            for match in regex.finditer(path):
                if not self._allowed(path, name, match.group(0)):
                    start, end = match.span()
                    start += path[start] == "/"
                    end -= path[end - 1] == "/"
                    after = path.find("/", end)
                    cuts.append((path.rfind("/", 0, start) + 1, len(path) if after < 0 else after))
        text, done = "", 0
        for start, end in sorted(cuts):
            if end > done:
                text += path[done:start] + "[…]" if start >= done else ""
                done = end
        return text + path[done:]

    def line(self, text: str, where: str, path: str | None, layer1: bool = True,
             among: list[tuple[str, re.Pattern[str]]] | None = None) -> None:
        # JSON may write a slash as "\/", and a path is no less a path for it.
        text = text.replace("\\/", "/")
        if layer1:
            for name, regex in PATTERNS:
                for match in regex.finditer(text):
                    if not self._allowed(path, name, match.group(0)):
                        self.findings.append(Finding(where, 1, name))
                        break
        if any(pattern.search(text) for pattern in RUNNER_PATTERNS):
            if not (path and self.paths and self.paths.private(path)):
                self.findings.append(Finding(where, 1, "private-runner"))
        for label in self.terms.search(text, among if text.isascii() else None):
            self.findings.append(Finding(where, 2, label))

    def text(self, text: str, where: str, path: str | None, layer1: bool = True) -> None:
        # The slash as line() reads it.
        among = self.terms.possible(text.replace("\\/", "/"))
        for number, line in enumerate(text.splitlines(), 1):
            self.line(line, f"{where}:{number}" if where else str(number), path, layer1, among)

    def blob(self, data: bytes, path: str, commit: str = "") -> None:
        """A file's content, and its path."""
        # Output names the file, and what is private can be in its path: the
        # path is shown with that cut out, here and on each finding inside.
        where = commit + self.shown(path)
        self.line(path, f"{where} (path)", path)
        private = self.paths is not None and self.paths.private(path)
        if self.paths is not None and not private and not self.paths.public(path):
            self.findings.append(Finding(f"{where} (path)", 1, UNLISTED))
        text = decoded(data) if picture_kind(data) is None else None
        if text is None:
            # Binary: personal terms only, as raw bytes and as text of any kind.
            found = [label for words in (data.decode("latin-1"), *readings(data))
                     for label in self.terms.search(words, self.terms.possible(words))]
            for label in dict.fromkeys(found):
                self.findings.append(Finding(f"{where} (binary)", 2, label))
            # A private file is never published, so it may be of any kind.
            if not private:
                self.binary(data, path, where)
            return
        before = len(self.findings)
        # What `text` is decoded as is a guess when the file has a NUL or a mark
        # (Chinese text has few NULs, a mark can lie, plain text can follow
        # UTF-16), so it is read in every other way too.
        for words in dict.fromkeys((text, *readings(data))):
            self.text(words, where, path)
        self.findings[before:] = dict.fromkeys(self.findings[before:])

    def binary(self, data: bytes, path: str, where: str) -> None:
        kind = picture_kind(data)
        problems = None if kind is None else picture_extras(kind, data)
        if problems is None:
            extension = path.rsplit("/", 1)[-1].rpartition(".")[2].lower()
            if not self._allowed(path, UNREADABLE, extension):
                self.findings.append(Finding(f"{where} (binary)", 1, UNREADABLE))
            return
        if any([not self._allowed(path, METADATA, problem) for problem in problems]):
            self.findings.append(Finding(f"{where} (binary)", 1, METADATA))

    def picture_words(self, text: str, path: str) -> None:
        """The words a picture shows."""
        where = f"{self.shown(path)} (words in the picture)"
        before = len(self.findings)
        for line in text.splitlines():
            self.line(line, where, path)
            # The reader often puts a space beside a mark: "nas. home. arpa".
            # A capital after it starts a sentence, so that one stays.
            joined = re.sub(r"\s*([./:_-])\s*(?=[a-z0-9])", r"\1", line)
            if joined != line:
                self.line(joined, where, path)
        # A reader may put the two halves of a name on two lines.
        for label in self.terms.search(" ".join(text.split())):
            self.findings.append(Finding(where, 2, label))
        self.findings[before:] = dict.fromkeys(self.findings[before:])


class PathLists:
    """Which files are published, and which never are."""

    def __init__(self, public: str, private: str):
        self.files: set[str] = set()
        self.folders: list[tuple[str, str]] = []  # (folder/, .extension)
        self.private_paths: list[str] = []
        for number, line in self._lines(public):
            folder, star, extension = line.partition("/**")
            if star:
                if not folder or "*" in folder or extension not in SOURCE_KINDS:
                    raise SystemExit(f"{PUBLIC_LIST}:{number}: expected a file, or 'folder/**' and one of {', '.join(SOURCE_KINDS)}")
                self.folders.append((folder + "/", extension))
            elif line.endswith("/") or any(ch in line for ch in "*?["):
                raise SystemExit(f"{PUBLIC_LIST}:{number}: expected a file, or 'folder/**' and one of {', '.join(SOURCE_KINDS)}")
            else:
                self.files.add(line)
        for number, line in self._lines(private):
            if re.match(r"(?:glob|regex|literal):", line) or "==>" in line:
                raise SystemExit(f"{PRIVATE_LIST}:{number}: expected a plain path")
            self.private_paths.append(line.rstrip("/"))

    def with_public(self, text: str) -> "PathLists":
        """These lists, and the files another commit's public list names."""
        both = PathLists("", "")
        both.files = self.files | {line for _number, line in self._lines(text) if "*" not in line}
        both.folders, both.private_paths = self.folders, self.private_paths
        return both

    @staticmethod
    def _lines(text: str):
        for number, raw in enumerate(text.splitlines(), 1):
            if raw.strip() and not raw.startswith("#"):
                yield number, raw.strip()

    @classmethod
    def load(cls, roots: list[Path], required: bool) -> "PathLists | None":
        texts = {}
        for name in (PUBLIC_LIST, PRIVATE_LIST):
            found = [(root / name).read_text(encoding="utf-8") for root in roots if (root / name).is_file()]
            if found:
                texts[name] = "\n".join(found)
        if not texts and not required:
            return None
        for name in (PUBLIC_LIST, PRIVATE_LIST):
            if name not in texts:
                raise SystemExit(f"check-publication: {name} is missing, so nothing says which files are published")
        return cls(texts[PUBLIC_LIST], texts[PRIVATE_LIST])

    def private(self, path: str) -> bool:
        return any(path == entry or path.startswith(entry + "/") for entry in self.private_paths)

    def public(self, path: str) -> bool:
        return path in self.files or any(
            path.startswith(folder) and path.endswith(extension) for folder, extension in self.folders)


# --- pictures ------------------------------------------------------------------

PNG = b"\x89PNG\r\n\x1a\n"
# What a picture needs to be drawn. Any other part is a finding.
PNG_PARTS = {b"IHDR", b"PLTE", b"IDAT", b"IEND", b"tRNS", b"cHRM", b"gAMA", b"iCCP", b"sBIT", b"sRGB", b"cICP",
             b"bKGD", b"hIST", b"pHYs", b"tIME", b"acTL", b"fcTL", b"fdAT"}
WEBP_PARTS = {b"VP8 ", b"VP8L", b"VP8X", b"ALPH", b"ANIM", b"ANMF", b"ICCP"}
# Exif: orientation, resolution, the sub-block's address, versions, colour space, size.
EXIF_TAGS = {0x0100, 0x0101, 0x0103, 0x0106, 0x0112, 0x011A, 0x011B, 0x0128, 0x0213, 0x8769,
             0x9000, 0x9101, 0xA000, 0xA001, 0xA002, 0xA003}


def picture_kind(data: bytes) -> str | None:
    if data.startswith(PNG):
        return "png"
    if data[:4] == b"RIFF" and data[8:12] == b"WEBP":
        return "webp"
    if data.startswith(b"\xff\xd8\xff"):
        return "jpeg"
    return None


def exif_is_plain(data: bytes) -> bool:
    """Whether an Exif block says only how to draw the picture."""
    try:
        if data.startswith(b"Exif\0\0"):
            data = data[6:]
        order = {b"II": "<", b"MM": ">"}[data[:2]]
        todo, seen = [struct.unpack_from(order + "I", data, 4)[0]], set()
        while todo:
            at = todo.pop()
            if at == 0 or at in seen:
                continue
            seen.add(at)
            count = struct.unpack_from(order + "H", data, at)[0]
            for i in range(count):
                tag, _type, _count, value = struct.unpack_from(order + "HHII", data, at + 2 + 12 * i)
                if tag not in EXIF_TAGS:
                    return False
                if tag == 0x8769:
                    todo.append(value)
            todo.append(struct.unpack_from(order + "I", data, at + 2 + 12 * count)[0])
        return True
    except (KeyError, struct.error):
        return False


def picture_extras(kind: str, data: bytes) -> list[str] | None:
    """What the picture carries besides the picture, by name; None when its parts can't be read."""
    extras: list[str] = []
    try:
        if kind == "png":
            at = len(PNG)
            while True:
                size, name = struct.unpack_from(">I4s", data, at)
                body = data[at + 8:at + 8 + size]
                if len(body) != size:
                    return None
                at += 12 + size
                if name == b"eXIf":
                    if not exif_is_plain(body):
                        extras.append("exif")
                elif name not in PNG_PARTS:
                    extras.append(name.decode("latin-1"))
                if name == b"IEND":
                    break
        elif kind == "webp":
            at, end = 12, 8 + struct.unpack_from("<I", data, 4)[0]
            if end > len(data):
                return None
            while at < end:
                name, size = struct.unpack_from("<4sI", data, at)
                body = data[at + 8:at + 8 + size]
                if len(body) != size:
                    return None
                at += 8 + size + size % 2
                if name == b"EXIF":
                    if not exif_is_plain(body):
                        extras.append("exif")
                elif name not in WEBP_PARTS:
                    extras.append(name.decode("latin-1").strip())
        else:
            at = 2
            while True:
                mark, code = data[at], data[at + 1]
                if mark != 0xFF:
                    return None
                size = struct.unpack_from(">H", data, at + 2)[0]
                body = data[at + 4:at + 2 + size]
                at += 2 + size
                if code == 0xDA:  # the picture itself, to the end mark
                    at = data.index(b"\xff\xd9", at) + 2
                    break
                if code == 0xE1 and body.startswith(b"Exif\0\0"):
                    if not exif_is_plain(body):
                        extras.append("exif")
                elif code == 0xFE:
                    extras.append("comment")
                elif 0xE1 <= code <= 0xEF and code != 0xEE and not (code == 0xE2 and body.startswith(b"ICC_PROFILE\0")):
                    extras.append(f"app{code - 0xE0}")
        if len(data) > at:
            extras.append("trailing-data")
    except (struct.error, IndexError, ValueError):
        return None
    return extras


def commits_since(root: Path, since: str) -> list[tuple[str, list[tuple[str, str]]]]:
    """Each commit after `since`, oldest first, with the (blob, path) of every file it adds or changes."""
    commits = git(root, "rev-list", "--reverse", f"{since}..HEAD", "--").decode().split()
    return [(sha, added(git(root, "diff", "--raw", "-z", "--no-abbrev", "--no-renames", "--diff-filter=AMT",
                            f"{sha}^", sha, "--"))) for sha in commits]


def added(raw: bytes) -> list[tuple[str, str]]:
    parts = raw.decode().split("\0")
    # A submodule has no blob.
    return [(meta.split()[3], path) for meta, path in zip(parts[0::2], parts[1::2]) if meta.split()[1] != "160000"]


def pictures(root: Path, which: str, paths: PathLists | None, since: str | None = None) -> list[tuple[str, str, bytes]]:
    """(blob, path, bytes) of each published picture in a range, or of all of them."""
    rows = []
    if which == "all":
        for row in git(root, "ls-tree", "-r", "-z", "--full-tree", "HEAD").decode().split("\0"):
            if row:
                meta, path = row.split("\t", 1)
                rows.append((meta.split()[2], path))
    else:
        rows = added(git(root, "diff", "--raw", "-z", "--no-abbrev", "--no-renames", "--diff-filter=AMT", which, "--"))
    if since:
        rows += [row for _sha, files in commits_since(root, since) for row in files]
    rows = list(dict.fromkeys(rows))
    rows = [(sha, path) for sha, path in rows if not (paths and paths.private(path))]
    return [(sha, path, data) for (sha, path), data in zip(rows, cat_blobs(root, [sha for sha, _ in rows]))
            if data is not None and picture_kind(data)]


# "PLANTED" in dots, five by seven, for a picture made at run time.
LETTERS = {"P": "1e11111e101010", "L": "1010101010101f", "A": "0e11111f111111", "N": "11191915131311",
           "T": "1f040404040404", "E": "1f10101e10101f", "D": "1e11111111111e"}


def planted_picture(word: str = "PLANTED", scale: int = 12) -> bytes:
    rows = [[0] * (6 * len(word) + 4) for _ in range(13)]
    for n, letter in enumerate(word):
        for y, bits in enumerate(bytes.fromhex(LETTERS[letter])):
            for x in range(5):
                rows[y + 3][n * 6 + x + 3] = bits >> (4 - x) & 1
    wide = [b"\0" + b"".join((b"\0" if bit else b"\xff") * scale for bit in row) for row in rows]
    raw = b"".join(line * scale for line in wide)

    def part(name: bytes, body: bytes) -> bytes:
        return struct.pack(">I", len(body)) + name + body + struct.pack(">I", zlib.crc32(name + body))

    head = struct.pack(">IIBBBBB", len(rows[0]) * scale, len(rows) * scale, 8, 0, 0, 0, 0)
    return PNG + part(b"IHDR", head) + part(b"IDAT", zlib.compress(raw)) + part(b"IEND", b"")


def read_picture(data: bytes) -> str:
    with tempfile.NamedTemporaryFile(suffix="." + str(picture_kind(data))) as file:
        file.write(data)
        file.flush()
        try:
            # Sparse text: a screen is scattered words, not a page.
            done = subprocess.run(["tesseract", file.name, "stdout", "--psm", "11", "-l", "eng"],
                                  capture_output=True, timeout=120, env=dict(os.environ, OMP_THREAD_LIMIT="1"))
        except (OSError, subprocess.TimeoutExpired) as error:
            raise SystemExit(f"check-publication: can't read pictures ({type(error).__name__})")
    if done.returncode != 0:
        raise SystemExit("check-publication: tesseract could not open a picture")
    return done.stdout.decode("utf-8", errors="replace")


def read_pictures(root: Path, which: str, out: Path, paths: PathLists | None, since: str | None = None) -> int:
    from concurrent.futures import ThreadPoolExecutor
    out.mkdir(parents=True, exist_ok=True)
    found = {sha: data for sha, _path, data in pictures(root, which, paths, since)}
    if found and not shutil.which("tesseract"):
        print(f"check-publication: {len(found)} picture(s) to read, and tesseract is not installed", file=sys.stderr)
        return 3
    if found and "PLANTED" not in read_picture(planted_picture()):
        raise SystemExit("check-publication: the picture reader missed its planted test")
    with ThreadPoolExecutor(os.cpu_count() or 1) as pool:
        for sha, text in zip(found, pool.map(read_picture, found.values())):
            (out / f"{sha}.txt").write_text(text, encoding="utf-8")
    print(f"check-publication: read {len(found)} picture(s)")
    return 0


# --- the planted test ----------------------------------------------------------

def samples() -> dict[str, str]:
    """A made-up text for each pattern, joined here so that no scan finds one in this file."""
    return {
        "private-network-name": "planted-host." + "home" + ".arpa",
        "home-directory-path": "/" + "Users/planted/notes",
        "private-ipv4": "192" + ".168.77.77",
        "ipv6-ula": "fd" + "00:77::1",
        "secret-store-reference": "op" + "://Planted/item",
        "email-address": "planted" + "@" + "planted-mail.com",
        "sammy-host": "planted" + ".heysammy" + ".app",
        "device-identifier": "0000" + "7777-0123456789ABCDEF",
        "ask-code": "K" + "777",
    }


def prove(terms: Terms, paths: PathLists | None) -> None:
    """Plant one of everything, in a file, a path, a message and a picture; stop if any is missed."""
    def caught(pattern: str, act, lists: PathLists | None = None) -> None:
        scanner = Scanner(terms, [], lists)
        act(scanner)
        if not any(finding.pattern == pattern for finding in scanner.findings):
            # A personal term is named by its line in the list, as in any finding.
            raise SystemExit(f"check-publication: missed its planted test for {pattern}, so its answer can't be trusted")

    for runner in RUNNER_NAMES:
        caught("private-runner", lambda s: s.blob(runner.encode(), ".github/workflows/ci.yml"))
    planted = samples()
    if set(planted) != {name for name, _ in PATTERNS}:
        raise SystemExit("check-publication: a pattern has no planted test")
    for name, text in [*planted.items(), *terms.entries]:
        caught(name, lambda s: s.blob(f"one\nsee {text} here\n".encode(), "planted.txt"))
        caught(name, lambda s: s.blob(b"ok\n", f"planted/{text}"))
        caught(name, lambda s: s.text(f"Subject\n\nsee {text}", "message", None))
        caught(name, lambda s: s.picture_words(f"see {text}", "planted.png"))
    picture = planted_picture()
    note = b"tEXtComment\0planted"
    marked = picture[:33] + struct.pack(">I", len(note) - 4) + note + struct.pack(">I", zlib.crc32(note)) + picture[33:]
    caught(METADATA, lambda s: s.blob(marked, "planted.png"))
    caught(UNREADABLE, lambda s: s.blob(b"PK\3\4\xff\xfe\0\0", "planted.zip"))
    if paths is not None:
        caught(UNLISTED, lambda s: s.blob(b"ok\n", "planted-folder/notes.md"), paths)


def decoded(data: bytes) -> str | None:
    """A file's text, or None when it is binary.

    A NUL byte alone does not make a file binary: UTF-16 text is half NULs,
    and one stray NUL in a text file would otherwise switch layer 1 off for
    the whole file. A file is binary when its start, NULs aside, is not UTF-8.
    """
    if data[:2] in (b"\xff\xfe", b"\xfe\xff"):
        return data.decode("utf-16", errors="replace")
    sample = data[:8192]
    if b"\0" not in sample:
        return data.decode("utf-8", errors="replace")
    # UTF-16 with no byte-order mark: every other byte of plain text is NUL.
    for nuls, others, codec in ((sample[1::2], sample[0::2], "utf-16-le"), (sample[0::2], sample[1::2], "utf-16-be")):
        if nuls.count(0) * 10 >= len(nuls) * 6 and others.count(0) * 10 <= len(others):
            return data.decode(codec, errors="replace")
    stripped = sample.replace(b"\0", b"")
    try:
        stripped.decode("utf-8")
    except UnicodeDecodeError as error:
        # The sample can end part way through a character; anything else
        # that is not UTF-8 is binary.
        if len(data) <= len(sample) or error.start < len(stripped) - 3:
            return None
    return data.replace(b"\0", b"").decode("utf-8", errors="replace")


def readings(data: bytes) -> list[str]:
    """What a file may say, whatever it looks like: as plain text (in an older
    encoding when it is not UTF-8) and, with a NUL in it, as plain text without
    the NULs and as UTF-16 in both byte orders, from either byte."""
    try:
        found = [data.decode("utf-8")]
    except UnicodeDecodeError:
        found = [data.decode(codec, errors="replace") for codec in ("utf-8", "cp1252", "mac_roman")]
    # An ASCII letter in UTF-16 is half NUL, so with no NUL there is no word to find.
    if b"\0" in data:
        found.append(data.replace(b"\0", b"").decode("utf-8", errors="replace"))
        found += [data[start:].decode(codec, errors="replace") for codec in ("utf-16-le", "utf-16-be") for start in (0, 1)]
    return found


def git(root: Path, *args: str, input: bytes | None = None) -> bytes:
    result = subprocess.run(["git", *args], cwd=root, input=input, capture_output=True)
    if result.returncode != 0:
        raise SystemExit(f"git {' '.join(args)} failed: {result.stderr.decode(errors='replace').strip()}")
    return result.stdout


def tracked(root: Path) -> list[str]:
    return [p for p in git(root, "ls-files", "-z").decode().split("\0") if p]


def scan_tree(scanner: Scanner, root: Path, staged: bool) -> None:
    if staged:
        entries = git(root, "ls-files", "-s", "-z").decode().split("\0")
        objects = []
        for entry in entries:
            if not entry:
                continue
            meta, path = entry.split("\t", 1)
            mode, sha, _stage = meta.split()
            if mode != "160000":  # submodules have no blob
                objects.append((sha, path))
        for (sha, path), data in zip(objects, cat_blobs(root, [sha for sha, _ in objects])):
            if data is not None:
                scanner.blob(data, path)
        return
    for path in tracked(root):
        file = root / path
        if file.is_symlink():
            scanner.blob(os.readlink(file).encode(), path)
        elif file.is_file():
            scanner.blob(file.read_bytes(), path)


def cat_blobs(root: Path, shas: list[str], limit: int | None = None):
    """Yield each blob's bytes (None when over limit), in order, from one git process."""
    if not shas:
        return
    proc = subprocess.Popen(
        ["git", "cat-file", "--batch"], cwd=root, stdin=subprocess.PIPE, stdout=subprocess.PIPE
    )
    assert proc.stdin and proc.stdout
    import threading

    def feed() -> None:
        try:
            for sha in shas:
                proc.stdin.write(sha.encode() + b"\n")
            proc.stdin.close()
        except BrokenPipeError:
            pass

    writer = threading.Thread(target=feed, daemon=True)
    writer.start()
    for _ in shas:
        header = proc.stdout.readline().split()
        if len(header) < 3:
            yield None
            continue
        size = int(header[2])
        data = proc.stdout.read(size)
        proc.stdout.read(1)
        yield None if limit is not None and size > limit else data
    writer.join()
    proc.wait()


def scan_messages(scanner: Scanner, root: Path, revs: list[str]) -> None:
    out = git(root, "log", "--format=%H%x00%B%x00", *revs, "--")
    parts = out.decode("utf-8", errors="replace").split("\0")
    for sha, body in zip(parts[0::2], parts[1::2]):
        sha = sha.strip()
        if sha:
            scanner.text(body, f"commit {sha[:10]} message line", None)


def scan_since(scanner: Scanner, root: Path, since: str) -> None:
    """Every commit after `since`, as the mirror would publish it."""
    def at(sha: str, name: str) -> str:
        if not git(root, "ls-tree", "-z", sha, "--", name):
            return ""
        return git(root, "cat-file", "blob", f"{sha}:{name}").decode("utf-8", errors="replace")

    for sha, files in commits_since(root, since):
        short = f"commit {sha[:10]}"
        # A file or an exception that was fine then may be off the lists by now.
        # What is private is today's list: that is the one the mirror leaves out.
        allow = scanner.allow + parse_allowlist(at(sha, ALLOWLIST))
        paths = scanner.paths and scanner.paths.with_public(at(sha, PUBLIC_LIST))
        local = Scanner(scanner.terms, allow, paths)
        # The mirror keeps a message's subject line and drops the rest.
        local.line(git(root, "show", "-s", "--format=%s", sha).decode("utf-8", errors="replace"), f"{short} subject", None)
        files = [(blob, path) for blob, path in files if not (paths and paths.private(path))]
        for (_blob, path), data in zip(files, cat_blobs(root, [blob for blob, _ in files])):
            if data is None:
                raise SystemExit(f"check-publication: can't read a file of {short}")
            local.blob(data, path, f"{short} ")
        scanner.findings += local.findings


def scan_history(scanner: Scanner, root: Path) -> None:
    # Every blob of every commit, once, with every path it appeared under.
    paths: dict[str, set[str]] = defaultdict(set)
    for line in git(root, "rev-list", "--all", "--objects").decode("utf-8", errors="replace").splitlines():
        sha, _, path = line.partition(" ")
        if path:
            paths[sha].add(path)
    kinds = git(root, "cat-file", "--batch-check", input="\n".join(paths).encode() + b"\n").decode().splitlines()
    blobs = []
    for line in kinds:
        bits = line.split()
        if len(bits) >= 2 and bits[1] == "blob":
            blobs.append(bits[0])
    seen: set[tuple[str, int, str]] = set()
    for sha, data in zip(blobs, cat_blobs(root, blobs, HISTORY_MAX_BYTES)):
        if data is None:
            continue
        for path in sorted(paths[sha]):
            local = Scanner(scanner.terms, scanner.allow)
            local.blob(data, path)
            for finding in local.findings:
                key = (path, finding.layer, finding.pattern)
                if key not in seen:
                    seen.add(key)
                    # The path is shown with what is private cut out, as everywhere.
                    scanner.findings.append(Finding(f"{scanner.shown(path)} (history)", finding.layer, finding.pattern))
    # Every path any commit added, under every name: a blob is listed above
    # under one path only, so an old name of a renamed file is read here.
    names = git(root, "log", "--all", "--no-renames", "--format=", "--name-only", "-z").decode(
        "utf-8", errors="replace"
    )
    for path in sorted({p.strip() for p in names.split("\0") if p.strip()}):
        local = Scanner(scanner.terms, scanner.allow)
        local.line(path, "", path)
        for finding in local.findings:
            key = (path, finding.layer, finding.pattern)
            if key not in seen:
                seen.add(key)
                scanner.findings.append(Finding(f"{scanner.shown(path)} (history path)", finding.layer, finding.pattern))
    # Commit messages and identities, once per pattern.
    out = git(root, "log", "--all", "--format=%H%x00%an <%ae>%x00%cn <%ce>%x00%B%x00").decode(
        "utf-8", errors="replace"
    )
    parts = out.split("\0")
    counts: dict[tuple[str, int, str], int] = defaultdict(int)
    for i in range(0, len(parts) - 4, 4):
        author, committer, body = parts[i + 1], parts[i + 2], parts[i + 3]
        for kind, text in (("commit identity", author + "\n" + committer), ("commit message", body)):
            local = Scanner(scanner.terms, [])
            local.text(text, "", None)
            for finding in {(f.layer, f.pattern) for f in local.findings}:
                counts[(kind, *finding)] += 1
    for line in git(root, "for-each-ref", "--format=%(refname)").decode().splitlines():
        local = Scanner(scanner.terms, [])
        local.line(line, "", None)
        for f in {(f.layer, f.pattern) for f in local.findings}:
            counts[("ref name", *f)] += 1
    for (kind, layer, pattern), count in sorted(counts.items()):
        scanner.findings.append(Finding(f"{kind} ({count} commits)" if kind != "ref name" else f"{kind} ({count})", layer, pattern))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--staged", action="store_true", help="scan the index instead of the working tree")
    parser.add_argument("--messages", metavar="RANGE", help="also scan the commit messages of RANGE")
    parser.add_argument("--pr-title", metavar="TEXT", help="also scan a pull request's title")
    parser.add_argument("--pr-body", metavar="TEXT", help="also scan a pull request's body")
    parser.add_argument("--history", action="store_true", help="scan all of history instead of the tree")
    parser.add_argument("--root", type=Path, default=ROOT,
                        help="the checkout to scan, read only as data (default: this script's own)")
    parser.add_argument("--layer1-only", metavar="REASON",
                        help="skip the personal list, and say why in the one note line")
    parser.add_argument("--allowlist", type=Path, metavar="FILE",
                        help=f"the reviewed allowlist to apply, in place of ROOT's own {ALLOWLIST}")
    parser.add_argument("--source-main", type=Path, metavar="DIR",
                        help="the private source repository: both path lists must exist, here or in DIR")
    parser.add_argument("--since", metavar="COMMIT", help="also scan every commit after this one, as published")
    parser.add_argument("--pictures", metavar="RANGE", help='the pictures a range (a...b) adds or changes, or "all"')
    parser.add_argument("--read-pictures", type=Path, metavar="DIR", help="read those pictures' words into DIR, and stop")
    parser.add_argument("--picture-text", type=Path, metavar="DIR", help="also scan the words read into DIR")
    args = parser.parse_args(argv)
    if args.history and args.staged:
        parser.error("--history and --staged do not combine")
    if bool(args.pictures) != bool(args.read_pictures or args.picture_text):
        parser.error("--pictures goes with --read-pictures or --picture-text")

    paths = PathLists.load([args.root] + ([args.source_main] if args.source_main else []),
                           required=args.source_main is not None)
    if args.read_pictures:
        return read_pictures(args.root, args.pictures, args.read_pictures, paths, args.since)

    if args.layer1_only is not None:
        # The personal list is not read at all, even if one is around.
        terms, note = Terms([]), f"layer 1 only: {args.layer1_only}"
    else:
        terms, note = Terms.load(dict(os.environ))
    if note:
        print(f"check-publication: {note}", file=sys.stderr)
    # --allowlist: the pull-request scan applies main's list over the PR's tree.
    allow = load_allowlist(args.allowlist or args.root / ALLOWLIST)
    prove(terms, paths)
    # What is on the lists now says nothing about files that are long gone.
    scanner = Scanner(terms, allow, None if args.history else paths)

    if args.history:
        scan_history(scanner, args.root)
    else:
        scan_tree(scanner, args.root, args.staged)
    if args.messages:
        scan_messages(scanner, args.root, [args.messages])
    if args.since:
        scan_since(scanner, args.root, args.since)
    if args.picture_text:
        for sha, path, _data in pictures(args.root, args.pictures, paths, args.since):
            words = args.picture_text / f"{sha}.txt"
            if not words.is_file():
                raise SystemExit(f"check-publication: nobody read the words in {scanner.shown(path)}")
            scanner.picture_words(words.read_text(encoding="utf-8"), path)
    if args.pr_title is not None:
        scanner.text(args.pr_title, "pull request title line", None)
    if args.pr_body is not None:
        scanner.text(args.pr_body, "pull request body line", None)

    problems = [str(f) for f in scanner.findings]
    if not args.history:
        present = set(tracked(args.root))
        for entry in allow:
            # An entry for a file the public copy leaves out is not stale.
            if not entry.used and entry.path in present:
                # A note, never a failure: a new exception lands in a pull
                # request of its own, before the code it covers (the
                # pull-request scan applies main's list), so for a while it
                # allows nothing on main.
                print(f"check-publication: note: {ALLOWLIST}:{entry.number}: allows nothing;"
                      " remove it if the code it covered is gone", file=sys.stderr)
    for problem in problems:
        print(problem)
    if problems:
        if args.history:
            advice = "History is only reported: a history rewrite removes them, this check changes nothing."
        else:
            advice = f"Reword them (AGENTS.md, publication rule); a reviewed layer-1 exception goes in {ALLOWLIST}."
            if any(f.pattern == UNLISTED for f in scanner.findings):
                advice += (f"\n{UNLISTED}: decide whether each file is published. If it isn't, keep it in private/"
                           f" or name it in {PRIVATE_LIST}. If it is, name it in {PUBLIC_LIST}.")
            if args.since and any(f.where.startswith("commit ") for f in scanner.findings):
                advice += ("\nA finding in a commit stays when a later one removes it, because the mirror publishes both."
                           f" A file that was never published can still go in {PRIVATE_LIST}; for anything else,"
                           " ask the maintainer how to take it out of main before the mirror runs again.")
            if any(f.pattern == METADATA for f in scanner.findings):
                advice += f"\n{METADATA}: export the picture again without metadata (cwebp -metadata none, or exiftool -all=)."
        print(f"check-publication: {len(problems)} finding(s). {advice}", file=sys.stderr)
        return 1
    layers = "layers 1 and 2" if terms.entries else "layer 1"
    print(f"check-publication: ok ({layers})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
