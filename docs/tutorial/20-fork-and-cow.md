# 20. One Process Becomes Two: `fork` and Copy-on-Write Address Spaces

Up to milestone 19, a process could be *created* (`SYS_SPAWN`) and *replaced*
(`SYS_EXEC`), but it could never be *duplicated*. That left a gap at the center
of the Unix process model. A shell wants to run a pipeline by creating a
process that is a copy of itself, redirecting that copy's descriptors, and then
replacing only the copy with `/bin/ls`. It does not want to load a fresh image
from scratch and hope it inherits the right cwd and open files.

Here is the crux: what does it mean for two processes to have the same virtual
memory? If both processes resume at the same instruction with the same stack
pointer and the same address space, then every data page is logically theirs.
Yet a later write by one must not be visible to the other. Copying every page
up front is the obvious answer, and it is also the wrong one: most pages are
never written after a fork, and copying them hides the ownership bug you
actually need to solve. Katana instead shares the physical pages read-only and
only copies a page when someone writes to it.

## Frames need owners, not just users

Before this milestone, a physical frame had exactly one owner. The allocator in
`src/memory.nim` tracked two bits per frame (`managedBitmap`, `usedBitmap`), so
`freeFrame()` could simply clear the used bit. Once a parent and child share a
leaf frame, nothing is simple anymore: destroying one address space during
`exec` or task teardown must not free a frame that the other address space still
maps.

The fix is a per-frame reference count in `src/memory.nim:399-467`:

```text
frameRefs: array[MaxFrames, uint16]

allocFrame()    -> refs = 1
retainFrame(f)  -> refs += 1   (reject overflow at high(uint16))
releaseFrame(f) -> refs -= 1   (last release returns frame to the free pool)
freeFrame(f)    -> requires refs == 1; shared frames must use releaseFrame()
```

Two details matter. First, `freeFrame()` refuses any frame whose count is not
exactly 1. That turns “oops, I freed a shared leaf” into an immediate failure in
the model tests instead of a random later corruption. Second, a DMA-leased
frame is still rejected by both `releaseFrame()` and `freeFrame()`; device
ownership is a separate authority and does not get lost in the refcount work.

Page-table pages themselves are never shared. Only leaf user frames are. So
`destroyAddressSpace()` in `src/paging.nim:595` frees the private page-table
tree with `freeFrame()` but calls `releaseFrame()` for each leaf.

## Cloning the page-table tree

`createAddressSpace()` already knew how to make a fresh PML4 that copies the
kernel entries and owns only user PML4 index 1. `cloneAddressSpace()` in
`src/paging.nim:677` builds on that. It copies the user subtree in two passes:

1. **Clone structure and retain leaves** (`cloneUserTable`, `src/paging.nim:622`).
   Each present intermediate entry gets a fresh zeroed page-table frame; each
   present leaf calls `retainFrame(childPhys)` and is copied into the child
   table. If any allocation fails partway through, the partial child is
   destroyed, releasing only the references it took, and the parent has not
   been modified yet.
2. **Mark writable leaves COW** (`markCowTable`, `src/paging.nim:648`). Only
   after the clone cannot fail, walk both trees. Every leaf that was writable
   gets `FlagWritable` cleared and software bit 9 (`FlagCow`, defined at
   `src/paging.nim:27`) set in *both* parent and child. Read-only code leaves
   are left alone: they stay shared and executable, without a COW marker.

The diagram for one data page and one code page looks like this:

```text
parent PML4/root @0x177000             child PML4/root @0x17e000
        |  user PML4 index 1                   |  user PML4 index 1
        v                                      v
   private PDPT/PD/PT                     private PDPT/PD/PT
        |                                      |
        +-----------> phys 0x179000 <----------+
                      data page, refs = 2
                      PTE: Present|User|NX|COW   (both spaces)

        +-----------> phys code frame <---------+
                      code page, refs = 2
                      PTE: Present|User|NX      (no COW; read-only exec)
```

The active parent's TLB may still hold a writable translation for a page whose
PTE just lost `FlagWritable`. `markCowTable()` therefore calls `invlpg()` for
every changed parent page when the source address space is the one in CR3. The
child is not active yet, so its translations need no flush.

## Writing to a shared page

A ring-3 write to a COW page raises vector 14 (`#PF`) with an error code whose
low three bits are Present + Write + User (`0b111`). `userFaultHook()` in
`src/usermode.nim:966` asks `tryBreakCowFault()` (`src/paging.nim:766`) whether
this is a COW write. That checks the error code, `CR2` in the user arena, the
active root, and finally the PTE itself: present, user, *not* writable, and
carrying `FlagCow`.

`breakCowPage()` (`src/paging.nim:718`) then does the actual copy:

1. allocate and zero a fresh frame;
2. copy 4 KiB through the HHDM from the old physical frame to the new one;
3. install the new physical address with the old flags minus `FlagCow` plus
   `FlagWritable`, preserving NX and cache bits and the User bit;
