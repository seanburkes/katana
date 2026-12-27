# Hardware Subsystems & VirtIO Research Notes

Working research log for device discovery, MMIO ownership, DMA-based I/O, and
device-side isolation in Katana. This is not a roadmap commitment: the
near-term targets are the shortlist most relevant now, while later targets
record work that needs a concrete prerequisite first.

Last prioritized: 2026-12-27. Sources include arXiv preprints through December
2026, FAST '26, USENIX ATC '25, and the primary VirtIO/PCIe/ACPI/Limine
specifications.

## Current Katana baseline

The completed hardware-subsystems, DMA-authority, IRQ/MSI-X, notification
policy, multi-entry virtqueue, and PAT/VA/console milestones
(`docs/tutorial/08-hardware-subsystems-and-virtio.md`,
`docs/tutorial/09-dma-lease-epochs.md`,
`docs/tutorial/10-irq-ownership-and-msix.md`,
`docs/tutorial/11-notification-policy-and-observability.md`,
`docs/tutorial/12-multi-entry-virtqueue-and-recovery.md`, and
`docs/tutorial/13-pat-va-console.md`) give us the device path:

- **Framebuffer and console (`src/framebuffer.nim`, `src/console.nim`,
  `src/font8x16.nim`).** The Limine framebuffer response is validated as
  untrusted HHDM data; mode, pitch, masks, and a type-7 memory-map cross-check
  are validated. The scanout is mapped explicitly through an allocated VA
  window with `cpWriteCombining` (PAT5; PTE flags `0x0088` = PAT+PWT) after
  checking CPUID PAT support and the observed Limine `IA32_PAT` layout
  (`0x0000010500070406`: WB/WT/UC-/UC/WP/WC/UC/UC). Bounded
  `putPixel`/`readPixel`/`fillRect` helpers handle 32bpp RGB masks. Reported QEMU
  mode: 1280x800, pitch 5120, 32bpp, physical base `0x80000000`, framebuffer VA
  `0x0000004000001000` after the APIC's page at `0x0000004000000000`. A bounded
  8x16 ASCII bitmap console renders with clipping, newline/carriage-return/tab,
  and one text-row scrolling, with serial fallback when no framebuffer is
  available; normal boot still does not initialize it. There is no keyboard
  input, ANSI parsing, or rich font support.
- **Kernel VA windows (`src/va.nim`).** A fixed-capacity (32-window) first-fit
  allocator owns the 64 GiB arena at `0x0000004000000000` with page-granular
  aligned reservations, explicit release, generation-tagged handles, and rollback
  on failed maps. Framebuffer, PCIe ECAM, APIC, VirtIO BARs, MSI-X tables, and
  paging test mappings all use it; no fixed per-device VA constants remain.
- **ACPI MCFG and PCIe ECAM (`src/acpi.nim`, `src/pci.nim`).** The XSDT/RSDT
  walk now validates an optional MCFG table and exposes bus allocations.
  `pciInit()` maps the segment-0 allocation at fixed VA `0x5100000000`
  uncacheable, bounds-checks every BDF/offset access, probes 32/64-bit BARs
  with memory decode temporarily disabled, and walks a bounded capability
  chain. QEMU `q35` exhibits seven devices, including VirtIO block functions at
  `0:3.0` (boot disk) and `0:4.0` (test disk), both `1af4:1001`.
- **VirtIO transport and block driver (`src/virtio.nim`, `src/virtioblk.nim`,
  `src/vqmodel.nim`).** Modern VirtIO 1.x PCI vendor capabilities
  (common/notify/ISR/device), `VIRTIO_F_VERSION_1`, and `VIRTIO_BLK_F_FLUSH`
  are required; legacy I/O-port transport is rejected. BARs are mapped at fixed
  per-bar VAs (`0x5200000000 + bar * 0x1000000`). The static split virtqueue is
  size 16 with four fixed 3-descriptor chains and eleven leased frames (three
  ring frames plus request/data frames per chain). `src/vqmodel.nim` holds the
  pure ring-slot, used-id mapping, sector-span, and generation-tagged in-flight
  slot model. Up to four requests may be outstanding: `virtioBlkSubmitRead`,
  `virtioBlkSubmitWrite`, and `virtioBlkSubmitFlush` return handles,
  `virtioBlkWaitHandle` waits on a handle, `virtioBlkCopyReadData` copies a
  completed read, and `virtioBlkReleaseHandle` reaps the slot; the old
  single-request helpers remain wrappers. Requests support 1–8 sectors inside
  one 4 KiB data frame, and flush uses `VIRTIO_BLK_T_FLUSH` with a two-descriptor
  chain. Completions are consumed in used-ring order and mapped through the
  chain head. Poll mode remains the default: completion is observed by spinning
  on `used.idx` with explicit acquire/release helpers and a bounded spin count.
  Interrupt mode is explicit (`vbmInterrupt`): it claims one IRQ object,
  programs MSI-X vector 0 for queue 0 (`queue_msix_vector = 0` read back,
  `msix_config = 0xFFFF`), keeps the vector masked until the handler and queue
  are ready, and unmasks only after `DRIVER_OK`. The top half reads the virtio
  ISR status and enqueues a deferred completion item when any chain is active;
  task context drains the used entries, completes DMA chain references,
  validates status, and copies data. Hybrid mode (`vbmHybrid`) uses the same
  submit/complete contract, spins for a bounded configured budget
  (`DefaultHybridPollBudget` 4096 in `src/notifymodel.nim`) and falls back to
  the owned-IRQ wait when the budget expires. `src/notifymodel.nim` defines the
  allocation-free completion counters and fixed latency histogram exposed by
  `virtioBlkNotifySnapshot()`. Timeout exhaustion writes `FAILED` and status 0,
  confirms the reset barrier on every lease, releases/frees frames, and
  reinitializes the device with fresh epochs while preserving stats and recovery
  counters; shutdown and recovery are idempotent. There is still no indirect
  descriptor, scatter-gather beyond the fixed three-descriptor chains,
  multiqueue, or hot-unplug support.
- **IRQ ownership, MSI-X, and deferred work (`src/irq.nim`, `src/msix.nim`,
  `src/deferred.nim`, `src/pci.nim`, `src/exceptions.nim`).** A fixed pool of
  external vectors (`0x40-0x5F`) is claimed through IRQ objects with one owner,
  explicit `masked -> active -> masked -> release` lifecycle, mask/unmask hooks,
  stale-handle rejection, vector reuse only after release, and an IRQ-owned EOI
  around the top-half handler. Audit counters record duplicate claims, bad
  transitions, stale handles, hook failures, masked deliveries, handler calls,
  and top-half duration. PCI MSI-X capability parsing validates table/PBA
  BARs, maps only the table pages at a per-BDF fixed VA, and programs/masks one
  vector with readback plus function enable/disable and INTx disable. The
  deferred queue is capacity 16, allocation-free, IRQ-safe on enqueue (including
  from an ISR), reports overflow, drains FIFO in task context, and wakes a task
  blocked on an empty queue. Still absent: I/O APIC or non-MSI-X MSI, multiple
  device vectors/queues, per-vector budgets, and scheduler-integrated blocking
  I/O waits beyond the existing `sti; hlt` helper.
