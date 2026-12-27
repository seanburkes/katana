# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Now — finish the inner loop (brakes before accelerators)

- [x] Add a local pre-commit hook (or one `just check` target wired into a hook) that
      runs the fast checks before a commit.

## Next milestone — hardware interrupts & time

Two ordered checkpoints: prove **ACPI/MADT discovery and asynchronous interrupt
delivery through the Local APIC** before adding **calibrated timer interrupts and a
monotonic clock**. Normal boot must still print `KATANA: BOOT OK` once and stay in
its idle/halt loop; expected diagnostics are opt-in test builds.

**Learning goal.** Own asynchronous interrupt delivery and time on x86-64.

- **A. ACPI, MADT, and interrupt delivery.** Learn how firmware describes interrupt
  controllers through ACPI (`RSDP`, `RSDT`/`XSDT`, `MADT`), why the legacy 8259 PIC
  must be silenced before enabling interrupts, how the xAPIC MMIO register block is
  enabled and addressed via an uncacheable kernel mapping, and how an external
  interrupt (self-IPI) travels from the Local APIC through an IDT external-vector
  gate, handler EOI, and `iretq` back to a halted CPU woken by `sti; hlt`.
- **B. Time.** Learn how an unclocked Local APIC timer is calibrated against a
  documented reference clock (polled PIT channel 2 at 1.193182 MHz), how to program
  a periodic timer vector, and how a minimal ISR maintains a monotonic tick/uptime
  counter without doing serial I/O or dynamic work in interrupt context.

**Deliverables — A. ACPI, MADT, and interrupt delivery**

- Add a Limine RSDP request at base revision 6 in the existing
  `.limine_requests` section and extend `just check-elf` to assert its order, ID,
  revision, request bytes, and new section size (`0x108`). Because base revision 6
  returns the RSDP address as an HHDM virtual pointer, validate that the response
  and every table it references are non-null, canonical, and fully inside
  HHDM-mapped physical ranges before dereferencing or summing lengths/checksums.
- Build a read-only ACPI discovery layer: validate the RSDP signature and checksum
  (v1 20-byte checksum; v2 extended length/checksum too), prefer `XSDT` when present
  and fall back to `RSDT`, validate every SDT header (signature, minimum length,
  bounds, checksum) and entry pointer, reject truncated/overflowing/duplicate tables,
  and require exactly one `APIC`/MADT table. Fail closed through the existing
  `KATANA: BOOT FAIL` path with deterministic reasons; retain/copy the needed table
  facts instead of relying on mutable ACPI memory.
- Parse and validate the MADT: require a supported revision and valid entry walk
  (each entry must fit inside the table), record the Local APIC base (including a
  type-5 Local APIC Address Override), processor Local APIC entries, and I/O APIC /
  interrupt-source-override/NMI entries for diagnostics only. For this single-CPU
  milestone require one usable enabled BSP Local APIC ID, reject x2APIC-only or
  unsupported configurations, and fail on malformed/unknown-length/truncated
  entries rather than guessing. Do not program the I/O APIC yet.
- Mask every line on the legacy 8259 PIC (master and slave, ports `0x20`/`0x21` and
  `0xA0`/`0xA1`) before any maskable interrupt can be delivered. Keep the PIC masked
  for the whole milestone; do not remap it or use its IRQs.
- Bring up the BSP Local APIC in xAPIC mode: add MSR read/write helpers if needed,
  ensure xAPIC rather than x2APIC mode, map the MADT-provided Local APIC physical
  page through the existing MMIO path (supervisor-only, NX, uncacheable, reject
  usable RAM), and use volatile register accessors. Read/check the APIC ID and
  version, set the task priority to 0, mask all local LVT entries initially, clear
  pending error status, and enable the Local APIC through the Spurious Interrupt
  Vector Register with a chosen spurious vector and IDT gate.
- Extend the IDT/assembly path with external-vector gates and stubs that share the
  existing normalized register frame. Use interrupt gates (IF cleared on entry,
  DPL 0), preserve every GPR across `iretq`, and route vectors through a small
  handler table. Unregistered external vectors fail closed with a deterministic
  diagnostic; the spurious-vector handler returns without EOI; timer/self-IPI
  handlers write EOI to the Local APIC. Keep CPU exceptions 0–31 working unchanged.
- Deliver the write-EOI contract and a self-IPI test: send a fixed IPI to self via
  the ICR, enable `IF` only after controllers, gates, and handlers are ready, wait
  in a bounded `sti; hlt` loop until the handler fires, and verify exactly one
  delivery, correct EOI, and intact register/stack state. Checkpoint A normal boot
  may still stay `IF=0` with no timer running.

**Deliverables — B. Time**

- Calibrate the Local APIC timer against the documented PIT channel-2 input clock
  (`1.193182 MHz`) using the port `0x61` gate/output and a bounded polling loop;
  PIT interrupts stay disabled and the PIC stays masked. Compute the observed APIC
  timer frequency with explicit integer overflow checks, reject zero/timeout or
  implausible results (state the accepted range), and record the observed value for
  the tutorial rather than hardcoding a QEMU frequency.
- Program the Local APIC timer in periodic mode with a chosen tick frequency (for
  example 100 Hz) using the calibrated count and a dedicated timer vector. The ISR
  must be minimal: increment a 64-bit tick counter, write EOI, and return; no serial
  output, allocation, or unbounded work in interrupt context.
