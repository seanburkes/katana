# 02 — Early exceptions

## The question

Your kernel is running and has just printed one line. Now suppose something
goes wrong: a divide by zero, an instruction the CPU does not recognize, a
load from an address that is not mapped. What does the CPU do?

It looks in a table you have not built yet. On x86-64 that table is the
Interrupt Descriptor Table (IDT), and its base and limit live in the `IDTR`
register. At reset `IDTR` has a base of 0 and a limit of 0. A fault while
`IDTR` is unusable becomes a second fault, and delivering that becomes a
triple fault — the CPU resets the machine instead of telling you anything.
The same silent reset happens if the CPU tries to switch to a stack you never
gave it, or if a gate points at a code segment from a GDT that is no longer
loaded.

So before we touch page tables, we need to own three pieces of CPU
state: a **GDT** with a kernel code and data segment, a **TSS** with a known
stack for emergencies, and an **IDT** whose gates point at our handlers. And
we need to agree on exactly what the CPU leaves on the stack when it jumps
there. That agreement is this milestone.

We are deliberately not enabling external interrupts. `IF` stays clear the
whole time; the only thing that can enter the IDT is a CPU exception.

## What we need to own

The three tables are just bytes in memory, but the CPU interprets them with
exact bit layouts.

**The GDT** in `src/exceptions.nim:35` is five 64-bit entries. The first is
the mandatory null descriptor. Entries 1 and 2 are the flat 64-bit kernel
code and data segments at selectors `0x08` and `0x10`. Entries 3 and 4 are
the two halves of the 16-byte 64-bit TSS descriptor at selector `0x18`.
`tssDescriptor()` (`src/exceptions.nim:69-77`) packs the TSS base and limit
into the split fields the hardware expects; the upper 32 bits of the base go
in the second qword.

The GDT descriptor itself is a 10-byte `GDTR` value: a 16-bit limit and a
64-bit base. `exceptionsInit()` (`src/exceptions.nim:89-124`) builds it and
calls `katana_load_gdt()` in `src/boot/isr.S:11-24`. Loading `GDTR` alone is
not enough: the old segment selector cache came from Limine's GDT. The loader
reloads `DS`, `ES`, `SS`, `FS`, and `GS` with `0x10`, then reloads `CS`
with `0x08` using a far return (`lretq`) rather than a move. You cannot
assign to `CS` with `mov`.

**The TSS** is a 104-byte structure (`src/exceptions.nim:36`). We only use
two fields in it: `IST1` at byte offset 36 points at the top of the dedicated
Double Fault stack (`katana_df_stack_top`, `src/boot/isr.S` `.bss`), and the
I/O map base at offset 102 is set to 104 (the TSS size) so there is no I/O
permission bitmap inside the limit. Everything else is zero. Loading the TSS
with `ltr` also makes the CPU set the descriptor's busy bit, which we saw in
GDB: the GDT entry changed from our `0x89` (available 64-bit TSS) to `0x8b`
(busy).

**The IDT** is 256 16-byte gates (`src/exceptions.nim:37`). We clear it and
install gates for vectors 0 through 31 using the stub addresses in
`katana_isr_stub_table` (`src/boot/isr.S:238+`). Each gate is an interrupt
gate (`type_attr = 0x8e`, DPL 0, 64-bit): the handler selector is `0x08`,
the handler offset is split across the gate, and the IST field is zero for
every vector except `#DF` (vector 8), whose gate has IST index 1. An
interrupt gate also clears `IF` on entry; we keep interrupts disabled anyway,
but there is no window where a fault handler runs with interrupts on.

The gate for vector 8 that GDB showed was:

```text
0xffffffff80007080:  0x80008e010008113c  0x00000000ffffffff
```

Decoding the low qword: offset low `0x113c`, selector `0x0008`, IST field
`1`, type `0x8e`, offset mid `0x8000`; the high qword supplies offset high
`0xffffffff`. Together that is handler address
`0xffffffff8000113c` (`katana_isr_8`).

The IDTR is built the same way as the GDTR and loaded by `lidt`
(`src/boot/isr.S:39-42`). `exceptionsInit()` runs in `kmain` after COM1 is
up and the Limine revision check passes, but before the `KATANA: BOOT OK`
line (`src/kernel.nim:25`). If table construction itself faults, we have not
claimed success.

