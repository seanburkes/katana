# Phase 0: Project Contract

Acceptance for Phase 0 is this documented tool inventory and contract, verified by a
single reproducible command: `just doctor`. It records the versions, paths, decisions,
and rejected alternatives that the Phase 1 boot milestone depends on. Any change to
these values is a deliberate contract change, not an incidental upgrade.

## Tool Inventory (reference host: Fedora Linux 45, 2026-12-27)

| Tool | Pinned / observed | Source | Notes |
| :--- | :--- | :--- | :--- |
| Nim | 2.2.12 | `mise.toml` | Freestanding backend; see recipe below. |
| Clang | >= 23.1.7 (observed 23.1.8) | system | Freestanding target `x86_64-unknown-none`. |
| LLD (`ld.lld`) | >= 23.1.7 (observed 23.1.8) | system | Explicit link stage. |
| binutils | >= 2.47 (observed 2.47) | system | `readelf`, `objdump`, `nm` for `just check-elf`. |
| just | >= 1.59.0 (observed 1.60.0) | system | Command interface; minimum version. |
| QEMU | >= 11.1.4 (observed 11.1.4) | system | `q35`, UEFI via OVMF; minimum version. |
| GDB | >= 18.1 (observed 18.1) | system | `just debug`. |
| mtools | >= 4.0.50 (observed 4.0.50) | system | `mformat`/`mmd`/`mcopy` for the ESP. |
| parted | >= 3.8 (observed 3.8.14) | user-local `/usr/bin`-compatible install | GPT creation (see `sgdisk` note). |
| Limine | 12.12.0 | vendored release binary | Bootloader; protocol base revision 6. |

## Pinned Artifacts and Checksums

The bootloader EFI binary and protocol header are vendored under
`third_party/limine/` from the Limine 12.12.0 release (`BOOTX64.EFI` and `limine.h`,
with the release's BSD-2-Clause `LICENSE`). The host provides the OVMF firmware.

| Artifact | Path | SHA-256 |
| :--- | :--- | :--- |
| Limine UEFI binary | `third_party/limine/BOOTX64.EFI` | `b44200c2eea9016fbe4df96b532a2f76dcd46401ea41c381cb9e9b965052b75c` |
| OVMF code (2 MiB) | `/usr/share/edk2/ovmf/OVMF_CODE.fd` | `0f62d68d0f840bce54fdf006c450453cc35b38bcaf3abbcaf7f9ee1e8e70ba3e` |
| OVMF vars (2 MiB) | `/usr/share/edk2/ovmf/OVMF_VARS.fd` | `6ed987af3a3c155be71665f510eae3e007eda9b8b94afd59d45e91c4a11565cc` |

`just doctor` compares these checksums. The Limine binary is vendored and therefore
stable; on a rolling distribution the OVMF checksums will drift when `edk2-ovmf` updates.
When that happens, the versions, paths, and hashes in this table and in the `justfile`
must be updated together.

## Freestanding Nim Recipe (verified on the reference host)

`--os:standalone` requires a project-supplied `panicoverride.nim`; without it Nim
refuses to compile. The recipe below produced C with no libc, no TLS, and no unresolved
symbols when compiled with the freestanding Clang flags.

```sh
nim c --os:standalone --cpu:amd64 --mm:none --noMain:on --compileOnly:on \
  -d:nimNoLibc --threads:off --panics:on --cc:clang \
  --nimcache:build/nimcache src/kernel.nim
```

`--compileOnly:on` stops after emitting C. `--noLinking:on` is **not** equivalent: it
also invokes the C compiler, using default (non-freestanding) flags, and would silently
produce objects that disagree with the kernel's flags.

Then compile each generated C unit (`build/nimcache/*.nim.c`, including `@psystem.nim.c`)
with:

```sh
clang --target=x86_64-unknown-none -ffreestanding -fno-pic -fno-pie \
  -mno-red-zone -mcmodel=kernel -mgeneral-regs-only -fno-stack-protector \
  -fno-builtin -fno-asynchronous-unwind-tables -ffunction-sections -fdata-sections \
  -O2 -I"$NIMLIB" -c <generated.c> -o <object>
```

and link with:

```sh
ld.lld -nostdlib -static -z max-page-size=0x1000 -z noexecstack --gc-sections \
  -T linker.ld <objects> -o build/kernel.elf
```

`panicoverride.nim` must define, at minimum, the two procedures Nim includes textually:

```nim
proc rawoutput(s: string) {.nimcall.} = discard   # route to COM1 in Phase 1
proc panic(s: string) {.nimcall.} = discard       # report and halt in Phase 1
```

The flags are load-bearing:

- `--threads:off` removes the standalone default's thread-local `localRaiseHook`, which
  would otherwise require TLS setup on bare metal.
- `--panics:on` removes exception machinery; defects become `panic` calls.
- `-d:nimNoLibc` drops hosted libc dependencies.
- Do **not** add `-nostdinc`: `nimbase.h` includes `<stdint.h>`, `<stddef.h>`,
  `<limits.h>`, and `<stdbool.h>`, satisfied by Clang's freestanding headers.
- `--noMain` still emits `NimMain`/`PreMain`/`NimMainModule`; call `NimMain` from the
  entry shim once module-level initializers exist.

## Architecture Decisions

- **Boot path:** UEFI first via Limine 12.12.0; BIOS deferred. Protocol base revision 6
  (0 through 5 are deprecated). The handoff ABI is System V without FP/SIMD.
- **Entry:** A minimal assembly `_start` shim is the default ELF entry (normalizes ABI
  state, calls `NimMain` when needed, calls `kmain`, halts on return). Direct entry to a
  `{.exportc, cdecl.}` `kmain` remains a verified fallback.
- **Requests:** Placed in `.limine_requests_start`, `.limine_requests`, and
  `.limine_requests_end` via `{.codegenDecl.}`/`exportc`, `KEEP`-retained, in their own
  writable loadable segment, and statically initialized so they exist in the loaded
  image before `NimMainModule` runs. Request variables are `volatile`.
- **Image:** GPT with a FAT32 ESP, built with `parted -s` + mtools at a fixed partition
  offset, entirely in disposable image files (no host disk writes).
- **Firmware:** 2 MiB OVMF pair, CODE read-only, disposable VARS copy, Secure Boot off.
- **Cache policy and kernel VA:** `cpWriteCombining` maps the framebuffer through
  PAT5 after validating CPUID PAT support and the Limine `IA32_PAT` layout
  (`PAT0=WB, PAT1=WT, PAT2=UC-, PAT3=UC, PAT4=WP, PAT5=WC, PAT6=UC, PAT7=UC`).
  Device registers default to `cpUncacheable` (PAT2). All dynamic kernel MMIO and
  test windows come from a fixed-capacity first-fit allocator (`src/va.nim`) in the
  64 GiB arena at `0x0000004000000000`; no fixed per-device VA constants remain.
- **Console:** ASCII 8x16 bitmap font over the framebuffer with newline/carriage-
  return/tab/backspace (including DEL) handling, bounded clipping, row scrolling,
  a bounded cell shadow (320x128 cells) storing a Unicode scalar + narrow/wide
  lead/continuation width + fg/bg palette index + bold/reverse attributes,
  inverse-video cursor rendering/erase, clear-line/
  clear-screen operations, and serial fallback when the framebuffer is
  unavailable. The fixed 16-color palette is `src/console.nim:ConsolePalette`
  (standard CGA-style 0..7 plus bright 8..15; default fg=15 white, bg=0 black).
  Console initialization is explicit and task-context only; normal boot
  initializes it before `/bin/init` spawns. `SYS_WRITE` routes user output
  through descriptor 1's terminal/file binding; terminal writes use
  `src/tty.nim` -> `consoleWriteTerminalChar`: framebuffer glyphs plus a
  byte-exact COM1 mirror when framebuffer mode is active, or serial-only once
  when uninitialized/serial fallback. Kernel boot/panic diagnostics stay direct
  on COM1.
- **Bounded ANSI/VT control sequences:** `src/ansi.nim` is a pure allocation-free
  byte-fed state machine (ground, ESC, CSI, CSI-discard, OSC/DCS ignore with
  BEL/ST terminators). CSI sequences support digits, `;` parameters (max 8,
  values saturated at 9999), private `?`, and a 32-byte timeout that discards to
  the final without leaking payload. Supported actions: cursor movement/address
  (`A/B/C/D/E/F/G/d/H/f`), erase display/line (`J/K` modes 0/1/2), SGR
  (`0/1/7/22/27`, 30-37/90-97 fg, 39/49 defaults, 40-47/100-107 bg; unknown
  params ignored), save/restore cursor (`ESC 7/8` and CSI `s/u`), show/hide
  cursor (`CSI ?25h/l`), alternate screen (`CSI ?1049h/l`), scroll region
  (`CSI Pt;Pb r`), insert/delete/erase chars (`@/P/X`), insert/delete lines
  (`L/M`), scroll up/down (`S/T`), DSR/CPR (`5n`/`6n`/`n`), primary/secondary
  DA (`c`/`0c`/`>c`/`>0c`), input modes (`?2004h/l` bracketed paste,
  `?1000/1002/1003h/l` mouse modes, `?1006h/l` SGR), and `ESC c` reset; ESC
  `7/8/c` and CAN/SUB/ESC recovery are handled. Erase/scroll blanks use the current background color with
  default blank attributes; `ED2` preserves cursor position (the shell `clear`
  builtin emits `ESC[2J ESC[H`). DECSC/DECRC saves position + SGR + cursor
  visibility. Unsupported/malformed sequences are ignored without rendering;
  the raw byte stream still mirrors to COM1 unchanged for a serial terminal.
  The initramfs shell adds `clear`; `tools/fixtures/termprobe.c` emits a split
  write deterministic ANSI stream for integration tests.
- **User mode and address spaces:** Address spaces are PML4 roots that share the
  kernel's higher half and low-half VA arena and own PML4 index 1
  (`0x0000008000000000..0x000000FFFFFFFFFF`). User mappings carry the U/S bit on
  every level and stay W^X and write-back. `switchAddressSpace()` writes CR3 per
  switch; `invalidateRange()` is the single-CPU TLB seam; destroying an inactive
  space releases its leaf frames and frees its private user page-table subtree
  and root. Physical frames carry a per-frame reference count: `allocFrame()`
  starts at 1, `retainFrame()`/`releaseFrame()` manage shared leaves, the last
  release frees the frame, and `freeFrame()` refuses shared or DMA-leased
  frames. Ring 3 can enter through either the legacy DPL-3 `int 0x80` gate or
  the fast `SYSCALL` instruction; the CPU uses TSS `rsp0` (and the synchronized
  `katana_syscall_stack_top` slot for `SYSCALL`) to reach the task's static
  kernel stack, and ring-3 faults terminate only the offending task.
  `src/fastsyscall.nim` checks CPUID extended leaf `0x80000001` EDX bit 11 and
  programs `IA32_EFER.SCE`, `IA32_STAR` (`kernel CS = 0x08`, user base
  `0x20`), `IA32_LSTAR` (`katana_syscall_entry`), and `IA32_FMASK`
  (`0x47700`: TF/IF/DF/IOPL/NT/AC), with readback validation at boot and after
  the self-test; missing support fails boot with a named diagnostic.
  `src/boot/fastsyscall.S` saves the user `rsp` in a single-CPU scratch slot,
  switches to the current task's kernel stack top, builds the same 176-byte
  `ExceptionFrame` with `errorCode = FastSyscallMarker`, and calls
  `katanaExceptionDispatch`. The shared `katana_trap_return` router in
  `src/boot/isr.S` checks that tag and returns marked frames through `sysretq`
  (loading user `rip`/`rflags`/`rsp` from the frame and restoring the user
  `cs`/`ss` via `STAR`), while `int 0x80`, interrupts, and faults return
  through `iretq`. `src/usermode.nim` counts all dispatches in `syscalls` and
  fast entries separately in `fastSyscalls`; `katana_sysret_count` counts
  `sysretq` returns. `src/fpu.nim` checks CPUID leaf-1 FXSR/SSE/SSE2 and enables
  baseline state support by setting `CR4.OSFXSR`/`CR4.OSXMMEXCPT`, setting
  `CR0.MP`, and clearing `CR0.EM`/`CR0.TS`; missing baseline features fail boot
  with a named diagnostic. When leaf-1 ECX advertises both XSAVE and AVX (and
  max leaf is at least `0xD`), it also sets `CR4.OSXSAVE`, programs
  `XCR0 = 0x7` (x87/SSE/AVX), validates `XGETBV` readback, leaf-`0xD` subleaf-0
  supported bits and state size (bounded by `FpuStateSize = 4096`; the observed
  AVX size is 832 bytes), and uses `xsave`/`xrstor` with a fixed mask `0x7`.
  Otherwise it keeps the FXSAVE/FXRSTOR fallback, which is what the default
  pinned `qemu64` CPU model uses; advertised XSAVE/AVX setup failure is a named
  `fpuBadXsave` boot failure. Every task slot owns a 64-byte-aligned 4096-byte
  state buffer in `src/tasks.nim` initialized to the default template
  (`FCW=0x037F`, `MXCSR=0x1F80`, `MXCSR_MASK=0xFFFF`, zero XMM/x87 data, and
  for XSAVE `XSTATE_BV=0x7` with zero YMM data). Real switches save the outgoing
  live state and restore the incoming image in the selected mode; same-task
  returns skip both. `src/boot/fpu.S` and `check-elf` keep the kernel itself
  compiled without FP/SIMD register operands. Static kernel task stacks carry a
  checked low-end canary.
- **Fault-safe user access:** Kernel access to user memory goes only through
  `src/uaccess.nim` (`copyFromUser`/`copyToUser`/`copyStringFromUser`). Range
  checks cover the user arena; copies run with maskable interrupts clear so the
  active CR3 and page tables stay pinned; `src/boot/uaccess.S` runs `rep movsb`
  with an active flag and fixup address. A kernel `#PF` while that flag is set is
  redirected by `src/exceptions.nim`'s kernel fault hook to the fixup return, so
  a bad user pointer becomes `uaFault`/`-EFAULT` instead of `KATANA: EXC`.
  Kernel page mappings (`mapPage`/`remapPage`) refuse the user arena so a
  supervisor mapping cannot hide inside user-pages space. `SYS_WRITE` stages up
  to 4 KiB through a kernel bounce buffer before emitting serial bytes.
  `copyToUser()` breaks any COW pages in its destination range before the raw
  `rep movsb` copy; read-only non-COW and unmapped pages still fault through
  the existing fixup-to-`uaFault` path.
- **ELF64 processes:** `src/elf.nim` validates and loads bounded little-endian
  x86-64 `ET_EXEC` images from kernel memory, a user pointer, or an arbitrary
  `ImageReader` callback (via fault-safe copies). Every `PT_LOAD` is checked
  for bounds, congruence, W^X, overlap, and stack-window collision before a
  fresh address space is populated; file bytes are copied and
  `p_memsz - p_filesz` is zeroed. The initial stack is a four-page window ending
  at `0x8000100000` (bottom `0x80000FC000`) with System V-style
  `[argc][argv...][NULL][envp...][NULL]` (up to 8 environment entries of 89
  bytes) and a 16-byte-aligned `rsp`; there is no auxv yet. A path load with
  zero supplied arguments synthesizes `argv[0]` from the exec path (bounded by
  `MaxElfArgLen`); explicit arguments pass verbatim. Environment strings are
  snapshotted from the owning task's bounded table at load time.
  Task IDs serve as process IDs with `parentId` and `exitStatus`; user tasks
  stay `tsDone` zombies until `taskReap`, `SYS_WAIT` blocks by re-executing
  `int 0x80` after wakeup, fault termination records
  `0x8000000000000000 | vector`, and path-based `SYS_SPAWN` resolves a file in
  the overlay VFS and streams it through the file-backed reader. Loader/read
  failures map to negative errnos through `errnoForElf`/`errnoForFs`
  (`-EINVAL` for malformed/unsupported/oversized images, `-EFAULT` for user
  copy/image faults, `-EIO` for block/read errors, `-ENOMEM` for frame or
  address-space exhaustion, `-EISDIR`/`-ENOENT` for path kinds).
- **In-place `SYS_EXEC` (17):** `SYS_EXEC(path, argv, argc)` copies path and
  argv with the existing user-copy helpers, resolves through the caller's cwd,
  and loads any readable VFS file (initramfs or writable KATFS2) into a fresh
  address space while the old image is still active. On any failure the new
  space is destroyed and the caller sees a negative errno with its old image,
  registers, fds, and cwd untouched. On success `taskReplaceCurrentAddressSpace`
  switches CR3 to the new root, updates the task's stored space, and destroys
  the now-inactive old root; the syscall handler rewrites the live trap frame
  (`rip`/`rsp` from the loader, GPRs cleared, user `rsp`/`ss` in the 16-byte
  return tail) and returns through the shared trap-return router (`iretq` for
  `int 0x80` frames, `sysretq` for marked fast-syscall frames). The task keeps
  its id, parent, scheduler state/weight, cwd, fd table (including offsets
  and unlinked-open lifetimes; there is no `O_CLOEXEC`), and task environment,
  and resets its per-task x87/SSE/AVX image and live CPU state to the default
  state template (`taskResetCurrentFpuState()`). `SYS_EXEC` is single-threaded, trap-only, and
  preserves the task's kernel stack and TSS `rsp0`. Audit counters track
  successful `execs` and failed `execFaults`.
- **Fork and copy-on-write `SYS_FORK` (18):** `SYS_FORK()` takes no arguments
  and is callable only from a ring-3 task in syscall trap context. The parent
  receives the child `TaskId`; the child receives 0 and resumes after the
  syscall instruction with copied GPRs, the preserved return-method tag, and
  user `rip`/`rflags`/`rsp`/`ss` on its own static kernel stack; task-slot,
  frame, or fs-resource exhaustion returns
  `-ENOMEM` (invalid context `-EINVAL`) with no partial task. The child inherits
  the parent's cwd, scheduler weight, task environment, and a snapshot of the
  parent's live FPU state image (`fpuSave`s the parent first, then copies the
  active state image);
  it stays runnable only after all state is installed. `cloneAddressSpace()`
  copies only the user PML4 subtree, retains every leaf frame, and marks
  writable leaves read-only with software
  PTE bit 9 (`FlagCow`) in both spaces; read-only code leaves stay shared
  without `FlagCow`; the parent's changed translations are invalidated. A
  user write `#PF` (`P=1/W=1/U=1`) or a kernel `copyToUser()` into a COW page
  copies the 4 KiB leaf into a fresh frame, restores writable, clears `FlagCow`,
  preserves NX/cache/user permissions, invalidates the TLB, and releases the
  old reference; allocation failure leaves the mapping unchanged and terminates
  the faulting task. Non-COW read-only/absent faults remain fatal. Open file
  descriptors point to fixed-capacity shared descriptions with reference
  counts (`MaxOpenFilesSystem = 48`, one entry per task/fd slot); each
  description is either a terminal endpoint or a file (node/offset/access),
  and fork duplicates the parent's full 0..7 table and shares file offsets and
  unlinked-file tombstone lifetime, with FS2 entry release at the last
  description close. Audit counters track
  `forks`, `forkFaults`, `cowBreaks`, and `cowFaults`. `SYS_EXEC` still keeps
  the descriptor table except that descriptors marked `FD_CLOEXEC` are
  closed only after a successful `SYS_EXEC` load and address-space switch, and
  destroying an old image releases only its references so a parent or sibling
  keeps shared frames alive.
