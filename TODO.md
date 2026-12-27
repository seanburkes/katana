# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone — DMA lease epochs and queued-descriptor authority

**Learning goal.** A `leased` bit proves only that a frame was handed to a device; it
does not prove that the device can no longer touch it. Learn why "stop requested" or
"one completion observed" is false finality when descriptors are queued, by encoding
per-frame device authority as an explicit epoch-tagged state machine and by making
reclamation wait for a device-reset retirement barrier.

**Ordered checkpoints.**

1. Add a pure lease-authority state machine (`Free -> Leased -> Queued -> Retiring ->
   Retired -> Free`) in `src/dmaauthority.nim`. Transitions: allocate, publish a
   descriptor-chain/queue reference, complete a reference, begin retire on stop/reset
   request, confirm reset barrier, release. Reject invalid transitions, double refs,
   stale epochs, and release while `Queued`/`Retiring`.
2. Extend `src/memory.nim`'s static DMA lease table with a monotonic lease epoch and
   per-lease authority state plus a 64-bit reference-chain mask. Keep `freeFrame()`
   refusing any leased frame; make `dmaLeaseRelease()` accept a `(phys, epoch)` token
   and refuse while queued or retiring.
3. Wire `src/virtioblk.nim` to the token API: publish a ring-ownership reference when
   the queue is enabled, publish chain 0 for the request/data frames before the
   availability publish and notify, complete chain 0 only after the used entry is
   observed, begin retire on teardown/timeout paths as needed, and confirm the reset
   barrier only after status 0 is read back. Never free frames before release succeeds.
4. Add `src/leasetest.nim` with deterministic model tests (submit/complete, timeout,
   late used entry after stop requested, reset barrier, stale epoch, queue reference,
   handoff/reuse, illegal transitions) and allocator-level tests. Add
   `tools/boot/test-leases.sh` and `just test-leases`.
5. Extend `tools/boot/test-hw.sh`'s virtio-blk variant to assert the live driver keeps
   ring frames queued while active and leaves zero leases after shutdown, while keeping
   the existing partial-init leak checks.
6. Update `docs/phase0-contract.md`, refresh the hardware-subsystems research baseline,
   and write `docs/tutorial/09-dma-lease-epochs.md` from observed output.

**Reproducible commands.**

- `just check`
- `just test-leases`
- `just test-hw`
- `just test-all`

**Acceptance criterion.** `just check` and `just test-all` are green; the lease
self-test prints `KATANA: LEASE OK` exactly once; the hardware self-test boot reports
`KATANA: VIRTIO OK` with the queue/active lease invariants checked; no leak or stale
epoch is accepted by the lease table.

**Verification checks.**

- Model: stopping a queue while a chain is queued refuses release/free, a late used
  entry does not permit release until the reset barrier is confirmed, and a stale
  `(phys, epoch)` token cannot mutate a reused lease slot.
- Allocator: `freeFrame()` refuses `Leased`, `Queued`, `Retiring`, and `Retired`
  frames; release refuses `Queued`/`Retiring`; epochs are nonzero and distinct across
  reuse; table exhaustion fails cleanly.
- Driver: while `virtioBlkInit()` is ready, three ring frames are `Queued` and the
  request/data frames return to `Leased` after each completion; `virtioBlkShutdown()`
  resets the device, confirms the barrier, and releases all five leases.
- ELF/symbols and normal boot smoke remain unchanged (`KATANA: BOOT OK` once).

**Out of scope.**

- Multi-inflight requests, descriptor chains beyond the existing three-descriptor
  request, queue-depth changes, flush, timeout-triggered automated reset, or a deferred
  completion task.
- IOMMU remapping, DMA direction/permission tags, capability tokens, or device
  ownership beyond the current single-device static pool.
- Interrupts/MSI-X, PAT/write-combining, or a kernel VA allocator.
- Formal proof; the model tests are executable state exploration only.

## Later
