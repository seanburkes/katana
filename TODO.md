# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone — sessions and job control

### Learning goal

Understand how a Unix terminal decides *which* processes receive keyboard signals:
process groups, sessions, a controlling terminal with a foreground process group,
and stop/continue job control. Extend the minimal signal model with SIGCONT,
SIGSTOP, and SIGTSTP, stopped task state, wait-for-stopped status, and group
signal targets. Move canonical input processing into the IRQ top half (pure line
feed + queued echo drained on trap return) so Ctrl-C/Ctrl-Z reach a foreground
job even when that job is not reading the terminal. Then teach `/bin/init` a
small job table with `&`, `jobs`, `fg`, `bg`, Ctrl-Z stop, and foreground
process-group terminal control.

### Ordered checkpoints

1. Extend signals in `src/signals.nim`/`src/tasks.nim`:
   - add `SIGCONT = 18`, `SIGSTOP = 19`, `SIGTSTP = 20`; default actions:
     terminate for INT/QUIT/KILL/TERM, stop for STOP/TSTP, continue for CONT;
   - reject ignore/default changes for SIGKILL, SIGSTOP, and SIGCONT; allow
     SIGTSTP ignore for the shell;
   - add `tsStopped` task state, per-task stop signal/report flag, delivery of
     stop at syscall entry (rewinding the retried syscall) and trap return,
     wake waiting parents on stop, and SIGCONT resume that clears pending stop
     bits; terminate signals wake stopped tasks so they can die;
   - extend `SYS_WAIT(child, status, options)` with `WaitStopped = 1` and
     `WaitNoHang = 2`; a stopped child reports `WaitStoppedTag | signal` once
     without reaping, while done children keep the existing status/reap ABI.
2. Add process groups and sessions to `src/tasks.nim`/`src/usermode.nim`:
   - per-task `pgid` and `sid`, inherited on spawn/fork (kernel direct spawns
     start at 0/0 so the first `setsid` succeeds);
   - syscalls `SYS_GETPID` (27), `SYS_SETPGID` (28), `SYS_GETPGID` (29),
     `SYS_SETSID` (30), `SYS_GETSID` (31) with self/child targeting,
     session-leader and same-session rules;
   - extend `SYS_KILL` with negative pid = process-group target (pid 0 stays
     invalid/ESRCH to preserve the old ABI), group signal delivery counts, and
     audit counters for calls/faults/stops/continues/group signals.
3. Add controlling-terminal foreground group state in `src/tty.nim`:
   - terminal session and foreground process-group fields, `setsid` acquiring
     an uncontrolled terminal, `SYS_TCGETPGRP` (32), `SYS_TCSETPGRP` (33) with
     terminal-fd, controlling-session, and same-session pgrp validation;
   - terminal-generated signals target the foreground process group instead of
     every terminal-holding task (falling back to the caller's group when the
     terminal is uncontrolled), and negative-pid kills target a group.
4. Move canonical line processing into the input IRQ path:
   - register a console-input byte hook from `src/tty.nim`; in canonical mode it
     feeds `src/line.nim` in the IRQ top half, queues echo bytes in a bounded
     ring drained by a trap-return auxiliary hook, and invokes a registered
     terminal-signal hook; raw mode leaves bytes in the raw ring unchanged and
     preserves syscall peek/consume fault safety;
   - add Ctrl-Z (`^Z\n` + SIGTSTP event) to the line discipline and preserve
     RX/consumed audit accounting and keyboard/raw model behavior.
5. Extend the shell fixture `tools/fixtures/init.c`:
   - startup calls `SYS_SETSID`, makes the shell process group foreground,
     ignores SIGINT/SIGQUIT/SIGTSTP, and keeps the existing prompt/transcripts;
   - foreground `run`, redirected `run`, and pipelines get their own process
     group and foreground terminal control, use stopped-aware waits, and add
     stopped jobs to a fixed job table with `[n] Stopped <label>` output;
   - add trailing `&` background job creation (via a fork supervisor so both
     single commands and pipelines are represented by one job pid/pgid), plus
     `jobs`, `fg [id]`, and `bg [id]` with background completion/stop polling;
   - add `/bin/jobprobe` with `model` and `spin` modes covering groups,
     sessions, foreground pgrp control, stop/continue waits, and a stoppable
     foreground job; initramfs becomes 19 entries.
