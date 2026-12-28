# Memory & Paging Research Notes

Working research log for modern OS memory and paging work. This is not a
roadmap commitment: the `Near-term candidates` section is the shortlist most
relevant to Katana now, while the `Watch list` records ideas that should wait
for a concrete prerequisite.

Last prioritized: 2026-12-26.

## Prioritization lens

When judging a paper or idea for Katana, rank it against these three goals
first:

1. **Simplicity & verifiability** — reduce hidden state, keep invariants
   explicit, and make behavior testable or describable.
2. **Isolation & capability/security** — memory protection, explicit ownership,
   capability-inspired mediation, and page-table integrity.
3. **Performance & scalability** — page-table walk cost, TLB invalidation,
   locking/shootdowns, huge pages, and multi-core behavior.

Secondary lenses kept for later: physical memory policy (fragmentation,
movable/unmovable classes, reclaim), heterogeneous/tiered memory (CXL, far
memory), and extensibility/policy seams (demand paging, COW, upcalls).

The current baseline (`docs/tutorial/03-physical-memory-and-paging.md`) gives
us explicit frame ownership, a 4 KiB bitmap allocator, kernel-owned 4-level
page tables, `invlpg` on map/unmap/remap, and a tested `#PF` path. Milestone 14
(`docs/tutorial/14-usermode-foundation.md`) adds per-task address-space roots
sharing kernel entries, user mappings with U/S propagation, `switchAddressSpace`
(CR3), a validated `invalidateRange` seam, and owned user-subtree teardown. The
candidates below should build on those seams rather than replace them.

## Near-term candidates

### 1. Page-table invariants and single source of truth

**Idea.** Keep the hardware page table authoritative for translation state.
Attach software metadata to page-table pages or PTEs keyed by physical frame
number rather than maintaining a second interval/VMA tree that must stay in
sync. Make page-table updates small operations with explicit pre/post
invariants.

**Why Katana.** Our page-table code already allocates zeroed frames, walks the
four levels, and validates leaf permissions, but software state is currently
limited to global allocator bitmaps and no per-mapping metadata exists. Small
invariants now (well-formed tables, owned child frames, no unexpected
aliasing, valid flags, consistent `CR3`) make later COW/capability work and
formal or model-based checks much easier.

**Concrete probes.**

- List the invariants `mapPage`, `remapPage`, and `unmapPage` should assert in
  debug/self-test builds: alignment, canonicality, intermediate-entry present
  and level, leaf ownership, `User=0`, W^X, and no duplicate mappings.
- Decide whether future region metadata belongs on page-table pages
  (CortenMM-style) or in a separate structure; record the ownership and locking
  rule before either exists.
- Keep tests able to inspect intermediate and leaf entries through the HHDM.

**Reading.**

