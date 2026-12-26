# 01 — Limine boot to COM1

## The question

Before your first line of kernel code runs, the machine is in a state you did not
build. There is no scheduler, no C library, no `main` called for you, and no
interrupt descriptor table unless you make one. A bootloader has loaded your ELF
into memory, set up paging, and jumped to its entry point. What exactly did that
bootloader promise you? Can you write a freestanding Nim program that accepts
that promise, proves it is running by sending one fixed line out of COM1, and
then stops cleanly?

That is the whole first milestone. Interrupts, memory allocation, user mode, and
everything else can wait until we can consistently get from firmware reset to
one known line of serial output and a deliberate halt.

## What the bootloader hands you

Katana uses the Limine protocol at base revision 6, booted through the UEFI
path. Limine loads each `PT_LOAD` segment of our ELF at its requested virtual
address with the segment's `PF_W` / `PF_X` permissions, then transfers control to
the ELF entry point. For an x86-64 Limine kernel, the machine state at entry is
part of the protocol, not something we discover by guessing:

- the CPU is in 64-bit mode, at supervisor privilege;
- `RFLAGS` is `0x2` — maskable interrupts and the direction flag are clear;
- `rsp` points to a valid stack of at least 64 KiB, in bootloader-reclaimable
  memory, with an invalid return address of 0 pushed on top;
- no IDT, TSS, or interrupt handlers have been set up for us.

The GDB observation at `_start` matched that contract here: `rip` was
`0xffffffff80001000`, `rsp` was `0xffff80000dbccff8` (so `rsp mod 16 == 8`),
`eflags` was `0x2`, and the word at `[rsp]` was `0`.

The "stack is valid" promise is a good example of why we treat the protocol as
a contract. You do not own that stack in this milestone. It lives in memory
Limine considers reclaimable later, and its size is only guaranteed to be at
least 64 KiB. The kernel uses a few hundred bytes of it, and we do not assume
anything about it beyond that.

## Laying out the kernel image

The linker script decides what the bootloader can map and where our symbols end
up. `linker.ld` puts everything in the higher half starting at
`0xffffffff80000000` and asks for page-sized alignment:

```text
0xffffffff80000000  .limine_requests   0x48 bytes   RW   requests + revision tag
0xffffffff80001000  .text              0x2d0 bytes  RX   _start, port I/O, Nim code
0xffffffff80002000  .rodata            0x100 bytes  R    Nim string literals
```

`readelf -lW build/kernel.elf` showed exactly three `PT_LOAD` segments with
those permissions and sizes, and the entry point `0xffffffff80001000` inside the
executable one. There is no `PT_INTERP`, no dynamic section, no relocations, and
no undefined symbols. This is a static `ET_EXEC` image.

Notice which sections are missing: there is no `.data` and no `.bss`. Nothing in
this kernel needs mutable global state yet, so the compiler emitted no bytes for
them and the linker omitted the empty writable data segment. The rules for
`.data` and `.bss` are already in `linker.ld:45-52`; they will matter as soon as
we keep a counter or a buffer. The only writable segment in this build is
`.limine_requests`, and it is first for a reason we will get to.

## Compiling Nim without an operating system

Nim normally assumes a hosted runtime: a C library, a garbage collector or
allocator, thread-local storage, and an exception mechanism. Bare metal needs
all of that stripped away before a single instruction can be trusted. The
`just build` recipe (`justfile:147-184`) drives the whole chain with explicit
steps rather than a magic Makefile.

First, Nim generates C only:

```sh
nim c --os:standalone --cpu:amd64 --mm:none --noMain:on --compileOnly:on \
  -d:nimNoLibc --threads:off --panics:on --cc:clang \
  --nimcache:build/nimcache src/kernel.nim
```

Each flag removes a dependency:

- `--os:standalone` tells Nim there is no OS underneath and makes it look for a
  project-supplied `panicoverride.nim`.
- `--mm:none` removes the allocator/GC runtime.
- `--threads:off` removes the TLS-backed raise hooks that standalone mode would
  otherwise emit.
- `-d:nimNoLibc` drops libc calls from the generated C.
- `--panics:on` turns defects into calls to `panic` instead of exception
  machinery.
