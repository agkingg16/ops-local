#!/usr/bin/env python3
"""Check an existing Apple Silicon Ops Local preview without rebuilding it."""

import argparse
import hashlib
import hmac
import json
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import sys
import tempfile
import time
import zipfile


APP = "Ops Local.app"
IDENTIFIER = "local.opslocal.monitor"
PREFIX = APP + "/Contents/"
DIRECTORIES = {APP + "/", PREFIX, *(PREFIX + name + "/" for name in ("_CodeSignature", "MacOS", "Resources"))}
EXECUTABLES = ("MacOS/OpsLocal", "MacOS/ops-sensors")
FILES = {PREFIX + name for name in (*EXECUTABLES, "Info.plist", "_CodeSignature/CodeResources",
                                   "Resources/CLAUDE_CODE.md", "Resources/PRIVACY.md",
                                   "Resources/NOTICE.md", "Resources/OpsLocal.icns")}
LICENSE = PREFIX + "Resources/LICENSE"
SETUP_GUIDE = PREFIX + "Resources/AI_SETUP.md"
MAX_BYTES = 16 * 1024 * 1024
CHUNK = 64 * 1024


class InvalidPreview(Exception):
    pass


def preview_version(name):
    # Keep the installer's canonical decimal format and six-digit upper bound.
    number = r"(?:0|[1-9][0-9]{0,5})"
    match = re.fullmatch(rf"Ops-Local-({number}\.{number}\.{number})-arm64-local\.zip", name)
    if not match:
        raise InvalidPreview("Expected an Ops Local Apple Silicon preview archive name")
    return match.group(1)


def regular_input(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    stream = os.fdopen(fd, "rb")
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        stream.close()
        raise InvalidPreview("Expected a regular archive and checksum file")
    return stream


def copy_verified(archive, checksum, destination):
    with regular_input(checksum) as stream:
        raw = stream.read(4097)
    expected = re.fullmatch(rb"([a-fA-F0-9]{64})  ([A-Za-z0-9.-]+)\r?\n?", raw)
    if not expected or expected.group(2) != os.fsencode(archive.name):
        raise InvalidPreview("Expected a SHA-256 sidecar for this archive name")
    digest = hashlib.sha256()
    with regular_input(archive) as incoming, destination.open("xb") as staged:
        total = 0
        while True:
            block = incoming.read(CHUNK)
            if not block:
                break
            total += len(block)
            if total > MAX_BYTES:
                raise InvalidPreview("Preview archive exceeds size limit")
            digest.update(block)
            staged.write(block)
    if not hmac.compare_digest(digest.hexdigest().encode("ascii"), expected.group(1).lower()):
        raise InvalidPreview("Preview archive does not match its SHA-256 checksum")


def check_zip(entries, version):
    names = [entry.filename for entry in entries]
    # Keep verifying sealed previews made before the guide was bundled.
    files = FILES | ({SETUP_GUIDE} if SETUP_GUIDE in names else set())
    if tuple(map(int, version.split("."))) >= (0, 5, 0):
        files |= {SETUP_GUIDE, LICENSE}
    if len(names) != len(set(names)) or set(names) != DIRECTORIES | files:
        raise InvalidPreview("Unexpected, missing or duplicate preview ZIP entry")
    if sum(entry.file_size for entry in entries) > MAX_BYTES:
        raise InvalidPreview("Unpacked preview exceeds size limit")
    for entry in entries:
        directory = entry.filename in DIRECTORIES
        mode = entry.external_attr >> 16
        expected_type = stat.S_IFDIR if directory else stat.S_IFREG
        if (entry.orig_filename != entry.filename or entry.create_system != 3
                or stat.S_IFMT(mode) != expected_type or mode & 0o7000
                # Accept data descriptors and the standard UTF-8 name flag.
                or entry.flag_bits & ~(0x08 | 0x800)
                or entry.compress_type not in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED)
                or (directory and entry.file_size) or (not directory and not entry.file_size)):
            raise InvalidPreview("Unexpected file type or encoding in preview ZIP")
    return files


