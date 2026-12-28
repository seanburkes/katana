# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone: writable filesystem and persistent namespace

**Learning goal:** turn the read-only initramfs namespace into a mutable,
persistent filesystem. A fixed-size on-disk (`KATFS2`) layout lives on a
dedicated disposable `virtio-blk` data disk, overlays the immutable initramfs
for reads, and supports file creation, writes, directory creation, unlink
lifetime for open descriptors, and durability across a reboot.

### Ordered checkpoints

1. **Block device discovery and data disk**
   - Add a host formatter/checker `tools/boot/katfs2.py` (or
     `mkfs-katfs2.py` + `check-katfs2.py`) for a raw `KATFS2` image: superblock
     with magic/version/geometry, fixed entry table, block bitmap, and data
     area. `mkimage.sh` creates a blank preformatted `build/data.img` (for
     example 16 MiB, 512-byte sectors); `run-qemu.sh` attaches it as a second
     `virtio-blk` drive by default.
   - Add a `src/blockdev.nim` (or equivalent) discovery helper over `pci.nim`/
     `virtioblk.nim` that finds the `KATFS2` disk by probing device capacity
     plus superblock magic, leaving the 64 MiB boot disk and the 1 MiB hardware
     test disks untouched. Do not initialize storage before compile-selected
     self-test branches; existing `test-hw`/`test-irq`/`test-notify`/
     `test-queue` DMA-lease and queue-state baselines must stay unchanged.
   - Add bounded device read/write/flush wrappers, a persistent
     `VirtioBlkDevice` ownership path for the mounted filesystem, and boot-time
     mount validation. A corrupt/unsupported KATFS2 superblock fails closed;
     existing read-only initramfs tests continue to work unchanged when no
     writable mount is requested.

2. **KATFS2 metadata model and overlay VFS**
   - Define the on-disk format in `src/fs2.nim` (or clearly separated
     `src/katfs2.nim` + VFS layer): superblock, fixed-capacity canonical path
     entries (kind, path bytes, size, contiguous extent start/count), block
     bitmap, and data blocks. Validate magic, version, geometry, path rules,
     duplicates, bitmap/extent ranges, overlaps, and padding before publishing
     the mount; use the existing KATFS1 path rules (no leading/trailing/doubled
     slashes, no `.`/`..` components in stored names).
   - Implement the merged namespace: resolve reads in the writable layer first
     and fall back to the initramfs; directory listing merges direct children
     from both layers in deterministic sorted order and omits duplicate names.
     Mutations affect only the writable layer; attempting to modify or unlink
     an initramfs-only entry returns a read-only error.
   - Implement allocation and growth for writable files with explicit
     out-of-space/full errors, free-space accounting, and flush of metadata and
     data through `virtioBlkWrite`/`virtioBlkFlush`. Define a bounded file-size
     and entry-count contract (no heap; reject oversized files/names/capacity
     requests with exact errors).

3. **Writable descriptors, syscalls, and open-file lifetime**
   - Extend `SYS_OPEN` flags from `0` to read/write access plus create and
     truncate bits while keeping flag `0` as read-only for all existing probes.
     Reject invalid combinations and directories opened for writing.
   - Add syscalls without changing the existing ABI of `SYS_WRITE` (stdout):
     - `SYS_FWRITE = 13` (`fd`, user buffer, length) — bounded 4 KiB bounce
       copy, writes at the open offset, grows the file, returns bytes written or
       negative errno, preserves offset on user-copy fault.
     - `SYS_SEEK = 14` (`fd`, signed offset, whence) — `SEEK_SET`/`CUR`/`END`,
       returns new offset or errno; reject negative results and directories.
     - `SYS_MKDIR = 15` (`path`) — create a writable directory; parent must
       exist and be a directory; existing merged path returns `-EEXIST`.
     - `SYS_UNLINK = 16` (`path`) — remove a writable file; initramfs entries
       are read-only, directories return `-EISDIR`, missing paths `-ENOENT`.
   - Implement unlink-of-open-file semantics with per-entry open references:
     the name disappears immediately, existing descriptors remain readable and
     writable at their offsets until the last descriptor closes or the task
     terminates, then blocks are freed. Coordinate refcounts with task
     termination/close-all and add audit counters (opens/writes/seeks/mkdirs/
     unlinks/allocations/frees/flushes/errors).
   - Extend errno mapping and tests for `-EEXIST`, `-ENOSPC`, `-EROFS`,
     `-EFBIG`/`-ENAMETOOLONG`, `-EFAULT`, `-EBADF`, `-EISDIR`, `-ENOTDIR`,
     `-ENOENT`, and `-EINVAL`.