- `--noMain:on` stops Nim from emitting a C `main`; `NimMain` still exists and
  is what the entry shim calls.
- `--compileOnly:on` stops after writing C into `build/nimcache/`; we do not let
  Nim invoke Clang with default hosted flags.

The generated C files are plain freestanding C — `@mkernel.nim.c`,
`@mserial.nim.c`, `@mboot@slimine.nim.c`, and `@psystem.nim.c`. `NimMain` calls
`PreMain` and then `NimMainModule`; in this milestone the module initializers are
empty, so the disassembly of `NimMain` is just a normal prologue, `pop rbp`,
`ret`. We still call it, because module-level initializers will exist later and
the entry sequence should already be right.

Clang then compiles each generated C unit for the freestanding target
(`justfile:167-174`). The flags are load-bearing:

- `--target=x86_64-unknown-none -ffreestanding -fno-pic -fno-pie` says there is
  no hosted environment and no position-independent relocation assumptions;
- `-mcmodel=kernel` keeps code and data references in the kernel's high-half
  address range;
- `-mno-red-zone` keeps signal/interrupt frames from clobbering assumed scratch
  space below `rsp`;
- `-mgeneral-regs-only` forbids floating-point and SIMD state, which we have not
  saved or initialized;
- `-fno-stack-protector -fno-builtin -fno-asynchronous-unwind-tables` removes
  runtime helpers and metadata we cannot supply in a bare-metal image;
- `-ffunction-sections -fdata-sections` lets the linker drop unreachable pieces
  with `--gc-sections`.

`src/boot/start.S` is assembled with the same target flags, and `ld.lld` links
everything statically into `build/kernel.elf` with `-T linker.ld --Map=...`
(`justfile:180-182`). Keeping the map file is what lets you confirm later that a
symbol landed in the section you thought it did.

### The hooks Nim insists on

Because `--os:standalone` expects `panicoverride.nim`, this file is included
inside Nim's `system` module rather than compiled as an ordinary peer module.
It defines the two names Nim's runtime calls when something goes wrong:
`rawoutput` and `panic` (`src/panicoverride.nim:7-14`). Here both should reach
the serial console, and `panic` must never return. To avoid creating an import
cycle from inside `system`, `panicoverride.nim` calls a small C-ABI bridge
exported by `src/serial.nim:69-70`; that bridge simply forwards the Nim string
to the bounded serial writer.

## Entry: a tiny assembly shim

You could point the ELF entry directly at a `{.exportc, cdecl.}` Nim function
when the program is this small. We keep a `_start` shim instead, because it gives
one place to establish the ABI state the C/Nim code expects and one place to
guarantee a halt if `kmain` ever returns. `src/boot/start.S:10-18` is short
enough to read as a sequence of promises:

```asm
_start:
    cli
    cld
    andq $-16, %rsp
    xorl %ebp, %ebp
    call NimMain
    call kmain
    jmp katana_halt
```

`cli` and `cld` make the interrupt and direction-flag state explicit rather than
relying on the loader. `andq $-16, %rsp` aligns the stack before the `call`;
System V requires `rsp % 16 == 0` immediately before a `call`, which means the
callee sees `rsp % 16 == 8` after the return address is pushed. At our GDB stop,
`rsp` was `...ff8`, so this instruction moved it to `...ff0`. `xorl %ebp, %ebp`
ends the frame-pointer chain. Then `NimMain` runs module initialization once,
`kmain` runs the kernel, and any return from either path lands in the halt loop.

The port-I/O helpers live in the same assembly file (`src/boot/start.S:33-38` and
`src/boot/start.S:43-48`): `katana_outb` and `katana_inb` take their arguments in the System V
registers and execute `outb`/`inb`. Nim's `serial.nim` imports them through
`importc` (`src/serial.nim:20-21`) instead of putting inline assembly in Nim.

## Telling Limine who we are: request markers and revision tag

Limine finds a kernel's protocol requests by scanning the loaded image for
special marker structures. In protocol revision 6, three input sections must
appear in this order inside a writable, loadable segment:

