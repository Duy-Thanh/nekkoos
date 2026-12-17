#!/usr/bin/env python3
"""Pack the first servers into BUNDLE.BIN and embed its SHA-256 in Kernel.exe.

    make_bundle.py <bundle-out> <kernel-exe> NAME=file [NAME=file ...]

Layout (little endian): "NKBN", u32 count, then `count` 32-byte entries
{ name[16] NUL-padded, u32 offset, u32 size, 8 bytes pad }, then the files,
each 16-byte aligned. The boot loader hands the bundle to the kernel in RAM;
the kernel checks it against the digest patched into Kernel.exe, which the
loader has already verified by RSA signature (so run this BEFORE signing).
"""
import hashlib, struct, sys

PLACEHOLDER = b"NEKKOOS-BUNDLE-DIGEST-PLACEHOLDR"      # 32 bytes, boot_bundle.pas


def main():
    if len(sys.argv) < 4:
        sys.exit(__doc__)
    out, kernel, items = sys.argv[1], sys.argv[2], sys.argv[3:]
    assert len(PLACEHOLDER) == 32
    entries, blobs = [], []
    offset = 8 + 32 * len(items)
    for item in items:
        name, path = item.split("=", 1)
        data = open(path, "rb").read()
        if len(name) > 15:
            sys.exit(f"name too long: {name}")
        offset = (offset + 15) & ~15
        entries.append(struct.pack("<16sII8x", name.encode(), offset, len(data)))
        blobs.append((offset, data))
        offset += len(data)
    image = bytearray(b"NKBN" + struct.pack("<I", len(items)) + b"".join(entries))
    for off, data in blobs:
        image.extend(b"\0" * (off - len(image)))
        image.extend(data)
    open(out, "wb").write(image)
    digest = hashlib.sha256(image).digest()

    k = bytearray(open(kernel, "rb").read())
    if k.count(PLACEHOLDER) != 1:
        sys.exit(f"{kernel}: digest placeholder found {k.count(PLACEHOLDER)} times, need exactly 1")
    k[k.index(PLACEHOLDER):k.index(PLACEHOLDER) + 32] = digest
    open(kernel, "wb").write(k)
    print(f"[bundle] {out}: {len(image)} bytes, {len(items)} files, sha256 {digest.hex()[:16]}... embedded in {kernel}")


main()