4. **Shell built-ins**
   - Extend `tools/fixtures/init.c` with `mkdir <dir>`, `cp <src> <dst>`
     (open source read-only, destination create/truncate, bounded read/write
     loop, close, report errors/bytes), `rm <path>` (unlink), and `cat <path>`
     (read and write bytes to stdout) for observable content checks. Keep
     `pwd`, `ls`, `cd`, `run`, `echo`, `help`, and `exit` working; update
     `help`.
   - Verify the shell uses the existing cwd/descriptor machinery: paths resolve
     relative to the shell's cwd, open descriptors and errors are reported
     clearly, and `cp` handles cross-layer reads (initramfs source to writable
     destination).

5. **Self-tests: model, ring-3, persistence, and host disk checks**
   - Add `src/fs2test.nim` with compile-selected variants (`KatanaFs2Test`)
     that mount a disposable data disk and test:
     - malformed KATFS2 superblock/table/bitmap/extent/overlap/path cases with
       exact errors and unchanged mount state;
     - overlay resolution, sorted merged `getdents`, writable sort order, and
       read-only mutation refusals;
     - create/write/seek/truncate/extend/ENOSPC, mkdir, cp-like copy, unlink
       (including open-file lifetime across close and task termination), and
       allocation/free accounting;
     - a ring-3 probe fixture (`tools/fixtures/fs2probe.S` or freestanding C)
       exercising the new syscall ABI and negative error paths with audit
       counters and baseline frame/task/descriptor/dma-lease restoration.
   - Add a two-boot persistence phase: first boot creates directories/files,
     writes content, truncates/deletes as appropriate, flushes, and exits;
     second boot mounts the same data disk image and verifies names, sizes,
     hashes/content, free-block accounting, and read/write behavior. Host-side
     `katfs2.py check` verifies the raw image superblock/bitmap/extents/content
     and that untouched/outside-extent sectors stay intact.
   - Add `tools/boot/test-fs2.sh` and `just test-fs2`; update
     `tools/boot/test-shell.sh`/`test-shell` for `mkdir`/`cp`/`rm`/`cat`
     transcript coverage and keep the existing read-only `test-fs` and all
     other suites green. Verify the default data disk doesn't disturb existing
     hardware tests' device selection or DMA lease baselines.

6. **Documentation and contract**
   - Document KATFS2 on-disk layout, overlay semantics, syscall numbers/flags/
     errors, data-disk attachment, and persistence/recovery limitations in
     `docs/phase0-contract.md` and `docs/tutorial/18-writable-fs-and-block-persistence.md`,
     using observed serial output, host disk checks, and real values.
   - Reset this file to `## Next milestone — not yet specified`.

### Reproducible commands

```sh
just build
just test-fs2
just test-shell
just test-fs
just check && just test-all
```

### Acceptance criterion

- Normal boot mounts the preformatted `KATFS2` data disk over the initramfs,
  reaches the shell prompt, and can run `mkdir work`, `cp /data/hello.txt
  work/hello.txt`, `cat work/hello.txt`, `ls work`, `rm work/hello.txt`, and
  `rm work` (with `rm` rejecting the directory) with deterministic output and
  errors.
- After exiting and rebooting QEMU with the same data disk, the created
  directory and any non-removed files remain visible and readable from the
  shell/kernel test, proving persistence through `virtio-blk` flush.
- `just test-fs2` prints `KATANA: FS2 OK` once; the host checker validates the
  raw KATFS2 image; all existing self-tests remain green.

### Verification checks

- Superblock/entry/bitmap/extent validation rejects every malformed case with
  exact errors and no state change; allocation/free totals and disk sectors
  match host-side inspection.
- Ring-3 `SYS_OPEN` flags, `SYS_FWRITE`, `SYS_SEEK`, `SYS_MKDIR`, and
  `SYS_UNLINK` return the documented values/errnos, including user-pointer
  faults and invalid fd/whence/directory combinations.
- Unlink-open semantics keep data accessible through existing fds and release
  blocks only on last close/termination; frame/task/descriptor/DMA-lease
  baselines return to zero.
- Two-boot persistence works on a disposable data disk; existing self-test
  suites and smoke boot remain unchanged with the default data drive attached.

### Out of scope

- Rename/link/symlink, permissions/ownership/timestamps, directory removal
  (`rmdir`), and `mkdir -p` or recursive `rm`.
- Journaling, crash consistency, fsck, writeback caching/eviction, large
  non-contiguous files, multiple writable disks, or mounting the boot FAT disk.
- `fork`/`exec`, `SYSCALL`/`SYSRET`, signals, pipes/redirection, framebuffer
  shell output, FPU/SMP.

## Later

- `fork`/`exec`, fast system-call path, FPU state, and SMP-safe
  descriptor/task/filesystem locking.
