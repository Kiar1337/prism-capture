#!/usr/bin/env python3
"""Repository, bundle, and asset hygiene check for Project Prism.

Checks tracked/staged repository files and built `.app` bundles for:
  - Machine-specific paths (/Users/..., /home/..., C:\\Users\\...)
  - Local username / $HOME / workspace folder strings
  - Email addresses, private keys, API tokens, and hardcoded signing identities
  - PNG metadata chunks (eXIf, tEXt, iTXt, zTXt, tIME), JPEG EXIF/XMP/COM segments, and JPEG XL ISOBMFF metadata boxes (Exif, xml , jumb, brob)
  - SVG <metadata> blocks and local URIs
  - Swift PrismLog calls that mark file paths/device names/errors as `privacy: .public`
  - .DS_Store files, Mach-O debug-map path symbols, and Finder/capture xattrs

Also provides `--scrub-assets <path...>` to safely strip EXIF/XMP/text chunks from
PNG images (preserving ICC color profiles and Retina pHYs DPI), strip EXIF/XMP/JUMBF
boxes from JPEG XL ISOBMFF containers, and remove Finder, quarantine, and
screen-capture extended attributes.
"""

from __future__ import annotations

import argparse
import ctypes
import ctypes.util
import os
import pathlib
import pwd
import re
import struct
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[4]

FORBIDDEN_PNG_CHUNKS = {b"eXIf", b"tEXt", b"iTXt", b"zTXt", b"tIME"}
JXL_CONTAINER_SIG = b"\x00\x00\x00\x0cJXL \r\n\x87\n"
FORBIDDEN_JXL_BOXES = {b"Exif", b"xml ", b"jumb"}
FORBIDDEN_XATTR_PREFIXES = (
    "com.apple.quarantine",
    "com.apple.FinderInfo",
    "com.apple.lastuseddate#PS",
    "com.apple.metadata:kMDItemWhereFroms",
    "com.apple.metadata:kMDItemIsScreenCapture",
    "com.apple.metadata:kMDItemScreenCaptureGlobalRect",
    "com.apple.metadata:kMDItemScreenCaptureType",
    "com.apple.metadata:_kMDItemUserTags",
    "com.apple.metadata:kMDLabel_",
)

GENERIC_USERNAMES = {
    "root", "admin", "administrator", "user", "runner", "runneradmin",
    "mac", "macos", "prism", "build", "builder", "nobody", "daemon",
    "guest", "test", "tester", "ci", "github", "actions", "ec2-user",
    "ubuntu", "debian", "distiller", "vagrant",
}

GENERIC_PARENT_DIRS = {
    "work", "workspace", "src", "source", "sources", "repo", "repos",
    "code", "project", "projects", "documents", "desktop", "downloads",
    "tmp", "temp", "var", "opt", "home", "users", "runner", "a", "s",
    "project prism", "prism", "prism-capture",
}

# Exact placeholder tokens allowed in specific documentation/test files.
# Any real local path (e.g. a real username) in these same files still fails.
ALLOWED_PLACEHOLDER_PATHS = {
    "AGENTS.md": {b"/Users/..."},
    "build_app.sh": {b"/Users/..."},
    "Tests/PrismTests/LifecycleTests.swift": {b"/Users/x"},
}

SELF_REL = ".agents/skills/prism-workflow/scripts/check_hygiene.py"

HOME_PATH_RE = re.compile(rb"/(?:Users|home)/[A-Za-z0-9._-]+|[A-Za-z]:\\Users\\[A-Za-z0-9._-]+")
EMAIL_RE = re.compile(rb"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b")
SECRET_PATTERNS = [
    ("private key", re.compile(rb"BEGIN [A-Z0-9 ]*PRIVATE KEY")),
    ("GitHub token", re.compile(rb"\b(?:ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})\b")),
    ("Google API key", re.compile(rb"\bAIza[0-9A-Za-z_-]{30,}\b")),
    ("OpenAI/Stripe-style secret key", re.compile(rb"\bsk-(?:live|test|proj)?-?[A-Za-z0-9]{20,}\b")),
    ("AWS access key", re.compile(rb"\bAKIA[0-9A-Z]{16}\b")),
]
SIGNING_ID_RE = re.compile(rb"(?:Developer ID (?:Application|Installer)|Apple Development):\s*[^\n\"']+")

