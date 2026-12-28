# 26. Sessions, Process Groups, and Job Control

Suppose you start a long-running program from the shell and press Ctrl-C. Which
program should get the signal? If only the shell got it, the child would keep
running; if every program got it, a background job would die too. Now suppose
you press Ctrl-Z instead: the foreground job should freeze, return control to
the shell, and later resume with `bg` or come back to the terminal with `fg`.
None of that is possible if the terminal only knows about "the task reading
stdin." The terminal needs a notion of *which group of processes currently owns
the keyboard*, and those processes need a way to stop and resume.

That is the crux of this milestone. We add **process groups**, **sessions**, and
a **controlling terminal** with a **foreground process group**, extend signals
with stop/continue actions and stopped-wait reporting, and move canonical line
discipline into the input IRQ path so Ctrl-C/Ctrl-Z work even when the
foreground job never calls `read()`. Then the shell gets a small job table:
trailing `&`, `jobs`, `fg`, `bg`, and Ctrl-Z.

The implementation still fits the no-heap `--mm:none` world: task slots carry
their pgid/sid, the terminal owns two integers, and the shell has a fixed
four-entry job table.

## Sessions, groups, and the controlling terminal

Every user `Task` now carries two ids alongside its kernel `TaskId` (which
doubles as a PID):

```text
  TaskId = pid
  pgid   = process group id (the pid of the group leader)
  sid    = session id (the pid of the session leader)
```

A **process group** is a set of processes that receive terminal-generated
signals together. A **session** is a set of process groups, one of which is the
terminal's **foreground process group**. Because Katana has one system terminal,
the terminal itself stores:

```text
  ttySessionIdValue      = session that controls this terminal (0 = none)
  ttyForegroundPgidValue = group currently allowed to own the keyboard
```

Fork and spawn inherit the parent's `pgid` and `sid`
(`src/tasks.nim:taskSpawnUser`/`taskForkCurrent`); processes spawned directly by
the kernel start at `0/0` so `/bin/init`'s first `setsid()` can succeed. The
shell calls `SYS_SETSID` at startup: if the caller is not already a session
leader (`sid == pid`), it becomes both a new session leader and a process-group
leader. `ttyAcquireControlling` (`src/tty.nim:166`) lets the first session that
asks claim an uncontrolled terminal and sets its foreground group to that
process group. A nested shell (such as `run /bin/init` in the shell test) simply
becomes its own session without stealing the existing terminal; its
`tcsetpgrp` calls fail and are ignored, so it still works as a synchronous
subshell.

The syscall surface is deliberately small:

| Syscall | Number | Purpose |
| :--- | :--- | :--- |
| `SYS_GETPID` | 27 | current task id/pid |
| `SYS_SETPGID` | 28 | move self or direct child into a group in the same session |
| `SYS_GETPGID` | 29 | query target pid (0 = self) group |
| `SYS_SETSID` | 30 | new session + new group + acquire uncontrolled terminal |
| `SYS_GETSID` | 31 | query target pid session |
| `SYS_TCGETPGRP` | 32 | foreground group for a terminal fd |
| `SYS_TCSETPGRP` | 33 | set foreground group for a terminal fd |

`taskSetPgid` (`src/tasks.nim:813`) enforces the rules that make process groups
meaningful: the target must be the caller or its direct child, a session leader
cannot change groups, and the target group must already exist in the same
session unless the target is creating its own group (`pgid == 0` or
`pgid == target`). Violations return `ESRCH`/`EPERM`. `TCGETPGRP`/`TCSETPGRP`
require a terminal descriptor (`ENOTTY` otherwise), require the caller's session
to match the terminal's controlling session (`EPERM` otherwise), and require the
new group to contain a live task in that session (`ESRCH` otherwise).

Negative pids in `SYS_KILL` now mean **process group**:

```text
  kill(pid > 0, sig)   -> one task
  kill(pid < 0, sig)   -> every live task with pgid == -pid
  kill(0, sig)         -> still -ESRCH (preserves the milestone 25 ABI)
```

`taskSendSignalToGroup` (`src/tasks.nim:864`) walks the fixed task table and
queues the signal for each matching member. That is what lets the shell resume
or kill an entire pipeline job with one `kill(-pgid, sig)` call.

