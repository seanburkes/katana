# 17. A Shell at the Edge of the Kernel: Console Input, Init, and Working Directories

At the end of the last milestone Katana could boot, validate an ELF, spawn a
user program by path, and read a read-only initramfs. Then it printed its
self-test result and stopped. That is a very capable test harness, but it is not
yet an operating system you can sit down and talk to. The kernel still had no
idea what to run when nobody had compiled in a test, and it had no way to hear
a keystroke from the person at the other end of the serial line.

This milestone answers one question: **how does a kernel hand control to a
user-space init program and then get out of its way, while keeping the
mechanisms for input, path names, and process lifetime inside the kernel?**
The answer has four parts: an I/O APIC route and UART receiver interrupt feed a
bounded input ring; a blocking `SYS_READ` turns that ring into a user-space
byte stream; a per-task current working directory gives relative paths a
meaning; and a normal-boot path spawns `/bin/init` from the initramfs.

## Boot ends with a program, not a halt

Until this milestone, `kmain` in `src/kernel.nim` ended in `timerIdleLoop()`
after running whichever compile-selected self-test was active. Now, after all
test variants have had their chance to halt, normal boot does four things
(`src/kernel.nim:179`):

1. calls `consoleInputInit()` to wire up COM1 receive;
2. selects the round-robin scheduler with `schedSelectPolicy(spRoundRobin)`;
3. calls `spawnInitProcess("/bin/init", initErr)` to load the shell ELF from the
   initramfs as a child of task 0;
4. enters a loop that reaps orphaned zombies, yields while another task is
   runnable, and otherwise sleeps in `timerIdleWaitOnce()` (`sti; hlt`).

The ELF loader and spawn code are the same code `SYS_SPAWN` already used. In
`src/usermode.nim:351`, `spawnPathForTask()` resolves a path through the task's
working directory, checks that the node is a file, gets its data slice with
`fsNodeData()`, runs `loadElf64Kernel()`, and hands the resulting address space
to `spawnLoadedElf()`. The syscall handler and the kernel boot path differ only
in where the path pointer comes from: a user pointer copied with
`copyStringFromUser()` versus a kernel string literal in
`spawnInitProcess()` (`src/usermode.nim:386`).

The initramfs in the built image is 58,189 bytes with 11 entries:

```text
$ nm -n build/kernel.elf | grep katana_initramfs
ffffffff80038800 R katana_initramfs_start
ffffffff80046b4d R katana_initramfs_end
```

and the shell fixture is a normal freestanding ELF at the same addresses every
fixture uses:

```text
Elf file type is EXEC (Executable file)
Entry point 0x8000000120
  LOAD 0x001000 0x0000008000000000 0x001000 FileSiz 0x001445 R E
  LOAD 0x003000 0x0000008000002000 0x000300 FileSiz 0x000310 R
  LOAD 0x004000 0x0000008000003000 0x000000 FileSiz 0x000040 RW
```

`tools/fixtures/init.c` is freestanding C rather than hand-written assembly.
It has no libc: `sys_write`, `cstrlen`, and the other helpers are local, and
the `int $0x80` wrapper is a three-argument inline assembly stub. The fixture
builder adds `-mcmodel=large` so Clang emits 64-bit absolute references to the
high fixture virtual address `0x0000008000000000`; the linker script
`tools/fixtures/elf.ld` also matches Clang's large-model `.ltext*`,
`.lrodata*`, `.ldata*`, and `.lbss*` section names. The resulting ELF is
checked by the same no-relocation and W^X fixture checks as the assembly
probes.

## Hearing a keypress: MADT, I/O APIC, and COM1

The UART was already initialized for transmission in `src/serial.nim`. To
receive, the kernel needs three separate pieces of hardware to agree:

```text
  host input
      |
      v
  COM1 16550 UART (0x3F8)          I/O APIC (0xFEC00000)        Local APIC
  +---------------------+          +---------------------+     +-----------+
  | FIFO receives byte  | --IRQ4-->| redir entry GSI 4   |---->| vector 0x40|
  | RDA, IER bit 0      |          | vector 0x40, unmasked|    | EOI       |
  +---------------------+          +---------------------+     +-----+-----+
                                                                      |
                                                                      v
                                                             IDT gate 0x40
                                                                      |
                                                                      v
                                                   consoleIrqHandler (top half)
```

