# 18. From Names to Bytes: A Writable Filesystem on a Block Disk

After the shell milestone Katana could resolve paths, open files, and print a
directory listing, but the namespace was a photograph of bytes in `.rodata`.
You could `cd` and `ls`, and then you hit a wall: `mkdir` had nowhere to put a
directory, `cp` had no `write` path to a file, and `rm` had no name to remove.
This milestone answers one question: **how does a named file become mutable,
durable state on a real block device without a heap, a journal, or a cache?**

The answer connects four layers that already existed but had never been wired
together:

```text
  shell (user space)
      |  SYS_OPEN / SYS_READ / SYS_FWRITE / SYS_SEEK / SYS_MKDIR / SYS_UNLINK
      v
  src/fs.nim  overlay VFS + per-task descriptors/cwd
      |  writable node index (-2 - i)       |  archive node index
      v                                      v
  src/fs2.nim  KATFS2 metadata/model     initramfs (KATFS1 in .rodata)
      |
      v
  src/blockdev.nim  sector read/write/flush
      |
      v
  virtio-blk data disk (build/data.img, 16 MiB, 32768 sectors)
```

## A dedicated data disk

The kernel already had a modern `virtio-blk` driver from the hardware-subsystem
milestones, but the only block device in a normal QEMU boot was the 64 MiB
`build/katana.img` holding Limine, the kernel, and the FAT32 ESP. Using that
disk as a filesystem would mean either parsing the boot GPT/FAT layout or
clobbering the bootloader. Instead, `tools/boot/mkimage.sh` now formats a fresh
16 MiB raw image, `build/data.img`, with `tools/boot/katfs2.py`, and
`tools/boot/run-qemu.sh` attaches it as a second `virtio-blk` drive:

```text
$ python3 tools/boot/katfs2.py format build/data.img
KATFS2: formatted build/data.img totalSectors=32768 freeBlocks=32751
```

Capacity alone identifies the disk: the boot disk is 131072 sectors, the
existing hardware self-test disks are 2048 sectors, and the data disk is
32768 sectors. `src/blockdev.nim` enumerates PCI, probes each virtio-blk
device's capacity, and initializes only the 32768-sector candidate, in poll
mode (`vbmPoll`), before reading sector 0. This keeps the hardware tests that
select the 1 MiB test disk by capacity unchanged: the extra data disk is
visible on the PCI bus, but only normal boot, `test-shell`, and `test-fs2`
mount it. In `src/kernel.nim`, the mount happens only after all compile-selected
self-test branches have had their chance to halt, so `test-hw`, `test-irq`,
`test-notify`, and `test-queue` still observe their original DMA-lease and
queue baselines.

## KATFS2 on disk

`KATFS2` is deliberately small enough to validate and maintain without
allocation. Its geometry is fixed in `src/fs2.nim` and `tools/boot/katfs2.py`:

```text
sector 0           superblock (512 bytes; 64 bytes of fields, rest zero)
sectors 1..8       entry table: 32 entries * 128 bytes = 4096 bytes
sectors 9..16      bitmap: 1 bit per data sector (32751 bits = 4094 bytes)
sectors 17..32767  data area: 32751 sectors (32751 * 512 = ~15.99 MiB)
```

A superblock stores the magic `KATFS2\0\0`, version 1, sector size 512, total
sectors 32768, entry capacity 32, entry size 128, and the entry/bitmap/data
start and count fields. An entry is a flat canonical path, not an inode tree:

```text
offset 0   kind u32        0 free, 1 file, 2 directory
offset 4   pathLen u32     bytes in path, 1..39
offset 8   size u64        file bytes (0 for directories)
offset 16  extentStart u64 first data sector (0 if no extent)
offset 24  extentSectors u64 contiguous sectors (<= 128 for a file)
offset 32  path[40]        canonical path, NUL-padded
offset 72  reserved[56]    must be zero
```

Paths use exactly the KATFS1 rules: relative to the filesystem root, no leading
or trailing slash, no duplicate slash, no `.` or `..` components, printable
ASCII bytes `0x21..0x7E`, and at most 39 bytes. Because paths are the keys,
directories do not store their own data or child pointers; a directory is just
a named entry with kind 2, and children are found by matching prefixes.

Every byte of metadata is treated as untrusted. Before a mount is published,
`validateSuperblockBytes()` checks magic, version, geometry, and reserved zero
bytes; `validateMetadataBytes()` checks every entry's kind, reserved bytes,
canonical path, uniqueness, directory zero-size rule, file size/extent bounds,
contiguous range in the data area, non-overlap between extents, and that the
bitmap bits exactly equal the union of those extents with padding bits clear.
The host checker enforces the same rules. The self-test mutates copies of the
mounted superblock, entry table, and bitmap in 20 ways (bad magic/version/
sector size/total sectors/entry count, reserved bytes, free entry with data,
bad kind, empty/double-slash/dotdot paths, directory with size, file with
missing/out-of-range extents, missing bitmap bit, overlap, duplicate path,
nonzero bitmap padding) and asserts each exact error while the mounted state
stays unchanged.

