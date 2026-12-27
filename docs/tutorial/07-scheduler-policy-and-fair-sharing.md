# 07 — A scheduler policy seam and weighted fair sharing

## The question

The previous milestone ended with a working scheduler: a fixed pool of six
tasks, cooperative yield, timer preemption through a one-shot APIC deadline,
and blocking message queues. But two questions were answered by hardcoded
choices rather than by a policy:

1. **Which ready task runs next?** `pickNextReady` scanned the task table in
   index order, so every task got one turn in strict round-robin order. Equal
   turns are a form of fairness, but they ignore weights, and there is no
   accounting that could tell you whether one task is getting its share.
2. **When should the next timer preemption happen?** `schedTickCallback`
   rescheduled itself with a fixed global quantum. The scheduling decision did
   not own the deadline, so a policy that wanted a different next deadline had
   nowhere to say so.

This milestone separates **mechanism** (saving and restoring a frame, running
the trap return path, arming the one-shot timer) from **policy** (choosing the
next task and the next deadline). It ships two policies behind that seam:
round-robin as the reference policy, and a weighted virtual-runtime policy as
the first policy that actually accounts for CPU time. Selection happens once
at boot. Runtime hot-swap is deliberately left out: swapping between two
policies while tasks are live needs explicit state reconciliation and timer
ownership rules that are more sharp edges than this milestone needs.

A second goal is archaeological: the timer deadline should be re-armed after
every scheduling decision, **including when the decision picks the task that
is already running**. That "same-task repick" path is a real bug class in
deadline schedulers; if it returns early without re-arming, preemption stops
silently and a CPU-bound task runs forever.

## Where the seam sits

### Mechanism stays in `tasks.nim`

`src/tasks.nim` still owns everything that must be true regardless of policy:

- the fixed task table and static 16 KiB stacks (`MaxTasks = 6`);
- saving the outgoing `ExceptionFrame`, IRQ guard depth, and saved RFLAGS;
- restoring the incoming frame and returning its stack pointer to the assembly
  ISR epilogue;
- task creation, exit, block, wake, and the `tsFree`/`tsReady`/`tsRunning`/
  `tsBlocked`/`tsDone` state machine;
- the transition from a timer callback (mark pending) to a scheduling decision
  (clear pending, pick a task, arm the next deadline) on the return path.

The policy lives in `src/scheduler.nim`. It receives explicit lifecycle hooks
rather than reaching into the task table:

- `schedPolicyOnSpawn(id, weight, nowNs)`
- `schedPolicyOnWake(id, nowNs)`
- `schedPolicyOnBlock(id)`
- `schedPolicyOnDone(id)`
- `schedPolicyOnSwitchOut(id, nowNs)`
- `schedPolicyOnSwitchIn(id, nowNs)`
- `schedPolicyDecide(currentId, nowNs, quantumNs): SchedDecision`

`SchedDecision` returns both `nextId` and `deadlineNs`. The caller, not the
policy, owns the timer: `src/tasks.nim` translates that deadline into a timer
token and arms it. Keeping timer arming outside the policy means there is one
place to enforce the re-arm invariant, and the policy module stays
allocation-free and testable with synthetic times.

The interface is statically dispatched with a `SchedPolicyId` enum and `case`
branches (or static tables), not a dynamically loaded plugin. That matters in
freestanding Nim with `--mm:none` and no libc: there is no heap to allocate
policy objects from, no module loader, and no need for indirect calls in the
scheduler hot path. `schedPolicyDecide` in `src/scheduler.nim:215` is a normal
in-kernel function; the disassembly shows direct branches on the policy byte
at `policyIdValue__scheduler_u24`.

### Boot-time selection, not runtime hot-swap

`src/scheduler.nim:110` accepts `schedSelectPolicy(policy)` only before the
scheduler has started. `tasksInit` initializes the default policy to
`WeightedFair` and registers the boot task. The first successful non-boot
`taskSpawn` or `taskEnablePreemption` calls `schedPolicyLockSelection`.
After that, `schedSelectPolicy` increments `selectRefusals` and returns
`false`.

The existing concurrency self-test explicitly selects `spRoundRobin` at the
start of `runTaskSelfTest` so its deterministic alternation sequence remains a
regression check for the reference policy. The new scheduler self-test checks
that the default is `spWeightedFair`, selects the variant policy under test at
boot, and later verifies that a second selection is refused and counted.

