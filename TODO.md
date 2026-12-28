# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone: console shell and init process

**Learning goal:** turn the kernel from a self-test harness into a system that
launches a real user-space init program on normal boot, accepts interactive input
from COM1 via an interrupt-driven console, tracks a per-process working
directory, and lets a shell launch other user programs by path.

### Ordered checkpoints

1. **Serial receive and console input ring**
   - Extend `src/serial.nim` with COM1 receive support: enable the UART data-ready
     interrupt (`IER` bit 0), drain the FIFO into a bounded kernel ring buffer,
     and expose byte-read/audit accessors. Do not block or print in the top half.
   - Extend MADT parsing in `src/acpi.nim` to capture the first I/O APIC
     physical address, GSI base, and max redirection entry from the type-1 entry.
   - Add `src/ioapic.nim` (or an I/O APIC section in `src/apic.nim`) to map the
     I/O APIC MMIO window through the VA allocator, program a masked redirection
     entry for ISA IRQ4 (GSI 4) targeting the BSP, and expose mask/unmask hooks.
   - Claim a vector through `src/irq.nim` (add `irqOwnerConsole`), register the
     serial top-half handler, mask/unmask the GSI through the IRQ mask hook, and
     wake a blocked console reader when bytes arrive. Verify IRQ delivery with an
     audit counter in the shell test.

2. **Console descriptors and blocking `SYS_READ`**
   - Reserve file descriptors 0 (stdin), 1 (stdout), and 2 (stderr) as implicit
     console slots for every user task; archive file opens allocate descriptors
     3..`MaxFdsPerTask-1`. Closing a console fd returns `-EBADF`. Keep
     `SYS_WRITE` as the stdout path (COM1).
   - `SYS_READ` on fd 0 reads available bytes from the console ring into the
     user buffer through `copyToUser`. If the ring is empty, rewind `rip` to
     `int $0x80`, mark the task blocked on a console wait channel (same retry
     pattern as `SYS_WAIT`), and return when the serial IRQ wakes it.
   - Keep kernel console input raw (no echo or line editing); the shell owns
     echoing and backspace handling. Document descriptor and error semantics.

3. **Per-task working directory and path syscalls**
   - Store a canonical cwd path (up to `MaxFsPathChars`) per task in `fs.nim`;
     new tasks inherit their parent's cwd, task 0/root starts at `/`, and reaped
     slots reset to `/`.
   - Add task-aware path resolution so relative `SYS_OPEN`, `SYS_STAT`,
     `SYS_SPAWN`, and the new syscalls resolve against the caller's cwd while
     absolute paths start at the archive root; keep root-relative helpers for
     existing model tests.
   - Add `SYS_CHDIR = 11` (`path` -> 0 or negative errno; rejects non-directories
     with `-ENOTDIR` and missing paths with `-ENOENT`) and `SYS_GETCWD = 12`
     (`buf`, `size` -> path length excluding NUL; writes the absolute canonical
     path including a leading `/`, with `/` for the root). Update
     `src/uaccess`/`src/usermode.nim` errno mapping and audit counters.

4. **Kernel path-spawn helper and init boot path**
   - Factor the `SYS_SPAWN` path-resolution/ELF-load/spawn logic into a
     kernel-callable helper usable outside a trap frame.
   - On normal boot (no compile-selected self-test variant), after all
     initialization and existing self-test checks, spawn `/bin/init` from the
     initramfs as a child of task 0 and enter the idle loop. Leave every
     existing `just test-*` branch unchanged by returning/halting as before.
   - Ensure `just test-boot` still proves exactly one `KATANA: BOOT OK` on COM1;
     update `tools/boot/smoke.sh` so the shell prompt after boot does not break
     the smoke assertion.

5. **User-space init/shell fixture**
   - Add `tools/fixtures/init.c` (freestanding C with a small `int $0x80`
     syscall wrapper, compiled by `build-elf-fixtures.sh`) and pack it as
     `/bin/init` in the initramfs. Keep code, rodata, data, and bss within the
     existing ELF fixture contract and image size limit.
   - Implement line input with echo, CR/LF and backspace handling, tokenization,
     and a cwd-aware prompt such as `katana:/> ` / `katana:/data> `.
   - Built-ins: `pwd`, `ls [path]` (uses `SYS_OPEN`/`SYS_GETDENTS`/`SYS_CLOSE`),
     `cd <dir>` (uses `SYS_CHDIR`), `run <path> [args...]` (uses `SYS_SPAWN`
     and blocking `SYS_WAIT`, reporting the child exit status), `echo`, `help`,
     and `exit`. Report unknown commands and syscall errors without crashing.
   - Update `tools/boot/build-initramfs.sh`, `src/fstest.nim`, and
     `tools/boot/test-fs.sh` for the new `/bin/init` archive entry count.