- **File-backed ELF loading:** `src/fs.nim:fsNodeReadAt` reads bounded chunks
  at arbitrary offsets from any VFS file node: archive files copy from the
  embedded image slice, writable KATFS2 files stream sectors through
  `fs2ReadEntry`. `src/usermode.nim:loadElfPathForTask` wraps that in an
  `ImageReader` for both `SYS_SPAWN` and `SYS_EXEC`, so no contiguous kernel
  buffer or heap copy is needed. KATFS2 files are capped at 64 KiB
  (`Fs2MaxFileBytes`), which equals `MaxElfImageBytes`; a valid ELF padded to
  exactly 64 KiB loads, while malformed/truncated/empty files and directories
  fail with no leaked frames. The initramfs shell gains `exec <path> [args...]`
  (replaces the shell on success; reports the error and continues on failure)
  while `run` keeps using `SYS_SPAWN`.
- **Read-only initramfs and VFS:** `tools/boot/build-initramfs.sh` packs a
  deterministic archive (`KATFS1` header, fixed 64-byte entry records, sorted
  NUL-padded relative paths, file data after the table) into
  `build/initramfs.img`, embedded in `.rodata` via `src/boot/initramfs.S`
  (27 entries including `/bin/fs2probe`, `/bin/nameprobe`, `/bin/linkprobe`,
  `/bin/hardlinkprobe`, `/bin/permprobe`, `/bin/envprobe`, `/bin/fdprobe`,
  `/bin/pipeprobe`, `/bin/ttyprobe`, `/bin/jobprobe`, `/bin/fullprobe`,
  `/bin/queryprobe`, and `/bin/utf8probe`; the validated archive cap is
  512 KiB so the fixture set has headroom). `src/fs.nim` validates the whole image
  before publishing it, normalizes kernel-copied user paths (`.`, `..`,
  duplicate/trailing slashes), and owns the unified bounded per-task
  descriptor table (`MaxFdsPerTask = 8`) whose slots reference shared
  descriptions (`MaxOpenFilesSystem = MaxTasks * MaxFdsPerTask = 48`). Every
  new ring-3 task is initialized with terminal descriptors 0 = readable,
  1/2 = writable; `SYS_OPEN` allocates the lowest free slot in 0..7, and
  duplicate/fork/close are reference-counted. `SYS_READ`/`SYS_WRITE`/
  `SYS_FWRITE`/`SYS_CLOSE`/`SYS_SEEK`/`SYS_GETDENTS` validate descriptor
  kind/access: wrong kind returns `EINVAL` and closed/wrong-access slots
  return `EBADF`. `SYS_DUP` (19) and `SYS_DUP2` (20) share descriptions with
  standard lowest-free/close-target/self-no-op semantics and clear
  `FD_CLOEXEC` on the new slot; audit counters track
  `dups`, `dup2s`, and `dupFaults`. The table supports `SYS_STAT` and 4 KiB/
  16-entry `MaxDirBatch` kernel bounce buffers. Each task owns a canonical cwd
  path inherited from its parent and reset on reap; relative paths resolve
  against the cwd and absolute paths against the archive root, with
  `SYS_CHDIR` (11) and `SYS_GETCWD` (12) as the path state interface. Task
  termination/reap releases all descriptor references exactly once; children
  of exiting tasks reparent to task 0, and the kernel idle loop reaps finished
  orphaned user tasks with an `orphanReaps` audit counter.