The ACPI MADT already told Katana where the local APIC lives. The first MADT
I/O APIC entry (type 1) also carries the I/O APIC's physical address and the
base GSI number it handles; `src/acpi.nim:182` now stores them in `MadtInfo`
as `ioApicPhys` and `ioApicGsiBase`. On QEMU q35 those values are observed as
`physical = 0xFEC00000` and `gsiBase = 0`.

`src/ioapic.nim` maps that page through the existing VA allocator and
uncacheable MMIO mapper, writes the selector register at offset `0x00`, and
accesses the indirect registers through the window at `0x10`. Registration 0
is the ID; register 1 is the version, whose bits 23:16 give the highest
redirection-table index. `ioapicInit()` (`src/ioapic.nim:54`) first masks every
redirection entry. Masking everything before any vector is programmed prevents
spurious interrupts from escaping during setup.

`consoleInputInit()` (`src/consoleinput.nim:110`) then claims a vector with
the existing IRQ ownership layer, adds `irqOwnerConsole`, and routes GSI 4 to
that vector:

```nim
let vector = irqVector(consoleIrqHandle)
if ioapicRouteGsi(ConsoleGsi, vector, madt.bspApicId) != iaOk: ...
serial.enableRxIrq()
```

`ioapicRouteGsi()` (`src/ioapic.nim:87`) writes the high dword with the BSP's
APIC ID in bits 31:24 and the low dword as active-high edge-triggered, masked,
with the allocated vector in bits 7:0. The IRQ layer's mask hook calls
`ioapicSetGsiMasked()` (`src/ioapic.nim:105`), which performs a
read-modify-write of bit 16, so `irqUnmask()` is what finally lets GSI 4 reach
the CPU. In the self-test the allocated vector is `0x40`, and reading the
redirection entry back shows `low = 0x00000040`, `high = 0x00000000` once
unmasked. If the entry is still masked, bit 16 shows up as `0x00010040`.

On the UART side, `serialInit()` changes the FIFO control register from the
old `0xC7` value to `0x07`. The old value selected a 14-byte FIFO trigger
level, which is fine for bulk transfers and terrible for a terminal: a single
typed character would sit in the FIFO waiting for either thirteen more bytes
or a character-timeout interrupt, and QEMU's model made that feel like a lost
keypress. `FCR = 0x07` enables and clears both FIFOs with a 1-byte receiver
trigger. `serial.enableRxIrq()` (`src/serial.nim:50`) sets `IER = 0x01`, which
enables only the received-data-available interrupt; transmit interrupts and
line-status interrupts stay off.

The IDT's external-vector trampoline calls `consoleIrqHandler()`
(`src/consoleinput.nim:88`) with interrupts disabled. A top half must be
bounded and must not print. It counts the interrupt, drains up to 64 bytes
from the UART while `LSR` says data is ready, pushes each byte into a 256-byte
ring, and if anything was pushed wakes tasks blocked on the console wait
channel:

```nim
while drained < ConsoleIsrDrainLimit and serial.rxReady():
  let b = serial.readByteNow()
  if ringPushLocked(b):
    rxByteCountValue = rxByteCountValue + 1'u64
    pushed = true
  inc drained
if pushed:
  let woke = taskWakeChannelFromIrq(addr consoleWaitChannel)
```

The ring has one producer (the ISR) and one consumer (the syscall handler), so
there are no locks in the fast path beyond the IRQ guard that the wake helper
already needs. Push and pop use wrapping `head`/`tail` indices modulo 256;
overflow is dropped and counted rather than overwriting unread bytes.

## Blocking without a waiting room

User code reads stdin with `SYS_READ(fd=0, buf, len)`. The syscall runs inside
the `int $0x80` trap with maskable interrupts disabled. It calls
`consoleInputPeek()` (`src/consoleinput.nim:143`) to copy available bytes into
the kernel bounce buffer *without* consuming them. If bytes are there,
`copyToUser()` runs; only after that copy succeeds does
`consoleInputConsume()` advance the ring head. A faulting user buffer therefore
returns `-EFAULT` without losing typed input.