## An overlay, not a replacement

Keeping the initramfs as a read-only fallback has a useful property: `/bin` and
`/data` remain supplied by the embedded archive, while the data disk starts
completely empty. `src/fs.nim` represents a resolved node with a signed `int`:

- `-1` is the root directory;
- `>= 0` is an archive (KATFS1) entry index;
- `<= -2` is a writable KATFS2 entry index: `idx = -2 - node`.

`normalizeForTask()` still turns a user path into a canonical component string
against the caller's cwd. `resolveOverlayNormalized()` then walks that string
one component at a time, checking the writable layer's exact-path lookup first
and falling back to the archive exact-path lookup. A writable file at path `p`
shadows any archive entry at `p`; creation refuses a path that already exists
in either layer, so a shadow only arises from a consistent disk. Intermediate
components are checked with `nodeIsDir()`, so `/data/hello.txt/x` still returns
`-ENOTDIR` while `/data/newdir` works because `data` is a directory in the
archive and `newdir` is a directory in KATFS2.

Directory listing is a merge. `collectChildren()` walks direct children from
the archive and from the live writable entries, deduplicates by name, and
insertion-sorts the result lexicographically. `SYS_GETDENTS` therefore returns
the same deterministic listing regardless of which layer supplied each child:
at the root, `bin`, `data`, and a writable `work` appear in order; under
`/data`, archive `empty`, `hello.txt`, `nested` and writable `newdir` sort
together as `empty`, `hello.txt`, `nested`, `newdir`.

Mutations touch only the writable layer. Attempting to open an archive file for
writing, truncate it, or unlink it returns `fsReadOnly` (mapped to `-EROFS`).
The archive is still kernel `.rodata`; it has no block addresses or mutable
metadata, and trying to pretend otherwise would be a lie.

## Reading, writing, growing, and flushing

The descriptor table now records access mode as well as node, offset, and
owner. `SYS_OPEN` interprets flags for the first time:

```text
bits 0..1   access: 0 read-only, 1 write-only, 2 read-write (3 invalid)
bit 2       create a writable file if missing
bit 3       truncate to zero (requires a writable file and write access)
```

Flag `0` remains read-only, so every existing fixture and probe keeps working.
Opening a path that does not exist without create returns `-ENOENT`; opening a
directory with write access or truncate returns `-EISDIR`; opening an archive
file with write access returns `-EROFS`; `open(O_CREAT)` on an existing
writable file reuses its entry, while `open(O_TRUNC)` frees its extent first.

A write to a writable file goes through `SYS_FWRITE` (13), which copies at most
4 KiB from user space with the fault-safe bounce buffer before touching the
filesystem. `src/fs2.nim:fs2WriteEntry()` then does three things:

1. **Grow the extent if needed.** KATFS2 extents are contiguous. If the write
   needs more sectors than the entry owns, `growEntryExtent()` finds a free
   contiguous run in the bitmap, marks it used, copies the old sectors to the
   new extent, writes zeroes to the new tail, frees the old extent, and updates
   the entry. A failed allocation returns `fsNoSpace` (`-ENOSPC`) without
   touching the file.
2. **Fill gaps and write sectors.** Writing beyond the old end zeroes the gap
   that `SYS_SEEK` skipped, then each 512-byte sector is read, patched with the
   requested bytes, and written back. Partial-sector writes therefore preserve
   neighboring bytes.
3. **Persist metadata and flush.** `persistMetadata()` writes the 8-sector
   entry table and the 8-sector bitmap, then issues `virtioBlkFlush`. A write
   is durable when the syscall returns. This write-through choice is slow (one
   small write rewrites 8 KiB of metadata and flushes), but it is easy to reason
   about and leaves no dirty cache to lose on reset.

`SYS_SEEK` (14) accepts `SEEK_SET` (0), `SEEK_CUR` (1), and `SEEK_END` (2) with
a signed 64-bit offset, rejects negative results and directories, and caps
offsets at 256 KiB so an offset cannot wrap or exceed what the filesystem can
address. `SYS_OPEN` with truncate and `fs2TruncateEntry()` free the whole
contiguous extent (no partial shrink), which is enough for `cp` and the tests.

## A name can disappear before its bytes do