PRISM_LOG_SENSITIVE_PUBLIC_RE = re.compile(
    r"PrismLog\.[A-Za-z0-9_]+\.[A-Za-z0-9_]+\s*\((?:[^()]|\([^()]*\))*?"
    r"\\\(\s*[^)\\]*(?:\.path\b|localizedName\b|deviceName\b|outputName\b|senderPath\b|localizedDescription\b|bookmark\b)"
    r"[^)\\]*privacy:\s*\.public",
    re.S,
)


def detect_host_identifiers(root: pathlib.Path) -> tuple[str | None, str | None, str | None]:
    """Return (home_dir, username, parent_workspace_dir) worth checking on this host."""
    home = os.environ.get("HOME") or ""
    if home and (home.startswith("/Users/") or home.startswith("/home/")):
        home_check: str | None = home
    else:
        home_check = None

    user = os.environ.get("USER") or ""
    if not user:
        try:
            user = pwd.getpwuid(os.getuid()).pw_name
        except Exception:
            user = ""
    user_check = user if (len(user) >= 4 and user.lower() not in GENERIC_USERNAMES) else None

    parent_name = root.parent.name
    parent_check = (
        parent_name
        if (
            len(parent_name) >= 5
            and parent_name.lower() not in GENERIC_PARENT_DIRS
            and parent_name.lower() != root.name.lower()
        )
        else None
    )
    return home_check, user_check, parent_check


def inspect_png_chunks(data: bytes) -> list[str]:
    issues: list[str] = []
    if len(data) < 8 or data[:8] != b"\x89PNG\r\n\x1a\n":
        return issues
    pos = 8
    while pos + 8 <= len(data):
        length, ctype = struct.unpack(">I4s", data[pos:pos + 8])
        pos += 8
        chunk_end = pos + length
        if chunk_end + 4 > len(data):
            break
        if ctype in FORBIDDEN_PNG_CHUNKS:
            issues.append(f"{ctype.decode('ascii')} ({length}B)")
        pos = chunk_end + 4
    return issues


def scrub_png_file(path: pathlib.Path) -> tuple[bool, list[str]]:
    """Strip forbidden metadata chunks from a PNG in-place while preserving color & DPI chunks."""
    data = path.read_bytes()
    if len(data) < 8 or data[:8] != b"\x89PNG\r\n\x1a\n":
        return False, []
    out = bytearray(data[:8])
    removed: list[str] = []
    pos = 8
    while pos + 8 <= len(data):
        length, ctype = struct.unpack(">I4s", data[pos:pos + 8])
        chunk_total = 12 + length
        if pos + chunk_total > len(data):
            out.extend(data[pos:])
            break
        if ctype in FORBIDDEN_PNG_CHUNKS:
            removed.append(ctype.decode("ascii"))
        else:
            out.extend(data[pos:pos + chunk_total])
        pos += chunk_total
    if removed:
        path.write_bytes(bytes(out))
        return True, removed
    return False, []


def inspect_jpeg_segments(data: bytes) -> list[str]:
    """Check JPEG bytes for APP1 (EXIF/XMP), APP13 (IPTC), or COM comment segments."""
    if len(data) < 4 or data[:2] != b"\xff\xd8":
        return []
    issues: list[str] = []
    pos = 2
    while pos + 4 <= len(data):
        if data[pos] != 0xFF:
            break
        marker = data[pos + 1]
        pos += 2
        if marker in (0xD9, 0xDA):  # EOI or SOS
            break
        if marker in (0x01,) or (0xD0 <= marker <= 0xD7):
            continue
        seg_len = struct.unpack(">H", data[pos:pos + 2])[0]
        if seg_len < 2 or pos + seg_len > len(data):
            break
        if marker == 0xE1:
            issues.append(f"APP1/EXIF-XMP ({seg_len}B)")
        elif marker == 0xED:
            issues.append(f"APP13/IPTC ({seg_len}B)")
        elif marker == 0xFE:
            issues.append(f"COM ({seg_len}B)")
        pos += seg_len
    return issues