6. **Shell self-test and documentation**
   - Add `src/shelltest.nim` with a `KatanaShellTest` compile define that:
     - unit-tests the console input ring model and cwd path-resolution rules;
     - initializes the console IRQ path, spawns `/bin/init`, and drives a
       deterministic command transcript over COM1;
     - checks prompt changes, `ls`/`pwd`/`cd`/`run` output, relative path
       resolution, child inheritance of cwd, expected syscall errors, console
       IRQ delivery/byte counters, and a clean shell exit/reap;
     - prints an auditable summary and `KATANA: SHELL OK`.
   - Add `tools/boot/test-shell.sh` and a `just test-shell` target. Feed commands
     from the host only after each prompt (FIFO/coproc or a small Python driver)
     so QEMU's stdin is deterministic; assert the exact transcript and summary.
   - Update `docs/phase0-contract.md` (architecture decisions, syscall table,
     interface contract, rejected alternatives) and add
     `docs/tutorial/17-shell-and-init.md` from observed serial output,
     registers, and audit counters.
   - Update own docs references to `MaxFdsPerTask` / initramfs entry count and
     reset this file to `## Next milestone — not yet specified` when complete.

### Reproducible commands

```sh
just build
just test-shell
just test-fs
just test-boot
just check && just test-all
```

### Acceptance criterion

- Booting normally prints `KATANA: BOOT OK` once, spawns `/bin/init` from the
  read-only initramfs, and reaches a `katana:/> ` prompt driven through COM1.
- A scripted session proves: `pwd` at `/`; `ls` shows `bin` and `data`; `cd
  data` moves the prompt to `/data`; relative `ls` lists `empty`, `hello.txt`,
  `nested`; `cd ..` returns to `/`; `run bin/child alpha beta` spawns the child,
  prints `ELF: child argv=alpha,beta`, and reports exit status 42; missing paths
  and bad commands produce readable errors; `exit` terminates init and the
  kernel reaps it cleanly.
- `just test-shell` prints `KATANA: SHELL OK` once; all existing self-test
  suites remain green.

### Verification checks

- `just check-elf` still passes; no FP/SIMD instructions in kernel or fixtures.
- `readelf`/`objdump` inspect the fixture ELF and the compiled shell syscall
  stub (`int $0x80` ABI); confirm no runtime relocations and W^X segments.
- GDB/QEMU inspection of the I/O APIC redirection entry for GSI 4 and the COM1
  `IER`/`IIR`/`LSR` state; confirm the serial IRQ vector is claimed, unmasked
  only after setup, and its handler drains bytes without printing.
- Confirm console input ring wrap/overflow behavior and that a blocked reader
  consumes bytes without losing or duplicating them after wakeup.
- Confirm the shell test's audit summary matches the expected transcript and
  that task slots, descriptors, cwd slots, frames, and stack canaries return to
  baseline after init exits and is reaped (task 0 remains).

### Out of scope

- Writable filesystems, `mkdir`/`cp`/`rm`, block-device-backed storage, and
  `SYS_SEEK`; the initramfs remains read-only.
- `fork`/`exec`, `SYSCALL`/`SYSRET`, signals, job control, pipes/redirection,
  and interactive line editing beyond echo/backspace.
- Framebuffer mirroring of shell I/O (shell terminal is COM1; framebuffer
  console remains covered by `just test-console`), FPU/XSAVE state, SMP, and
  permissions/ownership checks.
- A multi-command shell scripting language; only the listed built-ins and
  child launching by path.

## Later

- Writable namespace (`mkdir`, `cp`, `rm`) on top of the existing `virtio-blk`
  stack.
- `fork`/`exec`, `SYS_SEEK`, fast system-call path, FPU state, and SMP-safe
  descriptor/task locking.