- **Pipes and descriptor control:** `src/fs.nim` adds a fixed pool of
  `MaxPipes = 8` bounded 1024-byte ring pipes with reference-counted read and
  write endpoint descriptions (`dkPipe`) in the same shared 48-description
  pool; endpoint closes follow descriptor reference counts, close of the last
  writer yields EOF on drain, and close of the last reader yields `EPIPE`
  (`-32`) on write. `SYS_PIPE` (21) allocates two lowest-free slots and
  returns the pair through the user pointer with rollback on copy fault.
  `SYS_FCNTL` (22) implements `F_DUPFD`, `F_DUPFD_CLOEXEC`, `F_GETFD`,
  `F_SETFD`, `F_GETFL`, and `F_SETFL` (`FD_CLOEXEC = 1`,
  `O_CLOEXEC = 16`, `O_NONBLOCK = 32`); `F_GETFL` reports access mode plus
  `O_NONBLOCK`, and `F_SETFL` can toggle `O_NONBLOCK` without changing the
  access mode. Pipe reads/writes copy through the existing kernel bounce
  buffers, consume/drain only after user copies succeed, return `EAGAIN`
  (`-11`) when nonblocking, and otherwise block by rewinding RIP to
  `int $0x80` and waiting on the pipe's wait channel until peer activity
  wakes all waiters. `SYS_READ`/`SYS_WRITE`/`SYS_FWRITE` dispatch pipe
  descriptors alongside terminal and file descriptors; `SYS_SEEK` and
  `SYS_GETDENTS` reject them with `EINVAL`, and wrong-end operations return
  `EBADF`. Descriptor flags live in the per-task slot; `O_CLOEXEC` sets
  `FD_CLOEXEC` at open, `dup`/`dup2`/`F_DUPFD` clear it, `fork` copies
  slots and flags, and successful `SYS_EXEC` closes only `FD_CLOEXEC` slots.
  Audit counters track `pipes`, `pipeReads`, `pipeWrites`, `pipeFaults`,
  `fcntls`, and `fcntlFaults`. The initramfs shell extends parsing to
  `< <path>` stdin redirection and `|` pipelines (up to 4 stages):
  single-command paths preserve `SYS_SPAWN` for unredirected `run` and fork +
  exec for redirected `run`, while pipeline stages fork, wire `pipe`/
  `dup2` endpoints, apply stage redirections, and either `SYS_EXEC` external
  commands or run builtins in the child; `cat` without a path reads stdin.
  `/bin/pipeprobe` exercises `SYS_PIPE`/`SYS_FCNTL`, blocking, `EPIPE`,
  `O_CLOEXEC` across exec, and fork-shared pipe ends.
- **Line discipline, termios, and terminal signals:** `src/line.nim` is a pure
  fixed-capacity canonical line discipline (`LineEditSize = 256`,
  `LineCookedSize = 256`, `LineEchoMax = 1024`, `LineHistoryEntries = 8`,
  `LineHistorySize = 256`, `LineKillRingEntries = 8`) with flags
  `TTY_ICANON = 1`, `TTY_ECHO = 2`,
  `TTY_ISIG = 4` (mask 7, default canonical+echo+isig). Canonical input buffers
  until CR/LF, normalizes CR to NL, supports Backspace/DEL erase, Delete,
  Left/Right/Home/End cursor movement via `ESC [ A/B/C/D/H/F` and
  `ESC [ 1/3/4/7/8 ~` plus Ctrl-A/B/E/F aliases, whitespace-delimited word
  motion via Alt-B/F (`ESC b/f`) and Ctrl-Left/Right (`CSI 1;5D/C`, also Alt
  modifier `1;3`), Ctrl-W word erase before the cursor, Alt-D forward word kill
  at the cursor, Ctrl-U prefix kill from start to cursor, Ctrl-K suffix kill
  from cursor to end, and a bounded 8-entry kill ring (`LineHistorySize` bytes
  per entry, surviving submission until `lineInit`). Every kill pushes a new
  ring entry or coalesces into the newest entry when it follows a kill in the
  same direction (backward kills prepend, forward kills append within the entry
  bound); motion, editing, history, submission, and yank commands break the
  chain. Ctrl-Y yanks the newest entry and records the inserted scalar range;
  Alt-Y (`ESC y`) rotates through older ring entries by replacing only that
  just-yanked range, wrapping to newest, and rejects an oversized replacement
  all-or-nothing with an overflow count and no line change. Ctrl-C discard +
  `^C\n` + SIGINT event, Ctrl-Z discard + `^Z\n` + SIGTSTP event, and Ctrl-D
  EOF (empty line yields a zero-length read; a non-empty line flushes without
  newline).
  Canonical input decodes UTF-8 incrementally through `Utf8Decoder`: each
  completed scalar is stored as canonical bytes with a per-scalar byte length,
  display width, and Unicode codepoint, and an `editCursor` scalar index
  drives mid-line insertion/deletion that shifts records and keeps byte
  starts/widths consistent. At end-of-line, printable echo and Backspace keep
  compact output (`echo` bytes / `eraseBackspaces = width` cells, 0 for
  combining marks and 2 for wide scalars); Ctrl-W and Ctrl-U at the end use
  compact `eraseBackspaces` for the killed cells, while cursor movement,
  mid-line edits, mid-line/prefix kills, history recall, and yank emit a
  bounded full-line redraw that moves left with `\b`, reprints the new UTF-8
  bytes, blanks removed tail cells with spaces, and returns to the new cursor
  column (`LineFeedResult.echo` holds up to 1024 bytes). Ctrl-Y and Alt-Y
  rebuild scalar/width records from a kill-ring entry, insert or replace
  all-or-nothing at the cursor/just-yanked range (capacity overflow rejects the
  whole operation), and leave history browsing. A bounded canonical escape
  parser consumes supported CSI edit keys with up to two numeric parameters
  (`CSI 1;5D/C` word motion), recognizes Alt-B/F/D/Y without inserting their
  payload, ignores unsupported/malformed/overflowed sequences into
  `escapesIgnored`, replays an unknown lone ESC's following key, and cancels on
  control bytes so Enter/Ctrl-C are never swallowed; `ESC [ 3 ~` deletes the
  scalar at the cursor. A fixed 8-entry byte ring records each non-empty
  submitted line; Up/Down browse newest-first, save/restore the current draft
  and cursor, and rebuild UTF-8 scalar/width records on recall, while editing
  a recalled line leaves browsing and boundary Up/Down is a no-op. Ctrl-R
  (`0x12`) and Ctrl-S (`0x13`) enter incremental reverse and forward history
  search over that ring without mutating the edit buffer. An empty reverse
  query first matches the newest entry and repeated Ctrl-R advances older; an
  empty forward query first matches the oldest entry and repeated Ctrl-S
  advances newer. Pressing the opposite search key while active switches
  direction from the current match toward the requested history end. Typed
  ASCII/UTF-8 scalars extend a bounded `LineHistorySize`-byte query and
  re-search from the active direction's boundary (newest for reverse, oldest
  for forward); Backspace/DEL removes one whole query scalar (never a partial
  UTF-8 sequence), and query-capacity overflow increments `overflows` without
  changing the query. While searching, the edit row renders
  `(reverse-i-search) '<query>': <match>` or
  `(failed reverse-i-search) '<query>': ` for reverse and
  `(i-search) '<query>': <match>` or `(failed i-search) '<query>': ` for
  forward, using display-cell backspace redraws and old-tail blanking; Enter
  accepts the matched history entry into the edit buffer (leaving history
  browsing) or keeps the untouched draft on a failed search, then submits
  normally, Ctrl-G cancels and redraws the untouched draft, Ctrl-C/Ctrl-Z keep
  their discard-and-signal behavior, and other controls/escape sequences are
  consumed without editing the hidden line. Bracketed paste markers are
  recognized in normal canonical editing (not during search): `CSI 200~`
  enters capture with no echo, printable ASCII and validated non-C1 UTF-8
  scalars accumulate in a bounded `LineEditSize` buffer with CR/LF/TAB mapped
  to one space and other C0/DEL/invalid UTF-8 discarded into `pasteDrops`, so
  embedded Enter/Backspace/Ctrl-C/Ctrl-Z/Ctrl-R/Ctrl-S/escape bytes never edit,
  signal, search, or submit the line. `CSI 201~` commits the whole buffered
  text at the cursor through the existing UTF-8 insertion/redraw path in one
  bounded redraw (oversized pastes reject all-or-nothing via `overflows`),
  empty pastes are no-ops, a mismatched end-marker prefix flushes as literal
  paste bytes, and leaving canonical mode resets incomplete capture with the
  decoder/escape/search state. C1
  controls are ignored, malformed/overlong/truncated sequences are dropped and
  counted in `utf8Invalid` while a following non-continuation byte is replayed
  through normal ASCII/control handling, overflow rejects an entire scalar
  without splitting it, and leaving canonical mode resets partial UTF-8
  decoder, escape parser, and search state. Audit counters track
  lines/bytesIn/bytesOut/erases/lineKills/interrupts/suspends/eofs/overflows/
  utf8Invalid/cursorMoves/historyRecalls/escapesIgnored/wordErases/tailKills/
  yanks/wordMoves/wordKills/killCoalesces/yankPops/reverseSearches/
  forwardSearches/searchCancels/pastes/pasteBytes/pasteDrops.
  `src/consoleinput.nim` exposes a byte hook:
  `src/tty.nim`'s `ttyInputByteHook` feeds canonical bytes to `lineFeed`
  directly in the input IRQ top half, queues echo bytes in a bounded 4096-byte
  ring drained by the trap-return auxiliary hook (`ttyDrainPendingEcho`), and
  invokes a registered terminal-signal hook; raw mode leaves bytes in the raw
  ring for the existing syscall peek/consume path. `src/tty.nim` owns one
  global `LineDiscipline` and preserves two-phase `linePeek`/`lineConsume`
  fault-safe reads. `SYS_TCGETATTR`
  (23) returns the flags word and `SYS_TCSETATTR` (24) validates/sets it on
  terminal descriptors only (`ENOTTY = -25` for files/pipes, `EBADF` for bad
  fds, `EINVAL` for unknown bits). `src/signals.nim` and `src/tasks.nim` add a
  minimal per-task pending/ignored mask for SIGINT (2), SIGQUIT (3), SIGKILL
  (9), SIGTERM (15), SIGCONT (18), SIGSTOP (19), and SIGTSTP (20): `SYS_SIGNAL`
  (25) selects default/ignore (SIGKILL, SIGSTOP, and SIGCONT cannot be
  ignored), `SYS_KILL` (26) targets live ring-3 tasks or a process group with
  negative pid (pid 0 remains invalid/`ESRCH`), blocked/stopped targets wake as
  appropriate, and pending default actions are delivered on syscall entry and
  trap return: terminate with status `128 + signal` or stop into `tsStopped`.
  `/bin/init` ignores SIGINT/SIGQUIT/SIGTSTP at startup and reads canonical
  lines without userspace echo; forked/spawned children start with default
  actions and their own foreground groups, so Ctrl-C terminates them (for
  example `run: exit status 130`) while the shell recovers its prompt.
  `/bin/ttyprobe` exercises termios flags/errors, raw byte delivery including
  Ctrl-C as data, canonical reads, ignored SIGINT, and default SIGKILL status
  137.
