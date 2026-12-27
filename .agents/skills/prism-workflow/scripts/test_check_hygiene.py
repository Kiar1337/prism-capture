#!/usr/bin/env python3
"""Plants violations in a temporary repository and checks that check_hygiene.py finds each of them.

Runs as part of `verify_build.sh --guardrails-only`, so also in CI. The planted values are fake and put together
from pieces, so this file passes the hygiene check itself.
"""

from __future__ import annotations

import os
import pathlib
import struct
import subprocess
import sys
import tempfile
import zlib

sys.dont_write_bytecode = True
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import check_hygiene  # noqa: E402

RANDOM = "A1b2C3d4E5f6G7h8I9j0"
HOME = "/Us" + "ers/janedoe"
WORD = "zorptester"


def png(*chunks: tuple[bytes, bytes]) -> bytes:
    body = [(b"IHDR", struct.pack(">IIBBBBB", 1, 1, 8, 0, 0, 0, 0)), *chunks, (b"IDAT", zlib.compress(b"\0\0")), (b"IEND", b"")]
    return b"\x89PNG\r\n\x1a\n" + b"".join(
        struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d)) for t, d in body
    )


def jxl(*boxes: tuple[bytes, bytes]) -> bytes:
    return check_hygiene.JXL_CONTAINER_SIG + b"".join(struct.pack(">I4s", 8 + len(d), t) + d for t, d in boxes)


PNG_TEXT = png((b"tEXt", b"Author\0Jane"))
JPEG_EXIF = b"\xff\xd8\xff\xe1\x00\x10Exif\0\0ABCDEFGH\xff\xd9"

# (what, path, content: text, bytes or a pathlib link target)
VIOLATIONS = [
    ("Mac home path", "docs/x.md", f"{HOME}/Project"),
    ("Linux home path", "docs/x.md", "/ho" + "me/janedoe/x"),
    ("Windows home path", "docs/x.md", "C:\\Us" + "ers\\janedoe\\x"),
    ("home path in a link", "docs/x.md", "x://open?path=%2FUs" + "ers%2Fjanedoe%2Fx"),
    ("home path in a file with allowed placeholders", "AGENTS.md", "/Us" + f"ers/... and {HOME}/x"),
    ("home path in UTF-16 with a byte order mark", "docs/x.strings", f"{HOME}/x".encode("utf-16")),
    ("home path in UTF-16 LE", "docs/x.strings", f"{HOME}/x".encode("utf-16-le")),
    ("home path in UTF-16 BE", "docs/x.strings", f"{HOME}/x".encode("utf-16-be")),
    ("temp folder path", "docs/x.md", "/private/var/fol" + "ders/ab/cdefghij0000gn/T/x"),
    ("link to a home folder", "docs/link", pathlib.PurePosixPath(f"{HOME}/x")),
    ("private word in a text", "docs/x.md", f"made by {WORD} here"),
    ("private word in a file name", f"docs/notes_{WORD}_1.md", "x"),
    ("email address", "docs/x.md", "jane.doe@" + "gmail.com"),
    ("private key", "docs/x.md", "-----BEGIN RSA PRIV" + "ATE KEY-----"),
    *((f"GitHub token gh{kind}_", "docs/x.md", f"gh{kind}" + f"_{RANDOM}{RANDOM[:16]}") for kind in "oprsu"),
    ("GitHub fine-grained token", "docs/x.md", "github" + f"_pat_{RANDOM}_{RANDOM}"),
    ("AWS key", "docs/x.md", "AKI" + "AIOSFODNN7EXAMPLE"),
    ("Google key", "docs/x.md", "AIz" + f"a{RANDOM}{RANDOM[:15]}"),
    ("OpenAI key", "docs/x.md", "sk" + f"-{RANDOM}{RANDOM}"),
    ("OpenAI project key", "docs/x.md", "sk" + f"-proj-Ab1_{RANDOM[:12]}-{RANDOM[:14]}_{RANDOM[:12]}"),
    ("Anthropic key", "docs/x.md", "sk" + f"-ant-api03-{RANDOM}-{RANDOM}"),
    ("Stripe key", "docs/x.md", "sk" + f"_live_{RANDOM}"),
    ("Slack token", "docs/x.md", "xox" + f"b-123456789012-{RANDOM}"),
    ("signing identity", "docs/x.md", "Developer ID Appli" + "cation: Jane Doe (AB12CD34EF)"),
    (".DS_Store added by force", "docs/.DS_Store", "x"),
    ("audit note added by force", "AUDIT_2026-01-01.md", "x"),
    ("PNG with EXIF", "docs/x.png", png((b"eXIf", b"MM"))),
    ("PNG with a text chunk", "docs/x.PNG", PNG_TEXT),
    ("PNG named .jpg", "docs/x.jpg", PNG_TEXT),
    ("JPEG with EXIF", "docs/x.jpg", JPEG_EXIF),
    ("JPEG without a file extension", "docs/x", JPEG_EXIF),
    ("JPEG XL with EXIF", "docs/x.jxl", jxl((b"Exif", b"\0\0\0\0MM"))),
    ("JPEG XL with compressed XMP", "docs/x.jxl", jxl((b"brob", b"xml abc"))),
    ("HEIC with EXIF", "docs/x.heic", b"\0\0\0\x18ftypheic\0\0\0\0infe\0Exif\0"),
    ("video with a location", "docs/x.mov", b"\0\0\0\x14ftypqt  \0\0\0\0qt  \xa9xyz+48.1"),
    ("WebP with EXIF", "docs/x.webp", b"RIFF\x20\0\0\0WEBPVP8X\0\0\0\0EXIF\0\0\0\0"),
    ("GIF with XMP", "docs/x.gif", b"GIF89a\1\0\1\0\0\0\0!\xff\x0bXMP DataXMP"),
    ("TIFF", "docs/x.tiff", b"II*\0\x08\0\0\0"),
    ("SVG with metadata", "docs/x.svg", "<svg><metadata>a</metadata></svg>"),
    ("SVG with a file link", "docs/x.svg", '<svg href="file:///x"/>'),
    ("public log of a path", "Sources/Prism/X.swift", 'PrismLog.app.info("p \\(url.path, privacy: .public)")'),
]