Terminal-generated signals no longer broadcast to every task holding a terminal
descriptor. `fsSendSignalToForegroundGroup` (`src/fs.nim:1689`) looks up
`ttyForegroundPgrp()` and delivers to that group only, falling back to the
caller's group if the terminal is still uncontrolled. So Ctrl-C at the shell
prompt targets the shell's group (the shell ignores SIGINT), while Ctrl-C in a
foreground job targets only the job's group and leaves a background job's group
alone.

## Stop, continue, and waiting for a stopped child

Job control adds three signals in `src/signals.nim`:

```text
  SIGCONT = 18   resume a stopped process (default continue)
  SIGSTOP = 19   stop unconditionally (cannot be ignored)
  SIGTSTP = 20   terminal stop (default stop, shell may ignore)
```

The default action table is now:

```text
  INT/QUIT/KILL/TERM -> terminate with status 128 + signal
  STOP/TSTP          -> stop the process (tsStopped)
  CONT               -> clear pending stop signals and resume
```

A stopped task is not dead and not reapable. `Task` gains a `stopSignal` and a
`stopReported` flag. `taskApplyPendingSignalInTrap` (`src/tasks.nim:714`)
handles the action at two points:

1. **At syscall entry** (`userSyscallDispatch`): if a stop is pending, it
   rewinds `frame.rip` two bytes to the `int $0x80` instruction and stops the
   task. When SIGCONT resumes it, the syscall retries with its original
   registers, just like the blocking-read retry contract.
2. **At trap return** (`taskTrapReturnHook`): a stop arriving from an IRQ or
   timer saves the interrupted user frame, marks the task stopped, and asks the
   scheduler for another runnable task.

Stopping calls `wakeWaitersFor` so a parent blocked in `SYS_WAIT` wakes up. The
wait syscall gained options in its previously unused third argument:

```text
  WaitOptionStopped = 1   report stopped children once, do not reap
  WaitOptionNoHang  = 2   poll: return 0 instead of blocking
  WaitStoppedTag    = 0x4000000000000000   status = tag | stop signal
```

When a child is `tsStopped` and `WaitOptionStopped` is set, `SYS_WAIT` peeks a
not-yet-reported stop (`taskPeekStoppedStatus`, `src/tasks.nim:755`), copies
`WaitStoppedTag | stopSignal` to user memory only after the copy succeeds, then
marks it reported and returns the child id without reaping. A second wait with
`WaitOptionStopped | WaitOptionNoHang` returns 0; the child is still alive in
the task table. Default exit/reap behavior and signal exit statuses are
unchanged.

SIGCONT is handled directly in `taskSendSignal` (`src/tasks.nim:666`): it clears
pending SIGSTOP/SIGTSTP bits, and if the task is `tsStopped` it marks it
`tsReady`, resets the stop report, schedules a wake, and requests a trap
schedule. A terminating signal sent to a stopped task also wakes it so it can
run to its trap and die (SIGKILL works on a stopped job). SIGKILL, SIGSTOP, and
SIGCONT cannot be ignored; SIGTSTP can, which is how the shell survives Ctrl-Z
at its own prompt.

The `tsStopped` state is integrated into `scheduleFromTrap` as a non-runnable
state like `tsBlocked`, so the scheduler removes stopped tasks from the ready
mask and never tries to run them until SIGCONT puts them back.

## Canonical input moves to the IRQ path

Milestone 25 pumped canonical input only when a blocked reader retried
`SYS_READ`. That was enough while every tested foreground child read the
terminal, but job control breaks that assumption: a spinning job such as
`/bin/jobprobe spin` never reads, yet Ctrl-Z must still reach it. If the shell
is blocked in `SYS_WAIT` and the child is spinning, nobody is in `ttyPeekInput`
to process the Ctrl-Z byte.

So the input path was split into three pieces:

```text
  COM1/PS/2 IRQ
       |
       v
  consoleinput byte hook (canonical) ---- false ----> raw ring (raw mode)
       |
       v
  lineFeed() + queueEcho() + terminal signal hook
       |                           |
       |                           +--> SIGINT/SIGTSTP to foreground pgrp
       +--> bounded echo ring ----> ttyDrainPendingEcho() on trap return
```