Runtime hot-swap is not just an API omission. A live swap would have to
recompute weights and virtual runtimes for every active task, cancel or
supersede the outstanding timer token, and decide whether a currently running
task carries its old accounting into the new policy. Those are solveable, but
they are policy-design work on their own. Boot-time selection gets the
mechanism/policy separation and the regression policy first.

## Weighted virtual runtime

### The accounting rule

Each task has a fixed nonzero `weight` chosen at spawn (default 1024, maximum
65535). In `src/scheduler.nim:193`, when a task leaves the CPU,
`elapsed = nowNs - lastInNs` is charged to its virtual runtime as

```text
delta_vruntime = elapsed * TaskWeightDefault / weight
vruntime += delta_vruntime
```

with saturating arithmetic so a huge elapsed time cannot wrap around to a tiny
`vruntime` and look like a task that had never run. `TaskWeightDefault` is
1024, so a default-weight task's virtual time advances at real time; a
weight-2048 task advances half as fast and is therefore selected about twice
as often. The clock is the calibrated monotonic TSC (`monotonicNsRaw` in
`src/timer.nim:172`), not a tick counter; it is read with interrupts disabled
in the trap return path where a nested IRQ guard would be unnecessary.

`decide` scans the runnable mask (`MaxTasks = 6`, a single bitmask) and chooses
the minimum `vruntime`, breaking ties by the lowest task ID. That tie-break is
what makes the synthetic 1:2 test deterministic: with weights 1024 and 2048
the scheduling pattern is exactly `0, 1, 1` repeating.

Blocked time is not charged: `schedPolicyOnSwitchOut` only accounts for time
while a task was actually switched in, and `schedPolicyOnBlock` clears the
runnable bit. On wake, `src/scheduler.nim:148` floors the woken task's
`vruntime` at the current minimum among runnable tasks. Without that floor, a
task that slept for a long time would keep a stale low `vruntime` and be
allowed to monopolize the CPU until it "caught up" — banking credit from
being asleep. With the floor, a waking task starts on equal footing.

Policy state lives in static arrays in `src/scheduler.nim`, indexed by task
slot: `weightedWeight`, `weightedVruntime`, `weightedLastInNs`,
`weightedHasLastIn`, plus the `weightedReady` mask. The core `Task` record in
`src/tasks.nim` does not grow policy-specific fields.

### Round-robin as a reference policy

`spRoundRobin` keeps the old semantics exactly: `schedPolicyDecide` scans
forward from `currentId + 1` modulo `MaxTasks` and picks the first runnable
task, wrapping back to the current task when it is the only runnable one. It
ignores weights and returns the same `nowNs + quantumNs` deadline as the
weighted policy. Its main job is to prove the seam did not change the old
behavior and to keep `just test-tasks` honest.

## The deadline belongs to the decision

The timer rework is in `src/tasks.nim:252-278`. The old callback did two
things: set `preemptPending`, then schedule its own next fixed-quantum tick.
The new callback does only the first:

```nim
proc schedTickCallback(ctx: pointer) {.nimcall.} =
  discard ctx
  preemptTickToken = 0'u32
  preemptPending = true
  preemptTickCountValue = preemptTickCountValue + 1'u64
```

The return path then runs `scheduleFromTrap`:

```
timer ISR fires -> callback sets pending, token becomes 0 -> EOI
        |
        v
taskTrapReturnHook sees TimerVector + pending
        |
        v
scheduleFromTrap:
  account outgoing runtime with monotonicNsRaw()
  mark state (ready/blocked/done) and update policy hooks
  decision = schedPolicyDecide(...)   // chooses next task + deadline
  armPreemptAfterDecision(decision.deadlineNs)
        |
        +-- next != current: switch frame/IRQ state
        +-- next == current: keep frame, re-arm timer, resume
```

`armPreemptAfterDecision` reschedules the existing token if one is still
active (for example on a cooperative yield while the timer has not fired), or
creates a fresh timer entry when the callback already consumed the previous
token. Both paths increment `policyRearms`. Crucially, the same-task repick
branch returns to the same frame only **after** that arming step. If a
policy picks the current task at a preemption point, the timer still has a
future deadline; the next tick will fire again.