- **Sessions, process groups, and job control:** every user `Task` carries
  `pgid` and `sid` plus stop signal/report state; spawn and fork inherit the
  parent's group/session (kernel direct spawns start at 0/0 so the first
  `setsid` succeeds). `SYS_GETPID` (27), `SYS_SETPGID` (28), `SYS_GETPGID` (29),
  `SYS_SETSID` (30), and `SYS_GETSID` (31) add self/child pgrp changes,
  session-leader/child/same-session validation, and session creation; negative
  `SYS_KILL` targets every live task in a process group. `SYS_WAIT` (4) uses
  the third argument as options: `WaitStopped = 1` reports a stopped child once
  as `WaitStoppedTag | signal` (`0x4000000000000000`) without reaping, and
  `WaitNoHang = 2` returns 0 when no report is ready; exit/reap behavior and
  statuses for done children are unchanged. The single terminal in `src/tty.nim`
  owns its controlling session and foreground process group: `SYS_SETSID`
  acquires an uncontrolled terminal, `SYS_TCGETPGRP` (32) and `SYS_TCSETPGRP`
  (33) validate terminal fd, controlling session, and same-session live group
  (`ENOTTY`/`EBADF`/`EPERM`/`ESRCH`), and terminal-generated signals target the
  foreground group (`fsSendSignalToForegroundGroup`) instead of broadcasting to
  every terminal holder. The shell fixture starts as a session leader with the
  terminal foregrounded, creates a new process group and foregrounds it for
  `run`, redirected `run`, and pipeline jobs (pipelines use a fork supervisor so
  each job has one pid/pgid), waits with `WaitStopped`, and keeps a fixed
  4-entry job table with labels. Trailing `&` launches background single
  commands or pipelines, `jobs` prints `[n] Running|Stopped <label>`, `fg [id]`
  resumes/foregrounds and waits (printing `fg: exit status N` or `[n] Stopped`),
  `bg [id]` resumes with SIGCONT, and prompt polling reports background
  Done/Stopped changes. `/bin/jobprobe model` exercises groups, sessions,
  foreground pgrp switching, stop/continue waits, and cross-session `EPERM`;
  `/bin/jobprobe spin` is the stoppable foreground/background fixture. Audit
  fields track getpid/setpgid/getpgid/getsid/setsid/tcgetpgrp/tcsetpgrp calls
  and faults, group kills, stops/continues, and `ttySuspends`/`ttyEchoDrops`.
- **Full-screen terminal operations:** `src/console.nim` keeps two static
  cell grids (`mainCells`/`altCells`), an active-grid selector, and an
  `AltReturnState` saving cursor position/SGR attributes/cursor visibility and
  scroll margins. `CSI ?1049h` saves that state, clears/enters the alternate
  grid, homes the cursor, and resets margins to full screen; `?1049l` restores
  the main grid and saved state and redraws the full framebuffer without
  disturbing main cells. `ConsoleLayout` carries zero-based inclusive scroll
  margins (`marginTop`/`marginBottom`) so newline/tab/wrap scrolling is confined
  to the region; `consoleScrollScreen` shifts region cells and uses
  `framebuffer.scrollUpRectPixels` to move only the region's pixel rectangle.
  `CSI Pt;Pb r` validates/defaults/clamps margins and homes the cursor; full
  margins are restored by `CSI r` and reset. ICH (`@`), DCH (`P`), ECH (`X`),
  IL (`L`), DL (`M`), SU (`S`), and SD (`T`) use the current background for BCE
  blanks, shift only within the line/scroll region, redraw the affected row or
  region, and leave cursor position unchanged except for DECSTBM/1049 homes.
  `/bin/fullprobe` emits a deterministic split-write stream exercising all of
  these plus alt-screen round-trip red attribute preservation;
  `tools/boot/test-fullscreen.sh` checks the exact raw COM1 stream once and
  PPM framebuffer cells for the final screen. Audit/console model checks live
  in `src/consoletest.nim` parser, layout, and exact-pixel variants.
- **Terminal query replies and input modes:** `src/console.nim` owns
  `TerminalInputModes` (bracketed paste, one active mouse mode, SGR mouse),
  exposes getters, resets modes on `ESC c`, and stores a registered
  `ConsoleResponseHook`. Query actions do not move the cursor or draw glyph
  bytes; `sendResponse` formats exact reply bytes from the current 1-based
  cursor/attributes state: DSR `CSI 5n` -> `CSI 0n`, CPR `CSI 6n`/`CSI n` ->
  `CSI row;col R`, primary DA `CSI c`/`0c` -> `CSI ?1;2c`, secondary DA
  `CSI >c`/`>0c` -> `CSI >1;10;0c`. `src/tty.nim:ttyInit` registers
  `ttyResponseHook`: reply bytes enter a bounded 256-byte reply ring, wake
  blocked console readers, and are served by `ttyPeekInput`/`ttyConsumeInput`
  before raw or canonical input with explicit reply source event `2`; replies
  bypass line editing/echo and preserve fault-safe two-phase peek/consume
  (`SYS_READ` passes the source event through consumption after `copyToUser`).
  Private input-mode sequences update console mode state (`?2004h/l`,
  `?1000/1002/1003h/l`, `?1006h/l`) and unknown/multi-parameter modes remain
  ignored. `src/terminput.nim` is a pure bounded encoder/model for future input
  hardware/paste sources: `encodeMouseEvent` encodes X10 (`ESC [ M Cb Cx Cy`,
  1-based coords capped at 223) and SGR (`ESC [ < b ; x ; y M/m`, button/
  release/motion/modifier bits, wheel press-only bounds) events according to
  the active mode, and `encodeBracketedPaste` wraps bytes as
  `CSI 200~ ... CSI 201~` with capacity checks. `/bin/queryprobe` sets raw
  mode, toggles all new input modes without leaking glyphs, sends DSR/CPR/DA
  queries and validates exact replies from stdin (including two queued queries),
  restores terminal flags, and prints a marker;
  `tools/boot/test-query.sh` checks the exact raw COM1 stream once, marker,
  clean screendump blank cells/marker glyph, and shutdown. The parser, response
  hook, mode state, and mouse/paste encoder model are covered in
  `src/consoletest.nim`.
- **UTF-8 decoding and wide characters:** `src/utf8.nim` is a pure bounded
  incremental decoder (1–4 byte scalars) returning `usNeedMore`/`usScalar`/
  `usInvalid`; it rejects overlong forms, UTF-16 surrogates, values above
  `U+10FFFF`, invalid leads, and lone continuations, and reports `reprocess`
  when a non-continuation byte interrupted a partial sequence so the caller
  can emit `U+FFFD` and replay that byte. `utf8Encode` produces the canonical
  1–4 byte sequence for a valid scalar (returning 0 for surrogates or values
  above `U+10FFFF`). `utf8CellWidth` classifies scalars
  as width 0 (combining marks, variation selectors, zero-width format
  controls, Hangul medial/final Jamo), width 2 (East Asian wide/fullwidth and
  common emoji/CJK extension ranges), or width 1 otherwise. `src/console.nim`
  decodes UTF-8 only in ANSI ground state; UTF-8 bytes inside CSI sequences
  stay ignored, `ESC c` resets partial decoder state, and malformed/truncated
  sequences emit replacement output while ASCII/ESC/control bytes still run
  through the parser. Console cells store `cp`/`width`; scalar layout advances
  1 for narrow, 2 for wide, and 0 for combining scalars, wraps wide output
  before drawing at the last column (scrolling at the bottom margin), and
  collapses wide scalars to narrow on a one-column grid. Hit testing and
  edits keep wide pairs intact: overwrites clear the paired half, rectangular
  erases normalize split pairs, and ICH/DCH/ECH clip orphan leads to narrow
  fallback while orphan continuations become blanks. Because the 8x16 bitmap
  font only covers printable ASCII, narrow ASCII draws its glyph, other
  narrow scalars draw the `?` replacement glyph, wide scalars draw a
  deterministic 16x16 hollow box across lead+continuation cells, and
  combining scalars are dropped without changing cursor or base cell.
  `/bin/fullprobe` remains the full-screen fixture and `/bin/utf8probe`
  exercises ASCII, narrow fallback, combining, CJK/emoji/fullwidth wide
  cells, and malformed/truncated recovery through the normal shell;
  `tools/boot/test-utf8.sh` checks the exact raw COM1 UTF-8 byte stream once
  and framebuffer screenshot pixels/cells. Decoder, width, layout, and
  rendering model tests live in `src/consoletest.nim`.
- **Console input, keyboard, I/O APIC, and init:** `src/acpi.nim` captures the
  first MADT I/O APIC address/GSI base and retains up to 16 Interrupt Source
  Override records (bus/source IRQ/GSI/flags, validating polarity/trigger and
  rejecting duplicates/reserved encodings). `madtResolveLegacyIrq` maps ISA
  IRQ4 (COM1) and IRQ1 (PS/2 keyboard) to their GSI/flags, defaulting to an
  identity active-high edge mapping when no override exists.
  `src/ioapic.nim` maps the I/O APIC MMIO window through the VA allocator,
  masks all redirection entries at boot, and programs active-high/active-low
  edge/level entries according to the decoded MADT flags. The console claims
  its IDT vector through `src/irq.nim` (`irqOwnerConsole`) with a mask hook that
  toggles its GSI mask bit. `src/serial.nim` enables the UART received-data
  interrupt (`IER = 0x01`) with a 1-byte FIFO RX trigger (`FCR = 0x07`). The
  bounded COM1 top half in `src/consoleinput.nim` drains the UART into a
  256-byte ring, never prints, and wakes blocked readers.
- **PS/2 keyboard:** `src/keyboard.nim` performs bounded i8042 port 0x60/0x64
  initialization (IRQ1 + translation config, scanning enable `0xF4`,
  ACK/timeout checks) and provides a pure scan-code-set-1 encoder state machine
  (make/break, Shift/Caps Lock, Ctrl/Alt, US punctuation/digits/letters, Enter,
  Backspace, Tab, Esc, E0/E1 prefix consumption). The keyboard claims
  `irqOwnerKeyboard`, routes its resolved GSI with a mask hook, and uses a
  bounded IRQ top half that translates scancodes and pushes bytes into the same
  input ring as COM1. Keyboard initialization failure disables the port and
  leaves the COM1 shell usable; audit counters report ready/error/IRQ/byte/
  scancode/drop state. `src/consoleinput.nim` keeps source-tagged counters
  (`rxIrqs`/`rxBytes` for COM1, `keyboardIrqs`/`keyboardBytes`/`keyboardScancodes`/
  `keyboardDrops` for PS/2) and mixed FIFO ordering. `src/tty.nim` presents
  the single system terminal device to descriptors: readable terminal reads
  peek/consume the same ring and block by rewinding RIP to `int $0x80` until
  either IRQ wakes the task; bytes are consumed only after `copyToUser`
  succeeds. Writable terminal writes go through the terminal sink. Normal boot
  initializes the framebuffer console and input paths, selects round-robin,
  spawns `/bin/init` from the initramfs as a child of task 0, yields into it,
  and enters a yield/reap/`sti; hlt` idle loop. The initramfs ships a
  freestanding C shell fixture (`tools/fixtures/init.c`) compiled with
  `-mcmodel=large` and the `int $0x80` ABI; its terminal is both the
  framebuffer console and COM1 mirror, with PS/2 + COM1 input. The shell adds
  `> <path>` stdout redirection, `< <path>` stdin redirection, and `|`
  pipelines using `dup`/`dup2`/`pipe`/`fork`/`exec`/`wait`: builtins
  save/restore fd 0/1, and redirected `run` uses fork + dup2 + exec + wait
  while unredirected `run` keeps the `SYS_SPAWN` path. `/bin/fdprobe`,
  `/bin/pipeprobe`, `/bin/ttyprobe`, `/bin/jobprobe`, `/bin/fullprobe`,
  `/bin/queryprobe`, and `/bin/utf8probe` exercise descriptors, pipes,
  terminal control, job control, full-screen operations, terminal
  query/input modes, and UTF-8/wide-cell rendering directly.
