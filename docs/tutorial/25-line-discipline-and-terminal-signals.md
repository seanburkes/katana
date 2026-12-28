# 25. Line Discipline and Terminal Signals

Type a few characters, hit Backspace, press Ctrl-U, or press Ctrl-C while a
program is running. Those keystrokes feel like part of the terminal, not part of
the program reading them. Yet a terminal is just a byte stream coming out of an
interrupt handler. Something has to sit between the raw bytes and `SYS_READ`: it
needs to hold input until a line is complete, erase characters visually and
logically, turn Ctrl-C into a signal, and turn Ctrl-D into end-of-file. That
something is the **line discipline**.

The crux of this milestone is the boundary between a device and a process. A
process should be able to ask for a line, not assemble one byte at a time with
its own echo loop, and a foreground child blocked on input should be
interruptible without the shell dying too. The implementation stays inside the
fixed-capacity, no-heap world of `--mm:none`: the edit buffer, cooked ring, and
signal masks are bounded static arrays, and the `int $0x80` retry contract from
earlier milestones still does the blocking.

## The terminal has two layers of buffering

Before this milestone, `consoleinput.nim`'s 256-byte ring was the whole story:
the COM1 and PS/2 IRQ top halves shoved bytes in, and `SYS_READ` drained them.
Now there is a second, policy layer between the ring and the user buffer:

```text
  COM1 / PS/2 IRQ
       |
       v
 +------------------+    lineFeed()    +----------------------+
 | raw console ring | ---------------> | LineDiscipline       |
 | 256 bytes        |   echo events    | edit[256]            |
 +------------------+                  | cooked ring[256]     |
                                       | eofPending/intPending |
                                       | flags + audit        |
                                       +----------+-----------+
                                                  |
                                        linePeek/Consume
                                                  v
                                           SYS_READ user buf
```

`src/line.nim:19` defines the pure state machine. It knows nothing about
hardware, logging, or tasks, which is why `src/linetest.nim` can test it before
the terminal is initialized. `src/tty.nim:90` (`ttyPeekInput`) is the adapter:
on a canonical read it drains the raw console ring one byte at a time, calls
`lineFeed`, writes any returned echo bytes through the terminal sink, and then
peeks a completed line. Raw bytes are consumed even while their line is still
incomplete, but no user read returns until a newline, Ctrl-D, or Ctrl-C event
is available.

Why not process the bytes in the IRQ handler and echo there? The IRQ handlers
stay print-free on purpose (the same rule from the interrupt milestones): the
top half only fills the raw ring and wakes waiters. Canonical processing runs
when the blocked reader retries its syscall, in task/trap context, where echo
can safely use the same `consoleWriteTerminalChar` path as user `SYS_WRITE`.
The tradeoff is that a terminal with no reader does not echo or signal until
some task reads; the shell always has a reader, and the tutorial states the
limit plainly rather than pretending the IRQ path prints.

Two-phase input still matters for fault safety. `ttyPeekInput` copies a line
into the kernel bounce buffer and reports EOF/interrupt as an event without
consuming it. Only after `copyToUser` succeeds does `SYS_READ` call
`ttyConsumeInput` (`src/tty.nim:121`). A bad user pointer therefore returns
`-EFAULT` with the line still in the cooked ring, just as a pipe must not lose
bytes on a failed copy.

## Canonical rules in a fixed buffer

The flags are deliberately small and stored as one `uint64` word, exposed by
`SYS_TCGETATTR` (23) and `SYS_TCSETATTR` (24):

```text
  TTY_ICANON = 1   buffer until newline / EOF event
  TTY_ECHO   = 2   kernel writes typed characters and edits back
  TTY_ISIG   = 4   Ctrl-C generates SIGINT
  default    = 7   ICANON | ECHO | ISIG
```

`lineFeed` (`src/line.nim:94`) implements the editing rules:

- CR and LF both append a normalized `\n` to the line and echo `\n`.
- Backspace (`0x08`) and DEL (`0x7f`) remove the last edit byte and echo
  `\b \b`, which moves the cursor left, blanks the cell, and moves it back.
- Ctrl-U erases the whole edit line and returns a count of backspaces to echo.
- Ctrl-C with `ISIG` discards the edit line, echoes `^C\n`, increments the
  interrupt event, and returns a SIGINT event.