- **DMA ownership (`src/memory.nim`, `src/dmaauthority.nim`).** A static
  64-slot lease table hands out epoch-tagged `(phys, epoch)` tokens and tracks
  each frame's authority state (`Free`, `Leased`, `Queued`, `Retiring`,
  `Retired`) with a 64-bit descriptor-chain/queue reference mask.
  `dmaLeaseAlloc()` allocates/zeroes and leases; `dmaLeasePublish()` records a
  chain or queue attachment; `dmaLeaseComplete()` retires an observed
  completion; stop/reset requests move to `Retiring`; only a confirmed device
  reset moves leases to `Retired` and clears outstanding references.
  `dmaLeaseRelease()` refuses queued, retiring, stale-epoch, and double
  releases and does not free the frame itself; `freeFrame()` refuses every
  leased state. Virtio-blk publishes queue ownership for its ring frames and
  per-chain-slot references for request/data frames, confirming the reset
  barrier before teardown or timeout recovery. `just test-leases` covers
  deterministic model and allocator cases; failed init, timeout recovery, and
  repeated shutdown paths prove no leaks. There is no IOMMU, no
  permission/direction tag, and no deferral of frees outside the driver's own
  reset path.
- **Platform.** Single-CPU x86-64, QEMU `q35`/OVMF, static kernel VA arena,
  preemptive tasks and SPSC
  message queues, one-shot APIC timer, xAPIC with MSI-X on one virtio-blk queue
  vector, no I/O APIC/MSI, no user mode, no address spaces, no SMP, and no
  capability enforcement. Normal boot remains silent on COM1 (`BOOT OK` once)
  and does not initialize devices.

Good targets must stay static/allocated-bounded (or explicitly define frame
ownership), be testable under QEMU with disposable images, and name the
hardware or software invariant they teach.

## Prioritization lens

Rank targets against these goals first:

1. **DMA correctness and ownership** — no device access after a buffer handoff
   or teardown; explicit authority for queued descriptors, bounce buffers, and
   asynchronous completions; reset is part of the protocol, not an afterthought.
2. **Determinism and notification policy** — bounded ISR work, observable
   completion/wake latency, and a principled choice among polling, interrupts,
   and hybrid waiting under contention.
3. **Isolation and least authority** — IOMMU-mediated DMA, per-device MMIO
   windows, IRQ/vector ownership, and eventually sub-page device-register
   delegation instead of whole-page kernel-bypass exposure.
4. **Simplicity and verifiability** — small state machines, testable leases and
   queues, host-side image checks, and model/proof work that starts from a tiny
   executable model rather than a Linux-scale framework.

Secondary lenses for later: virtualized I/O extensions, accelerator/SVA memory
sharing, cache-policy performance, and formal verification of driver lifecycles.

Suitability legend:

- **High** — directly useful in the current single-CPU fixed-pool kernel; small
  testable seam now.
- **Medium** — needs one adjacent feature (IOMMU, user mode, a second device,
  or an interrupt ownership seam) to become concrete.
- **Low** — needs a missing architectural pillar (ring 3/address spaces, SMP,
  CHERI/IOMMU hardware, coherent interconnects, or formal tooling); keep as a
  design constraint or watch-list item.

## Targets at a glance

| Horizon | Rank | Target | Suitability now | First seam / gate |
| :--- | ---: | :--- | :--- | :--- |
| Near | 1 | DMA reclamation finality, epochs, and queued-descriptor authority | High | Extend `memory.nim` leases with epochs + outstanding-descriptor tracking and deterministic lifecycle tests; read Quietus/dmaplane |
| Near | 2 | IRQ ownership objects, one MSI-X virtio-blk vector, bounded top-half/deferred completion | High | Replace bare vector registration with IRQ descriptors/allocator; enable one queue vector after device reset rules are pinned |
| Near | 3 | Poll/interrupt/hybrid notification policy with completion/wait observability | High | Add a per-queue mode + latency/first-completion counters and counters around `virtioBlk` polling; read DPAS and Linux I/O-stack analysis |
| Near | 4 | Multi-entry virtqueue, in-flight requests, flush, indirect/scatter-gather, timeout/reset recovery | High (subset Medium) | Queue depth > 1, descriptor chains, `VIRTIO_BLK_T_FLUSH`, bounded timeout and reset/reinit with host verification |
| Near | 5 | ~~PAT/write-combining framebuffer, kernel VA allocator, minimal text console~~ (done in milestone 13) | Done | `cpWriteCombining` verified against PAT layout; fixed VAs replaced by `src/va.nim`; console covered by `just test-console` |
| Mid | 6 | IOMMU-backed DMA remapping (VT-d/AMD-Vi) + IOVA map/unmap + DMA frame pools | Medium–High | First map only leased frames for virtio-blk; fault-injection test with an unmapped DMA address; measure IOTLB cost |
| Mid | 7 | Reusable VirtIO transport + second device (`virtio-rng` then `virtio-net`/`vsock`) | Medium | Extract queue/feature/notification seams; one extra device with separate queues; no shared-queue host frameworks yet |
| Mid | 8 | Interrupt/vector isolation, budgets, and scheduler-visible latency contracts | Medium | Per-vector budget/mask ownership and ISR latency telemetry; one device IRQ integrated with one-shot scheduler and deferred work |
| Mid | 9 | Capability-shaped device authority (IRQ, MMIO window, DMA lease tokens) | Medium | Explicit token objects around IRQ/MMIO/DMA; static ownership checks/invariants before any user-mode driver delegation |
| Far | 10 | Sub-page MMIO capabilities, protected user-space drivers, and kernel-bypass sharing | Low–Medium | Needs user mode/address spaces + capability hardware (CHERI-style) or IOMMU/PKS-like mediation; read CAPIO, Safe Sharing, Lauberhorn |
| Far | 11 | Verified driver-lifecycle core and driver isolation attack-surface analysis | Low–Medium | Start with Lean/model state-machine for DMA/queue/reset; later map/verify a small NIC/block driver core; read Quietus, Pancake, Theseus, SoK |
| Far | 12 | Coherent-interconnect/programmed-I/O device model | Low | Needs CXL/coherent accelerator hardware; use as a design lens for MMIO/DMA APIs and measurement methodology |
| Far | 13 | Accelerator/GPU shared virtual addressing and driver observability | Low | Needs user mode, address spaces, GPU/accelerator device; read Lodger, UMA sharing study, GHOST Driver |
| Far | 14 | Paravirtual I/O extensions and guest/host device offload (if Katana hosts guests) | Low | Needs a hypervisor/guest model; watch virtio-ndp, EXO, cross-IP coalescing, vsock-net |

## Near-term targets