If the ring is empty, the syscall cannot just spin; no other user task or the
kernel idle loop could run, and the CPU would burn time with interrupts
disabled. Instead `src/usermode.nim:552` does the same trick `SYS_WAIT` already
uses:

```nim
frame.rip = frame.rip - 2'u64   # back up to the int $0x80 instruction
frame.rax = SysRead
consoleInputWaitBlocked()
taskBlockOnChannelInTrap(consoleWaitChannelAddr())
```

`taskBlockOnChannelInTrap()` (`src/tasks.nim:386`) marks the current user task
`tsBlocked` with `waitingOn` set to the console's channel address and asks the
trap-return hook to schedule. The scheduler parks the task's frame and switches
to the boot task, which is sitting in its yield-and-`hlt` idle loop. When the
serial IRQ arrives, `taskWakeChannelFromIrq()` (`src/tasks.nim:403`) walks the
task table, moves blocked tasks on that channel to `tsReady`, and records that
the IRQ's return path must schedule. The CPU returns from the ISR into the
shell, the shell retries the very same `int $0x80` instruction, and this time
the ring is nonempty.

Why does the idle loop look like a three-line loop rather than a single halt?

```nim
while true:
  discard taskReapOrphans()
  taskYield()
  while schedAnyReadyExcept(0'u32):
    taskYield()
  timerIdleWaitOnce()
```

Because the boot task is still a scheduler participant, not a magical "idle
thread". With the default weighted-fair policy, a boot task that has just
spent milliseconds in `hlt` can look like it has used a lot of virtual runtime,
and a ready user task can be skipped on a tie unless the boot task yields
again. Selecting round-robin for interactive boot and checking
`schedAnyReadyExcept()` before sleeping keeps the boot idle loop from ever
sleeping while a user task is runnable. Self-test variants still select their
own scheduler policy before spawning tasks.

## Facing a path: descriptors 0/1/2 and a per-task cwd

Once the shell is alive, it needs something to talk to and a notion of "where"
it is. File descriptors 0, 1, and 2 are now reserved for stdin, stdout, and
stderr of every user task. They are not entries in the archive `openSlots`
table; `FirstFileFd = 3` and `MaxOpenFilesPerTask = 5` in `src/fs.nim:21`.
`fsOpenForTask()` (`src/fs.nim:534`) starts allocating at descriptor 3 and
rejects closing/reading a console descriptor through the archive path as
`-EBADF`. `SYS_WRITE` remains the stdout syscall, writing to COM1.

The working directory is stored as a canonical path, at most 39 bytes, in two
arrays indexed by `TaskId` inside `src/fs.nim`: `cwdPaths` and `cwdLens`. Root
is represented by length zero. `normalizeForTask()` (`src/fs.nim:354`) is the
cwd-aware sibling of the old path normalizer:

- a path whose first byte is `/` is absolute and normalizes from the archive
  root, exactly as before;
- a relative path is prefixed with the task's cwd plus `/`, then goes through
  the same component stack, so `.`, duplicate slashes, and `..` work uniformly.

`fsResolveForTask()` (`src/fs.nim:421`) uses that normalized path for every
path-taking syscall: `SYS_OPEN`, `SYS_STAT`, `SYS_SPAWN`, `SYS_CHDIR`, and
`SYS_GETCWD`. `SYS_CHDIR` (number 11) resolves the target, stats it, rejects a
file with `-ENOTDIR` and a missing component with `-ENOENT`, then copies the
normalized bytes into the caller's cwd. `SYS_GETCWD` (number 12) writes an
absolute path with a leading `/` into a kernel buffer and copies it to the
user buffer with `copyToUser`; too small a buffer is `-EINVAL`.