- Ctrl-D on an empty line records a zero-length EOF event. On a non-empty line
  it flushes the partial line without a newline.
- Printable ASCII is appended while leaving one byte of room for the newline;
  overflow increments an audit counter and drops the excess input.

Completed bytes, not incomplete edits, live in the 256-byte cooked ring. That
separation is what makes `read(0, buf, n)` behave like a terminal instead of a
pipe: it sees one complete line at a time. `linePeek` (`src/line.nim:152`)
copies at most up to the first newline without advancing, so a caller with a
small buffer can receive a prefix; `lineConsume` advances the ring, and
`lineConsumeEvent` clears one EOF or interrupt event when the user read returns
zero.

Raw mode is the absence of this policy. When `TTY_ICANON` is clear,
`ttyPeekInput` goes straight to `consoleInputPeek`, does not echo, and does not
interpret Ctrl-C: `0x03` is just a byte. That is what a full-screen editor or a
terminal probe wants, and `/bin/ttyprobe raw` verifies it.

## A small signal model, delivered on the way back to ring 3

Ctrl-C is only useful if it can stop the right process. Before this milestone
Katana had tasks, wait/reap, and blocking retry channels, but no signals. The
new model in `src/signals.nim` and `src/tasks.nim` is intentionally minimal:

```text
  SIGINT = 2   SIGQUIT = 3   SIGKILL = 9   SIGTERM = 15
  action: default terminate (exit status 128 + sig) or ignore
  SIGKILL cannot be ignored
```

Each `Task` gains two bitmasks: `pendingSignals` and `ignoredSignals`. A task
calls `SYS_SIGNAL(sig, action)` (25) to choose default or ignore, and
`SYS_KILL(pid, sig)` (26) targets a live ring-3 task. `taskSendSignal`
(`src/tasks.nim:631`) validates the signal and target, checks the ignore mask
(except for SIGKILL), ORs the bit into `pendingSignals`, and wakes a blocked
target by clearing its wait state and marking it ready. There are no custom
handlers or user signal frames yet; the word "signal" here means a pending
default action or ignore bit.

When does a pending signal actually take effect? A task can be blocked inside a
syscall, resuming at the rewound `int $0x80`, or running in ring 3 between
traps. Two hooks cover those cases:

1. `userSyscallDispatch` calls `taskDeliverPendingSignalInTrap()` at entry
   (`src/usermode.nim`). A retried read or wait after a wakeup therefore sees
   the signal before it can block again.
2. `taskTrapReturnHook` calls the same check before returning to user mode
   (`src/tasks.nim`), covering the task that signalled itself, a timer preempt,
   and a signal queued during an earlier syscall.

`taskDeliverPendingSignalInTrap` (`src/tasks.nim:660`) picks the lowest pending
non-ignored signal and calls `taskTerminateCurrentInTrap(128 + sig)`. That
reuses the existing trap termination path: close descriptors, mark the task
`tsDone`, wake a waiting parent, and request a scheduler decision on the trap
return. A parent blocked in `SYS_WAIT` wakes and observes, for example, status
`130` for SIGINT or `137` for SIGKILL.

How does a terminal Ctrl-C choose targets without sessions or process groups?
In this milestone the rule is a documented placeholder: every live ring-3 task
that currently holds a terminal descriptor receives the signal
(`fsSendSignalToTerminalTasks` at `src/fs.nim:1689`). The shell ignores SIGINT;
its children start with default actions because `fork` creates a fresh `Task`
without copying the ignore mask, and `SYS_SPAWN` creates fresh default
descriptors and masks. So Ctrl-C at the prompt is discarded by the line
discipline, ignored by the shell, and followed by a new prompt; Ctrl-C while
`/bin/ttyprobe waitint` reads the terminal terminates the child while the shell
survives and reaps it. Foreground process groups will replace this broadcast
rule in the sessions/job-control milestone.

That delivery path also explains a subtle ordering detail in the live test:

```text
katana:/> run /bin/ttyprobe waitint
TTY: waitint ready
^C
run: exit status 130
katana:/> 
```

The child is blocked in `SYS_READ` on the terminal. The Ctrl-C byte arrives,
the child's retried read pumps it through `lineFeed`, sees the SIGINT event,
broadcasts it to terminal holders (itself queued, the shell ignored), returns
zero for the read, and then the trap-return hook terminates the child before it
can execute another user instruction. The shell's `SYS_WAIT` returns the
signal status and prints `run: exit status 130`.

