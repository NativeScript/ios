#!/usr/bin/env python3
"""Set the build platform of every object in static archives.

V8 has no visionOS target, so the visionOS libraries are the iOS ones with each
object's LC_BUILD_VERSION rewritten. The linker rejects an object whose platform
differs from the image's, even inside an archive.

The command is rewritten in place: it keeps its size, so every member keeps its
offset and the archive's symbol table stays valid, and no member is dropped or
renamed (V8's archives contain duplicate member names). Objects already on the
requested platform are left alone, and an archive with nothing to change is not
written, so running this again is a no-op. (`vtool -set-build-version
-replace` needs spare header space even to replace the command, and a plain
clang object has none.)

Usage: set_archive_platform.py [--check] --platform <visionos|visionossim>
                               --minos <x.y> --sdk <x.y> <archive.a>...

With --check nothing is written; the exit status is 1 if any object would change.
"""
import argparse
import os
import struct
import sys
import tempfile

PLATFORMS = {"visionos": 11, "visionossim": 12}

AR_MAGIC = b"!<arch>\n"
MH_MAGIC_64 = 0xFEEDFACF
LC_BUILD_VERSION = 0x32


def encode_version(text):
    parts = [int(p) for p in text.split(".")] + [0, 0]
    major, minor, patch = parts[:3]
    return (major << 16) | (minor << 8) | patch


def members(data):
    """Yield (name, offset of the member's contents) for each archive member."""
    pos = len(AR_MAGIC)
    while pos + 60 <= len(data):
        header = data[pos : pos + 60]
        name = header[0:16].decode("ascii").strip()
        size = int(header[48:58].decode("ascii").strip())
        body = pos + 60
        if name.startswith("#1/"):
            name_len = int(name[3:])
            name = bytes(data[body : body + name_len]).rstrip(b"\0").decode()
            body += name_len
        yield name, body
        pos += 60 + size + (size & 1)


def build_version_offset(data, obj):
    """Offset of the object's LC_BUILD_VERSION command, or None."""
    (magic,) = struct.unpack_from("<I", data, obj)
    if magic != MH_MAGIC_64:
        return None
    (ncmds,) = struct.unpack_from("<I", data, obj + 16)
    cmd_off = obj + 32
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, cmd_off)
        if cmd == LC_BUILD_VERSION:
            return cmd_off
        cmd_off += cmdsize
    return None


def retag(path, platform, minos, sdk, check):
    """Return the number of objects that are (or would be) changed."""
    with open(path, "rb") as f:
        data = bytearray(f.read())
    if not data.startswith(AR_MAGIC):
        sys.exit(f"{path}: not a static archive")

    changed = 0
    for name, obj in members(data):
        if name.startswith("__.SYMDEF"):
            continue
        cmd = build_version_offset(data, obj)
        if cmd is None:
            # Stripping the platform instead would only trade this error for a
            # linker warning on every link, so stop and let someone look.
            sys.exit(f"{path}({name}): not a 64-bit Mach-O object with LC_BUILD_VERSION")
        (current,) = struct.unpack_from("<I", data, cmd + 8)
        if current == platform:
            continue
        struct.pack_into("<III", data, cmd + 8, platform, minos, sdk)
        changed += 1

    if changed and not check:
        fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path) or ".")
        try:
            with os.fdopen(fd, "wb") as f:
                f.write(data)
            os.chmod(tmp, os.stat(path).st_mode)
            os.replace(tmp, path)
        except BaseException:
            os.unlink(tmp)
            raise
    return changed


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--platform", required=True, choices=sorted(PLATFORMS))
    parser.add_argument("--minos", required=True)
    parser.add_argument("--sdk", required=True)
    parser.add_argument("--check", action="store_true")
    parser.add_argument("archives", nargs="+")
    args = parser.parse_args()

    platform = PLATFORMS[args.platform]
    minos = encode_version(args.minos)
    sdk = encode_version(args.sdk)

    pending = 0
    for path in args.archives:
        changed = retag(path, platform, minos, sdk, args.check)
        if changed and not args.check:
            print(f"  {os.path.basename(path)}: {changed} object(s) set to {args.platform}")
        pending += changed
    if args.check and pending:
        sys.exit(1)


if __name__ == "__main__":
    main()
