#!/usr/bin/env python3
"""Stage JMR540_unlocked_dump, restore permissions/ownership/device nodes from
system_unlocked.img via mkfs.ubifs -D devtable, and repack into system_modified.img."""

import os
import shutil
import stat
import struct
import subprocess
import tempfile
from collections import defaultdict

BASE_DIR = "/home/altaf/Downloads/JMR540_unlocked_system"
DUMP_DIR = os.path.join(BASE_DIR, "JMR540_unlocked_dump")
ORIG_IMG = os.path.join(BASE_DIR, "system_unlocked.img")
OUT_IMG = os.path.join(BASE_DIR, "system_modified.img")

SKIP_TOP = {".git", "README.md", "tree.txt"}
SKIP_REL = {"home/root/.ash_history", "run/utmp"}


def parse_img_metadata(img_path):
    """Extract (mode, uid, gid, dtype, dev_rdev) for every path in ORIG_IMG."""
    with open(img_path, "rb") as f:
        data = f.read()
    peb_size = 0x20000
    lebs = {}
    for p in range(len(data) // peb_size):
        b = p * peb_size
        if data[b:b + 4] != b"UBI#" or data[b + 0x800:b + 0x804] != b"UBI!":
            continue
        vid, lnum = struct.unpack(">II", data[b + 0x808:b + 0x810])
        sq = struct.unpack(">Q", data[b + 0x828:b + 0x830])[0]
        if vid == 0 and (lnum not in lebs or sq > lebs[lnum][0]):
            lebs[lnum] = (sq, data[b + 0x1000:b + peb_size])

    inos, dents = {}, {}
    for _, (_, buf) in sorted(lebs.items()):
        offs = 0
        while offs + 24 <= len(buf):
            magic, _, sq, nlen, ntype, _ = struct.unpack("<IIQIBB2x", buf[offs:offs + 24])
            if magic != 0x06101831 or nlen < 24:
                break
            node = buf[offs:offs + nlen]
            if ntype == 0:
                k0 = struct.unpack("<I", node[24:28])[0]
                uid, gid, mode = struct.unpack("<III", node[96:108])
                dlen = struct.unpack("<I", node[112:116])[0]
                extra = node[160:160 + dlen]
                if k0 not in inos or sq > inos[k0][0]:
                    inos[k0] = (sq, mode, uid, gid, extra)
            elif ntype == 2:
                k0 = struct.unpack("<I", node[24:28])[0]
                inum, _, dtype, nl = struct.unpack("<QBBH4x", node[40:56])
                name = node[56:56 + nl].decode("utf-8", errors="replace")
                if (k0, name) not in dents or sq > dents[(k0, name)][0]:
                    dents[(k0, name)] = (sq, inum, dtype)
            offs += ((nlen + 7) // 8) * 8

    children = defaultdict(list)
    for (p, name), (_, inum, dtype) in dents.items():
        if inum != 0:
            children[p].append((name, inum, dtype))

    meta = {}
    def walk(dir_inum, prefix):
        for name, inum, dtype in children.get(dir_inum, []):
            rel = f"{prefix}/{name}" if prefix else name
            if inum in inos:
                _, mode, uid, gid, extra = inos[inum]
                rdev = None
                if dtype in (3, 4) and len(extra) >= 4:
                    val = struct.unpack("<I", extra[:4])[0]
                    major = (val >> 8) & 0xfff
                    minor = (val & 0xff) | ((val >> 12) & ~0xff)
                    rdev = (major, minor)
                meta[rel] = (mode, uid, gid, dtype, rdev)
            if dtype == 1:
                walk(inum, rel)

    walk(1, "")
    return meta


def main():
    meta = parse_img_metadata(ORIG_IMG)
    print(f"Loaded metadata for {len(meta)} paths from {os.path.basename(ORIG_IMG)}")

    with tempfile.TemporaryDirectory(prefix="jmr540_repack_") as td:
        rootfs = os.path.join(td, "rootfs")
        os.makedirs(rootfs)

        for entry in os.listdir(DUMP_DIR):
            if entry in SKIP_TOP:
                continue
            src = os.path.join(DUMP_DIR, entry)
            dst = os.path.join(rootfs, entry)
            if os.path.islink(src):
                os.symlink(os.readlink(src), dst)
            elif os.path.isdir(src):
                shutil.copytree(src, dst, symlinks=True)
            else:
                shutil.copy2(src, dst)

        for rel in SKIP_REL:
            p = os.path.join(rootfs, rel)
            if os.path.lexists(p):
                os.unlink(p)

        os.makedirs(os.path.join(rootfs, "dev", "pts"), exist_ok=True)

        devtable_path = os.path.join(td, "devtable.txt")
        dt_lines = [
            "# <name> <type> <mode> <uid> <gid> <major> <minor> <start> <inc> <count>"
        ]

        # Override menu permissions cleanly (avoid devtable keeping 0764 on modified static HTML)
        custom_overrides = {
            "usr/www/cgi-bin/ext_common.sh": 0o755,
            "usr/www/cgi-bin/mExtender.cgi": 0o755,
            "usr/www/cgi-bin/mAdvRouter.cgi": 0o755,
            "usr/www/cgi-bin/mUsbStorage.cgi": 0o755,
            "usr/www/cgi-bin/mStaStatus.cgi": 0o755,
            "usr/www/no-cgi/networkSubNewMemu.html": 0o644,
            "usr/www/no-cgi/networkMobileSubMenu.html": 0o644,
            "usr/www/no-cgi/networkNewMenu.html": 0o644,
            "usr/www/no-cgi/networkMobileMenu.html": 0o644,
            "usr/www/no-cgi/mainMenuNewLogin.html": 0o644,
            "usr/www/no-cgi/mainMenuNewUsrMgt.html": 0o644,
            "usr/www/index.html": 0o644,
            "usr/www/js/common.js": 0o644,
            "usr/www/en-jio/mStatus.html": 0o644,
            "etc/mdev.conf": 0o644,
            "etc/mdev/mdev-mount.sh": 0o755,
            "etc/mobileap_cfg.xml": 0o644,
            "etc/wpa_supplicant.conf": 0o644,
            "etc/ath/webcfg": 0o644,
            "etc/init.d/start_QCMAP_ConnectionManager_le": 0o755,
            "etc/init.d/fx_sta": 0o755,
            "etc/init.d/power_config": 0o755,
            "etc/init.d/ftpd": 0o755,
            "etc/mdev/automountsdcard.sh": 0o755,
            "lib/firmware/wlan/qca_cld/WCNSS_qcom_cfg.ini": 0o644,
        }

        # Apply normal file/dir permissions on disk first (need write bit on dirs while setting children)
        dir_modes = []
        for rel, (mode, uid, gid, dtype, rdev) in sorted(meta.items()):
            perm = stat.S_IMODE(mode)
            disk_p = os.path.join(rootfs, rel)
            if dtype == 3:
                dt_lines.append(f"/{rel} b {perm:o} {uid} {gid} {rdev[0]} {rdev[1]} - - -")
            elif dtype == 4:
                dt_lines.append(f"/{rel} c {perm:o} {uid} {gid} {rdev[0]} {rdev[1]} - - -")
            elif dtype == 5:
                dt_lines.append(f"/{rel} p {perm:o} {uid} {gid} - - - - -")
            elif dtype == 1 and not os.path.islink(disk_p):
                os.makedirs(disk_p, exist_ok=True)
                dir_modes.append((disk_p, perm))
                if (perm & 0o7000) or uid != 0 or gid != 0:
                    dt_lines.append(f"/{rel} d {perm:o} {uid} {gid} - - - - -")
            elif dtype == 0 and os.path.isfile(disk_p) and not os.path.islink(disk_p):
                if rel in custom_overrides:
                    os.chmod(disk_p, custom_overrides[rel])
                else:
                    os.chmod(disk_p, perm & 0o777)
                    if (perm & 0o7000) or uid != 0 or gid != 0:
                        dt_lines.append(f"/{rel} f {perm:o} {uid} {gid} - - - - -")

        # Set directory permissions deepest-first
        for disk_p, perm in sorted(dir_modes, key=lambda x: len(x[0]), reverse=True):
            os.chmod(disk_p, perm & 0o777)

        # Ensure all custom/modified files have proper modes
        for rel, perm in custom_overrides.items():
            os.chmod(os.path.join(rootfs, rel), perm)

        with open(devtable_path, "w") as f:
            f.write("\n".join(dt_lines) + "\n")
        print(f"Generated devtable with {len(dt_lines) - 1} entries")

        ubivol_rel = "rootfs.ubivol"
        ubivol = os.path.join(td, ubivol_rel)
        cfg_rel = "config.ini"
        cfg_ini = os.path.join(td, cfg_rel)
        out_rel = "system_modified.img"
        out_tmp = os.path.join(td, out_rel)

        with open(ubivol, "wb"):
            pass

        subprocess.run([
            "qemu-arm", "-L", "rootfs",
            "rootfs/usr/sbin/mkfs.ubifs",
            "-m", "2048", "-e", "126976", "-c", "1073",
            "-x", "lzo", "-f", "8", "-k", "r5", "-p", "1", "-l", "5", "-F",
            "-U", "-D", "devtable.txt",
            "-r", "rootfs", ubivol_rel,
        ], cwd=td, check=True)

        ubivol_sz = os.path.getsize(ubivol)
        vol_size = max(42029056, ((ubivol_sz + 126975) // 126976) * 126976)
        print(f"rootfs.ubivol size: {ubivol_sz} bytes, using vol_size={vol_size}")

        with open(cfg_ini, "w") as f:
            f.write(
                "[rootfs-volume]\n"
                "mode=ubi\n"
                f"image={ubivol_rel}\n"
                "vol_id=0\n"
                f"vol_size={vol_size}\n"
                "vol_type=dynamic\n"
                "vol_name=rootfs\n"
            )

        subprocess.run([
            "qemu-arm", "-L", "rootfs",
            "rootfs/usr/sbin/ubinize",
            "-p", "131072", "-m", "2048",
            "-o", out_rel, cfg_rel,
        ], cwd=td, check=True)

        shutil.move(out_tmp, OUT_IMG)
        print(f"Created {OUT_IMG} ({os.path.getsize(OUT_IMG)} bytes)")


if __name__ == "__main__":
    main()
