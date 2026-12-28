#!/usr/bin/env python3
"""Build a deterministic Katana read-only initramfs archive.

Layout (little-endian):
  header (32 bytes): magic "KATFS1\\0\\0", version u32, entryCount u32,
                     tableOffset u64, totalSize u64
  entries (entryCount * 64 bytes):
                     type u32 (1=file, 2=dir), pathLen u32,
                     dataOffset u64, dataLength u64, path[40] NUL-padded
  data:              file bytes starting at or after table end
"""
import os
import struct
import sys

HEADER = struct.Struct("<8sIIQQ")
ENTRY = struct.Struct("<IIQQ40s")
MAGIC = b"KATFS1\0\0"
HEADER_SIZE = HEADER.size
ENTRY_SIZE = ENTRY.size
MAX_ENTRIES = 32
MAX_PATH = 39
MAX_ARCHIVE = 128 * 1024


def main() -> int:
    if len(sys.argv) != 3:
        print("usage: mkinitramfs.py <rootdir> <output>", file=sys.stderr)
        return 2
    root, out_path = sys.argv[1], sys.argv[2]
    nodes = []
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames.sort()
        filenames.sort()
        rel_dir = os.path.relpath(dirpath, root)
        if rel_dir != ".":
            nodes.append((rel_dir.replace(os.sep, "/"), 2, None))
        for name in filenames:
            rel = os.path.join(rel_dir, name) if rel_dir != "." else name
            full = os.path.join(dirpath, name)
            nodes.append((rel.replace(os.sep, "/"), 1, full))
    nodes.sort(key=lambda item: item[0])
    if len(nodes) > MAX_ENTRIES:
        print(f"mkinitramfs: too many entries ({len(nodes)} > {MAX_ENTRIES})",
              file=sys.stderr)
        return 1
    table_end = HEADER_SIZE + len(nodes) * ENTRY_SIZE
    data = bytearray()
    entries = []
    for path, kind, full in nodes:
        raw_path = path.encode("ascii")
        if not raw_path or len(raw_path) > MAX_PATH:
            print(f"mkinitramfs: bad path {path!r}", file=sys.stderr)
            return 1
        if kind == 2:
            data_offset = table_end
            data_len = 0
        else:
            while len(data) % 8 != 0:
                data.append(0)
            data_offset = table_end + len(data)
            with open(full, "rb") as f:
                blob = f.read()
            data.extend(blob)
            data_len = len(blob)
        padded = raw_path + b"\0" * (40 - len(raw_path))
        entries.append((kind, len(raw_path), data_offset, data_len, padded))
    total_size = table_end + len(data)
    if total_size > MAX_ARCHIVE:
        print(f"mkinitramfs: archive too large ({total_size} bytes)",
              file=sys.stderr)
        return 1
    archive = bytearray()
    archive.extend(HEADER.pack(MAGIC, 1, len(entries), HEADER_SIZE, total_size))
    for kind, path_len, data_offset, data_len, padded in entries:
        archive.extend(ENTRY.pack(kind, path_len, data_offset, data_len, padded))
    archive.extend(data)
    assert len(archive) == total_size
    os.makedirs(os.path.dirname(out_path) or ".", exist_ok=True)
    with open(out_path, "wb") as f:
        f.write(archive)
    print(f"mkinitramfs: {out_path} {total_size} bytes, {len(entries)} entries")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
