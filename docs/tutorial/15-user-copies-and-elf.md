# 15. Touching User Memory Safely and Turning ELF Files into Processes

Suppose a ring-3 program hands the kernel a pointer. It might be a good pointer
to its own buffer. It might be zero, a kernel address, the last byte before the
user arena ends, a read-only code page, or a page that simply is not mapped.
From the kernel's point of view there is no difference: it is just a number in a
register. The previous milestone built a privilege boundary and a syscall gate,
but the first `SYS_WRITE` implementation still walked the page tables once, then
cast the user virtual address to a kernel pointer and read it directly. That
worked for the test probe and was wrong as a general rule.

Two questions drive this milestone. First: how does the kernel read or write
user memory when the access itself can fault, without turning a bad pointer into
a kernel panic? Second: how does the kernel go from a statically linked ELF file
to a running process with `argv`, an exit status, and a parent that can wait for
it?

The answers are separate but connected. Every pointer passed to `SYS_SPAWN` or
`SYS_WAIT` is hostile until proven otherwise, and a real program cannot be
loaded by copying a fixed blob into three fixed pages anymore.

## A pointer is not a promise

On x86-64, a CPL-0 load or store normally does not check the U/S bit the way a
ring-3 access would: the kernel can read supervisor pages. It still checks
presence and protection. A kernel read of an unmapped user virtual address
raises `#PF`; a kernel write to a read-only user page raises `#PF`; a bad range
or a non-canonical address can raise `#GP` or produce a value the kernel should
never have looked at. In Katana, a kernel-origin exception printed
`KATANA: EXC` and halted. That is the right behavior for a kernel bug, and the
wrong behavior for a user-supplied pointer.

The obvious-looking fix is to walk the page tables first, confirm every page is
present and writable, and then copy. That helps, but it is not the whole story.
The walk duplicates hardware permission logic, and future features such as
demand paging, copy-on-write, or another CPU changing a page table would make
the walk stale between validation and use. Katana instead keeps the walk out of
the copy fast path and treats a real hardware fault as the authoritative answer.

There are two invariants that make that safe on this single-CPU kernel:

- The copy range must lie wholly inside the user arena
  (`0x0000008000000000..0x000000FFFFFFFFFF`). Supervisor addresses and wrapping
  ranges are rejected before any instruction touches them.
- The user arena is for user mappings only. `src/paging.nim` now makes the
  kernel `mapPage` and `remapPage` paths return `pgUserAddressRange` for that
  range, while `mapAddressSpacePage` requires `user: true` and sets U/S at every
  level. There can be no supervisor-only page hiding inside a user address
  space for CPL 0 to read where ring 3 could not. (There is no SMAP on the
  `qemu64` CPU model, so U/S would not stop a CPL-0 access anyway; the paging
  invariant is the defense. Enabling SMAP later would add `stac`/`clac` around
  the copy.)

The copy also has to pin the address space. A timer interrupt arriving halfway
through a copy could switch CR3 to another task, and the second half of the copy
would read from the wrong page tables. `copyFromUser` and `copyToUser` wrap the
copy in `irqLock()` (`src/uaccess.nim:79` and `:96`), which clears IF and
restores the caller's flag state on return. Inside a syscall the gate already
entered with IF clear, but kernel self-tests and future callers may call the
helpers with interrupts enabled.

## The fixup return

Here is the core trick, in `src/boot/uaccess.S`:

```text
katana_copy_user_mem(dst, src, len):
    active = 1
    fixup  = &.Lfixup
    rep movsb
    active = 0
    fixup  = 0
    return 0
.Lfixup:
    active = 0
    fixup  = 0
    return 1
```

If `rep movsb` takes a page fault, the CPU pushes a trap frame on the kernel
stack and enters vector 14. The ISR saves the general-purpose registers and
calls `katanaExceptionDispatch` (`src/exceptions.nim:425`). For a kernel-origin
exception the dispatcher now asks a registered kernel fault hook before printing
`KATANA: EXC` (`src/exceptions.nim:476`). `uaccess.nim`'s hook looks at vector
14 and the `katana_uaccess_active` flag. If both are set, it rewrites the saved
instruction pointer to the recorded `.Lfixup` address, puts `1` in the saved
`rax`, and reports that the fault was handled.