def unpack(staged, directory, version):
    with zipfile.ZipFile(staged) as archive:
        files = check_zip(archive.infolist(), version)
        if archive.getinfo(PREFIX + "Info.plist").file_size > 16 * 1024:
            raise InvalidPreview("Preview bundle metadata exceeds size limit")
        info = plistlib.loads(archive.read(PREFIX + "Info.plist"))
        expected = {"CFBundleIdentifier": IDENTIFIER, "CFBundlePackageType": "APPL",
                    "CFBundleExecutable": "OpsLocal", "CFBundleShortVersionString": version}
        if not isinstance(info, dict) or any(info.get(key) != value for key, value in expected.items()):
            raise InvalidPreview("Preview bundle identity or version does not match")
        # Verify headers, bounds, overlaps and CRC for all entries before
        # creating any bundle path. Only these fixed names can be written.
        if archive.testzip() is not None:
            raise InvalidPreview("Preview ZIP integrity check failed")
        for name in sorted(DIRECTORIES):
            (directory / name).mkdir(mode=0o700)
        for name in sorted(files):
            with archive.open(name) as source, (directory / name).open("xb") as output:
                while True:
                    block = source.read(CHUNK)
                    if not block:
                        break
                    output.write(block)
    return directory / APP


def checked(command, error, **kwargs):
    result = subprocess.run(command, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                            timeout=20, check=False, **kwargs)
    if result.returncode != 0:
        raise InvalidPreview(error)


def verify_bundle(app):
    checked(["/usr/bin/codesign", "--verify", "--deep", "--strict", "--test-requirement",
             f'=identifier "{IDENTIFIER}"', app], "Preview bundle signature or signing identity rejected")
    for relative in EXECUTABLES:
        binary = app / "Contents" / relative
        checked(["/usr/bin/codesign", "--verify", "--strict", binary], "Preview executable signature rejected")
        result = subprocess.run(["/usr/bin/file", "-b", binary], capture_output=True, text=True, timeout=10)
        if result.returncode or result.stdout.strip() != "Mach-O 64-bit executable arm64":
            raise InvalidPreview("Expected Apple Silicon executable")
    for relative in EXECUTABLES:
        (app / "Contents" / relative).chmod(0o700)


def verify_local_commands(app, work):
    home, temp = work / "home", work / "tmp"
    home.mkdir(mode=0o700)
    temp.mkdir(mode=0o700)
    env = {"HOME": str(home), "CFFIXED_USER_HOME": str(home), "TMPDIR": str(temp) + "/",
           "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"}
    command = ["/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)(deny network*)",
               app / "Contents/MacOS/OpsLocal"]
    checked([*command, "--check-install"], "Isolated packaged install check failed", env=env)
    storage = home / "Library/Application Support/Ops Local"
    named = storage / "Profiles/preview-check/claude-limits.json"
    default = storage / "claude-limits.json"
    reset = int(time.time()) + 3600

    def synthetic_capture(args, percent):
        payload = {"rate_limits": {"five_hour": {"used_percentage": percent, "resets_at": reset}}}
        checked([*command, *args, "--claude-statusline"], "Synthetic status-line command failed",
                env=env, input=json.dumps(payload).encode())

    synthetic_capture(["--profile", "Preview-Check"], 35)
    if not named.is_file() or default.exists():
        raise InvalidPreview("Named status line did not stay in the isolated profile")
    synthetic_capture([], 64)
    for path, percent in [(named, 35), (default, 64)]:
        if (stat.S_IMODE(path.stat().st_mode) != 0o600
                or json.loads(path.read_bytes())["limits"]["five_hour"]["used_percentage"] != percent):
            raise InvalidPreview("Synthetic status-line snapshots were not private and independent")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("checksum", type=Path, help="SHA-256 sidecar obtained through a trusted channel")
    args = parser.parse_args()
    os.umask(0o077)
    try:
        version = preview_version(args.archive.name)
        with tempfile.TemporaryDirectory(prefix="ops-preview-") as folder:
            work = Path(folder)
            staged = work / "preview.zip"
            copy_verified(args.archive, args.checksum, staged)
            app = unpack(staged, work, version)
            verify_bundle(app)
            verify_local_commands(app, work)
    except InvalidPreview as error:
        print(error, file=sys.stderr)
        return 1
    except (OSError, ValueError, KeyError, TypeError, RuntimeError, zipfile.BadZipFile,
            plistlib.InvalidFileException, subprocess.TimeoutExpired):
        print("Preview archive or isolated verification could not be completed.", file=sys.stderr)
        return 1
    print("Verified preview checksum, archive contents, bundle signatures, local SQLite and isolated status lines.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