`src/consoleinput.nim:setConsoleInputByteHook` lets the IRQ top half offer each
received byte to a hook before falling back to the raw ring. `ttyInit` registers
`ttyInputByteHook` (`src/tty.nim:66`). In canonical mode the hook calls the pure
`lineFeed`, queues any echo bytes/backspaces in a bounded 1024-byte ring, and
calls the registered terminal signal hook if the byte produced Ctrl-C or
Ctrl-Z. In raw mode the hook returns false, so the byte still lands in the raw
ring and the existing fault-safe peek/consume path is unchanged.

Two small deferred mechanisms keep the IRQ top half print-free and avoid
interrupt-context console side effects:

- `ttyDrainPendingEcho` (`src/tty.nim:117`) is called by a new trap-return
  auxiliary hook (`setTrapAuxHook` in `src/tasks.nim`) before returning to the
  interrupted context. It moves queued echo bytes to the terminal sink in
  chunks. Echo is no longer tied to a read syscall retry.
- The signal hook calls `fsSendSignalToForegroundGroup`; if any foreground task
  actually received the signal (`queued > 0`), `ttyClearReadInterrupt` drops
  the line discipline's read-interrupt event so the shell does not see a stale
  EOF/interrupt from the killed child's Ctrl-C. If only the shell ignored the
  signal (Ctrl-C at the prompt), the event remains and the shell's read returns
  zero to reprint the prompt.

The line discipline itself gains Ctrl-Z: with `ISIG` on it discards the current
edit line, echoes `^Z\n`, increments a `suspends` audit counter, and emits a
`leSigTstp` event. The raw console counters still satisfy the shell audit:
bytes consumed by the IRQ hook increment both `rxBytes` and `consumedBytes`, so
the existing shell summary (`consumed == rxBytes`) stays intact.

## The shell gets a job table

`tools/fixtures/init.c` keeps a fixed `Job jobs[4]` table with `active`,
`stopped`, `pid`, `pgid`, and a 48-byte label joined from the command tokens.
Startup (`shell_init_job_control`, `tools/fixtures/init.c:446`) ignores
SIGINT/SIGQUIT/SIGTSTP, calls `SYS_SETSID`, and foregrounds the shell's own
group. The shell treats each foreground job as a process group:

- Unredirected `run` still uses `SYS_SPAWN` (preserving the existing spawn
  audit), immediately calls `SYS_SETPGID(pid, pid)`, foregrounds that group, and
  waits with `WaitOptionStopped` (`foreground_wait`, `tools/fixtures/init.c:427`).
  If the child stops, it restores the shell as foreground, stores the job as
  `[n] Stopped <label>`, and returns to the prompt.
- Redirected `run` forks, puts the child in its own group, foregrounds it, and
  uses the same stopped-aware wait.
- A pipeline runs under a forked **supervisor** (`cmd_pipeline`,
  `tools/fixtures/init.c:1047`) that becomes group leader, runs the existing
  fork/pipe/wait body, and exits. The shell waits on the supervisor pid, so a
  pipeline job has one pid/pgid for `fg`/`bg`/`jobs` while all stage children
  inherit its group. Ctrl-C/Ctrl-Z delivered to the group stops or kills the
  supervisor and stages together.
- Background commands are parsed by a trailing `&` token in `shell_main`
  (`tools/fixtures/init.c:1154`). Single commands fork and `exec`/run directly
  under a new group; background pipelines fork a supervisor. The parent records
  the job and prints `[n] pid`.

`jobs` polls only non-stopped jobs with `WaitOptionNoHang | WaitOptionStopped`,
updates stopped/done state, and prints `[n] Running|Stopped <label>`. Prompt
loops poll with notification so background completions/stops print `[n] Done` or
`[n] Stopped` at the next prompt. `bg [id]` sends SIGCONT to `-pgid` and prints
`[n] Running <label>`; `fg [id]` foregrounds the group, resumes it if stopped,
waits stopped-aware, and prints `[n] Stopped <label>` or `fg: exit status N`.
`fg 9` on a missing job prints `fg: no such job 9` and recovers the prompt.