- **QEMU monitor test seam:** `tools/boot/run-qemu.sh` keeps `-monitor none` by
  default and accepts `KATANA_QEMU_MONITOR` to attach a monitor URL (for example
  a Unix socket). `tools/boot/qemu_monitor.py` sends bounded HMP `sendkey` and
  `screendump` commands for PS/2 input and framebuffer screenshots without new
  host dependencies.
- **Writable KATFS2 on a dedicated data disk:** `tools/boot/mkimage.sh` formats a
  fresh 16 MiB raw `build/data.img` with `tools/boot/katfs2.py` and
  `tools/boot/run-qemu.sh` attaches it as a second `virtio-blk` drive.
  `src/blockdev.nim` selects the data disk by capacity (32768 sectors) and
  capacity-probes PCI before `virtioBlkInit` in poll mode; storage is mounted
  only on normal boot, the shell test, `KatanaFs2Test`, `KatanaJournalTest`,
  `KatanaPermTest`, `KatanaExecTest`, `KatanaForkTest`, `KatanaFdTest`, and
  `KatanaPipeTest`, after all compile-selected self-test branches so existing
  DMA-lease and queue baselines are untouched. KATFS2 v2 geometry is fixed:
  sector 0 superblock (magic, version 2, sector size, total sectors, entry
  capacity/size, entries/bitmap/data offsets, data count 32495, journal start
  32512, journal sector count 256, reserved tail zero), 32 fixed 128-byte path
  entries (kind, pathLen, size, contiguous extent start/count, path[40],
  linkCount, linkTarget, mode, uid, gid, atime/mtime/ctime with zero padding and
  reserved tail), a bit-per-data-sector allocation bitmap, data extents, and a
  fixed redo journal region at sectors 32512..32767; `src/fs2.nim` validates
  superblock, canonical paths, duplicates, link targets/counts, metadata
  mode/padding/reserved invariants, extent ranges/overlaps, and exact bitmap
  consistency before publishing a mount. Mutations stage entry-table, bitmap,
  and data sectors through the journal and checkpoint them after commit; all
  KATFS2 sector I/O is routed through the bounded write-back block cache
  (`src/blockcache.nim`) and every journal flush drains dirty cache slots before
  issuing `virtioBlkFlush`. `src/fs.nim` overlays writable entries over the
  read-only initramfs: writable wins on reads, directory listings merge direct
  children in lexical order, initramfs-only paths are read-only, and unlink
  keeps an unreferenced-by-name inode alive as a tombstone until the last open
  descriptor closes or terminates. `SYS_OPEN` supports access bits 1/2 plus
  create/truncate flags (flag 0 remains read-only); `SYS_FWRITE` (13),
  `SYS_SEEK` (14), `SYS_MKDIR` (15), and `SYS_UNLINK` (16) are added while the
  old stdout (`fd 1`) `SYS_WRITE` ABI is unchanged, while `SYS_FWRITE` (13)
  writes any writable terminal or file descriptor. The initramfs shell adds
  `mkdir`, `cp`, `rm`, and `cat`, then later `exec` on top of the file-backed
  loader, plus `>` stdout redirection. Namespace mutations add `SYS_RENAME`
  (34) and `SYS_RMDIR` (35): `src/fs2.nim:fs2RenamePath` validates canonical
  source/target paths, atomically replaces a file destination while preserving
  open-handle tombstones (`KindUnlinked`), replaces an empty non-open directory
  destination, rejects wrong-kind/nonempty/self-subtree/busy cases, rewrites
  all descendant paths for a moved directory (checking the 39-char bound and
  duplicate targets first), and snapshots/restores entries plus the bitmap and
  block counters if the single metadata persist fails. `fs2RemoveDirEntry`
  removes only empty, unreferenced directories. `src/fs.nim` adds
  `fsRenameForTask`/`fsRmdirForTask` with normalized paths, read-only archive
  refusal, cwd updates for tasks inside renamed directories (with path-bound
  checks), cwd/open-handle busy checks for `rmdir`, and errno mappings for
  `ENOTEMPTY` (-39), `EBUSY` (-16), and `ENAMETOOLONG` (-36); the user audit
  tracks `renames`/`rmdirs`. The shell gains `mv <src> <dst>` and
  `rmdir <dir>`, and `/bin/nameprobe` plus `src/nametest.nim` verify model,
  ring-3, and two-boot persistence behavior.
- **Symbolic links and bounded path resolution:** KATFS2 adds `KindSymlink = 4`
  with a non-empty target of at most `Fs2MaxSymlinkBytes = 127` bytes stored in
  a one-sector extent; metadata validation, lookup, directory listings
  (dirent kind 3), rename descendant rewrites, unlink tombstones, and
  `fs2Audit.symlinks` include symlink entries. `src/fs.nim` replaces lexical
  normalize-then-walk with `resolvePathForTask`, a fixed-buffer component
  resolver that starts from cwd or root, expands symlinks using relative
  targets against the link's parent (absolute targets reset to root), applies
  `.`/`..` only after expansion, caps the work buffer and eight expansions
  (`ELOOP = -40`), and enforces the canonical 39-character bound. Operations
  choose final follow/no-follow and missing-final behavior: open/follow stat/
  chdir/exec follow final links; mkdir/unlink/rename/rmdir/readlink/lstat do
  not; create-through-dangling symlinks creates at the resolved target path;
  `chdir` stores the canonical physical path. `SYS_SYMLINK` (36),
  `SYS_READLINK` (37), and `SYS_LSTAT` (38) expose the operations with
  fault-safe copies and `symlinks`/`readlinks`/`lstats` audit counters; stat
  wire kind 3 is `fkSymlink` with size equal to target length. The shell gains
  `ln -s <target> <link>` and `readlink <path>`, `/bin/linkprobe` exercises
  ring-3 paths/errnos/EFAULT, and `src/linktest.nim` verifies the model and
  two-boot persistence; host `tools/boot/katfs2.py` validates symlink extents,
  counts `links=`, and accepts `--expect-link path=target`.
- **Hard links and link counts:** KATFS2 adds `KindHardlink = 5` alias entries
  whose reserved `linkTarget` field names the canonical `KindFile` or
  `KindUnlinked` data slot; canonical file/unlinked entries carry a
  `linkCount` matching their own path (when live) plus all alias references,
  and remaining reserved bytes stay zero. Metadata validation checks alias
  target kind/index, zero alias payload fields, link-count agreement, and
  persisted `KindUnlinked` canonical entries that still have live aliases.
  `fs2DataIndex` redirects read/write/truncate/retain/release and opened
  descriptor nodes to the canonical data holder, so aliases share one extent
  without duplicating bitmap ownership; unlink decrements link count and frees
  data only at the last path reference and descriptor release. `fs2RenamePath`
  treats renaming two links to the same file as a no-op, decrements a replaced
  alias's canonical count, and rewrites alias paths inside moved directory
  subtrees. `fsLinkForTask` resolves the source with final symlink following
  (writable regular files only), resolves the destination without following
  its final component, rejects existing destinations/directories/archive
  sources/missing parents/path-bound overflow, and maps `EEXIST`, `ENOENT`,
  `EPERM`, `ENOTDIR`, `EROFS`, and `ENAMETOOLONG`. `SYS_LINK` (39) exposes it
  with fault-safe path copies and a `links` user audit counter; the shell
  `ln` builtin accepts `ln <src> <dst>` alongside `ln -s <target> <link>`.
  Host `katfs2.py` validates the link fields and accepts
  `--expect-hardlink path=target` and `--expect-link-count path=N`.
- **Permissions, ownership, and timestamps:** KATFS2 entry bytes 80..128 carry
  `mode` (u16, 9 permission bits), `uid`/`gid` (u32), `atime`/`mtime`/`ctime`
  (u64 monotonic nanoseconds), zero padding at 82/92, and an 8-byte zero
  reserved tail. Validation rejects non-zero padding/reserved bytes, mode bits
  above `0777`, any metadata on free or hardlink-alias slots, and accepts
  zero-mode/zero-time records; host `katfs2.py` mirrors those invariants and
  adds `--expect-mode`, `--expect-owner`, `--expect-atime`, and
  `--expect-mtime` (hardlink paths resolve to canonical metadata). Per-task
  `uid`/`gid` default to root `0:0`, inherit through spawn/fork, survive exec,
  and reset on reap; `SYS_GETUID` (43), `SYS_GETGID` (44), `SYS_SETUID` (45),
  and `SYS_SETGID` (46) read or change them (root any 32-bit id; non-root only
  its current id, otherwise `EPERM`). `nodeAccessForIds` selects exactly one
  owner/group/other `rwx` triad with root bypass; ancestor directories require
  search, reads require `r`, writes/truncates require `w`, creates/removes/
  renames/links require parent `w+x`, `chdir` requires directory `x`, and ELF
  execution requires `x`. Archive entries synthesize root-owned `0555`
  metadata and the root directory `0755`. `SYS_CHMOD` (40), `SYS_CHOWN` (41),
  and `SYS_UTIME` (42) add fault-safe metadata updates with
  `chmods`/`chowns`/`utimes` and `getuids`/`getgids`/`setuids`/`setgids`/
  `credentialErrors` user audit counters; `chmod`/`chown`/`utime` follow final
  symlinks, reject archive targets with `EROFS`, and validate mode bits,
  root/owner rules, and the `u32`-max `chown` keep sentinel. Entry creation
  initializes all three timestamps, write/truncate update `mtime` and `ctime`,
  metadata/namespace changes update `ctime`, and `atime` changes only on
  explicit `utime` (null times pointer means now). The stat wire grows to 64
  bytes (`kind`, `size`, `mode`, `uid`, `gid`, `atime`, `mtime`, `ctime`). The
  shell gains `chmod`, `chown`, `touch`, and `id`; `/bin/permprobe` plus
  `src/permtest.nim` verify owner/group/other enforcement, credentials,
  `EFAULT`, non-root ELF execute denial/allowance, hardlink metadata sharing,
  and two-boot persistence.
- **Environment strings and `argv[0]` synthesis:** Every task slot carries a
  bounded environment table (`MaxVars = 8`, `NAME` max 24 bytes with
  letter/underscore start and alphanumeric/underscore tail, `VALUE` max 64
  bytes, stored as `NAME=VALUE` of at most 89 bytes); it starts empty, is
  copied on user spawn and fork, preserved across exec, isolated per task, and
  cleared when a reaped slot becomes a fresh `Task()`. `SYS_GETENV` (47)
  returns the value length and writes a NUL-terminated value (short buffer
  `-ERANGE`, missing `-ENOENT`, bad name/value/flags `-EINVAL`); `SYS_SETENV`
  (48) takes `(name, value, flags)` where flags 0 preserves an existing value
  and 1 overwrites, returning `-ENOSPC` on a full table; `SYS_UNSETENV` (49)
  succeeds for present or absent names; `SYS_ENV_ENTRY` (50) copies the raw
  `NAME=VALUE` bytes at an index and returns `-ENOENT` past the end. All four
  copy user strings/buffers through the fault-safe helpers and map bad user
  pointers to `-EFAULT`; `getenvs`/`setenvs`/`unsetenvs`/`envEntries`/`envErrors`/
  `envFaults` audit counters track them. The loader projects the table onto
  the standard `envp` stack vector, and zero-argument `SYS_SPAWN`/`SYS_EXEC`
  calls synthesize `argv[0]` from the path while explicit arguments stay
  verbatim (preserving probe-mode arguments). The shell gains `export
  NAME=value`, `unset NAME`, `env`, and `$NAME`/`${NAME}` expansion; `/bin/envprobe`
  plus `src/envtest.nim` verify model limits/errors, ring-3 syscalls/EFAULT,
  synthesized `argv[0]`, fork isolation, spawn inheritance, exec preservation,
  and audit/resource cleanup.