## The shell becomes a canonical-line consumer

Before this change `tools/fixtures/init.c` read one byte at a time and did its
own echo and backspace handling. With kernel echo enabled that would double
every character, so `read_line` (`tools/fixtures/init.c:195`) now issues one
`SYS_READ` for a line and strips the trailing newline. `_start` calls
`SYS_SIGNAL(SIGINT, SIG_IGN)` before entering `shell_main`; the prompt loop
treats a zero-length read (Ctrl-D or Ctrl-C discard) as an empty line and
prints a fresh prompt. Existing builtins, redirection, and pipelines are
untouched because they only see the resulting line text.

The transcript shows both editing and signal recovery:

```text
katana:/> pwd
/
katana:/> echo abX^H ^Hc
abc
katana:/> echo junkZ^H ^H^H ^H^H ^H^H ^H^H ^H^H ^H^H ^H^H ^H^H ^H^H ^H^H ^Hecho clean
clean
katana:/> katana:/> echo partial^C
katana:/> run /bin/ttyprobe waitint
TTY: waitint ready
^C
run: exit status 130
katana:/> run /bin/ttyprobe raw
TTY: raw ready
TTY: raw ok
run: exit status 0
katana:/> run /bin/ttyprobe canon
TTY: canon ready
hi!
TTY: canon ok
run: exit status 0
katana:/> run /bin/ttyprobe attrs
TTY: attrs ok
run: exit status 0
katana:/> exit
bye
```

Read the control bytes carefully. `^H ^H` after `echo abX` is the kernel's
three-byte `\b \b` erase echo; the shell received `echo abc`. The long run of
`^H ^H` after `echo junkZ` is the ten-character Ctrl-U erase; the shell received
only `echo clean`. `katana:/> katana:/>` is Ctrl-D returning a zero-length line
followed by the shell reprinting its prompt. `echo partial^C` shows Ctrl-C
discarding the incomplete line and reprinting the prompt. In the raw probe,
`A`, `0x03`, and `B` are sent with no newline and no echo; `0x03` arrives as
data, the probe prints `TTY: raw ok`, and a following `attrs` run confirms the
flags were restored to the default `7`.

The individual pieces are also checked without the shell. `src/linetest.nim`
tests the pure `LineDiscipline` model (canonical buffering, CR/LF, multiple
lines, partial reads, Backspace/DEL, Ctrl-U, overflow recovery, Ctrl-D empty and
partial, Ctrl-C event, flag validation) and then boots `/bin/ttyprobe attrs`
and `/bin/ttyprobe sig` in ring 3. `attrs` checks default flags on fds 0/1,
`EINVAL` for an unknown flag bit, `EBADF` for fd 7, `ENOTTY` (-25) on a file
descriptor, SIGKILL-ignore rejection, invalid signal/pid errors, and
ignore/default toggling. `sig` uses two pipes and `fork` to verify that an
ignored SIGINT leaves a child alive and that an unignored SIGKILL terminates a
spinning child with status 137. Observed model output:

```text
TTY: model ok
TTY: attrs ok
TTY: child survived
TTY: sig ok
TTY: kill ok
TTY: summary lines=9 erases=1 interrupts=1 eofs=2 termios=7 signals=3 kills=2
KATANA: TTY OK
```

The new suite is `just test-tty` (`src/linetest.nim` + `tools/fixtures/ttyprobe.c`
+ `tools/boot/test-tty.sh`). Its live half drives the normal shell over COM1
with exact byte comparisons so that an unexpected echo during raw mode fails
rather than hiding in the transcript. Observed result:

```text
$ just test-tty
  ok    model: canonical line discipline, flags, Ctrl-C/D, ttyprobe attrs/signals (build/serial-tty-model.bin)
  ok    live: canonical editing, Ctrl-D/Ctrl-C, child signal 130, raw mode, flag restore (build/serial-tty-live.bin)
tty: all variants passed
```

The initramfs now packs 18 entries including `/bin/ttyprobe` (`mkinitramfs:
build/initramfs.img 151653 bytes, 18 entries`); the filesystem tests' expected
entry count moved from 17 to 18 accordingly.

## What was verified and what was not