## Why Double Fault gets a different stack

Every exception normally uses whatever stack was current when it happened.
That is fine until the exception *is* a stack problem, or causes a second
fault while the first handler is already using the stack. If the CPU keeps
pushing frames onto a broken or overflowing stack, it runs out of places to
put them and triple faults.

x86-64 has a hardware escape hatch: the Interrupt Stack Table in the TSS.
When an IDT gate's IST field is nonzero, the CPU unconditionally loads `RSP`
from the corresponding `ISTn` field before pushing the interrupt frame. We
give `#DF` its own 16 KiB `.bss` stack and point IST1 at its top. If a normal
fault handler recursively faults, the Double Fault handler still has clean
stack space to report what happened.

When the CPU switches stacks for an IST event, it saves the old `SS:RSP` on
the new stack along with `RFLAGS`, `CS`, `RIP`, and the error code. Intel's
manual also says the new `SS` selector is forced to NULL in this path. GDB
showed exactly that: inside the `#DF` handler `SS` read `0000`, while the
stack frame's saved old `SS` was `0x10`. The handler's frame is sitting far
below the old stack, in `0xffffffff80006f50`, which is inside our dedicated
`0xffffffff80003000..0xffffffff80007000` stack.

## The frame the CPU leaves, and normalizing it

The x86-64 exception frame is not uniform. Some exceptions push an error
code and some do not. For a fault, `RIP` points at the faulting instruction;
for a trap like `int3` it points after the instruction. Our entry stubs in
`src/boot/isr.S:133-183` normalize this immediately:

```text
without hardware error code        with hardware error code
        (e.g. #UD)                         (e.g. #GP, #PF)
  +------------------+               +------------------+
  |       RIP        |               |    error code    |  <- hardware
  +------------------+               +------------------+
  |       CS         |               |       RIP        |
  +------------------+               +------------------+
  |     RFLAGS       |               |       CS         |
  +------------------+               +------------------+
  |       RSP        |               |     RFLAGS       |
  +------------------+               +------------------+
  |       SS         |               |       RSP        |
  +------------------+               +------------------+
                                     |       SS         |
                                     +------------------+
  stub pushes 0 (dummy error code)
  stub pushes vector number
```

After the stub, every vector has the same top-of-stack shape:
`vector`, `error_code`, `RIP`, `CS`, `RFLAGS`, and (in 64-bit mode) the
hardware also pushed `RSP` and `SS`. The common path
`katana_isr_common` (`src/boot/isr.S:191-231`) then saves all 15
general-purpose registers and calls the Nim dispatcher.

There is one ABI detail worth pausing on. The compiler generated our kernel
with the System V ABI, which requires `RSP % 16 == 0` immediately before a
`call`. An exception can arrive at any instruction, so the stack pointer at
entry is not guaranteed to be aligned the way a normal function call expects.
The common stub saves the frame, keeps its address in `r12`, rounds `RSP`
down with `andq $-16, %rsp`, passes the frame pointer in `rdi`, and calls
`katanaExceptionDispatch`. On return it restores `RSP` from `r12`, pops the
15 saved registers, drops the two normalized words, and executes `iretq`.
`r12` is itself one of the registers saved in the frame, so the pop sequence
restores its original value.

The all-register save means a handler that returns does not disturb the
interrupted code's registers, including caller-saved ones. We test that
explicitly: `katana_test_breakpoint()` (`src/boot/isr.S:54-93`) loads nine
known values into caller-saved registers, executes `int3`, then compares all
nine after the handler returns and returns 1 only if every one survived.
`runExceptionTest()` turns a 0 into a halt with `KATANA: EXC REG FAIL` rather
than a success line.

The Nim `ExceptionFrame` (`src/exceptions.nim:21-32`) mirrors the save
layout one-for-one, and a `static doAssert sizeof(ExceptionFrame) == 160`
makes a layout change a compile error rather than a mysterious wrong field.
`katanaExceptionDispatch` (`src/exceptions.nim:145-159`) reads the vector and
error code, prints:

```text
KATANA: EXC <vector decimal> 0x<16 hex digits error code>
```