- **KATFS2 write-ahead journal and crash recovery:** The last 256 sectors of
  the data disk are a fixed redo journal: sector `JournalHeaderSector` is the
  commit header (`KATJRNL1` magic, version 1, entry count, FNV-1a checksum over
  descriptors plus payload, zero reserved tail), the next three sectors hold up
  to 192 unique target-sector `u64` descriptors, and following sectors hold
  replacement 512-byte payload images. All mutating sector writes go through
  `txnWriteSector`, which coalesces repeated targets into journal payload slots
  and supports transaction-local reads through `txnReadSector`; `persistMetadata`
  stages entry/bitmap sectors and commits. `commitJournalTxn` writes
  descriptors, checksums payload/descriptors, flushes, writes the commit
  header, flushes, checkpoints targets, flushes, clears the header, and flushes
  again. Uncommitted transactions abort before checkpointing; post-commit
  checkpoint failure fails closed (`mountedValue = false`). On mount,
  `recoverJournal` treats a zero header as clean, clears a non-magic torn header
  as uncommitted, and validates/replays a full committed header idempotently
  before metadata validation, then clears and flushes the header. Invalid
  committed journals return `f2BadJournal` (mapped to `fsBadWritable`); audit
  counters track `journalCommits`, `journalReplays`, `journalRecoveredSectors`,
  and `journalErrors`. Test-only `fs2SetCrashInjection` points cover
  before-commit, after-commit, and mid-checkpoint crashes, and host
  `katfs2.py` validates v2 geometry and rejects dirty/invalid journals.
  `src/journaltest.nim` plus the four-boot `tools/boot/test-journal.sh` verify
  normal multi-sector writes, before-commit rollback, after-commit replay,
  mid-checkpoint idempotent replay, and final raw-image content.
- **KATFS2 block cache:** `src/blockcache.nim` implements an allocation-free
  8-slot, fully associative write-back sector cache (512-byte sectors) with
  caller-supplied read/write callbacks, valid/dirty/tag/data/stamp arrays, LRU
  replacement, dirty write-back on eviction and explicit flush, cache reset,
  dirty-count query, and hit/miss/writeback/eviction/flush stats. Backend
  write failures leave the failed slot dirty for a later flush retry. `src/fs2.nim`
  initializes the cache after data-disk discovery and routes every superblock,
  journal, metadata, and data read/write through `cacheReadSector`/
  `cacheWriteSector`; `flushDevice` calls `cacheFlush` before `blockdevFlush`
  so journal payload/header/checkpoint ordering remains durable, and `Fs2Audit`
  reports `cacheHits`, `cacheMisses`, `cacheWritebacks`, `cacheEvictions`, and
  `cacheFlushes`. `src/cachetest.nim` plus `tools/boot/test-cache.sh` verify
  LRU victim selection, dirty eviction, flush failure/retry, real KATFS2
  write/read cache counters, and final host image content.
- **Freestanding runtime helpers:** `src/boot/mem.S` supplies `memcpy` and `memset`
  for compiler-emitted aggregate copies; no libc is linked.

## Rejected Alternatives

- **Distro Limine package:** Fedora 45 does not package Limine; the 12.12.0 release
  bootloader binary and `limine.h` header are vendored under `third_party/limine/`.
- **`-nostdinc` + `freestanding-c-hdrs`:** correct for the pure-C template but breaks
  Nim's `nimbase.h` unless extra headers are supplied, so it is not used here.
- **`sgdisk`:** not installed; `parted` + mtools covers GPT/ESP without adding a package.
- **ISO image:** deferred; the FAT disk image is the smaller, disposable UEFI path.
- **Vendoring firmware now:** deferred in favor of the system `edk2-ovmf` package plus
  checksum checks; revisit if reproduction on another host fails.
- **`SYSCALL`/`SYSRET` for the first ring-3 milestone:** deferred in favor of a
  DPL-3 `int 0x80` interrupt gate. The gate reuses the verified normalized
  `ExceptionFrame` and `iretq` path; the syscall ABI is isolated in
  `src/usermode.nim` so a fast path can replace it later.
- **Page-table prewalk instead of copy fault fixup:** rejected because hardware
  protection bits (`#PF` on a read-only or absent page) would still need a
  recovery path, and duplicating the walk invites divergence from hardware
  semantics. The copy path checks range bounds, masks interrupts, and converts a
  real `#PF` to `uaFault`; user-arena kernel mappings are forbidden separately.
- **Staging whole ELF images in kernel memory:** no general kernel heap exists
  under `--mm:none`; an `ImageReader` streams headers and segments from the
  fixture bytes, from user memory, or from a VFS node (archive slice or KATFS2
  sectors) directly into the new address space's frames.
- **Eagerly copying every user frame during `fork`:** rejected in favor of a
  page-table clone that retains leaf frames and marks writable leaves read-only
  with a software `FlagCow` bit. Eager copying would duplicate all resident data
  immediately, hide missing reference-count/teardown bugs, and leave no natural
  path to later demand paging; the COW model exercises `#PF` handling and
  shared-frame release now.
- **Parsing ANSI/VT escape sequences in the terminal-foundation milestone:**
  deferred. The foundation first establishes the PS/2/IRQ/ring/console seam and
  a pixel-correct cursor/backspace/scroll model; the following terminal-control
  milestone adds the bounded CSI state machine, palette/attributes, and cursor
  addressing so parser state does not complicate the hardware integration.
- **Full VT/ANSI emulation beyond query replies/input-mode state (UTF-8/wide
  glyphs, 256/true color, custom tab stops, origin/autowrap modes, sixel,
  extended mouse protocols/focus):** deferred. This slice adds alternate
  screen, scroll regions, insert/delete/erase chars/lines, scroll up/down,
  DSR/DA replies, and bracket/mouse mode state plus pure X10/SGR/paste
  encoders; UTF-8/wide cells need a glyph-width model, and there is no mouse
  driver or paste source yet.
- **Adding a PS/2 mouse driver or clipboard/paste injection just to exercise
  mouse and bracketed-paste encoders:** rejected for this milestone. The
  protocol state and encoders are pure and bounded (`src/terminput.nim`) and
  verified by model tests; wiring a hardware input device belongs with device
  discovery/IRQ work rather than terminal parser changes.
- **Heap-allocated screen buffers or unlimited screen state:** rejected under
  the fixed-capacity `--mm:none` contract. The main and alternate grids are
  static `MaxConsoleCells` arrays with bounded framing; scroll/insert/delete
  counts are clamped to region/screen dimensions and malformed sequences stay
  ignored without input-side replies.
- **Keeping console fds in a separate side table:** rejected. A descriptor
  whose kind lives in the slot rather than in two or three parallel tables lets
  `dup2` replace a file with the terminal (or vice versa) without special cases;
  the single 0..7 table also makes `SYS_OPEN` lowest-free and fork copying
  uniform.
- **Putting the terminal device in a descriptor-kind wrapper with heap
  allocation:** rejected. The one system terminal plus fixed 48-description
  pool is enough to prove descriptor composition under `--mm:none`; multiple
  terminals/PTY support remains deferred.
- **Changing `SYS_WRITE` to a three-argument `write(fd, buf, len)` syscall:**
  rejected to preserve the existing fixture ABI. `SYS_WRITE(buf, len)` writes
  current descriptor 1, while `SYS_FWRITE(fd, buf, len)` is the generic
  descriptor write for both terminal and file slots.
- **Making `SYS_SPAWN` inherit the caller's descriptor table:** rejected for
  this milestone. Existing `run` behavior expects a fresh child with default
  terminal fds; shell redirection uses `SYS_FORK` + `SYS_DUP2` + `SYS_EXEC` +
  `SYS_WAIT` when the child must inherit redirected descriptors.
- **Heap-allocated or unbounded pipes:** rejected for this milestone. A fixed
  pool of eight 1024-byte ring pipes matches the no-heap `--mm:none` contract
  and the bounded descriptor pool; endpoints are ordinary reference-counted
  descriptions, so `dup`/`fork` and close-on-exec need no pipe-specific
  ownership rules.
- **Delivering `SIGPIPE` or a line discipline in the pipe milestone:**
  deferred. Closing the last reader makes writes return `EPIPE` directly;
  `SIGPIPE`, terminal signals, and canonical input belong to the following
  line-discipline and job-control milestones.
- **Implementing pipelines by buffering output in user space or temporary
  files:** rejected. Shell pipelines use kernel pipes with fork + dup2 + exec
  so producer and consumer run concurrently and backpressure comes from the
  same blocking wait-channel mechanism as terminal reads and `SYS_WAIT`.
- **Custom signal handlers in the line-discipline and job-control milestones:**
  still deferred. Signals support only default actions (terminate/stop/continue)
  and ignore; delivering user handler frames and signal masks needs its own
  milestone and acceptance criteria.
- **Polling or scanning for terminal readers instead of a foreground process
  group:** rejected for job control. The line discipline IRQ hook delivers
  Ctrl-C/Ctrl-Z to the terminal's foreground pgrp, so a foreground job that
  never reads the terminal still stops or dies; the shell switches the
  foreground pgrp around foreground and resumed jobs.
- **Delivering Ctrl-C only when a reader retries its syscall:** rejected after
  line discipline milestone. A spinning foreground job never reads, so signals
  and echo would wait forever; canonical processing moved to the IRQ byte hook
  with echo deferred to trap return and signal delivery through task masks.
- **POSIX job-control I/O stops, orphan SIGHUP, and async SIGCHLD:** deferred.
  SIGTTIN/SIGTTOU, terminal-hangup SIGHUP, and asynchronous SIGCHLD
  notifications are out of scope; the shell polls job state at prompts and
  commands, and processes in a background group may still write or read the
  terminal directly.
- **Job specs (`%1`, `%+`, `%-`) and multi-job scheduling policies:** rejected
  for this milestone in favor of the bounded `[n]` integer job table and
  explicit `fg`/`bg` ids; dynamic heaps and PID reuse remain out of scope.
- **Processing canonical editing directly in the IRQ top half:** rejected for
  this milestone. The IRQ handlers stay print-free and only fill the raw ring;
  canonical pumping/echo runs when the blocked reader retries its syscall so
  echo uses the same terminal sink path as user writes without IRQ-context
  console side effects.
- **Putting the line discipline in the shell fixture:** rejected because raw
  descriptors and multiple readers must share one terminal device state;
  keeping canonical buffering and echo in `src/line.nim`/`src/tty.nim` makes
  raw/canonical switching and Ctrl-C signal generation kernel device behavior,
  and lets `/bin/ttyprobe` verify it without going through the shell.