### 1. DMA reclamation finality, epochs, and queued-descriptor authority

**Idea.** The current lease table proves "this frame was leased and not freed",
but it does not capture *when all operations that could still access the frame
have retired*. Recent work names the missing property **false finality**:
requesting a stop or observing one completion does not mean queued descriptors,
asynchronous callbacks, or deferred copybacks can no longer touch the buffer.
Quietus formalizes **authority-set finality** in Lean and builds a verified
checker that analyzes reconstructed driver lifecycles against each DMA
provider's retirement guarantees; applied to Linux and Zephyr it found 32
machine-checked violations across 29 drivers. `dmaplane` takes the complementary
systems view: make buffer orchestration an explicit kernel layer with lifecycle
management, completion-safe flow control, and teardown under load.

**Why Katana.** Our milestone is already explicit about leases and reset-before-
release for the single in-flight request case, but the moment virtio-blk has
more than one descriptor or a stop/reset path that can race a completion, the
"one request at a time" argument disappears. A small epoch/authority state
machine is the cheap next step, and the Quietus result is a concrete warning
that "we stopped the queue" is not a reclamation proof.

**Concrete probes.**

- Add an epoch or generation to each DMA lease and record which descriptor
  chain(s) may still reference each frame. Release requires either (a) all
  used entries with that epoch observed and the device reset, or (b) a
  documented device-reset retirement barrier with a test that proves it.
- Define a small authority state machine per frame (`Free`, `Leased`,
  `Queued`, `Retiring`, `Released`) and write deterministic model tests for
  submit/complete/timeout/reset/handoff sequences, including "stop requested
  but a used entry arrives later".
- Add a test that calls `freeFrame()` while a second descriptor is still queued
  and while a reset is in flight; require refusal until the device stops or the
  queue is quiesced. Keep the existing partial-init/shutdown leak checks.
- If multi-inflight requests are introduced (target 4), make completion events
  and deferred reclamation explicit rather than freeing in the submitter's
  stack frame.

**Reading.**