Why does returning to `.Lfixup` work without unwinding anything? The assembly
copy routine has no prologue that pushes registers or adjusts `rsp`. At the
moment of the fault, `rsp` points directly at the return address of the call to
`katana_copy_user_mem`. A ring-0 interrupt frame sits below that on the stack
and `iretq` pops it off; when execution resumes at `.Lfixup`, `rsp` is exactly
where it was at the fault and a plain `ret` returns to the Nim wrapper. The
wrapper sees `1` and returns `uaFault`. Callee-saved registers were never
modified by the assembly routine; caller-saved registers are allowed to be
clobbered.

```text
kernel stack before fault          after hook rewrites the frame
+----------------------+           +----------------------+
| saved r15..rax       |           | saved r15..rax       |  rax = 1
| vector=14, err=0     |           | vector=14, err=0     |
| rip = inside rep     |  ---->    | rip = .Lfixup        |
| cs, rflags           |           | cs, rflags           |
+----------------------+           +----------------------+
| return addr to Nim   |           | return addr to Nim   |
+----------------------+           +----------------------+
```

A fault outside an active copy leaves the flag clear, so the hook returns false
and the original fail-closed path still prints `KATANA: EXC`. The negative
`test-uaccess` variant proves that with a deliberate kernel `#PF` at
`0xdead0000`:

```text
KATANA: EXC 14 0x0000000000000000 cr2=0x00000000dead0000
```

One flag and one fixup address are enough because Katana is single-CPU and
interrupts are masked across the copy. This is not reentrant across cores; an
SMP design would make the fixup state per-CPU or put it in an exception table
keyed by instruction pointer.

A failed copy is not atomic. `copyToUser` may have written earlier bytes before
the fault, and `copyFromUser` may have partially filled the kernel destination.
Callers must not use a failed `copyFromUser` result as data. `SYS_WRITE`
(`src/usermode.nim:291`) therefore copies up to 4 KiB into a kernel
`writeBounce` buffer first and emits serial bytes only after `copyFromUser`
returns `uaOk`. The test payload writes 8 bytes from a mapped stack page and asks
for 16, crossing into the unmapped page above the stack; even though the first 8
bytes (`PARTIAL\n`) were copied into the bounce buffer, nothing is emitted and
the syscall returns `-EFAULT`. The payload then prints its survivor message from
its code page and exits zero.

`copyStringFromUser` loops byte-wise through `copyFromUser`, requiring the NUL
terminator to fit in the caller's capacity. It exists so `SYS_SPAWN` can turn
user pointers into bounded kernel-owned strings before parsing an ELF image.

## An ELF file is a recipe, not a memory image

ELF64 is not magic. An `Elf64_Ehdr` at offset 0 is 64 bytes: four identification
bytes, a class byte (`2` for 64-bit), a little-endian data byte (`1`), type
`ET_EXEC` (2), machine `EM_X86_64` (62), an entry virtual address, the program
header table offset/count/size, and header size fields. The program header table
is an array of 56-byte `Elf64_Phdr` entries. The only entries that map memory
are `PT_LOAD`; each gives a file offset, virtual address, file size, memory size,
and permission flags `PF_R`/`PF_W`/`PF_X`. The loader does not execute the file;
it builds the address space that the file describes.

`src/elf.nim` validates the whole recipe before allocating anything:

- Header magic, 64-bit class, little-endian data, version, `ET_EXEC`,
  `EM_X86_64`, header sizes, and a non-empty program header table bounded by the
  image length.
- Each `PT_LOAD`: `memsz > 0`, `filesz <= memsz`, file range within the image,
  virtual range inside the user arena, `vaddr mod 4096 == offset mod 4096`,
  no W+X, no page overlap with another segment or the stack window.
- The entry point must lie inside an executable segment's file-backed bytes.
  `PT_INTERP`, `PT_DYNAMIC`, and `PT_TLS` are rejected rather than ignored;
  other non-`PT_LOAD` entries such as `PT_GNU_STACK` are skipped.