- **Using a polling keyboard loop or USB HID first:** rejected for this
  milestone because Q35 exposes a legacy i8042 PS/2 controller with IRQ1/GSI1
  that exercises the existing IRQ ownership and I/O APIC layers directly; USB
  enumeration would add a controller stack before proving the terminal seam.
- **Retrying `copyToUser` inside the kernel `#PF` hook for COW pages:** rejected
  because `rep movsb` restart state is subtle and the hook already has a
  fail-closed fixup contract. `copyToUser()` instead breaks COW for its
  destination range before the raw copy; non-COW readonly/unmapped faults stay
  on the existing fixup path.
- **Blocking `SYS_WAIT` by returning from the syscall stack:** the trap return
  path switches tasks by replacing the saved frame, not by resuming a C call
  stack. On a not-yet-done child the handler marks the task blocked and rewinds
  `rip` two bytes to the syscall instruction (`int $0x80` or `syscall` are both
  two bytes); the retried syscall completes normally after the parent is woken.
- **Replacing `int 0x80` outright with `SYSCALL`/`SYSRET`:** rejected for this
  milestone. Both entry paths share the normalized `ExceptionFrame`,
  dispatcher, blocking retry, fork/exec, and signal paths; keeping the DPL-3
  gate gives explicit legacy coverage while C fixtures migrate to `syscall`
  and embedded assembly payloads stay on `int 0x80`. Fast-frame return is
  tagged in `errorCode` so the existing `iretq` router remains the fault and
  interrupt return path without adding a second saved-context format.
- **POSIX tar/cpio initramfs format:** rejected for this milestone because a
  custom fixed-record `KATFS1` archive is trivial to validate in freestanding
  Nim without heap, string, or size-alignment assumptions; the archive builder
  is deterministic and the byte format is documented in
  `tools/boot/mkinitramfs.py` and `src/fs.nim`.
- **Demand-loading program bytes or staging whole ELF images in a heap:**
  rejected because there is no kernel heap under `--mm:none`; the shared
  `ImageReader` path reads archive slices directly and streams writable KATFS2
  sectors through the existing fixed `fs2` sector buffer into the new address
  space's frames.
- **Implementing `exec` as spawn-child then exit:** rejected for this milestone
  because `SYS_EXEC` is a process-image replacement with distinct semantics:
  it must return errors without killing the caller, preserve the calling task's
  id/parent/cwd/fd table, and free the old image only after a successful load.
  `fork`/clone plus exec composition is deferred to the next process milestone.
- **Polled serial input in the kernel idle loop:** rejected because a polled
  loop would spin or require a synthetic timer while the shell waits for a
  keypress; COM1 instead uses the I/O APIC GSI 4 route, UART RX interrupt, and
  the same trap-retry blocking pattern as `SYS_WAIT`. The 16550 FIFO trigger is
  set to 1 byte so a single typed character asserts RDA without waiting for a
  14-byte FIFO timeout.
- **Per-process working directory before the shell milestone:** deferred in the
  read-only initramfs milestone (all paths resolved at `/`) and implemented in
  the console shell milestone as a canonical cwd path per task with
  `SYS_CHDIR`/`SYS_GETCWD`.
- **Initial address-space shell as assembly only:** the init/shell fixture is
  freestanding C instead of hand-written assembly so line editing, tokenizing,
  and directory formatting remain readable; it is built with the same
  no-relocation, W^X fixture contract and avoids libc via its own helpers and
  syscall stubs.

- **Flat KATFS2 path table and contiguous extents instead of an inode tree or
  block cache:** rejected/deferred to keep metadata validation, allocation, and
  read/write paths small and provable without a heap; each mutation now
  stages its changed sectors in the fixed redo journal and checkpoints them
  after commit, trading performance for an auditable crash-consistency story.
  A fixed 8-slot write-back cache now sits in front of sector I/O; read-ahead,
  variable sizing, multi-device coherence, and persistent cache metadata remain
  out of scope, and the journal is fixed-size and covers one transaction at a
  time, not concurrent checkpoints or log-structured data.
- **Adding a full inode table for rename/hard-link milestones:** deferred.
  Flat path entries still identify open handles and unlink tombstones, so
  `rename` can rewrite one path or a directory prefix transactionally; hard
  links reuse the existing entry table by making one canonical slot own the
  extent and pointing `KindHardlink` alias slots at it with a persisted link
  count, keeping the fixed 32-slot geometry and single-persist transactions.
  Permissions/ownership/timestamps, directory hard links, and dirfd variants
  remain separate later work. Replacing a non-empty directory, renaming across
  the read-only initramfs overlay, and `rmdir` on an open directory are
  rejected rather than emulated with partial deletes.
- **Lexically normalizing paths before resolving symlinks:** rejected. A path
  such as `/link/../x` must expand `link` before applying `..`, and a relative
  target can move above the original directory; the resolver therefore walks
  components with a fixed work buffer, rewrites the resolved path as it goes,
  and bounds expansions to eight (`ELOOP`). Putting targets in a separate
  metadata field or inode table would duplicate the existing one-sector extent
  storage and its bitmap checks; `O_NOFOLLOW`, `symlinkat/readlinkat` dirfd
  variants, and mount points remain out of scope.
- **Formatting or reusing the boot FAT/PAT disk:** rejected because the 64 MiB
  boot image belongs to Limine and the ESP; a fixed-capacity dedicated
  16 MiB data disk isolates writable state and leaves the 1 MiB hardware-test
  disks selectable by capacity.
- **Writable ramfs first with block persistence later:** rejected in favor of
  putting the overlay directly on `virtio-blk` so unlink lifetime, allocation
  accounting, and persistence are exercised together on a disposable disk.
- **Searching a copy of the edit line or rendering search in a second row:**
  rejected. Reverse and forward search only mutate a directional search view
  and render a derived status from the existing fixed history ring, so cancel
  is just a redraw of the untouched edit line and accept loads the matched
  entry through the existing scalar rebuild path. Regex or case-insensitive
  matching, search wrapping past either history end, tab completion, history
  persistence, and multi-row wrap-aware redraw remain deferred.
- **Passing bracketed-paste payloads through normal key dispatch or adding a
  shell-side enable sequence:** rejected for this milestone. The line
  discipline recognizes `CSI 200~`/`CSI 201~` directly and buffers sanitized
  paste bytes until the closing marker, so pasted newlines/controls cannot
  submit or signal; a single redraw reuses the existing UTF-8 insertion path.
  Advertising `?2004h/l` from `/bin/init`, mouse/clipboard sources, paste undo,
  paste during incremental search, and multi-line/wrap-aware editing remain
  deferred.
- **User-owned `envp` pointer ABI instead of a per-task environment table:**
  rejected for this milestone. The existing three-argument syscall ABI has no
  room for an `envp` pointer without adding a fourth register convention or
  new `execve`-style syscalls, and every process image would have to copy and
  validate user-side pointer arrays. A fixed per-task table keeps environment
  mutation syscall-driven, makes fork/spawn/exec inheritance and isolation
  deterministic, and lets the loader build a standard System V `envp` stack;
  user-memory `environ`, `execve(envp)` replacement, and auxv remain deferred.
  Synthesizing `argv[0]` only when a caller supplies zero arguments preserves
  the existing probe-mode ABI while giving `/bin/init` and bare `run`/`exec`
  commands a conventional name.
- **Lazy `CR0.TS` FPU switching now, or XSAVEOPT/XSAVEC/AVX2/AVX-512 state:**
  deferred. Eager state save/restore of the bounded active image on real
  switches is simple, auditable, and already exercised by preemption tests; a
  fault-on-first-use owner tracker would add `#NM` handler and preemption
  ordering complexity before lazy switching has a measured payoff. XSAVE/AVX
  state components are implemented with a fixed `XCR0 = 0x7` mask and the
  default `qemu64` CPU model keeps the FXSAVE fallback; `just test-xsave`
  overrides QEMU with `-cpu max` to exercise the XSAVE/AVX path. Optional
  compaction/supervisor features, wider state components, and a different
  default CPU baseline remain out of scope; `src/fpu.nim` fails closed on
  missing baseline features or invalid advertised XSAVE setup.
## Interface Contract

Current targets, each backed by the exact commands recorded here.