The foreground-group concept is visible in the background test: pressing Ctrl-C
at the shell prompt after starting `run /bin/jobprobe spin &` delivers SIGINT to
the shell's group (ignored), not to the background job's group, so `jobs` still
shows the job running.

## Seeing it work

The new suite is `just test-jobs` (`src/jobtest.nim` + `tools/fixtures/jobprobe.c`
+ `tools/boot/test-jobs.sh`). The model half boots `/bin/jobprobe model`, which
checks GETPID/GETPGID/SETSID/GETSID, SETPGID rules and errors, TCGETPGRP/TCSETPGRP
validation and cross-session EPERM, a group SIGTSTP stop reported through
`SYS_WAIT` without reaping, WaitNoHang polling, SIGCONT resuming a child blocked
in a pipe read, a foreground pgrp switch to a child and back, and SIGKILL killing
a stopped/waiting group with status 137. Observed model output:

```text
JOB: groups ok
JOB: child continued
JOB: stop ok
JOB: foreground ok
JOB: session ok
JOB: model ok
JOB: summary getpid=2 setpgid=6 setsid=2 tcsetpgrp=3 groupkills=3 stops=1 conts=1
KATANA: JOB OK
```

The live half drives the normal shell over COM1:

```text
katana:/> jobs
katana:/> fg 9
fg: no such job 9
katana:/> run /bin/jobprobe spin
JOB: spin ready
^Z
[1] Stopped run /bin/jobprobe spin
katana:/> jobs
[1] Stopped run /bin/jobprobe spin
katana:/> bg 1
[1] Running run /bin/jobprobe spin
katana:/> jobs
[1] Running run /bin/jobprobe spin
katana:/> fg 1
^C
fg: exit status 130
katana:/> jobs
katana:/> run /bin/jobprobe spin &
[1] 2
katana:/> JOB: spin ready
^C
katana:/> jobs
[1] Running run /bin/jobprobe spin
katana:/> fg 1
^C
fg: exit status 130
katana:/> jobs
katana:/> exit
bye
```

Read the sequence: Ctrl-Z echoes `^Z` and stops the foreground child; `jobs`
shows `[1] Stopped`; `bg 1` sends SIGCONT and reports Running; `fg 1`
foregrounds the job and blocks the shell until Ctrl-C produces `fg: exit status
130`. Then the background launch prints `[1] 2` (job slot 1, pid 2) and the
child's ready marker arrives after the prompt; Ctrl-C at the prompt does *not*
kill that job (`jobs` still shows Running); `fg 1` brings it back and Ctrl-C
terminates it with status 130. The next `jobs` is empty because the foreground
wait reaped it and removed the job entry.

Observed suite result:

```text
$ just test-jobs
  ok    model: sessions, process groups, foreground pgrp, stop/continue waits, jobprobe (build/serial-jobs-model.bin)
  ok    live: jobs/fg/bg, Ctrl-Z stop/continue, Ctrl-C exit 130, background isolation (build/serial-jobs-live.bin)
jobs: all variants passed
```

The initramfs now packs 19 entries including `/bin/jobprobe` (`mkinitramfs:
build/initramfs.img 165309 bytes, 19 entries`); the filesystem tests' expected
entry count moved from 18 to 19. The assembly wait callers (`parent.S` and
`fsprobe.S`) now clear `rdx` before `SYS_WAIT` so the new options argument is
well-defined, and unknown option bits are masked for compatibility with older
callers.

## What was verified and what was not

Verified under QEMU/OVMF:

- model/ring-3 `/bin/jobprobe model`: GETPID/GETPGID/SETSID/GETSID, SETPGID
  self/child rules and `EPERM`/`ESRCH`/`EBADF`/`ENOTTY` errors, TCSETPGRP
  validation and cross-session `EPERM`, group SIGTSTP stop reported once by
  `SYS_WAIT` without reaping, WaitNoHang `0`, SIGCONT resuming a child blocked
  on a pipe, foreground pgrp switch to a child and back, and group SIGKILL
  status 137;