- **Quietus: Detecting False Finality in DMA Buffer Reclamation** —
  [arXiv:2612.04862](https://arxiv.org/abs/2612.04862) (Dec 2026). Lean model
  of authority-set finality, checker for Linux/Zephyr, reproduced violations.
- **The DMA Streaming Framework: Kernel-Level Buffer Orchestration for
  High-Performance AI Data Paths** —
  [arXiv:2603.10030](https://arxiv.org/abs/2603.10030) (v2 Mar 2026).
  `dmaplane` as an explicit UAPI for ring command channels, DMA buffer
  lifecycle, cross-device sharing, NUMA placement, flow control, and teardown.
- **Asterinas: A Linux ABI-Compatible, Rust-Based Framekernel OS with a Small
  and Sound TCB** —
  [arXiv:2506.03876](https://arxiv.org/abs/2506.03876) (USENIX ATC 2025).
  `DmaStream`/`DmaCoherent` only over untyped memory, and a DMA mapping pool to
  reduce IOTLB churn.

**Gate to promote.** Promote immediately before multi-inflight virtio-blk or
before any path that can free a buffer without resetting the device; keep the
first version as executable state tests, not a proof project.

### 2. IRQ ownership objects, one MSI-X virtio-blk vector, and bounded completion handling

**Idea.** The next device mechanism is asynchronous completion. Rather than
calling a bare `registerIrqHandler(vector)`, give each device an explicit IRQ
object: owner, vector, mask/unmask authority, acknowledgement/EOI path,
lifetime, and a policy for top-half vs deferred completion. For virtio-blk,
enable one MSI-X vector for queue 0, keep a bounded top half that only
records/acknowledges completion, and move buffer reclamation or wakeups to a
deferred task. The hardware-interrupt research note already identifies this as
the next stage after poll-first VirtIO; recent interrupt-isolation work shows
why minimizing and isolating interrupt interference matters even on general-
purpose kernels.

**Why Katana.** Polling proved the queue protocol, so an interrupt path can now
be tested against a known-good polling baseline. Our current IRQ system has
global vector registration and no per-device ownership or budget, and the
scheduler is preemptive on a single CPU; a badly bounded ISR directly threatens
the scheduling latency invariants from milestones 06–07.

**Concrete probes.**

- Add an IRQ descriptor/vector allocator that owns one vector per device queue;
  refuse duplicate claim, unmask only after the handler and device are ready,
  and require an explicit release/reset sequence before vector reuse.
- Add MSI-X capability discovery to `src/pci.nim` (table/PBA BARs, vector
  table entry address/data/vector control), program one entry for the
  virtio-blk queue, mask INTx, and verify the ISR sees only the expected
  completion.
- Keep the top half bounded: acknowledge/clear ISR, record queue state and
  completion index, and wake a deferred completion path; measure interrupt
  entry-to-exit and interrupt-to-task-wake latency separately.
- Test a race where a completion arrives between polling and interrupt
  enabling, a spurious interrupt after reset, and an interrupt while the
  vector is masked during teardown.

**Reading.**

- **DPAS: A Prompt, Accurate and Safe I/O Completion Method for SSDs** —
  FAST '26, [USENIX page](https://www.usenix.org/conference/fast26/presentation/seo),
  DOI [10.69025/fast.2026.279626](https://doi.org/10.69025/fast.2026.279626).
  Shows polling/interrupt/hybrid trade-offs and CPU-contention failure modes.
- **Towards Deterministic Sub-0.5 us Response on Linux through Interrupt
  Isolation** — [arXiv:2509.03855](https://arxiv.org/abs/2509.03855) (v7 Oct
  2025). Dedicated APIs to reduce timer/IPI interference and jitter.
- Existing Katana
  [`docs/research/hardware-interrupts-time.md`](hardware-interrupts-time.md)
  targets 4 and 6 (vector ownership, ISR telemetry, deferred work, MSI-X).

**Gate to promote.** Promote after target 1's teardown rules are clear and
poll-first virtio-blk remains green; enable interrupts one queue/device at a
time, never by default for all devices.

### 3. Poll/interrupt/hybrid notification policy and completion observability

**Idea.** "Should this queue poll, take interrupts, or sleep-then-poll?" is a
runtime policy question, not a per-driver constant. DPAS tracks recent I/O
latency for hybrid polling and dynamically switches among polling, interrupts,
and a latency-informed sleep-then-poll mode; it reports lower CPU usage than
Linux hybrid polling and YCSB gains under CPU/I/O interference. `Behind a
Simple Read` decomposes a Linux buffered read into work, processing time, and
critical-path wait, showing that device waiting dominates SSD cold reads and
modeling first-completion wait and completion capacity across layers. For
Katana, the useful seam is a queue-level notification mode plus explicit
completion/wait accounting.

**Why Katana.** We have no numbers yet for our polled virtio-blk path: spin
count, completions per slice, wake-to-run latency, or cost of a false wake.
Without counters and a policy seam, adding interrupts can only be judged by
"it works", not by a measurable latency/CPU trade-off. DPAS is a strong
argument for keeping polling and interrupts on the same queue interface and
switching based on observed latency/contention rather than choosing once.

**Concrete probes.**

- Add a `NotificationMode = poll | interrupt | hybrid` field/service at the
  virtqueue boundary with one shared submit/complete API. Start with explicit
  boot-time selection and no dynamic switching.
- Record per request/queue: submit timestamp, first completion, used index,
  poll spins, interrupt count, ISR entry/exit TSC, completion-to-wake latency,
  and timeout/error counts. Report max/last/p50-style buckets statically
  without dynamic allocation.
- Use the counters to compare polling vs interrupt under idle and CPU
  contention, then add a simple latency-window heuristic (analogous to PAS) as
  a later milestone; keep the policy deterministic in self-tests with injected
  timestamps.
- Model "device waiting" separately from software queue work in the test
  harness so a slow path is visible instead of hidden in a single elapsed time.
- Treat observability as first-class but bounded: GHOST-Driver's kernel-side
  submission breakdown (ioctl, buffer validation, fence, ring, DMA scheduling,
  interrupt fence) is a useful checklist for what would be hidden if we only
  instrumented user-visible completion.

**Reading.**

- **DPAS** — FAST '26, [USENIX page](https://www.usenix.org/conference/fast26/presentation/seo).
  PAS uses the two most recent I/Os to adjust hybrid sleep duration; DPAS
  switches among polling, interrupts, and PAS. Reports 21 percentage-point CPU
  reduction vs Linux hybrid polling for 4 KB random reads and 9%/5% YCSB gains.
- **Behind a Simple Read: Understanding Work and Waiting in the Linux I/O
  Stack** — [arXiv:2610.10137](https://arxiv.org/abs/2610.10137) (v2 Oct 2026).
  Buffered-read decomposition, folio/bio/request wait chain, first-completion
  and completion-capacity model (median absolute prediction error <= 7.43%).
- **GHOST Driver** — [arXiv:2611.03649](https://arxiv.org/abs/2611.03649)
  (Jul 2026). eBPF-based kernel-side GPU driver latency breakdown across six
  submission stages; single-author preprint, useful as an instrumentation
  design checklist rather than a scored result.
- **Adios to Busy-Waiting for Microsecond-scale Memory Disaggregation** —
  EuroSys 2025, [DOI:10.1145/3689031.3717475](https://doi.org/10.1145/3689031.3717475).
  Polling vs yielding/notification tail-latency context.

**Gate to promote.** Promote when target 2's interrupt path exists and the
polling baseline has counters; do not add dynamic switching before both modes
share one queue contract and deterministic tests.

### 4. Deeper virtqueue, flush, descriptor chains, and timeout/reset recovery

**Idea.** Our queue has depth 8 but only one descriptor chain in flight and
only one 512-byte sector per request. The next protocol milestone is a genuinely
usable block driver: claim multiple descriptors, use indirect descriptors or
scatter-gather chains for multi-sector I/O, expose flush semantics for
durability, and define timeout/reset/reinitialization so a wedged device cannot
leak leases or leave stale descriptors. Paravirtual storage research (EXO's
eBPF-extended virtio-blk and host-side vhost paths) explains why the queue and
notification boundary matters, while Quietus supplies the reclamation rules.

**Why Katana.** A filesystem or shell later needs more than one sector at a
time and needs to know when a write is durable. Before adding a filesystem,
the block transport should have a small, tested request lifecycle: multiple
outstanding requests, ordered completion processing, timeout, and reset that
returns the device and its leases to a known state. This is also the cheapest
way to exercise target 1's authority rules with real concurrency.

**Concrete probes.**

- Make the virtqueue allocate at least two descriptor chains, track in-flight
  chains in a fixed table, and complete them in used-ring order; test wraparound
  of `avail.idx`/`used.idx` and used-slot reuse.
- Add `VIRTIO_BLK_T_FLUSH` (type 4) with a host-visible test: after writing and
  flushing, verify the signature survives QEMU termination; compare with a
  write without flush as observed, not assumed.
- Support multi-sector requests via chained descriptors (or indirect descriptors
  only if the feature bit is negotiated), checking physical-frame sizing and
  bounds; keep a one-sector fast path.
- Add a bounded timeout path: on spin exhaustion or device error, set status
  `FAILED`/reset, wait for reset, clear in-flight authority, release leases, and
  reinitialize; inject a stalled completion in a test mode (e.g. device reset
  while a descriptor is pending) and verify no leaked lease/frame.
- Keep device reset and transport close idempotent under repeated calls.

**Reading.**

- **VirtIO 1.2 Specification** — split-ring descriptor flags (`NEXT`,
  `WRITE`, `INDIRECT`), event suppression, notification data, and block flush
  request semantics.
- **A Tale of Two Paths: Optimizing Paravirtualized Storage I/O with eBPF** —
  ACM, [DOI:10.1145/3760404](https://doi.org/10.1145/3760404), 2026. EXO extends
  virtio-blk for KVM/QEMU storage paravirtualization and compares against
  virtio-blk/vhost-blk/vhost-user-blk; read as host-side context for the queue
  contract, not as a required Katana feature.
- **RosenBridge: A Framework for Enabling Express I/O Paths Across the
  Virtualization Boundary** — FAST '26,
  [USENIX page](https://www.usenix.org/conference/fast26/presentation/qiu),
  pages 425–441. `virtio-ndp` with uBPF offload, guest-host address-translation
  helpers, bounded access scope, and fairness; shows how virtio device designs
  grow address-translation and policy helpers.
- **Quietus** — [arXiv:2612.04862](https://arxiv.org/abs/2612.04862); drives the
  timeout/reset/reclamation test matrix.

**Gate to promote.** Promote a subset (multi-inflight + flush) as soon as a
filesystem/block consumer exists; keep indirect/scatter-gather behind a feature
negotiation test and do not add host-side virtualization features to Katana's
guest driver.

### 5. PAT/write-combining framebuffer, VA allocator, and minimal console

**Idea.** The framebuffer currently maps uncacheable at a fixed VA. Limine's
boot tables mapped framebuffer pages write-combining (`PAT[5]`), and cache
policy is not a micro-optimization: a 2026 study of CPU-GPU memory sharing
over unified memory reports that UC memory forces each write to bypass the
cache and can increase write time by up to 300x compared with cached/coherent
paths. Add a `cpWriteCombining` page-table policy, verify PAT availability and
layout, and replace fixed VAs with a small allocator that can reserve windows
for framebuffer, BARs, ECAM, and DMA mappings. With that, a bounded bitmap-font
text console becomes practical and testable (QEMU screendump + readback).

**Why Katana.** The milestone deliberately chose UC to keep correctness simple
and isolate device mapping from the bootloader's cache policy. The next gain is
engineering clean: write-combining makes scanout output usable for a console,
and a VA allocator removes the hidden collision risk between fixed constants
(`0x5000000000`, `0x5100000000`, `0x5200000000`, test VAs) as more devices
arrive. This target has lower research novelty than the others, but high
practical suitability and a clear acceptance criterion.

**Concrete probes.**

- Add `CachePolicy.cpWriteCombining`; set the PTE PAT bit (bit 7 for 4 KiB
  pages) after checking CPU PAT support and the PAT MSR layout; keep existing
  paging self-tests inspecting flags and add an explicit WC mapping test.
- Verify on QEMU that the framebuffer PTE decodes to WC and that pixel
  readback/screendump checks still pass; document what was not verified on
  real display hardware.
- Add a small static VA-window allocator (bump/free-list with alignment and
  bounds) and move `FramebufferVa`, `EcamVa`, `VirtioBarVaBase`, and test VAs
  behind it; test overlap rejection and rollback on failed multi-page maps.
- Add an 8x8/8x16 font glyph renderer with clip/bounds checks, a serial
  fallback when no framebuffer response exists, and a `just test-fb` screendump
  or pixel-hash verification. Keep normal-boot policy explicit.

**Reading.**

- **Limine Boot Protocol** — x86-64 caching section: WB HHDM, WC framebuffer,
  PAT layout (`PAT0=WB`, `PAT5=WC`).
- **Intel SDM Volume 3** — PAT/MSR and page-table PAT bit rules; MTRR
  interaction caveats.
- **Characterizing CPU-GPU Memory Sharing over Unified Memory Architecture** —
  [arXiv:2610.13125](https://arxiv.org/abs/2610.13125) (Oct 2026). Reports UC
  write-path penalties up to 300x and portability issues across UMA platforms;
  use as motivation and as a warning that cache policy is device-specific.
- **Limine Framebuffer / Flanterm FB Init Params** — cursor/font/canvas shape
  if we later emulate terminal appearance.

**Status (milestone 13).** Promoted and implemented as `src/va.nim`,
`cpWriteCombining` with fail-closed PAT validation, `src/font8x16.nim` /
`src/console.nim`, and `just test-console`. Remaining UI work (keyboard input,
line editing, ANSI terminal behavior, and normal-boot console policy) stays out
of scope until a shell consumer exists.

## Mid-term targets

### 6. IOMMU-backed DMA remapping and DMA frame pools

**Idea.** With an IOMMU (Intel VT-d or AMD-Vi on Katana's x86-64 target), the
device receives I/O virtual addresses that map only the frames the driver
leased, with read/write permissions, instead of raw physical addresses.
Asterinas demonstrates the shape in its OSTD framework: `DmaStream` and
`DmaCoherent` mappings can be created only over untyped memory, and a DMA mapping
pool reduces IOTLB churn. Lodger attacks the opposite overhead in Shared Virtual
Addressing by giving the host a record of pages the device actually uses; IOMMU
interference work shows translation contention is measurable, and RISC-V SVA
evaluation quantifies IOTLB cost on embedded SoCs.

**Why Katana.** Our lease table is explicitly software discipline because
Limine base revision 6 leaves VT-d/AMD-Vi disabled unless the Keep IOMMU
request is used. An IOMMU turns the lease model into a hardware-enforced
boundary and exercises the roadmap's seL4-inspired "physical memory tokens"
direction. It also raises real performance questions (map/unmap per request vs
persistent DMA pools, IOTLB invalidation, interference) that are worth learning
on QEMU before claiming capability isolation.

**Concrete probes.**

- Request the Limine x86-64 Keep IOMMU feature only when the milestone
  explicitly enables IOMMU setup; discover DMAR/IVRS ACPI tables and validate
  their bounds/checksums the same way as MCFG.
- Add an `IommuDomain` with map/unmap of leased frames (read/write direction),
  invalidation on unmap/remap, and a bounded IOVA allocator; reuse target 1's
  authority/epoch rules so a device can never retain a stale translation after
  reset.
- Give virtio-blk `dmaIova` addresses in its virtqueue descriptors while CPU
  accesses still use HHDM; add a negative test that submits a descriptor
  pointing at an unmapped/unauthorized frame and observes a device fault or
  blocked DMA rather than memory corruption.
- Compare per-request map/unmap with a pre-mapped pool (Asterinas-style) and
  record map latency, IOTLB miss effects, and interference under a second
  device; keep the results tied to QEMU/hardware specifics rather than claiming
  universal numbers.
- Do not claim revocation until teardown/invalidation ordering is tested across
  pending descriptors and reset.

**Reading.**

- **Asterinas** — [arXiv:2506.03876](https://arxiv.org/abs/2506.03876), ATC
  2025. OSTD DMA mapping types over untyped memory, IOMMU default-on
  evaluation, and DMA region pooling.
- **Lodger: Cutting the Memory Management Overhead of Shared Virtual
  Addressing** — [arXiv:2612.14113](https://arxiv.org/abs/2612.14113) (Dec
  2026). IOMMU accessed-bit/presence-bit record of device-used pages;
  invalidations only for used pages; 14.5% (SW, Intel) / 13.4% (HW emulation,
  GH200) improvement over Linux.
- **Beyond the Bermuda Triangle of Contention: IOMMU Interference in Mixed
  Criticality Systems** — [arXiv:2508.19670](https://arxiv.org/abs/2508.19670)
  (Aug 2025). Shared IOTLB/caching interference on Arm SMMUv2; up to 1.79x
  DMA delay for small transfers.
- **Evaluating IOMMU-Based Shared Virtual Addressing for RISC-V Embedded
  Heterogeneous SoCs** — [arXiv:2502.17398](https://arxiv.org/abs/2502.17398)
  (Feb 2025). Up to three dependent IOTLB-miss accesses; 4.2–17.6% runtime
  overhead without LLC, 0.4–0.7% with LLC.
- **Intel VT-d / AMD-Vi architecture specifications** — actual register,
  invalidation, and fault-reporting contracts for our x86-64 target.

**Gate to promote.** Promote after target 1's epochs/teardown are stable and
either a security/isolation goal or a second DMA device justifies the IOTLB
and setup cost. Keep the Limine Keep-IOMMU request opt-in until the kernel can
actually configure and validate the IOMMU.

### 7. Reusable VirtIO transport and a second VirtIO device

**Idea.** Factor common PCI capability discovery, status/feature negotiation,
queue setup, notification, and completion handling out of `virtioblk.nim`, then
add one small second consumer (for example `virtio-rng` first, then a minimal
virtio-net/vsock path). Recent paravirtual I/O papers show the broader design
space: cross-IP request coalescing moves the fan-out point to the
SPDK/vhost-user backend to reduce per-device guest round trips; Vsock-net uses
virtio-vsock as a proxy to remove the guest TCP/IP stack from the TCB;
RosenBridge adds a virtio-ndp device with bounded uBPF offload and guest-host
translation helpers.

**Why Katana.** We deliberately kept the milestone block-only. Before adding a
network stack or device multiplexing, test that the transport seam is real and
that two devices with separate queues/DMA leases do not conflict. The recent
papers give a "what not to copy yet" list: host-side coalescing/offload and
virtualization-boundary features are only meaningful once Katana has a guest or
hypervisor model; the reusable guest-side transport is the right immediate
step.

**Concrete probes.**

- Define a small `VirtioPciTransport` queued by `virtio.virtq` (queue setup,
  add descriptor chain, notify, poll/consume used) with static dispatch and no
  heap; keep `virtioblk` as the first user.
- Add `virtio-rng` as a second consumer: feature negotiation, one request
  buffer/used entry, entropy into a bounded test buffer; verify independent
  BAR mappings, vector/queue ownership, and lease accounting.
- Only when networking is in scope: design TX/RX queues and a minimal device
  contract; decide explicitly whether a guest network stack belongs in the TCB
  (Vsock-net's lesson) and whether zero-copy/scatter-gather is worth the queue
  complexity.
- Keep notification mode per queue (target 3) and IRQ ownership per queue
  (target 2); ensure a device reset releases only that device's frames/vectors.

**Reading.**

- **Cross-IP Request Coalescing: Relocating the Fan-out Point in Virtualized
  I/O** — [arXiv:2607.02969](https://arxiv.org/abs/2607.02969) (Jul 2026,
  IEEE CAL submission). Compound multi-device guest request dispatched at the
  SPDK/vhost-user backend; up to 1.78x lower latency than per-device baseline.
- **Vsock-net: Safe and Fast Paravirtualized Network I/O for Confidential
  VMs** — [arXiv:2612.02371](https://arxiv.org/abs/2612.02371) (Dec 2026).
  Virtio-vsock proxying to remove the guest TCP/IP stack from the TCB;
  optimized virtio-vsock data path.
- **RosenBridge** — FAST '26, [USENIX page](https://www.usenix.org/conference/fast26/presentation/qiu).
  `virtio-ndp`, uBPF offload, address-translation helpers, access-scope
  limits, and multi-path throttling.
- **VirtIO 1.2 Specification** — transport vs device layers, feature bits, and
  device-specific config spaces.

**Gate to promote.** Promote the transport extraction when the second consumer
is concrete; keep net/vsock/offload in the watch list until Katana has user
mode/network use cases.

### 8. Interrupt/vector isolation, budgets, and scheduler-visible latency contracts

**Idea.** After one device IRQ works, treat interrupt delivery as a budgeted
resource: per-vector entry/exit timestamps, max ISR duration, deferred-work
queue bounds, mask/unmask ownership, and observable interference with the
one-shot scheduler. The interrupt-isolation paper centralizes and minimizes
timer/IPI interference on Linux to achieve sub-0.5 us response; our earlier
hardware-interrupt research note already calls for per-vector telemetry, storm
accounting, and deferred work.

**Why Katana.** Katana now has a clean preemption timer and IPC blocking
machinery, but no device ISR exists. The first device IRQ is the moment to
define an interrupt contract that the scheduler can reason about: a long ISR
must not turn a 2 ms quantum into an unbounded pause, and a device completion
must not corrupt the one-shot timer re-arm invariant.

**Concrete probes.**

- Add a per-vector descriptor with `owner`, `ack`, `mask/unmask`,
  `budgetNs`, `count`, `maxIsrTsc`, `unhandledCount`, and `masked`.
- Instrument ISR entry/exit and compare preemption timer deadline misses with
  and without a synthetic storm from a second timer/self-IPI vector.
- Move completion processing beyond "record used index" into a bounded deferred
  queue drained by a task; define whether deferred work can run with interrupts
  masked and which locks/allocations are forbidden.
- Add a test that verifies masking a device vector during reset prevents a
  stale interrupt from reaching a freed/reused vector; feed scheduler latency
  counters into self-test assertions.

**Reading.**

- **Towards Deterministic Sub-0.5 us Response on Linux through Interrupt
  Isolation** — [arXiv:2509.03855](https://arxiv.org/abs/2509.03855) (2025).
- **DPAS** — FAST '26, [USENIX page](https://www.usenix.org/conference/fast26/presentation/seo).
- **SoK: Understanding the Attack Surface in Device Driver Isolation
  Frameworks** — [arXiv:2412.16754](https://arxiv.org/abs/2412.16754) (Dec
  2024). Compartment Interface Vulnerabilities (CIVs) remain prevalent even in
  driver-isolation systems; CFI reduces but does not eliminate them.
- Existing Katana [`hardware-interrupts-time.md`](hardware-interrupts-time.md)
  targets 3–4 (IRQ ownership and telemetry/storm defense).

**Gate to promote.** Promote alongside target 2 once one real device IRQ exists;
do not build an I/O-APIC/priority framework until a second interrupt source or
measured latency problem requires it.

### 9. Capability-shaped device authority (IRQ, MMIO, DMA tokens)

**Idea.** Give each device driver explicit authority tokens for its MMIO
window, IRQ vector, and DMA leases, mediated by a small kernel object layer.
This is the Theseus/seL4 direction in the roadmap and is motivated by recent
systems: Asterinas isolates drivers behind `DmaStream`/`DmaCoherent` and a
framekernel boundary; "Trust Nothing" builds an FPGA capability architecture
where scheduler, allocator, DMA drivers, and peripherals are all untrusted and
a Zephyr-derived soft RTOS has no run-time software TCB. The driver-isolation
SoK warns that compartment interfaces themselves have an attack surface (CIVs),
so token boundaries need explicit invariants, not just an API rename.

**Why Katana.** Our current kernel has explicit typed `PhysAddr`/`VirtAddr`
helpers, fixed DMA leases, and a kernel-owned page table, but no enforcement
object: any kernel code can call `mapMmioRange` or `freeFrame` and any
registered handler can claim a vector. Small kernel objects with checked
ownership are a natural bridge to the roadmap's capability-inspired direction
and make later user-mode drivers meaningful.

**Concrete probes.**

- Define static bounded tables for `IrqCap`, `MmioCap`, and `DmaCap` with
  alloc/transfer/revoke operations and invariant checks; start with one owner
  per object and explicit handoff only at driver init.
- Make `framebuffer`, `pci`, `virtio`, and `virtioblk` go through these
  objects; reject double-map, use-after-revoke at open/closed boundaries, and
  DMA submission using a frame not leased to that device.
- Add a model test that shuffles token ownership across simulated devices and
  checks no unauthorized access path exists; keep revocation rules aligned with
  target 1's authority-set finality.
- Treat capabilities as kernel-internal static authority first; only consider
  user-mode delegation after target 10 prerequisites exist.

**Reading.**

- **Asterinas** — [arXiv:2506.03876](https://arxiv.org/abs/2506.03876) (ATC
  2025). OSTD frame-kernel design, typed memory/DMA capabilities, minimal TCB.
- **Trust Nothing: RTOS Security without Run-Time Software TCB (Extended
  Version)** — [arXiv:2603.08400](https://arxiv.org/abs/2603.08400) (Mar 2026).
  FPGA capability architecture around legacy peripherals; untrusted scheduler,
  allocator, DMA drivers, and peripherals.
- **SoK: Understanding the Attack Surface in Device Driver Isolation
  Frameworks** — [arXiv:2412.16754](https://arxiv.org/abs/2412.16754) (Dec
  2024). CIV taxonomy and prevalence across driver-isolation frameworks.
- **Combining Type Checking and Formal Verification for Lightweight OS
  Correctness** — [arXiv:2501.00248](https://arxiv.org/abs/2501.00248) (Dec
  2024). Theseus experience applying type checks + hybrid verification to the
  memory subsystem and a 10 Gb Ethernet driver.

**Gate to promote.** Promote when there is a second driver or an actual
isolation boundary to protect; otherwise this becomes API ritual without an
enforcement test.

## Far-future targets

### 10. Sub-page MMIO capabilities, protected user-space drivers, and kernel-bypass sharing

**Idea.** Standard page-granular MMUs cannot expose only a device's data-plane
registers without also exposing privileged control registers on the same page.
CAPIO uses CHERI capabilities to create sub-page "slices" of MMIO on ARM
Morello, enabling safe kernel-bypass access to a commodity NIC with byte-level
control. Safe Sharing of Fast Kernel-Bypass I/O tackles mutually distrusting
applications sharing a kernel-bypass service through protected user-level
libraries, bounded execution for process reclamation, and defense against a
buffer-unmapping attack. Lauberhorn takes a different hardware direction: a
cache-coherent smartNIC integrated with the OS scheduler, reducing RPC dispatch
to a few instructions while retaining scheduling flexibility. These are the
"what does a future user-mode driver model need" papers.

**Why Katana.** This is the long-term destination of the capability direction,
but Katana has no ring 3, address spaces, process model, or capability hardware
yet. Reading now guides small design choices: keep MMIO windows explicit and
bounded, keep DMA authority separate from raw pages, and avoid baking
whole-page assumptions into the IRQ/MMIO APIs. It is not an implementation
target yet.

**Concrete probes (only after prerequisites).**

- If user mode arrives, start with a driver *process* mapped only its BAR page
  and an IOMMU domain, then measure the trust gap that CAPIO addresses with
  sub-page capabilities.
- Keep a protected-library/protected-server shape in mind for shared device
  services: bounded request time, no unbounded waits inside trusted library
  code, and explicit shared-buffer ownership.
- Do not add CHERI/CXL/smartNIC dependencies to the kernel before the base
  x86-64 user-mode + IOMMU path exists.

**Reading.**

- **CAPIO: Safe Kernel-Bypass of Commodity Devices using Capabilities** —
  [arXiv:2512.16957](https://arxiv.org/abs/2512.16957) (Dec 2025). CHERI/ARM
  Morello sub-page MMIO capability slices; safe-access commodity NIC driver.
- **Safe Sharing of Fast Kernel-Bypass I/O Among Nontrusting Applications** —
  [arXiv:2509.02899](https://arxiv.org/abs/2509.02899) (Sep 2025). Protected
  user-level libraries, bounded-time calls, buffer-unmapping defense, shared
  NIC latency/throughput prototype.
- **Lauberhorn: Bypassing kernel bypass for flexible, ultra-low-overhead RPC** —
  [arXiv:2612.14617](https://arxiv.org/abs/2612.14617) (Dec 2026). Coherent
  smartNIC + OS scheduler; CPU-FPGA prototype, low-latency RPC with core
  reassignment.
- **User Space Network Drivers** — [arXiv:1901.10664](https://arxiv.org/abs/1901.10664)
  (2019). Classic baseline for user-space NIC drivers over virtio/hardware;
  useful comparison point.

**Gate to promote.** Promote only after ring 3 + address spaces + IOMMU exist;
treat sub-page MMIO as a requirement for any kernel-bypass driver delegation.

### 11. Verified driver-lifecycle core and isolation attack-surface analysis

**Idea.** Formal verification is moving from toy drivers to realistic ones:
Pancake compiles verified imperative driver code via CakeML/Viper and verifies
a performant Ethernet NIC driver; Theseus combines Rust type checking with
targeted formal verification for its 10 Gb Ethernet driver; Quietus formalizes
DMA authority-set finality in Lean and verifies a checker against real driver
lifecycles. The driver-isolation SoK systematizes why isolation interfaces
leak attack surface. For Katana, the realistic first step is a tiny executable
state model of DMA/queue/reset ownership that can be model-checked or refined
toward Lean proof, not whole-kernel verification.

**Why Katana.** Our freestanding Nim code has no formal verification tooling,
but the implicit invariants are now explicit enough to model: lease states,
descriptor generation, used-ring retirement, reset ordering, and IRQ
mask/unmask lifetimes. Quietus's failure mode is exactly the one our small
driver can plausibly introduce when it grows queued requests; a model test now
and a proof later is a better ROI than formalizing page tables first.

**Concrete probes.**

- Extract the pure DMA/queue/reset state machine from `virtioblk.nim` /
  `memory.nim` into a small, deterministic model with event traces
  (submit/complete/timeout/reset/shutdown/free) and exhaustive bounded tests;
  include adversarial schedules (completion after reset request, stale used
  entry, vector reuse).
- Encode the same states/transitions as invariants in a Lean or TLA-style
  document; use it to check target 1's implementation, not to replace tests.
- Add property tests for PCI capability parsing bounds (malformed cap chains,
  BAR overflow, BAR overlap with usable RAM) using synthetic config space.
- When a second driver exists, audit its compartment/API surface against the
  CIV classes from the SoK (unchecked pointers, length mismatches, lifetime
  confusion, leaked authority).

**Reading.**

- **Quietus** — [arXiv:2612.04862](https://arxiv.org/abs/2612.04862) (Dec 2026).
  Lean formalization + verified checker for DMA reclamation finality.
- **Verifying Device Drivers with Pancake** —
  [arXiv:2501.08249](https://arxiv.org/abs/2501.08249) (v2 May 2025). Verified
  compiler/translator pipeline and a performant NIC driver.
- **Combining Type Checking and Formal Verification for Lightweight OS
  Correctness** — [arXiv:2501.00248](https://arxiv.org/abs/2501.00248) (Dec
  2024). Theseus memory + 10 Gb Ethernet driver experience.
- **SoK: Understanding the Attack Surface in Device Driver Isolation
  Frameworks** — [arXiv:2412.16754](https://arxiv.org/abs/2412.16754) (Dec 2024).
- **Asterinas** — [arXiv:2506.03876](https://arxiv.org/abs/2506.03876) (ATC
  2025). Framekernel/TCB minimization as an alternative to whole-driver proof.

**Gate to promote.** Promote after target 1 for the model state machine; widen
to proof/verified driver only if Katana adopts a verification-friendly core or
an isolation boundary with a concrete threat model.

### 12. Coherent interconnect and programmed-I/O device model

**Idea.** Conventional OS device design assumes DMA + descriptor rings +
interrupts. Rethinking Programmed I/O for Fast Devices, Cheap Cores, and
Coherent Interconnects challenges that on CXL 3.0/coherent fabrics: CPU
load/store transfers with an open cache-coherence protocol can beat DMA for
fine-grained accelerator invocation and RPC-like workloads, and be competitive
in throughput. A future Katana device interface should not assume every
interaction is a DMA ring.

**Why Katana.** Katana targets x86-64 QEMU and early virtio devices, so CXL
and coherent accelerators are not present. Still, the paper is a useful design
lens: keep MMIO/PIO paths direct and bounded, measure request granularity, and
separate "device memory" from "DMA buffer" concepts so a future coherent
mapping can reuse the ownership model without pretending it is a ring buffer.

**Concrete probes.**

- Keep `mapMmioRange`/MMIO access primitives capable of small, ordered
  load/store transactions independent of DMA ring code; add a synthetic
  programmed-I/O self-test (e.g. a device register window with a software
  model) before CXL hardware exists.
- When evaluating any future accelerator/device, compare descriptor-ring DMA
  against direct MMIO/PIO for small request sizes; record latency and cache
  policy assumptions.
- Do not build CXL support yet.

**Reading.**

- **Rethinking Programmed I/O for Fast Devices, Cheap Cores, and Coherent
  Interconnects** — [arXiv:2409.08141](https://arxiv.org/abs/2409.08141) (v3
  Apr 2025). Cache-coherence protocol exposing transitions to a smart device;
  three accelerator/dataflow/NIC use cases.

**Gate to promote.** Promote only with CXL/coherent-interconnect hardware or an
accelerator whose request granularity makes ring overhead the measured
bottleneck.

### 13. Accelerator/GPU shared virtual addressing and driver observability

**Idea.** Accelerators make DMA ownership and address translation much more
complex: SVA shares process page tables with a device (Lodger), UMA makes CPU
and GPU share physical memory with subtle cache/coherence and mapping rules
(2026 UMA study), and GPU driver stacks hide large submission/fence/DMA/
interrupt costs (GHOST Driver). These are far-future targets for Katana because
they need user mode, address spaces, and a GPU/accelerator device, but they
inform how not to overfit today's DMA/MMIO APIs.

**Why Katana.** The roadmap cites Theseus/seL4 inspiration and later userspace
goals, not accelerators. Following this work keeps the long-term capability
model honest: "physical frame lease" is not sufficient once devices use shared
virtual addresses and page aging; revocation/invalidation and device-used page
tracking become part of the contract.

**Concrete probes (future).**

- Keep IOVA generation behind an interface so SVA can later plug in a process
  page table; keep invalidation explicit rather than hidden in unmap.
- Add a per-device submission/fence/completion trace ring (bounded, allocation-
  free) before bringing up any accelerator so invisible wait time is measurable.
- Watch UMA/cache-policy findings when choosing framebuffer/accelerator
  mappings; do not assume CPU and device share all cache attributes.

**Reading.**

- **Lodger** — [arXiv:2612.14113](https://arxiv.org/abs/2612.14113) (Dec 2026).
- **Characterizing CPU-GPU Memory Sharing over Unified Memory Architecture** —
  [arXiv:2610.13125](https://arxiv.org/abs/2610.13125) (Oct 2026). Four
  platforms; correctness/performance of cache policies and shared memory;
  libumsh reduces data-plane time 16–75% across nine systems.
- **GHOST Driver** — [arXiv:2611.03649](https://arxiv.org/abs/2611.03649) (Jul
  2026). Kernel-side GPU driver submission breakdown with eBPF.
- **SwarmIO: Towards 100 Million IOPS SSD Emulation for Next-generation
  GPU-centric Storage Systems** — [arXiv:2604.06668](https://arxiv.org/abs/2604.06668)
  (Apr 2026). Emulation/performance context for GPU-initiated I/O, not a core
  Katana target.

**Gate to promote.** Promote only when Katana has user-mode address spaces and
an accelerator device; use the reading list now as a constraint on DMA/IOMMU
API design.

### 14. Paravirtual I/O extensions and guest/host offload (if Katana hosts guests)

**Idea.** If Katana ever acts as a hypervisor or runs behind a
VMM/hypervisor boundary, recent paravirtual device work is relevant:
RosenBridge's `virtio-ndp` offloads near-data-processing operations to the host
userspace with bounded uBPF programs and translation helpers; EXO extends
virtio-blk for KVM/QEMU storage I/O; cross-IP coalescing batches multi-device
guest requests at an SPDK backend; Vsock-net moves the guest network stack out
of the CVM TCB. Today these are host/VMM-side features, not guest-driver
requirements.

**Why Katana.** Katana is currently a guest under Limine, not a hypervisor, and
has no virtualization subsystem. Keeping these papers in the watch list is
useful: they show how virtio feature bits, notification suppression, address
translation, and fairness policies evolve once a guest/host boundary exists. It
also warns against importing host-side complexity (eBPF in the hypervisor
userspace, compound requests) into a minimal guest driver.

**Concrete probes (only if hosting guests).**

- Define the guest/host boundary and memory translation helpers before adding
  any offload feature; bound what a guest can ask the host to execute.
- Keep virtio queue policy/notification seams separate from device-specific
  offload; test fairness/backpressure across multiple guests.
- Treat guest TCB reduction as a first-class design axis when choosing guest
  network/storage devices (Vsock-net lesson).

**Reading.**

- **RosenBridge** — FAST '26, [USENIX page](https://www.usenix.org/conference/fast26/presentation/qiu).
- **A Tale of Two Paths: Optimizing Paravirtualized Storage I/O with eBPF** —
  ACM [DOI:10.1145/3760404](https://doi.org/10.1145/3760404) (2026).
- **Cross-IP Request Coalescing** — [arXiv:2607.02969](https://arxiv.org/abs/2607.02969)
  (Jul 2026).
- **Vsock-net** — [arXiv:2612.02371](https://arxiv.org/abs/2612.02371) (Dec
  2026).

**Gate to promote.** Promote only if Katana adds a VMM/hypervisor or guest
model; otherwise record as context for virtio feature/queue decisions.

## Watch list / explicitly deferred

- Legacy VirtIO I/O-port transport, PCI bridges/window assignment beyond MCFG
  bus scanning, and I/O-port configuration access.
- Full virtio-net TCP/IP stack in the kernel (keep network stack out of TCB
  until a user-mode/process model exists).
- CHERI/Morello, CXL, smartNIC, and GPU hardware support (no matching hardware
  in the QEMU environment).
- Filesystem/partition parsing and device-mapper abstractions on top of
  virtio-blk; keep the block-device milestone at raw sectors plus flush/reset.
- Linux-scale cgroup/load-balancing/notification frameworks; take only small
  invariant/property ideas that fit Katana's static, no-heap kernel.
- Full formal proof of drivers before the DMA/queue/reset state machine has
  stabilized; model testing and checked invariants come first.
