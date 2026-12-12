#!/usr/bin/env python3
import argparse
import hashlib
import struct
from pathlib import Path

PAGE_SIZE = 2048


def pad(data: bytes, align: int = PAGE_SIZE) -> bytes:
    rem = len(data) % align
    return data if rem == 0 else data + b"\x00" * (align - rem)


def build_qcdt_v3(dtb: bytes) -> bytes:
    dtb_p = pad(dtb, PAGE_SIZE)
    msm_ids = [0x122, 0x128, 0x129, 0x12A, 0x12B]
    hdr = bytearray(struct.pack("<4sII", b"QCDT", 3, len(msm_ids)))
    for mid in msm_ids:
        hdr += struct.pack(
            "<10I",
            mid,      # platform_id (soc_id)
            0x8,      # variant_id (MTP)
            0x0,      # subtype_id
            0x10000,  # soc_rev
            0, 0, 0, 0,  # pmic_rev[0..3] wildcard
            PAGE_SIZE,   # offset
            len(dtb_p),  # size
        )
    return pad(bytes(hdr), PAGE_SIZE) + dtb_p


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--kernel", required=True)
    ap.add_argument("--ramdisk", required=True)
    ap.add_argument("--dtb", required=True)
    ap.add_argument("--cmdline", required=True)
    ap.add_argument("-o", "--output", required=True)
    args = ap.parse_args()

    kernel = Path(args.kernel).read_bytes()
    ramdisk = Path(args.ramdisk).read_bytes()
    dtb = Path(args.dtb).read_bytes()
    qcdt = build_qcdt_v3(dtb)

    # Boot memory layout: kernel@0x80008000, second@0x80F00000, ramdisk@0x81800000, tags@0x81E00000
    if 0x80008000 + len(kernel) >= 0x80F00000:
        raise ValueError(f"kernel too large ({len(kernel)} bytes) for 0x80008000..0x80F00000")
    if 0x81800000 + len(ramdisk) >= 0x81E00000:
        raise ValueError(f"ramdisk too large ({len(ramdisk)} bytes) for 0x81800000..0x81E00000 (max {0x600000})")

    cmd_bytes = args.cmdline.encode("ascii")
    if len(cmd_bytes) >= 512:
        raise ValueError("cmdline too long for boot header")

    sha = hashlib.sha1()
    for part in (kernel, ramdisk, b"", qcdt):
        sha.update(part)
        sha.update(struct.pack("<I", len(part)))
    img_id = sha.digest().ljust(32, b"\x00")

    hdr = struct.pack(
        "<8sIIIIIIIIII16s512s32s1024s",
        b"ANDROID!",
        len(kernel), 0x80008000,
        len(ramdisk), 0x81800000,
        0, 0x80F00000,
        0x81E00000,
        PAGE_SIZE,
        len(qcdt),
        0,
        b"",
        cmd_bytes.ljust(512, b"\x00"),
        img_id,
        b"\x00" * 1024,
    )
    out = pad(hdr) + pad(kernel) + pad(ramdisk) + pad(qcdt)
    Path(args.output).write_bytes(out)
    print(f"Wrote {args.output}: {len(out)} bytes (kernel={len(kernel)}, ramdisk={len(ramdisk)}, qcdt={len(qcdt)})")


if __name__ == "__main__":
    main()