def _iter_isobmff_boxes(data: bytes):
    """Yield (start, end, hdr_len, box_type) for top-level ISOBMFF boxes."""
    pos = 0
    total = len(data)
    while pos + 8 <= total:
        size, btype = struct.unpack(">I4s", data[pos:pos + 8])
        hdr = 8
        if size == 1:
            if pos + 16 > total:
                break
            size = struct.unpack(">Q", data[pos + 8:pos + 16])[0]
            hdr = 16
        elif size == 0:
            size = total - pos
        if size < hdr or pos + size > total:
            break
        yield pos, pos + size, hdr, btype
        pos += size


def _jxl_forbidden_box_label(data: bytes, start: int, end: int, hdr: int, btype: bytes) -> str | None:
    size = end - start
    if btype in FORBIDDEN_JXL_BOXES:
        return f"{btype.decode('ascii')} ({size}B)"
    if btype == b"brob" and size >= hdr + 4:
        inner = data[start + hdr:start + hdr + 4]
        if inner in FORBIDDEN_JXL_BOXES:
            return f"brob/{inner.decode('ascii')} ({size}B)"
    return None


def inspect_jxl_boxes(data: bytes) -> list[str]:
    """Check JPEG XL ISOBMFF container bytes for EXIF, XMP (`xml `), JUMBF, or `brob`-wrapped metadata boxes."""
    if not data.startswith(JXL_CONTAINER_SIG):
        return []
    issues: list[str] = []
    for start, end, hdr, btype in _iter_isobmff_boxes(data):
        label = _jxl_forbidden_box_label(data, start, end, hdr, btype)
        if label is not None:
            issues.append(label)
    return issues


def scrub_jxl_file(path: pathlib.Path) -> tuple[bool, list[str]]:
    """Strip forbidden EXIF/XMP/JUMBF (including brob-wrapped) boxes from a JPEG XL container in-place."""
    data = path.read_bytes()
    if not data.startswith(JXL_CONTAINER_SIG):
        return False, []
    out = bytearray()
    removed: list[str] = []
    last_end = 0
    for start, end, hdr, btype in _iter_isobmff_boxes(data):
        if start > last_end:
            out.extend(data[last_end:start])
        label = _jxl_forbidden_box_label(data, start, end, hdr, btype)
        if label is not None:
            removed.append(label)
        else:
            out.extend(data[start:end])
        last_end = end
    if last_end < len(data):
        out.extend(data[last_end:])
    if removed:
        path.write_bytes(bytes(out))
        return True, removed
    return False, []


_DARWIN_LIBC = None
if sys.platform == "darwin":
    _libc_name = ctypes.util.find_library("c")
    if _libc_name:
        _DARWIN_LIBC = ctypes.CDLL(_libc_name, use_errno=True)
        _DARWIN_LIBC.listxattr.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_size_t, ctypes.c_int]
        _DARWIN_LIBC.listxattr.restype = ctypes.c_ssize_t
        _DARWIN_LIBC.removexattr.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_int]
        _DARWIN_LIBC.removexattr.restype = ctypes.c_int


def _list_all_xattrs(path: pathlib.Path) -> list[str]:
    if _DARWIN_LIBC is not None:
        raw_path = os.fsencode(path)
        size = _DARWIN_LIBC.listxattr(raw_path, None, 0, 1)  # XATTR_NOFOLLOW = 1
        if size <= 0:
            return []
        buf = ctypes.create_string_buffer(size)
        read = _DARWIN_LIBC.listxattr(raw_path, buf, size, 1)
        if read <= 0:
            return []
        return [name.decode("utf-8", errors="replace") for name in buf.raw[:read].split(b"\x00") if name]
    if hasattr(os, "listxattr"):
        try:
            return list(os.listxattr(path, follow_symlinks=False))
        except OSError:
            return []
    return []


def list_sensitive_xattrs(path: pathlib.Path) -> list[str]:
    attrs = _list_all_xattrs(path)
    return [a for a in attrs if any(a.startswith(p) for p in FORBIDDEN_XATTR_PREFIXES)]


def clear_sensitive_xattrs(path: pathlib.Path) -> list[str]:
    removed: list[str] = []
    raw_path = os.fsencode(path)
    for attr in list_sensitive_xattrs(path):
        if _DARWIN_LIBC is not None:
            if _DARWIN_LIBC.removexattr(raw_path, attr.encode("utf-8"), 1) == 0:
                removed.append(attr)
        elif hasattr(os, "removexattr"):
            try:
                os.removexattr(path, attr, follow_symlinks=False)
                removed.append(attr)
            except OSError:
                pass
    return removed


