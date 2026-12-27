# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone — IRQ ownership, MSI-X virtio-blk completion, and deferred work

**Learning goal.** Polling proves the virtqueue protocol, but asynchronous completion
needs an interrupt path whose ownership and work are bounded. Learn why a bare
`registerIrqHandler(vector)` is not enough: a vector needs an explicit owner and
mask/unmask lifecycle, MSI-X routes one device queue to one CPU vector, the top half
only acknowledges and records the event, and the used-ring observation, DMA lease
completion, and waiter wakeup happen in deferred task context.

**Ordered checkpoints.**

1. Add a fixed IRQ ownership layer in `src/irq.nim`: vector pool in the external
   vector range, owner busy/claim refusal, allocated (masked) -> active (unmasked)
   transitions with mask/unmask hooks, explicit mask before release, stale-handle
   rejection, vector reuse only after release, and an IRQ-owned EOI path around the
   top-half handler. Add ownership/audit counters and unregister support to
   `src/exceptions.nim`.
2. Add a bounded, allocation-free deferred-work queue in `src/deferred.nim`:
   IRQ-safe enqueue (including from an ISR), explicit overflow/drop counter, FIFO
   drain in task context, timestamped items, and waiter wakeup for a task blocked on
   an empty queue. Add a safe interrupt-wait helper so an interrupt cannot be lost
   between checking for work and `sti; hlt`.
3. Add PCI MSI-X capability discovery and table programming in `src/pci.nim`/
   `src/msix.nim`: validate table BIR/offset/length against the BAR, map the table
   window, program one vector's message address/data for the local APIC, mask/unmask
   one vector, enable/disable MSI-X, and disable INTx.
4. Extend `src/virtioblk.nim` with an explicit `vbmPoll`/`vbmInterrupt` mode
   (`vbmPoll` stays the default and existing `just test-hw` remains the polled
   reference). In interrupt mode: allocate one IRQ object, program MSI-X vector 0,
   set `queue_msix_vector = 0` with readback, keep the vector masked until the handler
   and queue are ready, and unmask only after `DRIVER_OK`. The top half reads the
   virtio ISR status and enqueues a deferred completion item; the deferred path
   observes the used entry, completes DMA chain references, copies/validates the
   result, and records interrupt-entry-to-exit plus interrupt-to-deferred latency.
5. Add `src/irqtest.nim`, `tools/boot/test-irq.sh`, and `just test-irq`: cover IRQ
   ownership/mask/release/reuse and deferred enqueue/drain/wake behavior, then live
   virtio-blk MSI-X reads/writes, a completion that happens while the vector is masked
   before unmask, a pending interrupt delivered after reset, masked-vector teardown,
   and vector reuse after shutdown.
6. Update `docs/phase0-contract.md`, refresh the hardware-subsystems research baseline,
   and write `docs/tutorial/10-irq-ownership-and-msix.md` from observed serial output,
   register values, and symbol addresses.

**Reproducible commands.**

- `just check`
- `just test-irq`
- `just test-hw`
- `just test-all`

**Acceptance criterion.** `just check` and `just test-all` are green; the new suite
prints `KATANA: IRQ OK` exactly once per variant; polled virtio-blk still prints
`KATANA: VIRTIO OK`; the interrupt-mode driver completes live reads and writes with
nonzero IRQ and deferred counts, confirms DMA leases are released on shutdown, and
survives the completion-before-unmask and reset-with-pending-interrupt races without
an unhandled IRQ or leak.

**Verification checks.**

- Ownership: duplicate owner claim is refused and counted; double unmask and release
  while active are refused; masking during an active vector and masking with a
  failing hook are observable; a stale handle cannot unmask an unrelated new claim;
  vector IDs are reused only after release; an IRQ delivered while allocated/masked
  is counted as masked-spurious, does not call the owner, and still sends EOI.
- Deferred: a full queue rejects new items and increments overflow; FIFO order and
  per-item timestamps hold; draining from interrupt context is refused/counted; an
  item enqueued from an ISR wakes a blocked worker task and the callback runs in that
  task with a nonzero wake-to-run delay.
- MSI-X: capability fields match QEMU's virtio-blk table size; programmed message
  address/data read back; vector mask/unmask and function enable/disable read back;
  teardown disables MSI-X and releases the IRQ handler.
- Driver: interrupt-mode read/write data matches the polled baseline and the host-side
  disk check; `just test-hw` and `just test-all` remain green; normal boot still emits
  exactly one `KATANA: BOOT OK` and no runtime `KATANA: IRQ` diagnostic.

**Out of scope.**

- Multi-inflight requests, queue depth changes, indirect descriptors, flush, or
  automated timeout/reset recovery beyond the existing single-request path.
- A full scheduler-visible I/O wait queue, priority inheritance, or changing blocking
  wake semantics; the deferred worker uses the existing block/wake primitive.
- SMP, per-CPU vector routing, I/O APIC/MSI (non-X), interrupt priorities, or
  interrupts for devices other than queue 0 of the virtio-blk test device.
- IOMMU/DMA remapping, user-mode drivers, capability-enforced device delegation, or
  formal verification.

## Later