Children inherit their parent's cwd, not the root. `taskSpawnUser()` in
`src/tasks.nim:285` calls `fsInheritCwdForTask()` before the new task is
runnable, and `taskReap()` (`src/tasks.nim:453`) resets the slot's cwd to
`/` so a reused task slot cannot inherit stale state. That is what lets the
shell do `cd data` and then `run ../bin/cwdprobe`, and lets `cwdprobe` call
`SYS_GETCWD` and open `hello.txt` relative to `/data`.

| Number | Call | Arguments | Result |
| :--- | :--- | :--- | :--- |
| 6 | `SYS_OPEN` | path, flags (0) | file fd 3..7 or errno |
| 7 | `SYS_READ` | fd, buf, len | bytes; fd 0 blocks on COM1 |
| 8 | `SYS_CLOSE` | fd | 0 or `-EBADF` for console fds |
| 5 | `SYS_SPAWN` | path, argv, argc | child pid, path relative to cwd |
| 11 | `SYS_CHDIR` | path | 0 or errno |
| 12 | `SYS_GETCWD` | buf, size | path length excluding NUL |

## Driving it

`just test-shell` builds the kernel with `-d:KatanaShellTest=1`, boots it, and
uses a small Python driver to wait for each prompt before writing the next
command to COM1. Waiting for the prompt makes the transcript deterministic and
also exercises the blocked-reader path at least once: the driver pauses 0.2 s
after the first prompt so the shell is definitely blocked in `SYS_READ` when
the first byte arrives. The kernel-side test (`src/shelltest.nim`) first
exercises the ring model (capacity, overflow, FIFO order, wrap-around) and the
cwd model (relative/absolute paths, `..`, errors, short `getcwd` buffer,
inheritance), then initializes the real console IRQ, spawns `/bin/init`, and
waits for the shell to exit. Observed serial transcript:

```text
KATANA: BOOT OK
katana:/> pwd
/
katana:/> ls
bin
data
katana:/> cd data
katana:/data> pwd
/data
katana:/data> ls
empty
hello.txt
nested
katana:/data> run ../bin/cwdprobe
CWD: /data
CWD: open ok
run: exit status 0
katana:/data> cd ..
katana:/> run bin/child alpha beta
ELF: child argv=alpha,beta
run: exit status 42
katana:/> cd missing
cd: no such file or directory: missing (errno 2)
katana:/> badcmd
sh: unknown command: badcmd
katana:/> ls /data
empty
hello.txt
nested
katana:/> exit
bye
SHELL: model ok
SHELL: summary rxBytes=105 rxIrqs=104 ringOverflows=0 waitBlocks=12 wakeups=12 consumed=105 chdirs=2 spawns=2 waits=2 fsErrors=1
KATANA: SHELL OK
```

The summary is the audit proof. `rxBytes=105` is exactly the number of bytes
the host script sent; `consumed=105` and `ringOverflows=0` show none were lost
or duplicated. `waitBlocks=12 wakeups=12` means every blocked console read was
woken by the serial IRQ (the exact block count depends on timing, so the test
requires only that both counters are equal and nonzero). `chdirs=2`,
`spawns=2`, `waits=2`, and `fsErrors=1` match the transcript: two successful
`cd`s, `cwdprobe` and `child` spawned and waited, and one `cd missing` error.
The self-test also asserts the task table is back to one entry, frames and
descriptors are at baseline, stack canaries are intact, and TSS `rsp0` is
cleared after the shell is reaped.

Reproduce the checks with:

```sh
just check
just test-shell
just test-fs
just test-all
```

Observed:

```text
$ just test-shell
  ok    positive: init spawn, console IRQ input, cwd, shell transcript, audit summary (build/serial-shell-1.bin)
shell: all variants passed

$ just check
smoke: KATANA: BOOT OK (once) from build/serial-smoke.bin in 6288 ms
check: build 5179 ms, elf 300 ms, boot 6295 ms, total 11774 ms
```

## What was verified and what was not

Verified under QEMU/OVMF:

- Normal boot prints `KATANA: BOOT OK` once, spawns `/bin/init` from the
  initramfs, and blocks in the idle loop at a `katana:/> ` prompt.