Only after those checks does it call `createAddressSpace`. Each page of each
segment gets a fresh owned frame from the physical allocator, is zeroed, has its
file-backed bytes copied in, and is mapped with permissions derived from the
flags: `PF_W` sets writable, absence of `PF_X` sets NX, and every leaf gets the
user bit through `mapAddressSpacePage`. The zero fill handles `.bss` and any
partial tail page automatically. `src/elf.nim` uses an `ImageReader` callback so
the same parser can read from a kernel fixture pointer
(`loadElf64Kernel`) or from a user pointer through `copyFromUser`
(`loadElf64User`, `src/elf.nim:435` and `:442`). No staging buffer for the whole
ELF is needed, which matters because `--mm:none` gives the kernel no heap.

The host-built child fixture shows the shape the loader expects:

```text
$ readelf -lW build/elf-fixtures/child.elf
  LOAD 0x001000 0x0000008000000000 ... FileSiz 0x0b8 MemSiz 0x0b8 R E
  LOAD 0x002000 0x0000008000001000 ... FileSiz 0x02b MemSiz 0x02b R
  LOAD 0x003000 0x0000008000002000 ... FileSiz 0x008 MemSiz 0x018 RW
  GNU_STACK ...
```

So after loading:

```text
0x0000008000000000  RX   .text (0x0b8 bytes)
0x0000008000001000  R    .rodata (0x02b bytes)
0x0000008000002000  RW   .data (8 bytes) + zeroed .bss (16 bytes total)
...
0x00000080000FC000  RW   stack page 0
0x00000080000FD000  RW   stack page 1
0x00000080000FE000  RW   stack page 2
0x00000080000FF000  RW   stack page 3
0x0000008000100000        first unmapped address above the stack
```

The loader's failure path tears the new address space down. The malformed
self-test mutates a copy of the child fixture twenty ways (bad magic/class/data/
version/type/machine/header sizes, `phnum=0`, out-of-bounds `phoff`, truncated
header, W+X, `filesz > memsz`, kernel `vaddr`, misaligned congruence,
`PT_INTERP`, overlapping segments, no loadable segments, bad entry, and a
partially mapped user image that faults during a segment copy) and checks that
every rejection leaves the free-frame count unchanged.

## Building the initial stack

A process does not begin with a C `main(argv, argc)` call frame. It begins at
the ELF entry point with raw registers and a stack the kernel prepared. For this
milestone Katana uses a System V-style layout with no `envp` or auxv:

```text
higher addresses
  0x8000100000  top (unmapped)
                "gamma\0"
                "child\0"
                padding to 16-byte alignment
  initialRsp -> [argc = 2]         8 bytes
                [argv[0] pointer] 8 bytes
                [argv[1] pointer] 8 bytes
                [NULL]            8 bytes
lower addresses  ...rest of stack...
```

`src/elf.nim:380` walks a cursor down from `UserElfStackTop`
(`0x8000100000`), placing each argument string plus its NUL byte, then reserves
`(1 + argc + 1) * 8` bytes for the header and aligns the resulting pointer down
to 16 bytes (`(cursor - headerSize) and not 0xF`). The header words and pointers
are written into the newly allocated stack frames through the HHDM mapping; the
new address space is not active yet, so the loader uses
`lookupAddressSpacePage` to find each stack frame's physical address and writes
through `physToVirt`. `taskSpawnUser` now takes an explicit initial `rsp`
instead of assuming the top of one page, and `initUserTaskFrame` places that
value in the `rsp` slot of the iret tail.

Both fixtures read the layout directly in assembly. The child checks that
`24(%rsp)` is NULL and `argc == 2`, verifies its `.data` word and zeroed `.bss`,
then prints its two argument pointers. The parent does the same for `argc == 3`,
then finds its embedded child ELF in its read-only data segment and passes that
user pointer to `SYS_SPAWN`.

## Processes that can be waited for

A task ID is now a process ID. `Task` in `src/tasks.nim` gained `parentId`,
`exitStatus`, and `waitingChild`. The lifecycle has one important rule: when a
user task finishes, its address space is destroyed after the scheduler switches
away, but its task metadata stays in `tsDone` until someone reaps it. The slot
allocator (`slotReusable`, `src/tasks.nim:216`) reuses free slots and finished
kernel tasks as before, but never a finished user task. `SYS_EXIT` records the
full 64-bit status from `rdi`; a user fault records
`0x8000000000000000 | vector`. `taskReap` copies the status out and resets the
slot to `tsFree`. The parent fixture's child exits 42 and the kernel test reads
the parent's exit status 7; a faulting fixture exits with
`0x800000000000000E` (`vector=14` tagged with the high bit).