There is one subtlety with the timer API: `timerScheduleAt` and
`timerReschedule` take their own IRQ guard, and the trap return path is
already running with interrupts disabled. `scheduleFromTrap` saves the
outgoing task's IRQ depth/flags first, then arms the timer, then restores the
incoming task's saved state with `irqSetRawState` before returning the frame.
That ordering keeps the timer bookkeeping from becoming the incoming task's
saved state.

`taskDisablePreemption` still cancels the active token and clears the pending
flag. Normal boot never enables preemption, so it still arms no scheduler
timer and enters the tickless idle loop. One small supporting change was
needed for the self-test: `taskWakeAll` (`src/tasks.nim:223`) now scans slot 0
as well as slots 1–5. Originally it skipped the boot task because only worker
slots blocked; the same-task re-arm test needs the boot task to block so the
worker is the only runnable task, and without scanning slot 0 the worker's
wake left the boot task blocked and the scheduler correctly failed with
`no runnable task`.

## What the self-test proves

`src/schedtest.nim` is compiled in with `-d:KatanaSchedTest=1` and one of
`-d:KatanaSchedPolicy=0` (round-robin) or `1` (weighted fair). It runs in two
layers.

### Deterministic policy-layer checks

These call the policy hooks directly with synthetic timestamps and no
hardware timer, so the expected numbers are exact:

1. **Round-robin order:** picks walk `1, 2, 0`, skip a blocked slot, preserve
   wake order, re-pick the sole runnable task, and return no deadline when the
   quantum is zero.
2. **Equal-weight weighted fairness:** 100 fixed slices split 50/50, and the
   returned deadline tracks `now + quantum` every time.
3. **Weighted 1:2 share:** 300 slices give task 0 about 100 and task 1 about
   200 (within ±2), and their sum is exactly 300.
4. **No starvation:** all six slots with equal weights get exactly 100 slices
   each over 600 slices, with no gap longer than `MaxTasks` slices.
5. **Wake floor:** a task blocked while another ran does not get to spend a
   stored-up vruntime deficit; after waking, the next 20 slices split 10/10.
6. **Saturation:** an elapsed time large enough to overflow the weight
   multiplication leaves the running task at a high vruntime (so it does not
   wrap and look cheap), and a deadline near `high(uint64)` saturates rather
   than wrapping.
7. **Same-task repick:** the sole runnable weighted task is returned with a
   fresh deadline.

### Runtime checks in QEMU

8. **Same-task re-arm:** enable preemption, spawn one worker, and block the
   boot task so only the worker is runnable. The worker spins until the tick
   counter advances by three without ever yielding. Every tick is a same-task
   repick; if the first repick forgot to re-arm, the tick counter would stop
   at one and the test would hang. The test asserts at least three same-task
   repicks, increased re-arm and decision counts, non-zero decision and switch
   costs, and the timer disarmed after disabling preemption.
9. **Weighted workers under preemption:** two CPU-bound workers with weights
   1024 and 2048 run under a 2 ms quantum; both must make progress, both must
   observe the other's progress, and the timer must be disarmed after disable.
10. **Selection lock:** a post-start `schedSelectPolicy` call is refused,
    counted, and leaves the active policy unchanged.
11. **Tickless edges:** no scheduler timer is armed before enable or after
    disable.

At the end it prints an evidence line (`SCHED: ...`) containing the audit
counters and TSC costs, then `KATANA: SCHED OK`. The test script boots both
policy variants and requires exactly one `BOOT OK` and one `SCHED OK` in each,
with no failure diagnostic.

## Observed evidence

Commands run from the milestone worktree:

```sh
just check
just test-sched
just test-tasks
just test-all
```

`just test-sched`:

```text
  ok    round-robin: KATANA: SCHED OK (once) from build/serial-sched-0.bin
  ok    weighted-fair: KATANA: SCHED OK (once) from build/serial-sched-1.bin
sched: all policies passed
```

The serial evidence line from each boot (TSC costs are emulated and vary a
little between runs):

```text
build/serial-sched-0.bin:
SCHED: policy=round-robin decisions=23 sameRepicks=3 rearms=23 selectRefusals=1 decisionMaxTsc=36260 switchMaxTsc=1253745

build/serial-sched-1.bin:
SCHED: policy=weighted-fair decisions=915 sameRepicks=894 rearms=915 selectRefusals=1 decisionMaxTsc=185296 switchMaxTsc=1019461
```