def scan_bytes_for_privacy(
    data: bytes,
    label: str,
    rel_key: str,
    *,
    is_bundle: bool,
    home_check: str | None,
    user_check: str | None,
    parent_check: str | None,
    allow_signing_id: bool = False,
) -> list[str]:
    errors: list[str] = []
    is_self = (not is_bundle) and (rel_key == SELF_REL)

    # 1. Home directory paths (/Users/..., /home/..., C:\Users\...)
    if not is_self:
        allowed_tokens = ALLOWED_PLACEHOLDER_PATHS.get(rel_key, set())
        bad_paths = [
            m.group(0).decode("utf-8", errors="replace")
            for m in HOME_PATH_RE.finditer(data)
            if m.group(0) not in allowed_tokens
        ]
        if bad_paths:
            errors.append(f"{label}: local home path leaked ({sorted(set(bad_paths))[:3]})")

    # 2. Exact $HOME or parent workspace directory name
    if not is_self and home_check and home_check.encode("utf-8") in data:
        errors.append(f"{label}: current $HOME path leaked")
    if not is_self and parent_check and parent_check.encode("utf-8") in data:
        errors.append(f"{label}: parent workspace directory name leaked")

    # 3. Current machine username (word/path bounded to avoid spurious substring matches)
    if not is_self and user_check:
        user_rx = re.compile(rb"(?:^|[^A-Za-z0-9_])" + re.escape(user_check.encode("utf-8")) + rb"(?:$|[^A-Za-z0-9_])", re.I)
        if user_rx.search(data):
            errors.append(f"{label}: current host username leaked")

    # 4. Real email addresses (text files only; skip binary files to avoid noise)
    if not is_bundle and not is_self and b"\x00" not in data[:4096]:
        bad_emails = []
        for m in EMAIL_RE.finditer(data):
            addr = m.group(0).decode("utf-8", errors="replace")
            lower = addr.lower()
            if lower.endswith("@users.noreply.github.com") or lower.endswith("@example.com"):
                continue
            bad_emails.append(addr)
        if bad_emails:
            errors.append(f"{label}: email address found ({sorted(set(bad_emails))[:3]})")

    # 5. Secrets / private keys / tokens
    if not is_self:
        for secret_name, rx in SECRET_PATTERNS:
            if rx.search(data):
                errors.append(f"{label}: potential {secret_name} detected")

    # 6. Hardcoded personal Apple signing identity
    if not is_self and not allow_signing_id and SIGNING_ID_RE.search(data):
        errors.append(f"{label}: hardcoded Apple signing identity detected")

    return errors


def git_rel_paths(root: pathlib.Path, staged_only: bool) -> list[str]:
    if staged_only:
        out = subprocess.check_output(
            ["git", "diff", "--cached", "--name-only", "--diff-filter=ACMR", "-z"],
            cwd=root,
        )
        # Keep every staged entry even if deleted/modified on disk; bytes come from `git show :<path>`.
        return sorted({p.decode("utf-8") for p in out.split(b"\x00") if p})

    tracked = subprocess.check_output(["git", "ls-files", "-z"], cwd=root)
    untracked = subprocess.check_output(
        ["git", "ls-files", "--others", "--exclude-standard", "-z"],
        cwd=root,
    )
    rels: set[str] = set()
    for raw in tracked.split(b"\x00") + untracked.split(b"\x00"):
        if not raw:
            continue
        rel = raw.decode("utf-8")
        if (root / rel).is_file():
            rels.add(rel)
    return sorted(rels)


def read_repo_bytes(root: pathlib.Path, rel: str, staged_only: bool) -> bytes | None:
    if staged_only:
        try:
            return subprocess.check_output(["git", "show", f":{rel}"], cwd=root)
        except subprocess.CalledProcessError:
            return None
    path = root / rel
    if not path.is_file():
        return None
    return path.read_bytes()