The interesting lifetime case is `unlink` while another descriptor is open.
Suppose `fdA` opens `/probe` read-write, `fdB` opens it read-only, and then
`SYS_UNLINK` removes `/probe`. The path must disappear immediately: a new
`open("/probe")` must fail with `-ENOENT`. The existing descriptors must keep
working, and the blocks must not be freed when the name goes away because
`fdA` may still write and `fdB` may still read.

`fsDestroyEntry` is therefore split into naming and storage. Every writable
entry index has a refcount incremented on open and decremented on close or
`fsCloseAllForTask()` during task termination. If `fs2UnlinkEntry()` sees
`refs == 0`, it frees the extent, clears the entry, and persists. If references
remain, it rewrites the entry with kind 3 (an in-memory/runtime tombstone) and
path length zero, removes it from path lookup because only kinds 1 and 2 are
live, and persists that. `fs2ReadEntry()`, `fs2WriteEntry()`, and
`fs2Audit()` treat kind 3 like a file, so open descriptors continue to work.
When the last reference closes, `fs2ReleaseEntry()` frees the extent, zeros the
slot, and persists again.

That is why the ring-3 probe reports success after a whole sequence of
operations on an unlinked file:

```text
FS2: probe ok
```

The probe checks, among other things, creating and writing `/probe`, seeking
and overwriting bytes, unlinking while two descriptors are open, verifying a
new open fails with `-ENOENT`, writing through the unlinked descriptor, reading
the updated bytes through the second descriptor, and then seeing the space
return after both close. It also checks `-EEXIST` on duplicate `mkdir`,
`-EISDIR` on writing/unlinking a directory, `-EROFS` on mutating an archive
path, `-EBADF`/`-EFAULT`/`-EINVAL` error mapping, and creating a nested
directory under `/pdir`.

## The syscall and shell surface

| Number | Call | Arguments | Result |
| :--- | :--- | :--- | :--- |
| 6 | `SYS_OPEN` | path, flags | fd 3..7 or negative errno |
| 7 | `SYS_READ` | fd, buf, len | bytes read or errno |
| 8 | `SYS_CLOSE` | fd | 0 or `-EBADF` |
| 13 | `SYS_FWRITE` | fd, buf, len | bytes written or errno |
| 14 | `SYS_SEEK` | fd, signed off, whence | new offset or errno |
| 15 | `SYS_MKDIR` | path | 0 or errno |
| 16 | `SYS_UNLINK` | path | 0 or errno |

`SYS_WRITE` (1) remains the stdout console write so all existing programs keep
their ABI. `tools/fixtures/init.c` gains four built-ins that compose these
calls: `mkdir <dir>`, `cp <src> <dst>` (open source read-only, destination
create/truncate, 512-byte read/write loop), `rm <path>`, and `cat <path>` (read
and write to stdout). A manual/shell-test session shows the overlay in action:

```text
katana:/> mkdir work
katana:/> ls
bin
data
work
katana:/> cd work
katana:/work> cp /data/hello.txt hello.txt
katana:/work> cat hello.txt
KATANA initramfs
katana:/work> ls
hello.txt
katana:/work> rm hello.txt
katana:/work> ls
katana:/work> cd ..
katana:/> rm work
rm: is a directory: work (errno 21)
```

The host checker on the raw disk after that manual session confirms only the
empty writable directory remains:

```text
KATFS2: check ok files=0 dirs=1 usedBlocks=0 freeBlocks=32751
```

## Persistence across a reboot

`just test-fs2` builds one kernel with `-d:KatanaFs2Test=1` and boots the same
binary twice without rebuilding, so `build/data.img` survives between QEMU
processes. Boot 1 recognizes a blank disk (no `/persist` entry), validates 20
malformed metadata cases, runs the overlay/model, spawns `/bin/fs2probe`, writes
`/persist/hello.txt` (17 bytes) and `/persist/note.txt` (16 bytes), then creates
directories until the 32-entry table is full and checks that the next create
returns `-ENOSPC`. Observed serial output:

```text
KATANA: BOOT OK
FS2: malformed cases=20
FS2: probe ok
FS2: entry capacity created=24
FS2: phase1 entries=32 usedBlocks=2 freeBlocks=32749 creates=36 unlinks=4 writes=650
KATANA: FS2 PHASE1 OK
```

Boot 2 mounts the same disk, sees `/persist`, verifies the two files' sizes and
contents, checks the merged directory listing, and appends `r2\n` to the
existing note without creating a new entry (the table is full). Observed:

```text
KATANA: BOOT OK
FS2: phase2 entries=32 usedBlocks=2 freeBlocks=32749 reads=52 writes=3
KATANA: FS2 OK
```

Finally the host parses the raw image and verifies metadata, bitmap/overlap
consistency, and the final persisted content hashes:

```text
$ python3 tools/boot/katfs2.py check build/data.img \
    --expect-sha256 persist/hello.txt=<sha256> \
    --expect-sha256 persist/note.txt=<sha256>
KATFS2: check ok files=3 dirs=29 usedBlocks=2 freeBlocks=32749
```

(The third file is the empty truncated `/m1/t.txt` left by the model tests;
directories include `/m1`, `/data/newdir`, `/pdir/sub`, the persisted `/persist`,
and the capacity-filler directories.)

Reproduce the checks with:

```sh
just check
just test-fs2
just test-shell
just test-fs
just test-all
```

Observed `just test-fs2` result:

```text
$ just test-fs2
  ok    boot1 metadata/model/ring-3 + boot2 persistence + host KATFS2 check (build/serial-fs2-1.bin, build/serial-fs2-2.bin)
fs2: all variants passed
```

## What was verified and what was not

Verified under QEMU/OVMF:

- The 16 MiB `KATFS2` data disk is discovered by capacity, mounted in poll mode
  only on normal boot/shell/fs2 paths, and does not disturb existing hardware
  self-test device selection or DMA lease baselines.
- 20 malformed superblock/entry/bitmap/extent cases fail with exact errors and
  leave the mounted filesystem state unchanged; the host checker agrees on the
  raw image layout and bitmap.
- Overlay reads/fallback, merged sorted `getdents`, writable mutations under
  archive directories, read-only refusals on initramfs paths, cwd-relative path
  resolution, sparse gap zeroing, truncate/extent freeing, and metadata-capacity
  `ENOSPC` all pass in the model and ring-3 probe.
- `SYS_OPEN` flags, `SYS_FWRITE`, `SYS_SEEK`, `SYS_MKDIR`, and `SYS_UNLINK`
  work through ring 3, including unlink-open lifetime across multiple
  descriptors, write/read after unlink, and last-close block reclamation.
- Two-boot persistence succeeds on the same data disk; the host checker
  verifies final file content hashes and block allocation.
- `just test-shell` runs an extended interactive transcript covering
  `mkdir`/`cp`/`cat`/`rm` and directory-refusal errors; `just test-all` keeps
  every existing suite green.

Not implemented or verified:

- Rename, hard links, symlinks, permissions/ownership/timestamps, `rmdir`,
  `mkdir -p`, and recursive `rm`.
- Journaling, crash consistency, fsck, tombstone recovery after a crash while an
  unlinked descriptor is open (validation rejects kind-3 entries on remount),
  writeback caching/eviction, and files larger than 64 KiB or non-contiguous
  extents.
- Multiple writable disks, mounting the boot FAT disk, and writable ELF
  execution (`fsNodeData` still streams only archive files for `SYS_SPAWN`).

## Summary

1. `tools/boot/katfs2.py`, `mkimage.sh`, and `run-qemu.sh` create and attach a
   fresh 16 MiB KATFS2 data disk; `src/blockdev.nim` finds it by capacity and
   exposes sector read/write/flush.
2. `src/fs2.nim` defines and validates the on-disk superblock, 32 fixed path
   entries, bitmap, and contiguous extents, and implements create/read/write/
   seek/truncate/unlink with write-through metadata persistence and flushes.
3. `src/fs.nim` overlays writable entries over the read-only initramfs, merges
   directory listings, tracks per-descriptor access modes and cwd, and keeps
   unlinked files alive by reference count until last close.
4. `src/usermode.nim` adds `SYS_FWRITE`, `SYS_SEEK`, `SYS_MKDIR`, and
   `SYS_UNLINK` and extends `SYS_OPEN` flags; `tools/fixtures/init.c` adds
   `mkdir`, `cp`, `rm`, and `cat`.
5. `src/fs2test.nim`, `src/fs2probe` (`fs2probe.c`), and
   `tools/boot/test-fs2.sh` prove metadata rejection, model/ring-3 behavior,
   capacity limits, two-boot persistence, and host-side image correctness.

## Things to try

- Run `cp /data/hello.txt /m1/t.txt` twice. Why is the second `cp` cheaper in
  blocks than the first, and what would `O_TRUNC` free?
- Fill the entry table and then try `open(O_CREAT)` an existing file. Which
  check happens first in `fsOpenForTask()` and why does it still succeed?
- Open `/persist/note.txt`, unlink it, keep the descriptor open, then kill QEMU
  with `Ctrl-C` and run `just test-fs2`. Which validation error do you see on
  the next mount, and where would a real filesystem put recovery code?
- Change `persistMetadata()` to skip `blockdevFlush` and run a two-boot test with
  QEMU killed immediately after the phase-1 marker. What persists, and what can
  disappear?
- Add `rename(old, new)` by copying one entry record and changing its path. What
  happens to an open descriptor when the renamed path's entry index stays the
  same?
