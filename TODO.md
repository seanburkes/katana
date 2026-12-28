# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone — line discipline and terminal signals

### Learning goal

Understand how a terminal device turns a raw interrupt-fed byte stream into
editable, signal-generating input. Add a fixed-capacity kernel line discipline
(canonical vs raw input, kernel echo, Backspace/Ctrl-U editing, Ctrl-C
interrupt, Ctrl-D canonical EOF), termios-like control syscalls, and a minimal
per-task pending/ignore/default-terminate signal model delivered on trap
return. Then teach `/bin/init` to read canonical lines and ignore SIGINT so
Ctrl-C interrupts foreground children and returns a fresh prompt without
userspace echo.

### Ordered checkpoints

1. Add a pure allocation-free line discipline in `src/line.nim`:
   - flags `TTY_ICANON = 1`, `TTY_ECHO = 2`, `TTY_ISIG = 4` (mask 7);
   - a bounded edit line and cooked output ring that buffer canonical input
     until newline, normalize CR to NL, implement Backspace/DEL erase with
     `\b \b` echo, Ctrl-U line kill, Ctrl-C discard + `^C\n` + SIGINT event,
     and Ctrl-D EOF (empty line is a zero-length read, non-empty flushes the
     partial line);
   - audit counters for lines, bytes, erases, interrupts, EOFs, and overflows.
2. Wire `src/tty.nim` to the global line discipline: canonical reads pump the
   raw console ring when retried after wakeup, echo through the terminal sink,
   and report signal events to the syscall layer; raw mode bypasses the line
   discipline and preserves immediate byte delivery. Keep two-phase
   peek/consume so a failed `copyToUser` cannot consume input.
3. Add minimal signal state to `src/tasks.nim` and syscall delivery in
   `src/usermode.nim`:
   - per-task pending and ignored signal masks with SIGINT (2), SIGQUIT (3),
     SIGKILL (9), and SIGTERM (15); default action terminates with exit status
     `128 + signal`, SIGKILL cannot be ignored;
   - `SYS_SIGNAL` (25) default/ignore control and `SYS_KILL` (26) process
     targeting; wake blocked targets and deliver pending default-terminate
     signals on trap return and on syscall retry;
   - broadcast terminal signals to live user tasks holding terminal descriptors
     as the placeholder before sessions/frontmost groups exist.
4. Add `SYS_TCGETATTR` (23) and `SYS_TCSETATTR` (24) using a direct flags word,
   validate terminal descriptors and flag masks with `ENOTTY` (-25), default to
   canonical + echo + isig, and extend user audit counters (`termiosCalls`,
   `termiosFaults`, `signalCalls`, `killCalls`, `signalFaults`,
   `signalsIgnored`, `signalsDelivered`).
5. Update the shell fixture `tools/fixtures/init.c` to ignore SIGINT and read
   canonical lines without userspace echo/backspace while preserving existing
   prompts, redirection/pipeline behavior, and `run: exit status N` (signal
   terminations report `128 + signal`). Add `/bin/ttyprobe` exercising
   termios flags/errors, raw input including Ctrl-C as data, canonical input,
   ignore/kill behavior, and a `waitint` mode terminated by Ctrl-C. Raise the
   initramfs to 18 entries.
6. Add the line-discipline/termios model self-test (`src/linetest.nim`),
   `tools/boot/test-tty.sh`, and `just test-tty` covering the model boot,
   `/bin/ttyprobe`, and live shell editing/Ctrl-C/Ctrl-D/raw/signal behavior.
   Update `docs/phase0-contract.md` and write
   `docs/tutorial/25-line-discipline-and-terminal-signals.md` from observed
   output.

### Reproducible commands

```sh
just check
just test-tty
just test-terminal
just test-shell
just test-pipe
just test-all
```

### Acceptance criterion

`just check` is green; `just test-tty` boots the model variant to
`KATANA: TTY OK` and drives the normal shell to produce exact transcripts for
canonical echo, Backspace, Ctrl-U, Ctrl-D, Ctrl-C prompt recovery, Ctrl-C
child termination with `run: exit status 130`, and raw mode with no echo or
signal; `just test-all` passes with existing suites unchanged except for the
documented 18-entry initramfs count.

### Verification checks

- Model: canonical buffering to newline, multiple lines and partial reads,
  CR/LF normalization, Backspace/DEL erase and echo, Ctrl-U line kill, line
  overflow, Ctrl-C event, Ctrl-D empty/partial EOF, flag validation, and raw
  passthrough invariants in `src/line.nim`.
- Ring 3: `/bin/ttyprobe` verifies default flags 7, TCSETATTR invalid mask
  `EINVAL`, non-terminal fd `ENOTTY`, raw read of three bytes including
  `0x03` without echo or termination, canonical line read, `SYS_SIGNAL`
  ignore + self `SYS_KILL` survival, SIGKILL ignore rejection, invalid
  pid/signal errors, and nonterminal descriptor rejection.
- Live shell: canonical editing and execution, Backspace/Ctrl-U echo, Ctrl-D
  prompt preservation, Ctrl-C discards the line and produces a new prompt,
  Ctrl-C terminates a foreground terminal reader with status 130, raw-mode
  probe restores terminal flags, exact COM1 transcripts, and no failure
  markers.
- Audit: line-discipline counters, termios/kill/signal audit fields advance;
  `fsOpenHandleCount`/`fsOpenDescriptionCount`/`fsOpenPipeCount` return to
  zero; no task or frame leaks; terminal flags restored to default after the
  live probe.
- Regression: `just test-terminal` framebuffer/serial cursor, Backspace,
  clear, and ANSI checks still pass; shell/pipes/fd transcripts unchanged.

### Out of scope

- Custom signal handlers (`sigaction`), signal masks/restart semantics, and
  signal-frame delivery to user code; only default terminate and ignore.
- SIGPIPE delivery (pipe writes still return `EPIPE` directly), SIGTSTP,
  SIGCONT, and SIGHUP.
- Sessions, controlling terminals, foreground process groups, job control,
  and shell background jobs (`&`).
- Multiple terminals/PTYs, `ioctl`, window size, terminal query responses,
  history/arrow editing, UTF-8/wide characters, XON/XOFF flow control, and
  kernel heap allocation.

## Later

### Terminal follow-up milestones

- **Sessions and job control:** controlling terminals, foreground process
  groups, session semantics, signal target groups, and shell job control.
- **Full-screen terminal extras:** alternate screen buffer, scroll regions,
  insert/delete operations, terminal query responses, mouse/bracketed paste,
  and UTF-8/wide-character support as needed after the initial terminal works.

### Other later work

- Fast system-call path, FPU/XSAVE state, and SMP-safe descriptor/task/filesystem
  locking.
- Rename/link/symlink, permissions/ownership/timestamps, `rmdir`, journaling or
  crash-recovery for KATFS2, and block caching.
- Dynamic linking/ELF interpreters; environment strings and `argv[0]` synthesis.