def scan_repo(root: pathlib.Path, staged_only: bool) -> list[str]:
    errors: list[str] = []
    home_check, user_check, parent_check = detect_host_identifiers(root)
    rels = git_rel_paths(root, staged_only=staged_only)

    for rel in rels:
        pure_path = pathlib.PurePosixPath(rel)
        if pure_path.name == ".DS_Store":
            errors.append(f"{rel}: .DS_Store file must never be tracked or staged")
            continue

        data = read_repo_bytes(root, rel, staged_only=staged_only)
        if data is None:
            continue

        errors.extend(
            scan_bytes_for_privacy(
                data,
                rel,
                rel,
                is_bundle=False,
                home_check=home_check,
                user_check=user_check,
                parent_check=parent_check,
            )
        )

        suffix = pure_path.suffix.lower()
        if suffix == ".png":
            bad_chunks = inspect_png_chunks(data)
            if bad_chunks:
                errors.append(
                    f"{rel}: PNG metadata chunks present ({', '.join(bad_chunks)}). "
                    f"Run: python3 {SELF_REL} --scrub-assets {rel}"
                )
        elif suffix in (".jpg", ".jpeg"):
            bad_segs = inspect_jpeg_segments(data)
            if bad_segs:
                errors.append(f"{rel}: JPEG metadata segments present ({', '.join(bad_segs)})")
        elif suffix == ".jxl":
            bad_boxes = inspect_jxl_boxes(data)
            if bad_boxes:
                errors.append(
                    f"{rel}: JPEG XL metadata boxes present ({', '.join(bad_boxes)}). "
                    f"Run: python3 {SELF_REL} --scrub-assets {rel}"
                )
        elif suffix == ".svg":
            txt = data.decode("utf-8", errors="ignore")
            if "<metadata" in txt.lower():
                errors.append(f"{rel}: SVG contains <metadata> block")
            if "file://" in txt:
                errors.append(f"{rel}: SVG contains local file:// URI")
        elif suffix == ".swift" and rel.startswith("Sources/Prism/"):
            txt = data.decode("utf-8", errors="ignore")
            if PRISM_LOG_SENSITIVE_PUBLIC_RE.search(txt):
                errors.append(f"{rel}: PrismLog logs sensitive path/device/error with `privacy: .public` (use `.private`)")

    return errors


def scan_bundle(root: pathlib.Path, bundle_path: pathlib.Path) -> list[str]:
    errors: list[str] = []
    if not bundle_path.is_dir():
        return [f"Bundle not found: {bundle_path}"]

    home_check, user_check, parent_check = detect_host_identifiers(root)
    allow_signing_id = bool(os.environ.get("PRISM_SIGN_IDENTITY"))

    for dirpath, dirnames, filenames in os.walk(bundle_path):
        dpath = pathlib.Path(dirpath)
        bad_dir_xattrs = list_sensitive_xattrs(dpath)
        if bad_dir_xattrs:
            rel = dpath.relative_to(bundle_path).as_posix()
            errors.append(f"{bundle_path.name}/{rel}: sensitive xattrs present ({', '.join(bad_dir_xattrs)})")

        for fn in filenames:
            fpath = dpath / fn
            rel = fpath.relative_to(bundle_path).as_posix()
            label = f"{bundle_path.name}/{rel}"

            if fn == ".DS_Store":
                errors.append(f"{label}: .DS_Store file inside app bundle")
                continue

            bad_xattrs = list_sensitive_xattrs(fpath)
            if bad_xattrs:
                errors.append(f"{label}: sensitive xattrs present ({', '.join(bad_xattrs)})")

            if fpath.is_symlink():
                continue

            data = fpath.read_bytes()
            errors.extend(
                scan_bytes_for_privacy(
                    data,
                    label,
                    rel,
                    is_bundle=True,
                    home_check=home_check,
                    user_check=user_check,
                    parent_check=parent_check,
                    allow_signing_id=allow_signing_id,
                )
            )

            suffix = fpath.suffix.lower()
            if suffix == ".png":
                bad_chunks = inspect_png_chunks(data)
                if bad_chunks:
                    errors.append(f"{label}: PNG metadata chunks present ({', '.join(bad_chunks)})")
            elif suffix in (".jpg", ".jpeg"):
                bad_segs = inspect_jpeg_segments(data)
                if bad_segs:
                    errors.append(f"{label}: JPEG metadata segments present ({', '.join(bad_segs)})")
            elif suffix == ".jxl":
                bad_boxes = inspect_jxl_boxes(data)
                if bad_boxes:
                    errors.append(f"{label}: JPEG XL metadata boxes present ({', '.join(bad_boxes)})")

    # Verify Mach-O binary contains no residual N_OSO / local-path debug symbols
    main_bin = bundle_path / "Contents/MacOS/Prism"
    if main_bin.is_file():
        try:
            nm_out = subprocess.check_output(["nm", "-a", str(main_bin)], stderr=subprocess.DEVNULL, text=True)
            for line in nm_out.splitlines():
                if " OSO " in line or "/Users/" in line or "/home/" in line:
                    errors.append(f"{bundle_path.name}/Contents/MacOS/Prism: debug symbol path leaked ({line.strip()[:120]})")
                    break
        except (OSError, subprocess.CalledProcessError):
            pass

    return errors