and for `#PF` (vector 14) appends ` cr2=0x<16 hex digits>` using
`katana_read_cr2()` (`src/boot/isr.S:47-50`). Every vector except `#BP` then
halts in the existing `cli; hlt` loop. `#BP` is a trap and returns through
`iretq`, which is how the test suite verifies that the restore path really
works.

## Deliberately triggering each vector

Normal boot must not change behavior: one `KATANA: BOOT OK` and a halt. So
the test triggers are compiled in only when asked for. `KatanaExcTest` in
`src/exceptions.nim:19` is an `{.intdefine.}` constant defaulting to `-1`;
`justfile:162-169` passes extra Nim defines from `KATANA_NIM_DEFINES`.
`tools/boot/test-exceptions.sh` builds one image per vector with
`-d:KatanaExcTest=<vector>`, boots it, and checks the serial capture.

The triggers live in `src/boot/isr.S`:

- vector 0 `#DE`: divide by zero with `divl %ecx`, `%ecx = 0`;
- vector 3 `#BP`: `int3`, then return to the sentinel check;
- vector 6 `#UD`: `ud2`;
- vector 8 `#DF`: remove the `#GP` IDT gate in memory, then trigger `#GP`;
  delivery of `#GP` finds no gate and raises `#DF`, which runs on IST1;
- vector 13 `#GP`: `int $0x80` with no IDT gate for vector `0x80`; the error
  code observed is `0x402` (IDT-referenced vector 0x80), and
- vector 14 `#PF`: read from `0xdead0000`, which Limine has not mapped for
  us; `CR2` reads `0x00000000dead0000` and the error code is 0.

The resulting serial lines from `just test-exceptions` were:

```text
  ok    vector 0: 'KATANA: EXC 0 0x0000000000000000' once, halted (build/serial-exc-0.bin)
  ok    vector 3: 'KATANA: EXC 3 0x0000000000000000' once, halted (build/serial-exc-3.bin)
  ok    vector 6: 'KATANA: EXC 6 0x0000000000000000' once, halted (build/serial-exc-6.bin)
  ok    vector 8: 'KATANA: EXC 8 0x0000000000000000' once, halted (build/serial-exc-8.bin)
  ok    vector 13: 'KATANA: EXC 13 0x0000000000000402' once, halted (build/serial-exc-13.bin)
  ok    vector 14: 'KATANA: EXC 14 0x0000000000000000 cr2=0x00000000dead0000' once, halted (build/serial-exc-14.bin)
exceptions: all vectors passed
```

The `#BP` capture also contains `KATANA: EXC OK` after the diagnostic line;
the fatal vectors do not. Note that vectors with no hardware error code
(0, 3, 6) and vectors with one (13, 14) produce the same four-field line
shape: the dummy zero and the real error code both arrive as a qword in the
same frame slot.

## Verifying the tables and the IST switch with GDB

Serial output proves handlers run, but not that the CPU is using the tables
and stack we think. For that we connected GDB to QEMU (`just debug`), set
breakpoints on `katana_test_gp` (after `exceptionsInit`) and
`katanaExceptionDispatch`, and inspected QEMU's register view.

Before the deliberate `#GP`, the system state was:

```text
CS =0008 0000000000000000 ffffffff 00af9a00 DPL=0 CS64 [-R-]
SS =0010 0000000000000000 ffffffff 00cf9300 DPL=0 DS   [-WA]
DS =0010 0000000000000000 ffffffff 00cf9300 DPL=0 DS   [-WA]
ES =0010 0000000000000000 ffffffff 00cf9300 DPL=0 DS   [-WA]
FS =0010 0000000000000000 ffffffff 00cf9300 DPL=0 DS   [-WA]
GS =0010 0000000000000000 ffffffff 00cf9300 DPL=0 DS   [-WA]
TR =0018 ffffffff80008030 00000067 00008900 DPL=0 TSS64-avl
GDT=     ffffffff80008000 00000027
IDT=     ffffffff80007000 00000fff
```

`GDT` has limit `0x27` (40 bytes, five descriptors) and base our
`katanaGdt`; `IDT` has limit `0xfff` (4096 bytes, 256 gates) and base our
`katanaIdt`; `TR` is selector `0x18` and its base is our TSS. The GDT bytes
read back as:

```text
0xffffffff80008000:  0x0000000000000000  0x00af9a000000ffff
0xffffffff80008010:  0x00cf93000000ffff  0x80008b0080300067
0xffffffff80008020:  0x00000000ffffffff
```

The data descriptor's access byte is `0x93` instead of the `0x92` we wrote:
the CPU sets the accessed bit when a segment is loaded. The TSS descriptor's
type is `0x8b` instead of `0x89` for the same kind of reason — `ltr` marked
the available TSS busy. The TSS memory at `0xffffffff80008030` contains
IST1 = `0xffffffff80007000` at byte 36 and the I/O map base `0x0068` (104)
at byte 102.

After clearing the `#GP` gate and raising `#GP`, which escalates to
`#DF`, the handler breakpoint landed with:

```text
rdi = 0xffffffff80006f50          # pointer to saved-register frame
rsp = 0xffffffff80006f30          # 0x50 bytes below the frame, still inside IST1
SS  = 0000                        # new SS forced to NULL on the IST switch
```

Dumping the frame at `rdi` showed vector 8 at offset 120, error code 0 at
offset 128, saved `RIP = 0xffffffff800010eb` (the `int $0x80` trigger in
`katana_test_gp`), `CS = 8`, `RFLAGS = 0x97`, and at offsets 160 and 168 the
old `RSP = 0xffff80000bc4efd8` (Limine's stack) and old `SS = 0x10`. That is
the hardware stack switch in action: the old stack was not touched, the new
frame lives in our `.bss` stack, and `TR`/TSS still points at the same TSS.

## What this milestone did and did not verify

Verified under QEMU q35 / OVMF with the pinned toolchain:

- `just check` still passes: ELF/segment checks, no undefined symbols, no
  FP/SIMD operands, and exactly one `KATANA: BOOT OK` in the normal boot
  smoke test.
- `just test-exceptions` passes all six vectors with exact line counts.
- The `#BP` path returns through `iretq`, preserves all tested caller-saved
  registers, and prints `KATANA: EXC OK` once.
- `#PF` reports `CR2 = 0x00000000dead0000`; `#GP` reports error code
  `0x0000000000000402`.
- GDB confirms GDT/IDT/TR bases, selector values, TSS IST1, and that the
  `#DF` frame is on the dedicated IST stack.

Not verified: real hardware or the Limine BIOS path; external interrupts
(PIC/APIC/timer), user mode, `SYSCALL`, a TSS I/O bitmap, paging changes or
demand fault handling, FP/SIMD state, nested IST faults, SMP, or stack
guard pages. IDT gates are installed only for vectors 0-31; an unexpected
exception in that range is reported and halted, while vectors outside it are
not installed and would escalate to `#GP`/`#DF`.

## Summary

1. `exceptionsInit()` builds a five-entry GDT (null, code `0x08`, data
   `0x10`, TSS `0x18`), a 104-byte TSS whose IST1 is a dedicated 16 KiB
   Double Fault stack, and a 256-gate IDT with gates 0-31 installed and
   vector 8 using IST1.
2. Assembly loaders reload `CS` with a far return, load the TSS with `ltr`,
   and load the IDT with `lidt`; external interrupts stay off.
3. Each exception stub normalizes the hardware frame by pushing a dummy
   error code and a vector number when needed, then saves all 15 GPRs and
   calls the Nim dispatcher with a 16-byte-aligned stack.
4. The dispatcher prints a deterministic diagnostic and halts for faults;
   `#BP` returns through `iretq`, and `just test-exceptions` exercises each
   path under QEMU while GDB verifies the tables and IST stack.

## Things to try

- Change the data selector in `katana_load_gdt` to `0x18` (the TSS
  descriptor) and boot. What fault do you get, and can the handler report it
  before the next fault?
- Remove the `IST = 1` assignment in `setGate` for vector 8, trigger the
  `#DF` test, and watch where the handler's frame lands. Why does this
  matter more once handlers can corrupt stacks?
- Change the common stub to skip `andq $-16, %rsp` and inspect the generated
  C/disassembly for a crash or alignment-sensitive failure. Which ABI
  promise did you break?
- Add a gate for vector 32 (external interrupt) with DPL 0 and trigger it
  with `int $32` while `IF` stays clear. Compare the saved `CS`/`RIP` with
  the `#BP` frame.