```text
offset  size  section                    purpose
+0x00   32    .limine_requests_start     start marker magic
+0x20   24    .limine_requests           base revision tag ([magic, magic, 6])
+0x38   16    .limine_requests_end       end marker magic
```

`src/boot/limine.nim:19-35` emits those three objects with `codegenDecl`
attributes that place each one in its named section, mark it `used`, align it to
8 bytes, and declare it `volatile`. They are statically initialized. That last
point matters: if the values were assigned at runtime inside `NimMainModule`,
the loaded image would still contain zeros when Limine scans it, and the
bootloader would never see the request. `readelf -x .limine_requests` confirms
the initial bytes are present, and the linker script keeps the input sections
in order with `KEEP` (`linker.ld:23-27`).

The section's segment must be writable (`linker.ld:8`). Limine does not just read
the base revision tag; it writes its answer back into the loaded image. We
declared the tag `volatile` so the compiler reads memory instead of constant
folding the literal `6` in `baseRevisionSupported()` (`src/boot/limine.nim:37-41`). The
protocol's encoding is:

- before boot, word 0 is the magic `0xf9562b2d5c95a6c8`, word 1 is magic
  `0x6a7b384944536bdc`, and word 2 is the requested base revision `6`;
- the bootloader writes the base revision actually used into word 1 (`6` here);
  when the requested revision is supported it also sets word 2 to `0`.

At `_start`, GDB read `&baseRevision` as:

```text
0xf9562b2d5c95a6c8  0x0000000000000006  0x0000000000000000
magic               loaded revision 6   supported == 0
```

If word 2 is not zero, our kernel must not claim success; `kmain` reports a
failed boot and halts instead.

## A UART with no interrupts and bounded patience

COM1 is a 16550-compatible UART at I/O port `0x3F8`. It has six registers we
care about at offsets 0–5: data, interrupt enable, FIFO control, line control,
modem control, and line status. `src/serial.nim:44-66` programs it for 115200
baud, 8 data bits, no parity, one stop bit:

- clear interrupt enable (`IER = 0`), because we have no IDT;
- set DLAB, write divisor `1` (115200 / 115200), then clear DLAB and set
  8N1 (`LCR = 0x03`);
- enable and flush the FIFOs (`FCR = 0xC7`), then assert DTR/RTS/OUT2
  (`MCR = 0x0B`);
- run a bounded loopback self-test: switch to loopback (`MCR = 0x1E`), write
  `0xAE`, poll the line-status data-ready bit (bit 0), read the byte back, and
  restore `MCR = 0x0B`.

Every poll in `serial.nim` counts down from `PollLimit = 1_000_000`. If the
UART is absent or wedged, initialization returns `false` instead of spinning
forever. Writing a byte (`src/serial.nim:29-36`) polls the transmit-holding-register
empty bit (LSR bit 5, `0x20`) with the same bound before sending the byte.
`writeString` (`src/serial.nim:38-42`) iterates over the Nim string a byte at a
time and stops on the first timeout.

`kmain` (`src/kernel.nim:15-26`) puts the pieces in a strict order:

1. initialize COM1; if that fails, halt (there is no working channel for a
   diagnostic, so failing closed is all we can do);
2. check `baseRevisionSupported()`; if false, write
   `KATANA: BOOT FAIL: unsupported Limine base revision\n` and halt;
3. write `KATANA: BOOT OK\n` exactly once;
4. halt forever.

Failure and panic output are also routed to COM1: `fail` (`src/kernel.nim:9-13`)
prefixes `KATANA: BOOT FAIL: `, and `panicoverride.nim`'s panic prefixes
`KATANA: PANIC: `. On the success path none of those bytes are emitted.

## Halt means more than one `hlt`

`katana_halt` (`src/boot/start.S:23-27`) is:

```asm
katana_halt:
.Lhalt_loop:
    cli
    hlt
    jmp .Lhalt_loop
```