4. `invlpg()` the virtual page in the active address space;
5. `releaseFrame()` the old physical frame.

If allocation or copy setup fails, the PTE is untouched and the faulting task
is terminated; no other process is affected. A write to a probe's read-only
code page has no `FlagCow` bit, so it is still a fatal user fault. That
distinction is why a software PTE bit matters: present + not-writable alone
cannot tell an original code page from a COW data page.

There is one kernel-side twist. Syscalls such as `SYS_READ`, `SYS_GETCWD`, and
`SYS_WAIT` write results into user memory through `copyToUser()`. A process that
just forked has a COW stack, so writing the return value can target a read-only
PTE from ring 0. Rather than relying on retrying a faulting `rep movsb`,
`copyToUser()` in `src/uaccess.nim:96` calls `prepareUserWriteRange()` before
the copy. It walks the destination pages and breaks any COW mappings; read-only
non-COW or unmapped pages are left for the existing `uaFault` fixup path.

## Making a task from a trap frame

`SYS_FORK = 18` (`src/usermode.nim:948`) enters `taskForkCurrent()` in
`src/tasks.nim:356`. This function is called inside the syscall trap, so the
parent's saved registers and user return state are sitting in `ExceptionFrame`
on the parent's kernel stack. The child gets a static 16 KiB kernel stack of its
own and a copy of that frame near the top (`initForkUserTaskFrame`,
`src/tasks.nim:207`):

```text
child kernel stack top  (TSS.rsp0 on switch to child)
    |  copied user ss        \
    |  copied user rsp        > 16-byte iretq tail
    |  rflags / cs / rip     /
    |  vector / errorCode     (normalized frame; zeroed)
    |  r15 .. rax             (GPRs copied; child rax = 0)
    v
  ... child kernel stack grows downward ...
```

The child's user stack pointer, code pointer, and stack contents are the same
virtual addresses as the parent's because the address space is cloned COW. The
child returns from `int 0x80` with `rax = 0`; the parent's live frame is then
updated by the syscall handler to return the new task id. The child's
`parentId`, inherited scheduler weight, and inherited cwd are installed before
the slot becomes `tsReady`, so the scheduler never sees a half-built task.

## Descriptors, offsets, and unlinked files

Fork also has to decide what “same open file” means. Unix says the child gets
new descriptor slots pointing to the *same open-file description*: a shared
offset and shared file lifetime. Katana's old model stored `node`, `offset`,
and `access` directly in each task's slot, which would give a child an
independent offset by accident.

`src/fs.nim:96` now separates the two levels:

```text
parent fd table                          descriptions[] (30 max)
  fd 3 -> desc 0  \                           desc 0
  fd 4 -> desc 1   +--> refs = 2, node = -2-index, offset = 2, access = RDWR
  ...            /                         /       |
child fd table  /                          |       +--> FS2 entry refcount = 1
  fd 3 -> desc 0 <-------------------------+            (tombstone while unlinked)
```

`fsForkForTask()` (`src/fs.nim:1242`) copies the slot table and increments each
description's `refs`. `SYS_READ`/`SYS_FWRITE`/`SYS_SEEK` mutate the shared
description's `offset`, so a read in the child advances the parent's position
too. Closing one descriptor decrements only the description's count; FS2's
entry reference (and the unlinked tombstone) is released only when the last
description goes away. The pool is fixed-capacity to match the rest of the
kernel — there is no heap under `--mm:none` — and failure rolls the child's
copied slots back.

## Watching it happen

The model test prints the real page-table addresses and flags from QEMU/OVMF
under QEMU's `qemu64` CPU. After cloning a parent with a writable data page,
the parent keeps the shared physical frame read-only with `FlagCow`, and the
child's first write gets a fresh frame and writable flags:

```text
FORK: model va=0x0000008000001000 parentRoot=0x0000000000177000 childRoot=0x000000000017e000 sharedPa=0x0000000000179000 parentFlags=0x8000000000000205 childPa=0x0000000000182000 childFlags=0x8000000000000007 refs=1,1
```

Decode the flags: `0x...0205` is `FlagCow | User | Present` with NX; the
parent's writable bit is gone. After the child breaks COW, `0x...0007` is
`Writable | User | Present` with NX and no COW bit, and both frames have
reference count 1: the old frame belongs to the parent, the new frame to the
child. The run also verifies that a read-only code page stays shared without
`FlagCow`, that a non-COW write still faults, and that destroying either
address space in either order returns `freeFrameCount()` to baseline.

Then ring 3 runs `tools/fixtures/forkprobe.c` as `/bin/forkprobe core`. It
checks the two return values of `SYS_FORK`, changes globals and stack locals
in a child and verifies the parent still sees its own values, writes through
`SYS_GETCWD` and `SYS_READ` into a just-forked COW stack, chdirs a child without
moving the parent, shares an unlinked file offset across fork, forks a child
that calls `SYS_EXEC` and prints:

```text
FORK: model ok
EXEC: probe argc=2 argv=plain,forked cwd=/work
USER: FAULT vec=14 rip=0x000000800000186d cr2=0x0000008000000000
FORK: probe ok
FORK: summary forks=11 forkFaults=1 cowBreaks=16 cowFaults=0
KATANA: FORK OK
```

The `USER: FAULT` line is intentional: one child writes to its read-only code
page and is terminated; its parent's `SYS_WAIT` receives
`0x800000000000000E` (the fault tag plus vector 14) and keeps running. The
summary comes from the audit deltas: 11 successful forks (including a nested
fork and four siblings), one failed fork at the six-task limit returning
`-ENOMEM` with no leak, 16 successful COW breaks, and zero COW allocation
failures. After the probe exits and is reaped, tasks, descriptors, frames, stack
canaries, and TSS `rsp0` are back at baseline.

Run it yourself with:

```sh
just build
just test-fork
just check && just test-all
```

## What was verified and what was not

Verified under QEMU/OVMF (single CPU, `qemu64`):

- per-frame reference counts start at 1, retain/release transition exactly,
  overflow and double release are rejected, exclusive free refuses shared
  frames, and DMA-leased frames cannot be released/freed while leased;
- cloning creates private page tables and shared leaf frames, sets `FlagCow`
  and read-only on writable leaves, preserves read-only executable code sharing,
  invalidates the active parent's translations, and a COW break allocates and
  copies a fresh frame, restores permissions, and releases the old reference;
- `SYS_FORK` returns child id in the parent and 0 in the child, both continue
  with correct inheritance, shared descriptor offsets/unlinked lifetime, cwd
  independence, fork+exec, failed exec in a child, child fault containment,
  nested fork, and task-slot exhaustion returning `-ENOMEM` without leaks;
- `uaccess` syscall writes into COW stack pages succeed, and all existing
  `test-memory`/`test-uaccess`/`test-user`/`test-elf`/`test-fs`/`test-shell`/
  `test-fs2`/`test-exec` and full `test-all` suites remain green.

Not implemented or verified:

- `vfork`, `clone` flags, threads/shared address spaces, demand paging, page
  replacement, user `mmap`/`brk`, swap, or copy-on-write for kernel mappings;
- pipes, redirection, `dup`/`dup2`/`fcntl`, `O_CLOEXEC`, signals, process
  groups/sessions, job control, environment strings, or shell pipeline syntax;
- fast `SYSCALL`/`SYSRET`, FPU/XSAVE (`CR0.TS` still traps ring-3 FP), SMP,
  dynamic linking, KATFS2 permissions/timestamps/rename/link/symlink/journaling;
- forced allocation failure inside `breakCowPage()` was not exercised on
  hardware (the model checks allocation-failure bookkeeping paths by inspection,
  and the summary verifies `cowFaults = 0` on the successful runs).

## Summary

1. `src/memory.nim` gives every tracked frame a reference count; `releaseFrame`
   frees the last reference and `freeFrame` refuses shared frames.
2. `src/paging.nim` clones user page tables, marks writable leaves read-only
   with software `FlagCow`, invalidates TLB entries, and breaks COW by copying
   a page into a fresh frame on write faults. `src/uaccess.nim` breaks COW in
   user copy destinations before a raw copy.
3. `src/tasks.nim` builds a child task from the live syscall trap frame on a
   new kernel stack, and `src/fs.nim` shares open-file descriptions and offsets
   through reference-counted descriptors.
4. `tools/fixtures/forkprobe.c`, `src/forktest.nim`, and
   `tools/boot/test-fork.sh` prove the semantics, failure paths, and leak-free
   teardown.

## Things to try

- In `breakCowPage()`, skip allocating a new frame when `frameRefCount(old) ==
  1`, just restore writable and clear `FlagCow`. Which audit counter changes,
  and why is that optimization legal only when the page is not shared?
- Delete the `invlpg()` call in `markCowTable()` and run `just test-fork`.
  Which fixture check fails first, and what does the CPU's stale TLB entry let
  the parent write?
- Make `fsForkForTask()` copy the offset value instead of sharing the
  description. Which probe assertion catches it, and which unlinked-file
  lifetime check fails?
- Fork a child that calls `SYS_READ` on a file into a local stack buffer, then
  comment out `prepareUserWriteRange()` in `copyToUser()` and run `just
  test-fork`. Explain the `USER: FAULT` you see and why the COW page should
  have been broken from ring 0.
- Change `breakCowPage()` to fail before updating the PTE when allocation is
  impossible, then add a model hook that exhausts frames. Verify the parent's
  shared frame still has its old PTE and no reference is lost.