`SYS_WAIT` is the interesting part because it must actually block. The syscall
handler runs inside a trap, and the scheduler switches tasks by replacing the
saved `ExceptionFrame`, not by returning into a suspended C call stack. So the
handler cannot simply call a blocking function and expect to resume inside it.
Instead, when the child is not `tsDone` yet, the handler:

1. subtracts 2 from the saved `rip` (the length of `int $0x80`, bytes `cd 80`)
   so the resumed user instruction is the syscall itself;
2. sets `state = tsBlocked` and `waitingChild = child` through
   `taskBlockOnChild` (`src/tasks.nim:359`);
3. sets `trapSchedulePending`.

On trap return the scheduler saves that frame and switches to another task. When
the child terminates, `taskTerminateCurrentInTrap` (`src/tasks.nim:378`) wakes
any task blocked on that child through `schedPolicyOnWake`. When the parent is
later scheduled again, `iretq` returns it to user mode at the `int $0x80`
instruction. It re-enters the kernel, this time the child is `tsDone`, the
handler copies the status to user memory with `copyToUser`, calls `taskReap`,
and writes the child pid into `frame.rax`. If the user status pointer is bad,
`copyToUser` fails with `-EFAULT` before the reap, so the zombie stays waitable.
That is exactly what the parent fixture tests: its first wait passes an unmapped
status pointer and receives `-14`; its second wait passes a valid stack pointer
and receives status 42.

If a parent exits while children are still alive, those children are reparented
to task 0 (the boot kernel task). There is no user init process yet and no
automatic orphan reaper; a future process-table milestone owns that policy.
`SYS_SPAWN` is deliberately a temporary syscall: it takes an ELF image pointer in
the caller's address space plus `argv`, copies the image through
`copyFromUser`, builds the child, and returns its pid. Once a filesystem exists,
path-based spawn replaces it; the loader underneath does not change.

The `SYS_SPAWN` error path shares the same safety story. The parent fixture first
calls `SYS_SPAWN` with an unmapped image pointer at `0x8000100000`; the loader's
first header read faults inside `copyFromUser`, recovers, returns
`elfImageFault`, and the syscall returns `-EFAULT` without killing either task.
A `SYS_WAIT` on pid 999 returns `-ECHILD`.

## Running it

```sh
just build
just check-elf
just test-uaccess
just test-elf
just check && just test-all
```

`just build` now runs `tools/boot/build-elf-fixtures.sh` first: the three
assembly fixtures (`child.S`, `parent.S`, `fault.S`) are compiled and linked by
the pinned clang/lld into fixed user VAs and embedded in the kernel's read-only
data. `test-uaccess` builds and boots two variants: the positive copy test and a
negative variant where an ordinary kernel `#PF` still halts.

Observed output:

```text
  ok    positive: cross-page copies, recovered #PF, rejected ranges, bad-write bounce (build/serial-uaccess-1.bin)
  ok    negative: kernel #PF outside active copy remains fail-closed (build/serial-uaccess-2.bin)
uaccess: all variants passed
```

The positive serial line is:

```text
UACCESS: from=16 to=3 faults=6 recovered=6 rejected=6 badwrites=1
```

Those six recovered faults include four direct unmapped/read-only faults, one
during `copyStringFromUser`, and one during the bad `SYS_WRITE` bounce copy.
`test-elf` produces:

```text
  ok    positive: malformed rejection, argv stacks, spawn/wait/reap, fault status (build/serial-elf-1.bin)
elf: all variants passed
```

with this observed serial stream from the fixture run:

```text
ELF: malformed cases=20
ELF: child argv=child,gamma
USER: FAULT vec=14 rip=0x000000800000000a cr2=0x0000008000100000
ELF: parent bad-root spawn ok
ELF: parent nonchild wait ok
ELF: parent argv=alpha,beta
ELF: child argv=child,gamma
ELF: parent bad waitptr ok
ELF: parent reaped child status=42
ELF: summary spawns=1 spawnfaults=1 waits=1 waitblocks=1 reaps=1 errors=2 badcopies=2
KATANA: ELF OK
```