`hlt` stops the processor until an interrupt or other wake event arrives. With
IF clear, maskable interrupts cannot wake it, but an NMI/SMI or a debugger can
resume execution at the next instruction. A single `hlt` would then fall through
into whatever bytes follow; the jump back to `cli; hlt` makes the intended state
a loop even if a wake event occurs. GDB stopped at `katana_halt` with `eflags =
0x82` (IF clear) and showed the disassembly above. Two seconds after detaching,
re-attaching found `rip = 0xffffffff80001019` (`katana_halt+2`, the jump back to
`cli`) with `eflags = 0x82`, still in the loop. Single-stepping across `hlt`
itself did not complete through the QEMU GDB stub, so that particular
instruction step was not observed; the loop, its state, and return to it were.

## Putting the ELF on a disposable disk

`tools/boot/mkimage.sh` builds a 64 MiB GPT image entirely in `build/`:

- `parted -s build/katana.img mklabel gpt` and `mkpart ESP fat32 1MiB 100%`;
- read the partition's start byte offset from `parted` (observed: `1048576`
  bytes, i.e. 1 MiB);
- `mformat -F -c 1 -v KATANA` formats the ESP as FAT32 at that offset;
- `mmd` creates `/EFI`, `/EFI/BOOT`, and `/boot`;
- `mcopy` installs Limine's `BOOTX64.EFI` at `/EFI/BOOT/BOOTX64.EFI`, our ELF at
  `/boot/kernel.elf`, and `limine.conf` at `/limine.conf`.

`limine.conf` (`limine.conf:1-7`) sets `timeout: 0`, `quiet: yes`, `terse: yes`,
and one Limine-protocol entry whose `path` is `boot():/boot/kernel.elf`. The
image listing from `mdir` showed those three files and the FAT32 ESP.

`tools/boot/run-qemu.sh` boots it with:

- `-machine q35 -cpu qemu64 -smp 1 -m 256M -display none`;
- the firmware pair as two pflash drives: `OVMF_CODE.4m.fd` read-only and a
  disposable copy of `OVMF_VARS.4m.fd` written to `build/OVMF_VARS.4m.fd` anew
  on each run;
- the image as a virtio raw drive;
- `-serial stdio -monitor none -no-reboot -no-shutdown`.

`just run` invokes that script; `just debug` adds `-S -gdb
tcp:127.0.0.1:1234`, which starts QEMU with the CPU paused at the reset vector
until GDB connects. Both commands are the recipes at `justfile:186-192`.

## What we actually observed

These are the commands run from the repository root on the reference host, with
the pinned tools (Nim 2.2.12, Clang/LLD 23.1.7, binutils 2.47, just 1.59.0,
QEMU 11.1.4, GDB 18.1, mtools 4.0.50, parted 3.8, Limine 12.12.0). On this host
the `just` in ambient `PATH` was a mise shim resolving 1.60.0, so the pinned
1.59.0 binary was invoked explicitly.

Build:

```sh
just build
```

It exited 0 and produced `build/kernel.elf` (30,624 bytes),
`build/kernel.map` (10,416 bytes), and `build/katana.img` (67,108,864 bytes).
`readelf -hW build/kernel.elf` reported `ELF64`, `EXEC`, `Machine: Advanced
Micro Devices X86-64`, entry `0xffffffff80001000`. `readelf -lW` gave the three
loadable segments shown earlier. `readelf -x .limine_requests` showed the start
marker, base revision tag, and end marker in that order. `readelf -dW` found no
dynamic section, `readelf -rW` found no relocations, `nm -u` was empty, and
`objdump -d` contained no FP/SIMD mnemonics.

Boot and capture serial:

```sh
timeout 60 tools/boot/run-qemu.sh </dev/null > build/serial-raw.bin
```

QEMU stayed alive until `timeout` sent SIGTERM (exit 124), which is the expected
result for a kernel that loops in `hlt`. On a loaded host the firmware can take
tens of seconds to reach our line (we observed about 34 s in one run), so use a
generous timeout. The captured 262 bytes include OVMF's firmware banner and
terminal escape sequences, then the kernel line:

```text
...BdsDxe: loading Boot0002 "UEFI Misc Device" from PciRoot(0x0)/Pci(0x3,0x0)^M
BdsDxe: starting Boot0002 "UEFI Misc Device" from PciRoot(0x0)/Pci(0x3,0x0)^M
^[[001;001H^[[001;001HKATANA: BOOT OK
```

