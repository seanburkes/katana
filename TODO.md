# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone — Multi-entry virtqueue, flush, and timeout/reset recovery

**Learning goal.** Extend the single-request virtio-blk path to a small
multi-inflight split virtqueue: fixed descriptor chains, multiple outstanding
requests tracked in a bounded table, multi-sector requests, a flush request, and
a bounded timeout that resets the device, retires DMA authority, releases the
frames, and reinitializes the device. The invariant being learned is that a
used-ring entry or a stop request is not a reclamation barrier; only a confirmed
device reset retires whatever the device might still access.

**Ordered checkpoints.**

1. Add a pure queue/slot model (`src/vqmodel.nim`): ring-index masking/wrap,
   per-slot descriptor-chain heads, and the fixed in-flight slot table with
   generation-tagged handles, complete/reap/stale-handle rules.
2. Raise the queue to 16 descriptors with 4 static chains of 3 descriptors
   (request header, data, status) and per-chain request/data DMA frames leased
   at init. Track in-flight chains in a fixed table and consume used entries in
   used-ring order, mapping `usedId` back to its chain slot.
3. Expose multi-inflight submit/wait/reap APIs while preserving the existing
   single-request helpers (`virtioBlkReadSector`, `virtioBlkWriteSector`,
   `virtioBlkSubmitReadSector`, `virtioBlkWaitCompletion`) on top of them.
   Keep interrupt mode's top-half/deferred split working for several active
   chains.
4. Support multi-sector chained requests (1–8 sectors within one 4 KiB data
   frame) with bounds/capacity checks and a one-sector fast path. Add
   `VIRTIO_BLK_T_FLUSH` (type 4) with the request-status completion contract.
5. Add bounded timeout recovery: on spin/wait exhaustion mark in-flight chains
   to retire, write `FAILED` and reset status 0, wait for reset confirmation,
   retire every lease, release/free frames, and reinitialize the device. Keep
   device reset, recovery, and transport close idempotent. Add a test-only
   stalled-submission hook and shortened poll limit so the timeout path is
   deterministic under QEMU.
6. Add `src/queuetest.nim` and `tools/boot/test-queue.sh` with a pure model
   variant and a live variant covering multi-sector I/O, several in-flight
   chains, ring/slot wraparound, flush durability observation on the host disk,
   timeout reset/reinit with no leaked leases/frames, and repeated shutdown.
   Update existing lease-count expectations in hw/irq/notify tests.

**Reproducible commands.**

```sh
just check
just test-queue
just test-all
```

**Acceptance criterion.**

- `just check` stays green.
- `just test-queue` prints exactly one `KATANA: QUEUE OK`, verifies the model
  variant, runs live multi-inflight/multi-sector/flush/timeout-recovery cases,
  and the host checks the disposable disk after QEMU terminates.
- `just test-all` passes every existing suite after the lease-count updates.

**Verification checks.**

- Model: ring slot masking across index wrap, descriptor head bounds, handle
  generation stale rejection, complete/reap idempotence, inflight capacity.
- Live: 8-sector write/read pattern, 4 simultaneous in-flight chains with a 5th
  rejected `vbBusy`, completion in used-ring order, `availIdx`/`usedIdx`
  wrapping past queue size, flush signature present on the host disk after
  QEMU termination, stalled request hits `vbTimeout`, recovery count increments,
  leases return to `3 queued + 2*4 leased` with none retiring/leaked, a normal
  request succeeds after recovery, and double `virtioBlkShutdown` is safe.
- Existing hardware, IRQ, notification, and lease suites remain green.

**Out of scope.** Indirect descriptors, multiqueue, hot-unplug, descriptor
chaining beyond the fixed 3-descriptor chains, a filesystem/block consumer,
IOMMU-backed DMA, dynamic notification-policy switching, and proving host
write-cache durability (flush completion is observed; host-disk persistence is
reported as observed under QEMU).

## Later