- **CortenMM** — SOSP 2025, [DOI 10.1145/3731569.3764836](https://doi.org/10.1145/3731569.3764836) — removes the duplicate VMA abstraction, makes page tables the source of truth, and verifies the core locking/page-table operations.
- **Modal Abstractions for Virtualizing Memory Addresses** — [arXiv:2307.14471](https://arxiv.org/abs/2307.14471) — formal vocabulary for "what does this PTE mean in which address space," including address-space switching and software page-table walks.
- **Combining Type Checking and Formal Verification for Lightweight OS Correctness (Theseus)** — [arXiv:2501.00248](https://arxiv.org/abs/2501.00248) — hybrid type-level and formal reasoning applied to `Pages`/`Frames` and page-table writes.
- **Scalable Address Spaces using Concurrent Interval Skiplist** — SOSP 2025, [DOI 10.1145/3731569.3764807](https://doi.org/10.1145/3731569.3764807) — the counterpoint: if we do keep a software address-space map, its data structure and locking are a first-order scalability decision.
- **EMT: An OS Framework for New Memory Translation Architectures** — OSDI 2025, [PDF](https://www.usenix.org/system/files/osdi25-chai-siyuan.pdf) — argues for a narrow OS interface above the page-table format so translation architectures can vary.

**Gate to promote.** Promote when a feature needs persistent per-mapping state
(COW, userfault-style policy, shared mappings, capabilities) or when the
page-table update API is stable enough to write invariant tests against.

### 2. Per-frame metadata and policy tags

**Idea.** Physical frames are not interchangeable. Track roles or classes such
as page-table, kernel image, DMA, movable, unmovable, reclaimable, or
secret/confidential. Use that metadata to drive allocation, accounting, and
later security policy.

**Why Katana.** The current allocator only has managed/used bits and a single
`USABLE` class. That is enough for a flat kernel, but the next allocator
questions — contiguous allocation, freeing page tables, reclaiming bootloader
memory, isolating shared physical pages, or capability-owned frames — all need
more than one bit. Per-frame metadata is also the natural place to attach the
page-table descriptors and ownership checks from candidate 1.

**Concrete probes.**

- Define a small `FrameKind`/`FrameFlags` model before implementing it, and
  identify which roles are reserved at boot, allocatable, or non-freeable.
- Keep the allocator policy separate from the frame metadata: tags describe
  what a frame is, not how the bitmap scans.
- Reserve metadata for page-table frames so hierarchy teardown/accounting can
  find them later (actual page-table freeing is still deferred).
- Treat "who may share a physical region with whom" as a future security
  question rather than only a performance/allocator one.

**Reading.**

- **Characterizing Physical Memory Fragmentation** — [arXiv:2401.03523](https://arxiv.org/abs/2401.03523) — fragmentation is driven by mixed allocation/reclaim behavior; contiguity is a policy problem, not something huge pages fix for free.
- **Citadel: Preventing Rowhammer Exploits via Low-Cost Domain-Aware Memory Allocation** — [arXiv:2409.15463](https://arxiv.org/abs/2409.15463) — physical allocation as an isolation policy between security domains, with controlled sharing.
- **Theseus** — [arXiv:2501.00248](https://arxiv.org/abs/2501.00248) — type/invariant thinking for frame and page ownership.
- **CortenMM** — SOSP 2025 — per-physical-frame descriptors for page-table pages.

**Gate to promote.** Promote when adding page-table frame reclamation,
contiguous allocation, kernel heap/DMA roles, or any sharing/isolation policy.
Until then, document the desired frame roles but keep the bitmap simple.

### 3. Range-aware TLB and address-space operations

**Idea.** Treat TLB invalidation and address-space switching as explicit
operations over an address space and a virtual-address range, not as scattered
single-page calls. Track per-address-space generations and, later, page-table
sharers so remote shootdowns can be added without rewriting the paging API.

**Why Katana.** We currently have a single address space and call `invlpg` per
changed page (plus a full `CR3` reload on switch). That is correct on one CPU,
but the API shape matters: adding a second address space, user mappings, or SMP
later should not require changing every caller of `mapPage`/`unmapPage`.
Performance/scalability and isolation both benefit from making the boundary
explicit now.

**Concrete probes.**

- Model the API as `invalidateRange(aspace, start, length)` with a single-CPU
  implementation that validates the range and issues `invlpg` per page (or
  reloads `CR3` for the current address space). Keep the current helpers as
  wrappers.
- Give each future address space a root frame identity and a generation/counter;
  do not add PCID/ASID hardware assumptions yet.
- Record which operations change translations and which only change software
  metadata, so future shootdown/verification code knows the synchronization
  points.

**Reading.**

- **numaPTE: Managing Page-Tables and TLBs on NUMA Systems (Hydra)** — [arXiv:2401.15558](https://arxiv.org/abs/2401.15558) — page-table replication, exact sharer tracking, and filtering TLB shootdowns.
- **Scalable Far Memory: Balancing Faults and Evictions** — SOSP 2025, [DOI 10.1145/3731569.3764842](https://doi.org/10.1145/3731569.3764842) — fault-in/eviction scalability hits TLB shootdowns, page accounting, and allocation.
- **Revelator** — [arXiv:2508.02007](https://arxiv.org/abs/2508.02007) — physical allocation can be shaped to make speculative translation predictable.
- **Modal Abstractions for Virtualizing Memory Addresses** — [arXiv:2307.14471](https://arxiv.org/abs/2307.14471) — address-space-rooted reasoning for switch and invalidation operations.

**Gate to promote.** Milestone 14 established multi-address-space roots and the
`invalidateRange` interface with exact single-CPU `invlpg` semantics.
Promote to range-batching, per-space generation counters, or shootdown
filtering when processes, large unmap operations, or SMP arrive.

## Other relevant papers (context, not current candidates)

- **Blindfold: Confidential Memory Management by Untrusted Operating System** — [arXiv:2412.01059](https://arxiv.org/abs/2412.01059) — capability-mediated OS access to confidential memory; useful long-term input for capability-inspired ownership.
- **BULKHEAD: Secure, Scalable, and Efficient Kernel Compartmentalization with PKS** — [arXiv:2409.09606](https://arxiv.org/abs/2409.09606) — Intel PKS compartmentalization and the monitor/TCB cost of intra-kernel isolation.
- **μFork: Supporting POSIX fork Within a Single-Address-Space OS** — [arXiv:2509.09439](https://arxiv.org/abs/2509.09439) — CHERI-based relocation/isolation and the compatibility cost of single-address-space designs.
- **Capstone** — [arXiv:2302.13863](https://arxiv.org/abs/2302.13863) — architectural capability design supporting multiple isolation models.
- **Jenga** — [arXiv:2510.22869](https://arxiv.org/abs/2510.22869) and **HADES: Tidying Up the Address Space** — [arXiv:2510.19765](https://arxiv.org/abs/2510.19765) — hot/cold placement and address-space layout as preconditions for page-level tiering/reclaim.
- **Nomad: Non-Exclusive Memory Tiering via Transactional Page Migration** — [arXiv:2401.13154](https://arxiv.org/abs/2401.13154) — shadow copies and transactional migration under tiering pressure.
- **Spice: Taming Serverless Cold Starts Through OS Co-Design** — [arXiv:2509.14292](https://arxiv.org/abs/2509.14292) — snapshot/restore as a memory-mapping problem.
- **Squeezy** — [arXiv:2411.12893](https://arxiv.org/abs/2411.12893) — segregated hot-plugged regions for faster VM memory reclamation.
- **GbHammer** — [arXiv:2406.13119](https://arxiv.org/abs/2406.13119) — PTE global-bit corruption as a page-table security example.
- **NanoZone** — [arXiv:2506.07034](https://arxiv.org/abs/2506.07034) — Arm CCA + Permission Overlay Extension for intra-process isolation with monitor-protected page tables.
- **cachebpf** — [arXiv:2502.02750](https://arxiv.org/abs/2502.02750), **eBPF-mm** — [arXiv:2409.11220](https://arxiv.org/abs/2409.11220) — extensible memory/reclaim policies; requires verifier and policy-interface design.
- **Copier** — SOSP 2025, [DOI 10.1145/3731569.3764800](https://doi.org/10.1145/3731569.3764800) — coordinated asynchronous memory copy as an OS service.
- **Octopus** — [arXiv:2501.09020](https://arxiv.org/abs/2501.09020) — sparse-topology CXL memory pooling.

## Watch list with gates

These are interesting directions from the survey that should not become
Katana work until their gate is real.

| Direction | Examples | Gate before revisiting |
| :--- | :--- | :--- |
| Hardware capabilities / single-address-space tradeoffs | Capstone, μFork, CHERI | A deliberate software-capability model exists, or capable hardware is targeted |
| Confidential / attested memory | Blindfold, NanoZone | A trusted monitor/threat model and confidential-memory hardware are in scope |
| Hardware intra-kernel isolation | BULKHEAD, TME-Box | A multicore/kernel-compartment threat model justifies CPU-specific keys/encryption |
| NUMA page-table replication and shootdown filtering | numaPTE/Hydra | SMP + NUMA hardware and real TLB contention |
| Tiered/CXL/far memory | Nomad, Jenga, HADES, Octopus, Scalable Far Memory | Multiple memory hardware tiers or processes with reclaim/migration exist |
| Extensible kernel memory policies | cachebpf, eBPF-mm, PageFlex | A safe in-kernel verifier and stable policy interface exist |
| Physical adversary defenses | Citadel, GbHammer | Physical DRAM topology and a Rowhammer/bit-flip threat model are being defended |
| Transparent huge pages and compaction | Fragmentation study, HADES | Explicit huge-page allocation exists and workloads show TLB pressure worth the bloat |
| Deduplication / KSM | FakeDD, KSM side channels | Shared-page accounting and side-channel threat model are understood |
| Memory hotplug / serverless restore | Squeezy, Spice | There is a process/VM lifecycle and reclaim model to restore or hot-remove |
| Full formal verification of VM | CortenMM, Modal Abstractions, Theseus | The page-table API is small, stable, and invariant-tested; choose a proof target first |

## Open tensions to watch

- **Hardware page table vs. software address-space abstraction.** Removing the
  duplicate VMA layer helps simplicity/scalability/verifiability, but fork/COW,
  swap, page cache, memory advice, and userfault-style policy all used to live
  there. Katana needs an explicit answer for where those semantics belong.
- **TLB coherence is the scalability wall.** There is no hardware TLB
  coherence; range invalidation, sharer tracking, and later shootdown filtering
  have to fit the address-space abstraction from the beginning.
- **Page-table metadata is security state.** PTE bits, software descriptors,
  and physical adjacency are all part of the attack surface, so "just a bit in
  the page table" deserves ownership and validation rules.
- **Verification versus feature growth.** Verified cores (CortenMM) and modal
  specs help, but hardware semantics, concurrency, and the full kernel TCB stay
  outside the proof. Keep the invariant surface small enough to test now.
- **Policy versus mechanism.** Fault resolution, reclaim, and allocation
  policy will eventually need application/guest/device input, but eBPF-style
  extensibility is premature until safe mechanism interfaces exist.