HARMLESS = [
    ("placeholder path", "AGENTS.md", "never commit /Us" + "ers/... paths"),
    ("no-reply address", "docs/x.md", "1+jane@users.noreply.github.com, jane@example.com"),
    ("retina image name", "docs/icon@2x.png", png()),
    ("hyphenated words", "docs/x.md", "sk-this-is-only-a-very-long-hyphenated-name"),
    ("private word inside a longer word", "docs/x.md", f"{WORD}s"),
    ("JPEG XL without metadata", "docs/x.jxl", jxl((b"ftyp", b"jxl \0\0\0\0jxl "), (b"jxlc", b"\xff\x0a"))),
    ("WebP without metadata", "docs/x.webp", b"RIFF\x0c\0\0\0WEBPVP8 \0\0\0\0"),
    ("UTF-16 text", "docs/x.strings", "hello there".encode("utf-16")),
    ("link inside the repository", "docs/link", pathlib.PurePosixPath("../README.md")),
]


def main() -> int:
    # Inside a git hook these variables point at the real repository, which must stay untouched.
    for name in [n for n in os.environ if n.startswith("GIT_")]:
        del os.environ[name]
    os.environ["PRISM_HYGIENE_PRIVATE_WORDS"] = f" {WORD.upper()} ,"
    failures: list[str] = []

    for cases, expected in ((VIOLATIONS, True), (HARMLESS, False)):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp) / "repo"
            root.mkdir()
            (root / ".gitignore").write_text(".DS_Store\nAUDIT_*.md\n")
            planted: dict[str, str] = {}
            for number, (what, rel, content) in enumerate(cases):
                rel = rel.replace("docs/", f"docs/{number}/")  # Every case gets its own file.
                assert rel not in planted, rel
                planted[rel] = what
                path = root / rel
                path.parent.mkdir(parents=True, exist_ok=True)
                if isinstance(content, pathlib.PurePath):
                    path.symlink_to(content)
                else:
                    path.write_bytes(content.encode("utf-8") if isinstance(content, str) else content)
            for args in (["init", "-q"], ["add", "-f", "-A"]):
                subprocess.run(["git", *args], cwd=root, check=True)

            for staged_only in (False, True):
                mode = "staged files" if staged_only else "whole repository"
                errors = check_hygiene.scan_repo(root, staged_only=staged_only)
                for rel, what in planted.items():
                    own = [e for e in errors if e.startswith((f"{rel}:", f"{rel} (file name):"))]
                    if bool(own) != expected:
                        failures.append(f"{what} ({mode}): " + ("not found" if expected else f"wrongly reported: {own}"))
                    if any(WORD in e.lower().replace(rel, "") for e in own):
                        failures.append(f"{what} ({mode}): the private word is printed")

    for failure in failures:
        print(f"HYGIENE TEST FAILED: {failure}", file=sys.stderr)
    if not failures:
        print(f"    Hygiene check tests passed ({len(VIOLATIONS)} planted violations, {len(HARMLESS)} harmless files).")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
