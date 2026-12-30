#!/usr/bin/env python3
"""Format/check a Katana KATFS2 writable filesystem raw disk image.

Layout (all little-endian, 512-byte sectors):
  sector 0: superblock (64 bytes of fields, rest zero)
    0   magic "KATFS2\\0\\0"
    8   version u32 (=1)
    12  sectorSize u32 (=512)
    16  totalSectors u64
    24  entryCapacity u32 (=32)
    28  entrySize u32 (=128)
    32  entriesStartSector u64
    40  bitmapStartSector u64
    48  dataStartSector u64
    56  dataSectorCount u64
  entries: entryCapacity * 128-byte records starting at entriesStartSector
    0   kind u32 (0 free, 1 file, 2 dir, 3 unlinked data owner,
                 4 symlink, 5 hardlink alias)
    4   pathLen u32
    8   size u64
    16  extentStart u64
    24  extentSectors u64
    32  path[40] NUL-padded
    72  linkCount u32 (canonical file/unlinked path references; else zero)
    76  linkTarget u32 (hardlink alias canonical slot; else zero)
    80  reserved[48] zero
  bitmap: one bit per data sector starting at bitmapStartSector
  data: file extents starting at dataStartSector
"""
import argparse
import hashlib
import os
import struct
import sys

SECTOR = 512
MAGIC = b"KATFS2\0\0"
VERSION = 1
MAX_ENTRIES = 32
ENTRY_SIZE = 128
MAX_PATH = 39
PATH_FIELD = 40
MAX_FILE_SECTORS = 128
MAX_FILE_BYTES = MAX_FILE_SECTORS * SECTOR
MAX_SYMLINK_BYTES = 127
DEFAULT_SIZE_MIB = 16

SUPER = struct.Struct("<8sIIQIIQQQQ")
ENTRY = struct.Struct("<IIQQQ40s56s")
KIND_FREE = 0
KIND_FILE = 1
KIND_DIR = 2
KIND_UNLINKED = 3
KIND_SYMLINK = 4
KIND_HARDLINK = 5


def geometry(total_sectors):
    entries_start = 1
    entries_sectors = (MAX_ENTRIES * ENTRY_SIZE + SECTOR - 1) // SECTOR
    bitmap_start = entries_start + entries_sectors
    bitmap_bytes = (total_sectors + 7) // 8
    bitmap_sectors = (bitmap_bytes + SECTOR - 1) // SECTOR
    data_start = bitmap_start + bitmap_sectors
    data_sectors = total_sectors - data_start
    return entries_start, entries_sectors, bitmap_start, bitmap_sectors, data_start, data_sectors


def fmt_super(total_sectors):
    entries_start, _, bitmap_start, _, data_start, data_sectors = geometry(total_sectors)
    header = SUPER.pack(MAGIC, VERSION, SECTOR, total_sectors, MAX_ENTRIES,
                        ENTRY_SIZE, entries_start, bitmap_start, data_start,
                        data_sectors)
    return header + b"\0" * (SECTOR - len(header))


def format_image(path, size_mib=DEFAULT_SIZE_MIB):
    total_sectors = size_mib * 1024 * 1024 // SECTOR
    if total_sectors <= geometry(total_sectors)[4] or total_sectors > 65536:
        raise ValueError("unsupported image size")
    data = bytearray(total_sectors * SECTOR)
    data[0:SECTOR] = fmt_super(total_sectors)
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data)


def valid_path(raw):
    if not raw or len(raw) > MAX_PATH:
        return False
    try:
        text = raw.decode("ascii")
    except UnicodeDecodeError:
        return False
    if text.startswith("/") or text.endswith("/") or "//" in text:
        return False
    for comp in text.split("/"):
        if comp in ("", ".", ".."):
            return False
        for ch in comp:
            if ord(ch) < 0x21 or ord(ch) > 0x7E:
                return False
    return True