- Expose a small time API: monotonic tick count and overflow-safe conversion to
  nanoseconds/microseconds from the calibrated tick rate, plus interrupt-safe read
  (`cli`/`sti` or equivalent) and `cli`/`sti`/`hlt` helpers. Document the clock
  resolution and that this is elapsed monotonic time only, not wall-clock time.
- Order initialization safely: parse ACPI/MADT, map the Local APIC, mask the PIC,
  install all IDT gates and handlers, configure LVT vectors, calibrate, and program
  the timer all while `IF=0`; only then print `KATANA: BOOT OK` and enter the normal
  idle loop with interrupts enabled (`sti; hlt` loop). Fatal failures still use
  `cli; hlt` and print no success line. The timer ISR must remain silent so normal
  boot still emits exactly one `KATANA: BOOT OK\n`.

**Reproducible commands**

- `just build` — unchanged build entry point.
- `just check-elf` — updated Limine RSDP request bytes/section-size checks still pass.
- `just check` — normal boot still emits exactly one `KATANA: BOOT OK\n`, then idles
  with timer interrupts enabled and no extra output.
- `just test-interrupts` — boot checkpoint A self-test: malformed synthetic ACPI/
  MADT rejection cases plus real discovery, PIC mask, Local APIC mapping/enable,
  and self-IPI delivery; assert `KATANA: INTR OK\n` once.
- `just test-time` — boot checkpoint B self-test: calibration, periodic timer
  interrupts, monotonic tick/uptime checks, and bounded `sti; hlt` wake test; assert
  `KATANA: TIME OK\n` once.
- `just test-exceptions`, `just test-memory`, `just test-paging` — existing
  milestones still pass unchanged.
- `just debug` — GDB/QEMU inspection of `IA32_APIC_BASE`, APIC SVR/TPR/LVT/ICR/ISR
  registers, PIC IMR, IDT external gate, `RFLAGS.IF`, and the tick counter.

**Observable acceptance criterion**

- **A.** `just test-interrupts` prints exactly one `KATANA: INTR OK\n` and halts
  after proving: real RSDP/MADT discovery succeeds; synthetic bad signature/
  checksum, truncated XSDT/MADT, entry-overrun, missing/duplicate MADT, missing BSP
  LAPIC, bad Local APIC base, and unsupported x2APIC-only cases are rejected
  deterministically; the PIC IMR reads all bits masked; the Local APIC page is
  mapped supervisor/NX/uncacheable and not usable RAM; and a self-IPI is delivered
  exactly once through the kernel IDT with the handler EOI completing and no
  unexpected/spurious vectors. In normal boot, GDB shows `IF=0` through setup and
  `IF=1` only after `BOOT OK`; checkpoint A leaves the timer masked.
- **B.** `just test-time` prints exactly one `KATANA: TIME OK\n` and halts after
  calibrating the LAPIC timer against PIT channel 2, proving the observed count is
  within the documented plausible range, periodic timer IRQs fire and are EOI'd,
  the tick counter increases monotonically, converted elapsed time agrees with the
  PIT reference within a stated tolerance, and `hlt` is woken by timer IRQs without
  any ISR serial output. In normal boot after `BOOT OK`, GDB shows `IF=1` in the
  `sti; hlt` idle loop, LVT timer unmasked in periodic mode, LAPIC ISR/EOI state
  consistent, and the tick counter advancing while COM1 output stays silent apart
  from the single success line.

**Verification checks**

- `just check-elf` asserts the updated request section (`0x108`, RSDP request in
  order), still rejects undefined symbols/relocations/forbidden sections/writable+
  executable segments, and adds no FP/SIMD instructions in the new port I/O, MSR,
  MMIO, `cli`/`sti`/`hlt`, or ISR stubs.
- `just check`, `just test-interrupts`, `just test-time`, and the existing test
  targets pass with exact serial line-count assertions, no `PANIC`/`BOOT FAIL`, and
  QEMU still alive in the expected halt/idle loop.
- GDB confirms descriptor/gate state, PIC masking, Local APIC register values, IF
  transition ordering, timer calibration result, ISR entry/return register
  preservation, and tick progression. Record actual observed MADT fields, PIC mask,
  APIC registers, calibrated timer frequency, tick counts, and tolerances in
  `docs/tutorial/04-hardware-interrupts-and-time.md` (written after acceptance,
  along with any real failures/rejected alternatives).

**Out of scope**

- SMP/AP bring-up, cross-CPU IPIs, per-CPU interrupt stacks/state, x2APIC, MSI/
  MSI-X, I/O APIC programming, PCI/device interrupt routing, and PIC remapping or
  active legacy IRQs.
- HPET, RTC, TSC/TSC-deadline clock sources, PIT interrupt delivery, wall-clock/
  calendar time, timezone, clock adjustment/slewing, and sub-tick precision beyond
  the calibrated tick/uptime API.
- Timer wheels, one-shot timers, sleep queues, scheduler preemption, context
  switching, bottom halves/threaded IRQs, locking, or message-passing work in ISRs.
- ACPI AML/DSDT parsing, power states, S5 shutdown, firmware/ACPI memory reclaim,
  SMBIOS, and tables beyond RSDP/RSDT/XSDT/MADT.
- User mode, syscalls, FP/SIMD save/restore, NMI/machine-check policy, IRQ stack
  guard pages beyond the existing stack, and dynamic runtime vector allocation/
  unregistration beyond the minimal handler registry needed here.
- Replacing existing exception behavior beyond preserving vectors 0–31 and sharing
  the external-vector frame/return path.

## Later