(`...` stands for omitted OVMF terminal escape sequences; `^M` is CR as shown
by `cat -v`, and the final line ends with LF.) The final 16 bytes are:

```text
4b 41 54 41 4e 41 3a 20 42 4f 4f 54 20 4f 4b 0a
K  A  T  A  N  A  :     B  O  O  T     O  K  \n
```

`KATANA: BOOT OK\n` occurred exactly once in the capture and was its suffix.
The earlier bytes came from OVMF, not from our kernel; we did not suppress the
firmware's serial console.

Debugger state:

```sh
just debug        # in one terminal; paused until a debugger connects
gdb -q build/kernel.elf
(gdb) target remote 127.0.0.1:1234
(gdb) hbreak *_start
(gdb) continue
```

Observed at the breakpoint:

```text
rip            0xffffffff80001000  <_start>
rsp            0xffff80000dbccff8
rbp            0x0
eflags         0x2
```

Then at `_start` the request tag read back as
`0xf9562b2d5c95a6c8  0x0000000000000006  0x0000000000000000`, and a breakpoint on
`kmain` showed `rip=0xffffffff80001084`, `rsp=0xffff80000dbccfe0`,
`eflags=0x46` (IF still clear; `kmain`'s prologue has already saved `rbp`).
A breakpoint on `katana_halt` showed `rip=0xffffffff80001017`, `eflags=0x82`.
Reattaching two seconds after detaching showed `rip=0xffffffff80001019` inside
the halt loop with `eflags=0x82`.

We also checked the failure path in a disposable copy: changing the check in
`baseRevisionSupported()` to compare word 2 against `42` made the kernel take
the fail branch. Serial output then contained zero occurrences of
`KATANA: BOOT OK\n` and exactly one `KATANA: BOOT FAIL: unsupported Limine base
revision\n`, ending with it, while QEMU remained alive in the halt loop.

Things this milestone did **not** verify: physical hardware (only QEMU q35 /
qemu64 with OVMF), the Limine BIOS path, interrupts or an IDT/TSS beyond keeping
interrupts disabled, any kernel-owned page tables or stack, or a real serial
device beyond QEMU's 16550 model. Independent manual verification and landing
approval are still pending. Also, `docs/phase0-contract.md` still records older
tool pins than the `justfile` used here, and `just doctor` on this host fails in
its Nim-library probe because `command -v nim` resolves to a mise shim; those
are recorded as gaps rather than fixed in this milestone.

## Summary

You now have the smallest complete loop from firmware to a halted kernel:

1. A freestanding Nim build turns source into freestanding C, Clang objects,
   and a static high-half ELF with three mapped segments.
2. The linker script gives the request sections a writable loadable segment and
   keeps them in marker order, so Limine can find the kernel's base revision 6
   request and write its answer back.
3. `_start` normalizes the entry state, calls `NimMain`, calls `kmain`, and
   falls into a `cli; hlt; jmp` loop.
4. `kmain` initializes a bounded-polling COM1 UART, checks the bootloader's
   answer, emits `KATANA: BOOT OK` + LF once, and halts.
5. QEMU, OVMF, and GDB let you observe each of those facts instead of assuming
   them.

## Things to try

- Remove the `KEEP` entries (and the `used` attributes) from the request
  objects and rebuild; watch what `--gc-sections` does to the markers and what
  Limine then does at boot.
- Change the `limine_requests` segment flags in `linker.ld` to read-only and
  inspect the resulting ELF and boot behavior. Why does the protocol need
  writable memory for the tag?
- Add a mutable global counter to `kernel.nim` and inspect `readelf -lW` and
  `readelf -SW`. Where do `.data` and `.bss` appear, and why can `.bss` have a
  larger memory size than file size?
- Remove the `andq $-16, %rsp` instruction and check the stack pointer at a
  callee under GDB. What ABI guarantee did you lose?
- Request a base revision that Limine 12.12.0 does not support (for example 7)
  and observe whether Limine boots the image and what our
  `baseRevisionSupported()` check reports.
- Move the success write before the base-revision check and see how a negative
  test (the disposable `42` change) changes; explain why ordering matters for
  fail-closed behavior.