| Target | Purpose |
| :--- | :--- |
| `just doctor` | Verify the toolchain, firmware, checksums, and Nim recipe. |
| `just build` | Build ELF test fixtures and the read-only initramfs archive, generate C, compile freestanding objects, and link `build/kernel.elf`. |
| `just check-elf` | ELF/segment/section/request/symbol/map inspections (`tools/check/check-elf.sh`). |
| `just test-boot` | Boot the FAT image under QEMU/OVMF and require exactly one `KATANA: BOOT OK\n`. |
| `just test-exceptions` | Build and boot the deliberate-exception test variants, asserting each normalized diagnostic once. |
| `just test-memory` | Build and boot the physical-memory self-test, asserting `KATANA: MEM OK` once. |
| `just test-paging` | Build and boot the paging self-test and expected-`#PF` variants, asserting each diagnostic once. |
| `just test-interrupts` | Build and boot ACPI/APIC interrupt self-test and unhandled-vector variant, asserting each diagnostic once. |
| `just test-time` | Build and boot the TSC/one-shot deadline, tickless-idle, and overrun self-test, asserting `KATANA: TIME OK` once. |
| `just test-irqsafety` | Build and boot the interrupt-guard/audit and telemetry self-test, asserting `KATANA: IRQSAFE OK` once. |
| `just test-tasks` | Build and boot cooperative/preemptive task and SPSC IPC self-test, asserting `KATANA: TASK OK` once. |
| `just test-sched` | Build and boot the scheduler policy self-test for both boot-time policies (round-robin and weighted fair), asserting `KATANA: SCHED OK` once per boot. |
| `just test-hw` | Build and boot the framebuffer, PCIe ECAM, and poll-first virtio-blk self-tests, asserting `KATANA: FB OK`, `KATANA: PCI OK`, and `KATANA: VIRTIO OK` once per variant, and verifying the disposable test disk on the host. |
| `just test-leases` | Build and boot the DMA lease authority model/allocator self-test, asserting `KATANA: LEASE OK` once. |
| `just test-irq` | Build and boot the IRQ ownership/deferred-work self-test and the MSI-X virtio-blk completion self-test, asserting `KATANA: IRQ OK` once per variant, and verifying the interrupt-mode test disk and MSI-X entry diagnostics on the host. |
| `just test-notify` | Build and boot the notification policy/counter model self-test and the live poll/interrupt/hybrid virtio-blk mode tests, asserting `KATANA: NOTIFY OK` once per variant and verifying the mode diagnostics and disposable test disk on the host. |
| `just test-queue` | Build and boot the multi-entry virtqueue model self-test and live multi-inflight/multi-sector/flush/timeout-recovery virtio-blk tests, asserting `KATANA: QUEUE OK` once per variant and verifying the diagnostics and disposable test disk on the host. |
| `just test-console` | Build and boot the VA-allocator/PAT/console model (including bounded ANSI parser state/actions), live write-combining framebuffer console (including cursor, Backspace, clear-line, scroll, ANSI palette/attributes/cursor movement/erase/save-restore/reset pixels), and serial-fallback variants, asserting `KATANA: CONSOLE OK` once per variant. |
| `just test-user` | Build and boot the ring-3 syscall/fault/preemption address-space self-test and the negative stack-canary variant, asserting FPU state policy, four contained faults (no `#NM`), `KATANA: USER OK` or `KATANA: TASK FAIL: stack canary corrupt` once. |
| `just test-fpu` | Build and boot the per-task FXSAVE/FXRSTOR state self-test on the default `qemu64` CPU (FXSAVE fallback), asserting CPUID/CR policy, ring-3 x87/SSE/MXCSR isolation across yields and timer preemption, fork snapshot inheritance/isolation, `SYS_EXEC` reset to the default state checked by `/bin/child`, audit deltas, reaping/frame accounting, stack canaries, TSS reset, and `KATANA: FPU OK` once. |
| `just test-xsave` | Build and boot the XSAVE/AVX per-task state self-test with QEMU `-cpu max`, asserting XSAVE+AVX detection, `CR4.OSXSAVE`/`XCR0=0x7` policy and 832-byte state size, ring-3 YMM/x87/SSE/MXCSR isolation across yields and timer preemption, fork inheritance/isolation, `SYS_EXEC` default reset including `/bin/child` conditional YMM checks, audit deltas, clean frames/tasks/TSS/canaries, and `KATANA: XSAVE OK` once. |
| `just test-fastsyscall` | Build and boot the fast `SYSCALL`/`SYSRET` path self-test, asserting MSR policy/readback (`EFER.SCE`, `STAR`, `LSTAR`, `FMASK`), direct ring-3 syscall dispatch with GPR/RFLAGS preservation and exact fast-entry/sysret counters, legacy `int 0x80` non-regression, blocking `SYS_WAIT` retry, fork child return, `SYS_EXEC` transition, timer preemption, audit/reap/frame accounting, stack canaries, TSS reset, and `KATANA: FASTSYSCALL OK` once. |
| `just test-uaccess` | Build and boot the fault-safe user-copy self-test and the negative kernel-`#PF`-outside-copy variant, asserting `KATANA: UACCESS OK` or the `KATANA: EXC 14` halt once. |
| `just test-elf` | Build and boot the ELF64 loader/process-lifecycle self-test, asserting the malformed corpus rejection, argv stacks, spawn/wait/reap diagnostics, and `KATANA: ELF OK` once. |
| `just test-fs` | Build and boot the read-only initramfs and filesystem syscall self-test, asserting malformed-archive rejection, VFS path/fd diagnostics, ring-3 open/read/close/stat/getdents, path spawn/wait/reap, orphan reaping, and `KATANA: FS OK` once. |
| `just test-shell` | Build and boot the console input/cwd/init self-test, driving `/bin/init` over COM1 with scripted commands, asserting prompts, `ls`/`pwd`/`cd`/`run`/`exec`/`export`/`unset`/`env`/`$VAR` output, cwd inheritance, environment audit counters, clean reap, and `KATANA: SHELL OK` once. |
| `just test-fs2` | Build and boot the KATFS2 writable filesystem self-test twice on the same disposable data disk, asserting v2 superblock/journal-geometry and malformed metadata cases, overlay/model and ring-3 probe diagnostics, entry capacity/ENOSPC, cross-boot persistence, phase summaries, host-side raw image/bitmap/extent/content/journal-clean checks, and `KATANA: FS2 OK` once on the second boot. |
| `just test-journal` | Build and boot the KATFS2 journal/crash-recovery self-test four times on the same disposable disk, asserting normal journal commits and multi-sector file data, before-commit crash leaves old data with zero replays, after-commit crash recovers new data with replay/recovered-sector counts, mid-checkpoint crash replays idempotently, final block/entry accounting and resource cleanup, host `katfs2.py` content/hash/geometry/journal-clean checks, and `KATANA: JOURNAL OK` once on the fourth boot. |
| `just test-cache` | Build and boot the KATFS2 block-cache self-test, asserting model LRU eviction, dirty write-back, explicit flush, failed-flush retry and stats, then real KATFS2 `/cache/file` 900-byte write and repeated cached reads with cache audit counters advancing, clean frames/tasks/descriptors/canaries/TSS, host `katfs2.py` content/hash and block totals, and `KATANA: CACHE OK` once. |
| `just test-namespace` | Build and boot the rename/rmdir namespace self-test twice on the same disposable data disk, asserting file/directory rename, open-handle survival across rename and atomic replacement, directory subtree path rewrites with cwd updates, error errnos, `rmdir` emptiness/busy/root checks, audit counters (`renames`/`rmdirs`), the `/bin/nameprobe` ring-3 syscall probe and EFAULT copies, cross-boot persistence, phase summaries, host-side KATFS2 metadata/content checks, and `KATANA: NAMESPACE OK` once on the second boot. |
| `just test-symlink` | Build and boot the symbolic-link/path-resolution self-test twice on the same disposable data disk, asserting KATFS2 symlink target extents, relative/absolute/intermediate/chained/dangling/loop resolution, expansion-sensitive `..`, bounded expansion `ELOOP`, final follow/no-follow rules for open/stat/mkdir/unlink/rename/rmdir/readlink/lstat, canonical cwd updates, dirent kind 3, target-length and EFAULT errors, the `/bin/linkprobe` ring-3 probe and `symlinks`/`readlinks`/`lstats` audit deltas, two-boot persistence, host KATFS2 `links=`/`--expect-link` validation, and `KATANA: SYMLINK OK` once on the second boot. |
| `just test-hardlink` | Build and boot the hard-link/link-count self-test twice on the same disposable data disk, asserting KATFS2 alias/link-count validation, shared reads/writes/truncation, canonical-unlink-with-alias and last-descriptor free timing, link-count and audit deltas, rename/replace/same-file no-op/directory rewrite/symlink-follow behavior, error errnos including `ENOSPC`, `EFAULT` copies, the `/bin/hardlinkprobe` ring-3 probe, two-boot persistence of both canonical-file and unlinked-canonical aliases, host KATFS2 `--expect-hardlink`/`--expect-link-count` validation, and `KATANA: HARDLINK OK` once on the second boot. |
| `just test-perm` | Build and boot the permissions/ownership/timestamp self-test twice on the same disposable data disk, asserting KATFS2 metadata validation, owner/group/other read/write/search enforcement, root bypass, `chmod`/`chown`/`utime` rules and errors, credential inheritance and syscall rules, timestamp mutation policies, hardlink metadata sharing and symlink-follow behavior, the `/bin/permprobe` ring-3 probe including non-root execute denial/allowance and EFAULT copies, audit deltas, two-boot persistence of exact metadata, host KATFS2 `--expect-mode`/`--expect-owner`/`--expect-atime`/`--expect-mtime` validation, and `KATANA: PERM OK` once on the second boot. |
| `just test-env` | Build and boot the environment/argv[0] self-test, asserting task environment limits/overwrite/order/unset errors, initial `envp` stack projection, synthesized `argv[0]` for zero-argument loads versus verbatim explicit args, ring-3 getenv/setenv/unset/env-entry syscalls including short buffers and EFAULT copies, fork isolation, spawn inheritance, exec preservation, audit deltas, and clean frame/task/descriptor state with `KATANA: ENV OK` once. |
| `just test-exec` | Build and boot the exec/writable-ELF self-test twice on the same disposable data disk, asserting file-backed loader/model and failed-exec error paths, `SYS_EXEC` fd/cwd/argv preservation, `SYS_SPAWN` from writable KATFS2, cross-boot persisted execution, phase summaries, host-side raw image/content hashes, and `KATANA: EXEC OK` once on the second boot. |
| `just test-fork` | Build and boot the fork/COW self-test, asserting frame refcount/release checks, COW clone/break model addresses/flags/refcounts, shared open-file description offsets/unlinked lifetime, ring-3 `SYS_FORK` wait/reap, fork+exec, child faults, nested forks, task-slot exhaustion, audit summary, and `KATANA: FORK OK` once. |
| `just test-fd` | Build and boot the descriptor-table model + `/bin/fdprobe` fixture, then drive the normal shell over COM1/monitor to verify builtin and forked/execed `>` redirection, file contents, terminal/framebuffer absence of redirected bytes, error recovery, and duplicate/dup2/close behavior; asserts `KATANA: FD OK` on the model variant and clean live transcript. |
| `just test-pipe` | Build and boot the pipe/fcntl/O_CLOEXEC model + `/bin/pipeprobe` fixture, then drive the normal shell over COM1 to verify stdin redirection, single- and multi-stage pipelines (builtin and external stages), pipeline-stage output redirection, file contents, error recovery, and clean probe/audit summaries; asserts `KATANA: PIPE OK` on the model variant and exact live transcript. |
| `just test-tty` | Build and boot the line-discipline/termios/signal model + `/bin/ttyprobe` fixture, then drive the normal shell over COM1 to verify canonical echo/Backspace/Ctrl-U/Ctrl-D/Ctrl-C recovery, UTF-8 scalar echo/editing and width-aware erase counts, cursor Left/Right/Home/End/Delete editing with bounded redraw echo, Ctrl-W word erase, Ctrl-K suffix kill, Ctrl-Y all-or-nothing yank, Ctrl-A/B/E/F motion aliases, history Up/Down recall and draft restore, Ctrl-R incremental reverse search and Ctrl-S incremental forward search display/advance/accept/Ctrl-G cancel, bracketed-paste literal capture/sanitization/commit/marker recovery/overflow, escape recovery, foreground Ctrl-C exit status 130, raw-mode data without echo or signal, flag restoration, and clean probe/audit summaries; asserts `KATANA: TTY OK` on the model variant and exact live transcript. |
| `just test-jobs` | Build and boot the sessions/process-group/job-control model + `/bin/jobprobe` fixture (groups/sessions/foreground pgrp/stop-continue waits), then drive the normal shell over COM1 to verify `jobs`, `fg`/`bg`, Ctrl-Z stop/continue, Ctrl-C exit status 130, trailing `&` background jobs, and foreground-group isolation (Ctrl-C at the prompt leaves background jobs running); asserts `KATANA: JOB OK` and exact live transcript. |
| `just test-fullscreen` | Build and boot `/bin/fullprobe` through the normal shell over COM1 with QEMU monitor screendumps; asserts the exact raw escape stream, alternate-screen main/cursor/attribute restoration, scroll-region newline isolation, ICH/DCH/ECH/IL/DL/SU/SD cell results, final marker, and clean shutdown. |
| `just test-query` | Build and boot `/bin/queryprobe` through the normal shell over COM1 with QEMU monitor screendump; asserts exact raw query/mode stream, ring-3 CPR/DSR/DA replies including queued queries, invisible query/mode sequences (blank framebuffer cells), marker glyph, no failure diagnostics, and clean shutdown. |
| `just test-utf8` | Build and boot `/bin/utf8probe` through the normal shell over COM1 with QEMU monitor screendump; asserts the exact raw COM1 UTF-8 byte stream once, ASCII/narrow-fallback/wide-box screenshot pixels, combining non-advance, malformed/truncated replacement recovery, marker glyphs, no failure diagnostics, and clean shutdown. |
| `just test-terminal` | Build and boot the keyboard/terminal self-tests: scan-code/input-ring model, live PS/2 i8042/IRQ/GSI delivery with QEMU monitor `sendkey`, and the normal `/bin/init` framebuffer shell driven by PS/2 keys + COM1 with `screendump` checks for cursor/Backspace/clear, raw serial mirror of `clear`/`termprobe` escape streams, and exact palette/attribute cells for `/bin/termprobe`; asserts `KATANA: KEYBOARD OK` and no failure diagnostics. |
| `just test-all` | Run every `tools/boot/test-*.sh` self-test suite. |
| `just run` | Boot the FAT image under QEMU/OVMF with COM1 on stdio. |
| `just debug` | `just run` plus `-S -gdb tcp:127.0.0.1:1234`. |
