# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone — notification policy and completion observability

**Learning goal.** Polling and interrupts are two policies on the same virtqueue, not
two separate drivers. Learn how to expose that choice at the queue boundary, add a
hybrid mode that polls briefly before sleeping on the interrupt, and measure the
work-versus-waiting split (submit, first completion, poll spins, ISR entry/exit,
deferred completion, errors) without dynamic allocation or formatting inside an ISR.

**Ordered checkpoints.**

1. Introduce a shared queue notification policy seam in `src/virtioblk.nim` (and
   helpers in `src/virtio.nim` where the queue contract belongs): `poll`, `interrupt`,
   and `hybrid`, selected explicitly at init. Poll and interrupt keep their existing
   single-request contract; hybrid spins for a bounded configurable budget and then
   falls back to the owned-IRQ wait path. Keep poll as the default and leave dynamic
   mode switching out of this milestone.
2. Add allocation-free, bounded completion observability on the block device: request
   sequence, submit timestamp, first-completion timestamp, last/max used index, poll
   spins, interrupt count, ISR entry/top-half duration, interrupt-to-deferred latency,
   wake-to-completion latency, timeout/error counts, and a small fixed latency histogram
   or min/last/max summary. Record only scalar stores/fences in interrupt context; no
   dynamic buffers, printing, or formatting from an ISR. Expose a snapshot for tests and
   document which timestamps remain zero when a mode's path is not exercised.
3. Add a pure, deterministic policy/counter model (e.g. `src/notifymodel.nim`) testable
   with injected timestamps: hybrid budget expiry transitions from poll to interrupt
   wait, early completion stays on the poll path, counters saturate/add without
   overflow, histograms ignore out-of-range samples, and snapshots preserve no-negative
   time deltas. Keep it allocation-free and directly used by `src/virtioblk.nim`.
4. Extend `src/irqtest.nim` or add `src/notifytest.nim` plus `tools/boot/test-notify.sh`
   and `just test-notify`: cover the deterministic model, then run live virtio-blk
   reads/writes in poll, interrupt, and hybrid modes against a disposable 1 MiB disk;
   verify data and host-side disk checks, poll exercises zero IRQs, interrupt exercises
   nonzero IRQ/deferred counts, hybrid exercises its configured path, timeout/error
   counters stay zero, and shutdown releases all leases and IRQ/MSI-X state in every
   mode. Report a compact per-mode timing/poll/interrupt summary from serial output.
5. Refresh `docs/phase0-contract.md` for the new test target and update the
   hardware-subsystems research baseline. Write `docs/tutorial/11-notification-policy-and-observability.md`
   from observed serial diagnostics, counters, and QEMU behavior.

**Reproducible commands.**

- `just check`
- `just test-notify`
- `just test-irq`
- `just test-hw`
- `just test-all`

**Acceptance criterion.** `just check` and `just test-all` are green; the new suite
prints `KATANA: NOTIFY OK` exactly once per variant; poll, interrupt, and hybrid
virtio-blk all complete live reads/writes with matching host-side disk data and zero
leaked DMA leases; the deterministic model proves the hybrid handoff and counter
invariants; existing poll and interrupt suites remain green.

**Verification checks.**

- Shared contract: one submit/complete API drives all three modes; mode selection is
  explicit at init; poll mode leaves interrupt/MSI-X state unclaimed; interrupt and
  hybrid release IRQ/MSI-X state on shutdown and on failed init.
- Observability: after a normal request, submit and first-completion timestamps are
  nonzero and ordered; poll mode reports poll spins with zero interrupts; interrupt
  mode reports nonzero IRQ/deferred counts and nonzero top-half/deferred latencies;
  timeout/error counts remain zero; snapshot reads take an IRQ-safe copy and never
  expose a negative delta.
- Hybrid: a deterministic injected-clock test proves a completion before budget expiry
  stays on polling and budget expiry enters the interrupt wait; live hybrid completes
  and its counters identify which path ran.
- Regression: `just test-hw` still reports `KATANA: VIRTIO OK`, `just test-irq` still
  reports `KATANA: IRQ OK`, normal boot still emits exactly one `KATANA: BOOT OK`, and
  no runtime `KATANA: IRQ`/`KATANA: NOTIFY` failure diagnostics appear.

**Out of scope.**

- Dynamic runtime switching or a latency-window/DPAS-style heuristic; this milestone
  fixes the mode and budget explicitly and leaves policy switching for later.
- Multi-inflight requests, queue-depth changes, indirect descriptors, flush,
  scatter-gather, or automated timeout/reset recovery.
- A scheduler-integrated blocking I/O wait or priority inheritance; hybrid still uses
  the existing `waitForInterruptUnless` helper.
- Multiple vectors, queues, or devices, I/O APIC/MSI (non-X), SMP, IOMMU, user-mode
  drivers, or a general tracing subsystem with file output.

## Later