- MADT captures I/O APIC `0xFEC00000` with GSI base 0; GSI 4 is routed to
  vector `0x40`, initially masked, then unmasked through the IRQ layer's mask
  hook. Observed redirection entry readback after unmask is
  `low=0x00000040`, `high=0x00000000`.
- COM1 receive uses `IER=0x01` and a 1-byte FIFO trigger; the top half drains
  bytes into the 256-byte ring and wakes blocked readers. The ring also passes
  direct full/overflow/wrap model checks.
- fd 0 reads block until serial input arrives; the peek/consume split leaves
  bytes unread until the user copy succeeds (model-tested by peeking without
  consuming, then consuming exactly the copied count); fds 3..7 are archive
  files and fds 1/2 are not readable.
- Per-task cwd state handles relative paths, absolute paths, `.`, `..`
  clamping, `ENOTDIR`/`ENOENT` errors, inheritance across spawn, reset on reap,
  and `SYS_CHDIR`/`SYS_GETCWD`.
- The initramfs shell supports prompt display, echo/backspace, `pwd`, `ls`,
  `cd`, `run`, `echo`, `help`, and `exit`; the scripted transcript and audit
  summary above are asserted by `test-shell`; all existing self-tests remain
  green under `just test-all`.

Not implemented or verified:

- A faulting user buffer on a blocking console `SYS_READ` was not separately
  exercised at boot; the peek/consume ordering is only model-tested.
- Writable filesystems (`mkdir`, `cp`, `rm`, `SYS_SEEK`), block-device-backed
  storage, and permissions/ownership/timestamps.
- `fork`/`exec`, `SYSCALL`/`SYSRET`, signals, job control, pipes/redirection,
  line editing beyond backspace, or a shell scripting language.
- Framebuffer output for the shell (COM1 is the terminal in this milestone;
  the 8x16 bitmap console remains covered by `just test-console`).
- FPU/XSAVE state, SMP-safe task/descriptor/cwd locking, or a user-mode reboot
  path after init exits (the boot idle loop simply keeps sleeping and reaping).

## Summary

1. `src/acpi.nim` captures the first I/O APIC from MADT; `src/ioapic.nim` maps
   its MMIO window, masks all entries at boot, and routes GSI 4 to an
   IRQ-allocated vector.
2. `src/serial.nim` enables the COM1 receive interrupt with a 1-byte FIFO
   trigger; `src/consoleinput.nim` drains it in a bounded top half into a
   256-byte ring and wakes tasks blocked on the console channel.
3. `src/usermode.nim` reserves fds 0/1/2 for console, makes fd 0 a blocking
   `SYS_READ` using the trap-rewind retry pattern, adds `SYS_CHDIR`/`SYS_GETCWD`,
   and factors path-based ELF spawning into `spawnPathForTask()`.
4. `src/fs.nim` stores and resolves per-task cwd paths, with inheritance on
   spawn and reset on reap; archive file descriptors now start at 3.
5. `src/kernel.nim` spawns `/bin/init` on normal boot and runs a
   yield/reap/`hlt` idle loop; `tools/fixtures/init.c` supplies a freestanding
   interactive shell, and `src/shelltest.nim` plus `tools/boot/test-shell.sh`
   prove the whole path end to end.

## Things to try

- Start the shell, then press three keys while the shell is blocked, before any
  newline. The top half should coalesce them into one ring fill and one wakeup.
  What does `rxIrqs` versus `rxBytes` tell you about how the host and QEMU
  scheduled the bytes?
- Change `FCR` in `src/serial.nim` back to `0xC7` and send a single character.
  How long does the shell wait before the character appears, and why?
- Comment out the `while schedAnyReadyExcept(0'u32): taskYield()` loop in
  `src/kernel.nim` and send commands as fast as the driver will go. Which
  command gets stuck, and where is the boot task parked?
- Run `cd data`, then `run ../bin/cwdprobe`; then run `/bin/cwdprobe` from `/`
  and observe the error. Which syscall returns `-ENOENT`, and which path got
  normalized?
- Make `SYS_GETCWD` return the path without the leading `/`. Which shell prompt
  changes, and which test assertion catches it?