Verified under QEMU/OVMF:

- pure line-discipline model: canonical buffering to newline, CR/LF
  normalization, multiple lines, newline-stopping partial reads, Backspace/DEL
  and Ctrl-U echo counts, overflow bounds and recovery, Ctrl-D empty and partial
  EOF, Ctrl-C SIGINT event and echo, flag validation, and audit counters;
- ring-3 `/bin/ttyprobe`: `SYS_TCGETATTR`/`SYS_TCSETATTR` default `7`, invalid
  mask `EINVAL`, non-terminal `ENOTTY`, bad fd `EBADF`, raw three-byte read
  including `0x03` as data with no echo or termination, canonical line read
  echoed by the kernel, ignored SIGINT surviving `SYS_KILL`, SIGKILL
  reject-ignore and default termination status `137`, invalid pid/signal errors;
- live `/bin/init`: canonical echo, Backspace, Ctrl-U, Ctrl-D prompt
  preservation, Ctrl-C line discard and prompt recovery, Ctrl-C terminating a
  foreground terminal reader with `run: exit status 130`, raw mode, restoration
  of flags to 7, exact COM1 transcript, and clean shutdown;
- audit fields (`termiosCalls`, `termiosFaults`, `signalCalls`, `killCalls`,
  `signalFaults`, `signalsIgnored`, `signalsDelivered`, plus line-discipline
  counters), no leaked descriptors/tasks/frames, intact stack canaries;
- existing `just test-terminal` framebuffer/keyboard/Backspace/ANSI checks,
  `just test-shell`, `just test-pipe`, `just test-fd`, `just test-fs`,
  `just check`, and the full `just test-all` suite.

Not implemented or verified:

- custom signal handlers/signal frames, signal masks/restart semantics, or
  delivery while a task is running until its next trap;
- SIGPIPE delivery (pipes still return `EPIPE` directly), SIGTSTP/SIGCONT/SIGHUP,
  sessions, controlling terminals, foreground process groups, and job control;
- multiple terminals/PTYs, `ioctl`, window size, terminal query responses,
  history/arrow editing, UTF-8/wide characters, XON/XOFF flow control;
- delivery to a task that never traps again (the signal stays pending until its
  next syscall or interrupt trap returns).

## Summary

1. `src/line.nim` owns the bounded canonical rules (edit buffer, cooked ring,
   flags, echo/edit events, Ctrl-C/D semantics) with no hardware dependencies;
   `src/tty.nim` pumps the interrupt-fed raw ring through it on read retry and
   keeps raw mode as a direct pass-through.
2. `SYS_TCGETATTR` (23) and `SYS_TCSETATTR` (24) expose one flags word
   (`ICANON|ECHO|ISIG`, default 7) on terminal descriptors only, with `ENOTTY`
   for non-terminals and `EINVAL` for unknown bits.
3. `src/tasks.nim` and `SYS_SIGNAL`/`SYS_KILL` (25/26) add per-task pending and
   ignored masks for SIGINT/SIGQUIT/SIGKILL/SIGTERM; pending default signals
   terminate with `128 + sig` at syscall entry or trap return, and terminal
   Ctrl-C broadcasts to terminal-holding tasks until sessions/job control exist.
4. `/bin/init` now consumes canonical lines and ignores SIGINT; `/bin/ttyprobe`
   and `just test-tty` verify the kernel line discipline, raw/canonical switch,
   signal ignore/kill behavior, and exact live shell transcripts.

## Things to try

- Run `just test-tty` after removing the `taskDeliverPendingSignalInTrap()`
  call from `userSyscallDispatch`; why can a blocked `waitint` child miss its
  SIGINT even though the trap-return hook still exists?
- Set the terminal to raw mode inside a shell front-end and press Ctrl-C; trace
  which byte reaches your program and why no SIGINT is generated. Then turn on
  `TTY_ISIG` with `TTY_ICANON` clear and compare with the current implementation.
- Change `LineEditSize` to 32 and feed a 40-character line; which counter
  advances, what does the next `SYS_READ` return, and why does Ctrl-U still
  recover the prompt?
- Why does the shell not inherit its ignored SIGINT across `fork` in this
  milestone, and what extra `SYS_SIGNAL` call would a Unix-faithful shell need
  before `exec` if ignore masks were inherited?