6. Add `src/jobtest.nim`, `tools/boot/test-jobs.sh`, and `just test-jobs`
   covering the model/ring-3 probe and a live shell transcript for background
   jobs, `jobs`, `fg`/`bg`, Ctrl-Z stop/continue, Ctrl-C termination, and
   foreground-group isolation. Update `docs/phase0-contract.md` and write
   `docs/tutorial/26-sessions-and-job-control.md` from observed output.

### Reproducible commands

```sh
just check
just test-jobs
just test-tty
just test-terminal
just test-shell
just test-pipe
just test-all
```

### Acceptance criterion

`just check` is green; `just test-jobs` boots the model variant to
`KATANA: JOB OK` and drives the normal shell through a live background job
(`&`), `jobs`, `fg`/`bg`, Ctrl-Z stop/continue, Ctrl-C termination with the
right exit status, and proves that Ctrl-C at the prompt does not kill a
background job; `just test-all` passes with the existing suites unchanged
except for the documented 19-entry initramfs count.

### Verification checks

- Model: `taskSetPgid`/setsid/getpgid/getsid rules, session/leader errors,
  same-session group validation, stopped state transitions, stopped wait
  reporting and no-reap, WaitNoHang polling, SIGCONT resume, SIGSTOP/SIGTSTP
  default stop, SIGKILL-ignore/STOP-ignore/CONT-ignore rejection, negative-pid
  group kills, and audit counters.
- Ring 3: `/bin/jobprobe model` verifies GETPID/GETPGID/SETSID/GETSID,
  SETPGID rules and errors, `TCGETPGRP`/`TCSETPGRP` validation and
  cross-session `EPERM`, group stop/continue with wait-stopped reporting,
  child continuation after SIGCONT, and `TCSETPGRP` switching; `/bin/jobprobe
  spin` prints a ready marker and yields until stopped/continued/killed.
- Live shell: `jobs` empty/error recovery, foreground spin job stopped with
  Ctrl-Z and shown in `jobs`, `bg` resumes it, `fg` brings it back, Ctrl-C
  terminates it with status 130; a background `&` job is unaffected by Ctrl-C
  at the shell prompt, then fg/bg lifecycle works; exact COM1 transcripts and
  no failure markers.
- Line/IRQ: Ctrl-C and Ctrl-Z are processed even when the foreground job is not
  reading the terminal; echo is still byte-exact and drained on trap return;
  raw mode still delivers control bytes as data.
- Regression: `just test-tty`, `just test-terminal`, `just test-shell`,
  `just test-pipe`, existing redirection/pipeline transcripts, and clean
  task/descriptor/frame/pipe accounting.

### Out of scope

- SIGTTIN/SIGTTOU stop-on-background-terminal-IO, orphaned process group
  SIGHUP, terminal hangup/disconnect, and automatic job notifications from an
  asynchronous SIGCHLD mechanism (shell polls at prompts/commands).
- Custom signal handlers, interactive SIGINT/SIGTSTP trapping in user code,
  and scripted POSIX job specs (`%1`, `%+`, `%−`).
- Multiple terminals/PTYs, `TIOCSCTTY`, `ioctl`, terminal resize, and
  full-screen terminal extras.
- Kernel heap allocation, dynamic job tables, SMP locking, and PID reuse beyond
  the fixed task slots.

## Later

### Terminal follow-up milestones

- **Full-screen terminal extras:** alternate screen buffer, scroll regions,
  insert/delete operations, terminal query responses, mouse/bracketed paste,
  and UTF-8/wide-character support as needed after the initial terminal works.

### Other later work

- Fast system-call path, FPU/XSAVE state, and SMP-safe descriptor/task/filesystem
  locking.
- Rename/link/symlink, permissions/ownership/timestamps, `rmdir`, journaling or
  crash-recovery for KATFS2, and block caching.
- Dynamic linking/ELF interpreters; environment strings and `argv[0]` synthesis.