def parse_and_check(path):
    with open(path, "rb") as f:
        data = f.read()
    if len(data) < SECTOR or len(data) % SECTOR != 0:
        raise ValueError("image size is not a positive multiple of 512")
    total_sectors = len(data) // SECTOR
    magic, version, sector_size, sb_total, cap, esize, estart, bstart, dstart, dcount = \
        SUPER.unpack_from(data, 0)
    if magic != MAGIC:
        raise ValueError("bad magic")
    if version != VERSION:
        raise ValueError("bad version")
    if sector_size != SECTOR:
        raise ValueError("bad sector size")
    if sb_total != total_sectors:
        raise ValueError("totalSectors mismatch")
    if cap != MAX_ENTRIES or esize != ENTRY_SIZE:
        raise ValueError("bad table geometry")
    exp = geometry(total_sectors)
    if (estart, bstart, dstart, dcount) != (exp[0], exp[2], exp[4], exp[5]):
        raise ValueError("bad area offsets")
    if any(data[64:SECTOR]):
        raise ValueError("superblock reserved bytes nonzero")

    entries = []
    records = {}
    used_names = set()
    used_ranges = []
    used_blocks = 0
    for i in range(MAX_ENTRIES):
        off = estart * SECTOR + i * ENTRY_SIZE
        kind, plen, size, extent_start, extent_sectors, name, reserved = \
            ENTRY.unpack_from(data, off)
        link_count = struct.unpack_from("<I", reserved, 0)[0]
        link_target = struct.unpack_from("<I", reserved, 4)[0]
        if any(reserved[8:]):
            raise ValueError(f"entry {i} reserved bytes nonzero")
        if kind == KIND_FREE:
            if plen or size or extent_start or extent_sectors or \
                    link_count or link_target or any(name):
                raise ValueError(f"free entry {i} not zero")
            continue
        if kind not in (KIND_FILE, KIND_DIR, KIND_UNLINKED,
                        KIND_SYMLINK, KIND_HARDLINK):
            raise ValueError(f"entry {i} bad kind {kind}")
        if kind == KIND_UNLINKED:
            if plen != 0 or any(name):
                raise ValueError(f"unlinked entry {i} has path")
            p = ""
        else:
            if plen == 0 or plen > MAX_PATH or plen >= PATH_FIELD:
                raise ValueError(f"entry {i} bad pathLen")
            if not valid_path(name[:plen]):
                raise ValueError(f"entry {i} bad path")
            if any(name[plen:]):
                raise ValueError(f"entry {i} path padding nonzero")
            p = name[:plen].decode("ascii")
            if p in used_names:
                raise ValueError(f"duplicate path {p}")
            used_names.add(p)
        records[i] = {
            "kind": kind,
            "path": p,
            "size": size,
            "link_count": link_count,
            "link_target": link_target,
        }
        if kind == KIND_DIR:
            if size or extent_start or extent_sectors:
                raise ValueError(f"dir {p} has data")
            if link_count or link_target:
                raise ValueError(f"dir {p} has link metadata")
            entries.append((kind, p, size, extent_start, extent_sectors))
        elif kind == KIND_HARDLINK:
            if size or extent_start or extent_sectors or link_count:
                raise ValueError(f"hardlink {p} has data or link count")
            if link_target >= MAX_ENTRIES:
                raise ValueError(f"hardlink {p} bad target {link_target}")
            entries.append((kind, p, size, extent_start, extent_sectors))
        else:
            if link_target:
                raise ValueError(f"entry {i} unexpected link target")
            if kind == KIND_SYMLINK:
                if link_count:
                    raise ValueError(f"symlink {p} has link count")
                if size == 0 or size > MAX_SYMLINK_BYTES or extent_sectors != 1:
                    raise ValueError(f"symlink {p} bad target extent")
            elif kind in (KIND_FILE, KIND_UNLINKED):
                if link_count == 0 or link_count > MAX_ENTRIES:
                    raise ValueError(f"entry {i} bad link count")
            if size > MAX_FILE_BYTES:
                raise ValueError(f"file {p or ('entry' + str(i))} too large")
            if extent_sectors > MAX_FILE_SECTORS:
                raise ValueError(f"file {p or ('entry' + str(i))} extent too large")
            if size > extent_sectors * SECTOR:
                raise ValueError(f"file {p or ('entry' + str(i))} size exceeds extent")
            if extent_sectors == 0:
                if size != 0 or extent_start != 0:
                    raise ValueError(f"file {p or ('entry' + str(i))} empty extent metadata")
            else:
                if extent_start < dstart or \
                        extent_start + extent_sectors > total_sectors:
                    raise ValueError(f"file {p or ('entry' + str(i))} extent out of range")
                label = p or ("entry" + str(i))
                used_ranges.append((extent_start, extent_start + extent_sectors, label))
                used_blocks += extent_sectors
            if kind != KIND_UNLINKED:
                entries.append((kind, p, size, extent_start, extent_sectors))

    for i, rec in records.items():
        if rec["kind"] == KIND_HARDLINK:
            target = records.get(rec["link_target"])
            if target is None or target["kind"] not in (KIND_FILE, KIND_UNLINKED):
                raise ValueError(f"hardlink entry {i} bad target {rec['link_target']}")
    link_refs = {i: 0 for i in records}
    for i, rec in records.items():
        if rec["kind"] == KIND_FILE:
            link_refs[i] += 1
        elif rec["kind"] == KIND_HARDLINK:
            link_refs[rec["link_target"]] += 1
    for i, rec in records.items():
        if rec["kind"] in (KIND_FILE, KIND_UNLINKED):
            if rec["link_count"] != link_refs[i] or link_refs[i] == 0:
                raise ValueError(f"entry {i} link count mismatch")

    used_ranges.sort()
    for a, b in zip(used_ranges, used_ranges[1:]):
        if a[1] > b[0]:
            raise ValueError(f"overlapping extents {a[2]} and {b[2]}")

    bitmap_off = bstart * SECTOR
    bitmap_bytes = (dcount + 7) // 8
    bitmap = data[bitmap_off:bitmap_off + bitmap_bytes]
    if any(data[bitmap_off + bitmap_bytes:(bstart + geometry(total_sectors)[3]) * SECTOR]):
        raise ValueError("bitmap padding nonzero")
    expected = bytearray(bitmap_bytes)
    for start, end, _ in used_ranges:
        for sec in range(start, end):
            idx = sec - dstart
            expected[idx // 8] |= 1 << (idx % 8)
    if bytes(bitmap) != bytes(expected):
        raise ValueError("bitmap disagrees with extents")
    return {
        "total_sectors": total_sectors,
        "entries": entries,
        "records": records,
        "used_blocks": used_blocks,
        "free_blocks": dcount - used_blocks,
    }


def cmd_format(args):
    format_image(args.image, args.size_mib)
    info = parse_and_check(args.image)
    print(f"KATFS2: formatted {args.image} totalSectors={info['total_sectors']} "
          f"freeBlocks={info['free_blocks']}")
    return 0


def cmd_check(args):
    info = parse_and_check(args.image)
    records = info["records"]
    files = {p: (size, start, count) for kind, p, size, start, count in info["entries"] if kind == KIND_FILE}
    links = {p: (size, start, count) for kind, p, size, start, count in info["entries"] if kind == KIND_SYMLINK}
    hardlinks = {rec["path"]: rec["link_target"]
                 for rec in records.values() if rec["kind"] == KIND_HARDLINK}
    path_to_index = {rec["path"]: idx for idx, rec in records.items()
                     if rec["kind"] in (KIND_FILE, KIND_DIR, KIND_SYMLINK,
                                        KIND_HARDLINK)}
    for spec in args.expect_link or []:
        if "=" not in spec:
            print(f"katfs2: bad --expect-link {spec!r}", file=sys.stderr)
            return 2
        path, want = spec.split("=", 1)
        if path not in links:
            print(f"katfs2: expected symlink missing: {path}", file=sys.stderr)
            return 1
        size, start, count = links[path]
        with open(args.image, "rb") as f:
            f.seek(start * SECTOR)
            content = f.read(size)
        if content != want.encode():
            print(f"katfs2: symlink target mismatch for {path}: {content!r} != {want!r}",
                  file=sys.stderr)
            return 1
    for spec in args.expect_hardlink or []:
        if "=" in spec:
            path, want = spec.split("=", 1)
            if path not in hardlinks:
                print(f"katfs2: expected hardlink missing: {path}", file=sys.stderr)
                return 1
            target = records.get(hardlinks[path])
            if target is None:
                print(f"katfs2: hardlink {path} target missing", file=sys.stderr)
                return 1
            if want == "-":
                if target["kind"] != KIND_UNLINKED:
                    print(f"katfs2: hardlink {path} target is not unlinked",
                          file=sys.stderr)
                    return 1
            elif target["kind"] != KIND_FILE or target["path"] != want:
                print(f"katfs2: hardlink {path} target mismatch: "
                      f"{target['kind']}:{target['path']!r}", file=sys.stderr)
                return 1
        elif spec not in hardlinks:
            print(f"katfs2: expected hardlink missing: {spec}", file=sys.stderr)
            return 1
    for spec in args.expect_link_count or []:
        if "=" not in spec:
            print(f"katfs2: bad --expect-link-count {spec!r}", file=sys.stderr)
            return 2
        path, want = spec.split("=", 1)
        if path not in path_to_index:
            print(f"katfs2: expected link-count path missing: {path}",
                  file=sys.stderr)
            return 1
        idx = path_to_index[path]
        rec = records[idx]
        if rec["kind"] == KIND_HARDLINK:
            idx = rec["link_target"]
        target = records.get(idx)
        if target is None or target["kind"] not in (KIND_FILE, KIND_UNLINKED):
            print(f"katfs2: link-count path is not a file: {path}",
                  file=sys.stderr)
            return 1
        try:
            count = int(want)
        except ValueError:
            print(f"katfs2: bad --expect-link-count {spec!r}", file=sys.stderr)
            return 2
        if target["link_count"] != count:
            print(f"katfs2: link-count mismatch for {path}: "
                  f"{target['link_count']} != {count}", file=sys.stderr)
            return 1
    for spec in args.expect_sha256 or []:
        if "=" not in spec:
            print(f"katfs2: bad --expect-sha256 {spec!r}", file=sys.stderr)
            return 2
        path, want = spec.split("=", 1)
        if path not in files:
            print(f"katfs2: expected file missing: {path}", file=sys.stderr)
            return 1
        size, start, count = files[path]
        with open(args.image, "rb") as f:
            f.seek(start * SECTOR)
            content = f.read(size)
        got = hashlib.sha256(content).hexdigest()
        if got != want:
            print(f"katfs2: sha256 mismatch for {path}: {got} != {want}",
                  file=sys.stderr)
            return 1
    nfiles = sum(1 for kind, *_ in info["entries"]
                 if kind in (KIND_FILE, KIND_HARDLINK))
    ndirs = sum(1 for kind, *_ in info["entries"] if kind == KIND_DIR)
    nlinks = sum(1 for kind, *_ in info["entries"] if kind == KIND_SYMLINK)
    print(f"KATFS2: check ok files={nfiles} dirs={ndirs} links={nlinks} "
          f"usedBlocks={info['used_blocks']} freeBlocks={info['free_blocks']}")
    return 0


def cmd_cat(args):
    info = parse_and_check(args.image)
    for kind, p, size, start, count in info["entries"]:
        if kind == KIND_FILE and p == args.path:
            with open(args.image, "rb") as f:
                f.seek(start * SECTOR)
                sys.stdout.buffer.write(f.read(size))
            return 0
    print(f"katfs2: missing file {args.path}", file=sys.stderr)
    return 1


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("format")
    p.add_argument("image")
    p.add_argument("--size-mib", type=int, default=DEFAULT_SIZE_MIB)
    p.set_defaults(func=cmd_format)
    p = sub.add_parser("check")
    p.add_argument("image")
    p.add_argument("--expect-sha256", action="append")
    p.add_argument("--expect-link", action="append")
    p.add_argument("--expect-hardlink", action="append")
    p.add_argument("--expect-link-count", action="append")
    p.set_defaults(func=cmd_check)
    p = sub.add_parser("cat")
    p.add_argument("image")
    p.add_argument("path")
    p.set_defaults(func=cmd_cat)
    args = ap.parse_args()
    try:
        return args.func(args)
    except Exception as exc:
        print(f"katfs2: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