The weighted run has many more decisions because the test harness's boot task
uses a non-blocking `taskYield` loop to wait for workers. Under virtual-time
accounting, a task that yields still consumes real CPU time for its yield
path, so it competes fairly with the CPU-bound workers and is picked many
times as its vruntime catches up. The `sameRepicks=3` in the round-robin run
is the minimum from the dedicated single-worker re-arm phase; the weighted
run also includes same-task repicks while the boot task is catching up in its
yield loop.

`just check` still passes the ELF contract, including no FP/SIMD operands, and
the default boot smoke test prints `KATANA: BOOT OK` once. `just test-all`
passes every earlier milestone as well as both scheduler policy variants.

Relevant symbols and static state from the built kernel:

```text
$ nm -n build/kernel.elf | grep -E 'policy|weighted|schedPolicy|scheduleFromTrap|schedTickCallback'
ffffffff8000b850 t schedPolicyDecide__scheduler_u165
ffffffff8000c360 t schedTickCallback__tasks_u252
ffffffff8000c380 t scheduleFromTrap__tasks_u266
ffffffff8001800c d policyIdValue__scheduler_u24
ffffffff8005e6fc b roundRobinReady__scheduler_u26
ffffffff8005e700 b weightedReady__scheduler_u27
ffffffff8005e750 b weightedWeight__scheduler_u28
ffffffff8005e780 b weightedVruntime__scheduler_u29
ffffffff8005e7f8 b preemptTickToken__tasks_u49
```

The policy decision is a direct call from `scheduleFromTrap` at
`0xffffffff8000c4cd`, and the return path arms the next deadline by either
`timerReschedule` or `timerScheduleAt` before the same-task comparison at
`0xffffffff8000c562`. A short excerpt of `schedPolicyDecide` shows the static
policy check and the min-vruntime scan:

```text
ffffffff8000b867: cmpb $0x0,0xc79e(%rip)   # policyIdValue
ffffffff8000b86e: je   ...                  # round-robin branch
ffffffff8000b870: mov  0x52e8a(%rip),%ecx  # weightedReady mask
ffffffff8000b876: test %ecx,%ecx
ffffffff8000b878: je   ...                  # no runnable task
```

## Deliberately not verified

Not in this milestone: runtime policy hot-swap, EEVDF eligibility/deadlines,
priority classes or inheritance, dynamic weight changes, SMP/per-CPU run
queues, deferred work, per-task trace rings, guard pages, and per-queue wait
lists. The weighted policy is a single virtual-runtime policy with a fixed
quantum; the seam should make a second policy small to add, but no claim is
made that the policy API is final. The decision/switch cost numbers are
single-site TSC deltas on emulated QEMU hardware, useful for checking that the
path is bounded and that the two costs are distinguishable, not as a
real-hardware benchmark. No proof or model checker was run; the synthetic
tests exercise the chosen finite scenarios and bounds, not all interleavings.

## Summary

1. `src/scheduler.nim` defines a static, allocation-free policy interface and
   boot-time selection with a start lock; round-robin is preserved as the
   reference policy and weighted virtual runtime is the default.
2. `src/tasks.nim` keeps the context-switch mechanism and now takes the next
   timer deadline from the scheduling decision, re-arming the one-shot timer
   after every decision, including same-task repicks.
3. `just test-sched` proves deterministic fairness/accounting properties for
   both boot-time policies, verifies the same-task re-arm path under QEMU, and
   refuses post-start selection; `just test-all` stays green.

## Things to try

- Make the timer callback forget to clear `preemptTickToken` and observe how
  `armPreemptAfterDecision` handles a token that has already fired. Which
  branch of the re-arm logic would be wrong if the token were reused?
- Change the wake floor to leave `vruntime` untouched and rerun the wake-floor
  scenario. How many consecutive slices does the woken task steal?
- Add a third policy (for example fixed-priority or simple FIFO) behind the
  same enum and boot selection. Which hooks need policy state that does not
  fit the current static arrays?
- Set weights on the two preemption workers in `testPreemptionAndSelectionLock`
  to 1:8 and count who runs more under a 2 ms quantum. How much of the ratio is
  hidden by the boot task's yield loop?