- kernel audit counters for getpid/setpgid/getpgid/getsid/setsid/tcgetpgrp/
  tcsetpgrp calls and faults, group kills, stops and continues, with no leaked
  tasks, descriptors, or frames, intact stack canaries, and cleared TSS `rsp0`;
- live `/bin/init`: `jobs` empty and missing-job error, foreground job stopped
  with Ctrl-Z and listed Stopped, `bg` resumes and `jobs` shows Running, `fg`
  foregrounds and Ctrl-C terminates with `fg: exit status 130`, trailing `&`
  background job, Ctrl-C at the prompt leaves the background job running, and
  `fg` + Ctrl-C then kills it; exact COM1 transcript and clean shutdown;
- IRQ-fed line discipline: Ctrl-C/Ctrl-Z worked while a foreground child was
  spinning in `yield` rather than reading; echo/Ctrl-C/Ctrl-Z bytes were still
  emitted correctly; `just test-tty`, `just test-terminal` (framebuffer/PS2/
  Backspace/ANSI), `just test-shell`, `just test-pipe`, `just test-fd`,
  `just test-fs`, and `just check` passed.

Not implemented or verified:

- SIGTTIN/SIGTTOU background-terminal I/O stops, orphaned process group SIGHUP,
  terminal hangup/disconnect, and asynchronous SIGCHLD job notifications
  (shell polls at prompts/commands);
- custom signal handlers/signal frames, interactive shell-visible signal
  masks/restart semantics, job specs like `%1`/`%+`, and `wait` builtin for
  arbitrary pids;
- multiple terminals/PTYs, `TIOCSCTTY`, `ioctl`, resize, and full-screen
  terminal extras;
- a background pipeline is represented by its supervisor pid; if the
  supervisor is killed before its stage children, those children are reparented
  and reaped by the kernel idle loop rather than tracked individually by the
  shell.

## Summary

1. `Task` gains `pgid`/`sid` and stop state; `SYS_GETPID`/`SETPGID`/`GETPGID`/
   `SETSID`/`GETSID` implement self/child group changes, same-session rules,
   and session creation; negative `SYS_KILL` targets a process group.
2. The terminal owns a controlling session and foreground process group;
   `SYS_TCGETPGRP`/`SYS_TCSETPGRP` validate access, and terminal-generated
   signals go only to the foreground group via `fsSendSignalToForegroundGroup`.
3. `SIGCONT`/`SIGSTOP`/`SIGTSTP` add stopped task transitions; `SYS_WAIT`
   options report a stop once with `WaitStoppedTag | sig` without reaping, and
   SIGCONT clears pending stops and resumes the saved syscall/trap frame.
4. Canonical line processing moved into the console IRQ byte hook with a
   bounded echo ring drained on trap return and a signal hook, so Ctrl-C/Ctrl-Z
   work even when the foreground job never reads; Ctrl-Z emits `^Z\n` and
   SIGTSTP.
5. `/bin/init` is a session leader with a fixed job table, foreground process
   groups for run/redirect/pipeline jobs, `&`, `jobs`, `fg`, `bg`, and stopped
   waits; `/bin/jobprobe` and `just test-jobs` verify the kernel model and live
   job-control transcript.

## Things to try

- Remove the `ttyClearReadInterrupt()` call from `broadcastTerminalSignal`;
  run `just test-jobs` and observe the stale interrupt event after Ctrl-C kills
  a foreground child. Which prompt appears twice and why?
- Start `run /bin/jobprobe spin &`, then try `tcsetpgrp(0, ...)` from the shell
  before `fg 1`; which validation rejects putting a group from another session
  in the foreground, and what happens when a non-controlling nested shell calls
  it?
- Send SIGCONT to a job that was never stopped (`kill(-pgid, SIGCONT)` from a
  tiny fixture); why does `taskSendSignal` not queue a pending signal for a
  running task, and what audit counter advances instead?
- Remove the `SYS_SIGNAL(SIGTSTP, SIG_IGN)` in `shell_init_job_control` and
  press Ctrl-Z at the shell prompt; trace the IRQ hook, foreground group signal,
  trap return stop, and why the shell would no longer be runnable.