`just check-elf` still rejects undefined symbols, TLS, relocations, W+X
segments, and FP/SIMD operands in kernel code. The fixture ELF binaries are data
in `.rodata`, not kernel executable code. All pre-existing suites stay green;
`test-user` was updated to reap its user tasks because user tasks are zombies
until reaped now.

## What was verified and what was not

Verified under QEMU/OVMF:

- `copyFromUser`/`copyToUser` handle valid cross-page copies, read-only pages,
  unmapped pages, supervisor/non-canonical/wrapping ranges, zero-length calls,
  and string copying.
- A real kernel `#PF` during an active copy recovers to `uaFault` and increments
  the recovered-fault counter; a kernel `#PF` outside a copy still prints
  `KATANA: EXC` and halts.
- `SYS_WRITE` with a buffer that crosses from a mapped page into an unmapped page
  returns `-EFAULT`, emits no partial serial output, and the ring-3 task keeps
  running.
- The ELF loader validates and rejects twenty malformed images with zero leaked
  frames, including a user-pointer image whose second page is unmapped during
  segment copy.
- Real clang/lld-linked ELF64 files load, receive `argc`/`argv` on a 16-byte
  aligned stack, spawn an embedded child, block in `SYS_WAIT`, observe status 42,
  reap the child, and exit with status 7; a faulting ELF child exits with the
  tagged vector status.
- Frame counts return to baseline, task slots return to `tsFree`, CR3 returns to
  the kernel root, stack canaries remain intact, and `TSS.rsp0` clears for the
  boot task.

Not implemented or verified:

- Filesystem-backed loading, path spawn, envp/auxv, dynamic linking, PIE/ASLR,
  relocations, demand paging, `fork`/COW, `exec`, threads, signals, or user init
  / orphan reaping beyond task-0 reparenting.
- `SYSCALL`/`SYSRET`, XSAVE/FPU state, PCID/TLB shootdown, or SMP-safe uaccess.
  The fixup state is one global because the kernel is currently single-CPU and
  masks interrupts across copies.
- `SYS_WAIT` rewinds RIP by two bytes assuming the syscall instruction is
  exactly `int $0x80`; changing the syscall ABI would need a different
  continuation mechanism.

## Summary

1. `src/uaccess.nim` and `src/boot/uaccess.S` give the kernel fault-safe
   `copyFromUser`, `copyToUser`, and `copyStringFromUser` routines: range-check
   the user arena, mask interrupts to pin CR3, run `rep movsb`, and let
   `src/exceptions.nim`'s kernel fault hook redirect `#PF` to a fixup return.
2. `src/elf.nim` validates ELF64 `ET_EXEC` images completely before allocating,
   maps fresh W^X user frames per `PT_LOAD` with BSS zeroing, and builds a
   16-byte-aligned `[argc][argv...][NULL]` initial stack.
3. `src/tasks.nim` and `src/usermode.nim` add process IDs, zombie/reap semantics,
   `SYS_EXIT(status)`, blocking `SYS_WAIT(pid, statusPtr)`, temporary
   buffer-based `SYS_SPAWN(image, argv)`, and fault-tagged exit statuses.
4. `tools/boot/test-uaccess.sh` and `tools/boot/test-elf.sh` prove the paths
   under QEMU, including malformed ELF rejection, bad user pointers, partial
   copy suppression, argv delivery, and wait/reap cleanup.

## Things to try

- Change `SYS_WRITE` to call `copyToUser` or bypass the bounce buffer and write
  directly from the user pointer. Run the bad-write test: does `PARTIAL\n`
  escape before the fault, and which audit counter changes?
- Remove the `va >= UserAddressSpaceBase` check from `copyFromUser` and ask it to
  read a kernel address. The hardware may not fault because CPL 0 ignores U/S;
  what keeps this from being a kernel-memory disclosure in Katana's current page
  tables, and what would change if a supervisor mapping existed in PML4 index 1?
- Point the child fixture's `p_vaddr` at a kernel address or set both `PF_W` and
  `PF_X`. Which loader error fires before any frame is allocated?
- Make `SYS_WAIT` return to user mode without rewinding RIP. What instruction
  does the parent execute instead, and how does the result change?
- Spawn a parent ELF with a large argument string just under `MaxElfArgLen`.
  Where on the stack does it land, and how does `initialRsp` shift when the
  header plus strings no longer fill a 16-byte boundary?