def scrub_assets(targets: list[pathlib.Path]) -> int:
    scrubbed_pngs = 0
    scrubbed_jxls = 0
    scrubbed_xattrs = 0

    def process_file(p: pathlib.Path) -> None:
        nonlocal scrubbed_pngs, scrubbed_jxls, scrubbed_xattrs
        suffix = p.suffix.lower()
        if suffix == ".png":
            changed, chunks = scrub_png_file(p)
            if changed:
                scrubbed_pngs += 1
                print(f"Stripped PNG chunks {chunks} from {p}")
        elif suffix == ".jxl":
            changed, boxes = scrub_jxl_file(p)
            if changed:
                scrubbed_jxls += 1
                print(f"Stripped JPEG XL boxes {boxes} from {p}")
        removed = clear_sensitive_xattrs(p)
        if removed:
            scrubbed_xattrs += len(removed)
            print(f"Cleared xattrs {removed} on {p}")

    for target in targets:
        if not target.exists():
            print(f"WARNING: path does not exist: {target}", file=sys.stderr)
            continue
        if target.is_dir():
            removed_dir = clear_sensitive_xattrs(target)
            if removed_dir:
                scrubbed_xattrs += len(removed_dir)
                print(f"Cleared xattrs {removed_dir} on {target}")
            for dirpath, _, filenames in os.walk(target):
                dpath = pathlib.Path(dirpath)
                if dpath != target:
                    removed_sub = clear_sensitive_xattrs(dpath)
                    if removed_sub:
                        scrubbed_xattrs += len(removed_sub)
                        print(f"Cleared xattrs {removed_sub} on {dpath}")
                for fn in filenames:
                    fpath = dpath / fn
                    if not fpath.is_symlink():
                        process_file(fpath)
        else:
            process_file(target)

    print(
        f"Scrub complete: {scrubbed_pngs} PNG(s) cleaned, "
        f"{scrubbed_jxls} JXL(s) cleaned, {scrubbed_xattrs} sensitive xattr(s) removed."
    )
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Prism Capture repo, bundle, and asset hygiene checker")
    parser.add_argument("--staged", action="store_true", help="Scan only git-staged files (for pre-commit hooks)")
    parser.add_argument("--bundle", type=pathlib.Path, help="Scan a built .app bundle (in addition to or without repo)")
    parser.add_argument("--bundle-only", action="store_true", help="Only scan --bundle, skip repo scan")
    parser.add_argument("--scrub-assets", nargs="+", type=pathlib.Path, help="Strip PNG/JXL metadata & sensitive xattrs from paths")
    args = parser.parse_args()

    if args.scrub_assets:
        return scrub_assets(args.scrub_assets)

    errors: list[str] = []
    if not args.bundle_only:
        errors.extend(scan_repo(ROOT, staged_only=args.staged))
    if args.bundle is not None:
        errors.extend(scan_bundle(ROOT, args.bundle))

    if errors:
        for err in errors:
            print(f"HYGIENE ERROR: {err}", file=sys.stderr)
        return 1

    scope = []
    if not args.bundle_only:
        scope.append("staged files" if args.staged else "tracked/workspace files")
    if args.bundle is not None:
        scope.append(str(args.bundle))
    print(f"    Hygiene check passed ({', '.join(scope)}).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
