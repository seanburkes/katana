# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone: Terminal descriptors, dup2, and shell redirection

**Learning goal:** finish the first process-integration slice of the initial
terminal. The on-screen terminal can now interpret ANSI output, but the console
is still hard-wired into syscalls instead of being a real per-process file
descriptor. `SYS_READ` special-cases fd 0, `SYS_WRITE` ignores its descriptors,
fds 0/1/2 cannot be closed or duplicated, and a child cannot send its output
anywhere except both the framebuffer and COM1. Turn fds 0/1/2 into ordinary
per-task descriptor slots backed by a terminal device, add `dup`/`dup2`, route
all descriptor reads/writes through one bounded table, and prove it with a
shell that can redirect output to a file. Line discipline, signals, pipes, job
control, and full-screen terminal extras stay for later slices.

### Gaps at `3154e83` (post-ANSI terminal milestone)

- **Console I/O bypasses descriptors.** `SYS_WRITE` loops over the copied user
  buffer and calls `consoleWriteTerminalChar` with no fd argument or access
  check; `SYS_FWRITE` rejects every fd below `FirstFileFd` (3). `SYS_READ`
  special-cases fd 0 as the console input ring, while fds 1/2 are rejected and
  fd 0 cannot name a file even if stdin were redirected.
- **0/1/2 are reserved, implicit slots.** `src/fs.nim` owns only file
  descriptors 3..7 (`FirstFileFd = 3`, `MaxFdsPerTask = 8`); `SYS_CLOSE` on
  0/1/2 returns `EBADF`, `SYS_OPEN` cannot allocate a closed low descriptor,
  and there is no duplicated-slot/refcount path for console descriptors.
  `fsForkForTask` copies only the file slots; new `SYS_SPAWN` children have an
  empty file table and rely on implicit console behavior; `SYS_EXEC` preserves
  only that file table.
- **No descriptor duplication or redirection.** There is no `SYS_DUP`/`SYS_DUP2`
  (numbers 19/20 are unused), no generic write on an arbitrary descriptor, no
  shell redirection syntax, and `/bin/init` has no fork wrapper so `run` uses
  `SYS_SPAWN` and a child cannot inherit a redirected fd table.
- **No terminal device object or descriptor tests.** The input ring
  (`src/consoleinput.nim`) and output router (`src/console.nim`/`src/serial.nim`)
  are called directly from the syscall dispatcher. The shell still performs
  its own echo/backspace editing in `read_line`; there is no fixture or test
  proving low-fd close/reopen/dup/dup2 sharing, wrong-access errors, fork/exec
  inheritance, or redirected output staying off the terminal.

### Ordered checkpoints

1. **Bounded terminal device and unified per-task descriptor table**
   - Introduce a terminal device abstraction (for example `src/tty.nim`) for
     the single system console: reading uses the existing console input ring
     and blocking/wake semantics; writing uses `consoleWriteTerminalChar` so
     framebuffer ANSI parsing and the raw COM1 mirror remain unchanged. It owns
     no heap, no new interrupt path, and no line discipline in this slice:
     bytes still reach `SYS_READ` raw and the shell keeps doing its own echo.
   - Replace the split implicit-console/file descriptor handling with one
     bounded per-task descriptor table covering all fds 0..7. Each slot is
     either empty or references a shared description with a kind (terminal or
     file), access mode, and reference count. File descriptions keep their
     shared offset/node/unlinked-tombstone lifetime so `dup`/`dup2` and fork
     share offsets exactly like existing fork tests require. Terminal
     descriptors reference the terminal device with read/write access.
   - Initialize every new user task (including `/bin/init` and `SYS_SPAWN`
     children) with default fds 0 = readable terminal, 1 and 2 = writable
     terminal. `SYS_OPEN` allocates the lowest free descriptor in 0..7, so a
     process that closes fd 1 can have `open` return fd 1. Closing a terminal
     descriptor releases only that reference and leaves the global terminal
     usable through other descriptors. Task termination/reap and all failure
     rollbacks close every slot exactly once.
   - Add explicit descriptor operations and make the existing syscalls use
     them without changing the old stdout `SYS_WRITE` ABI:
     - `SYS_WRITE(buf, len)` still writes to the process's descriptor 1 (stdout)
       through the terminal/file descriptor layer, so redirecting fd 1 changes
       where the shell's `write_str` goes and closing fd 1 makes it fail;
     - `SYS_READ(fd, buf, len)` works on any readable terminal or file
       descriptor, blocks/retries on an empty terminal, and returns `EBADF` for
       empty/wrong-access slots and `EINVAL` for wrong-kind operations;
     - `SYS_FWRITE(fd, buf, len)` becomes the general write operation for
       writable terminal or file descriptors while preserving the bounded
       bounce buffer and copy-fault rollback rules;
     - `SYS_CLOSE(fd)` closes 0..7, is idempotent only in the sense that a
       second close returns `EBADF`, and releases the last description
       reference; `SYS_OPEN` continues to create/truncate files as today;
     - `SYS_SEEK`/`SYS_GETDENTS` remain file operations and reject terminal
       descriptors without corrupting state.
   - Preserve fork/exec/spawn contracts: `SYS_FORK` duplicates the full
     0..7 table and shares descriptions with refcounts; `SYS_EXEC` preserves
     the descriptor table (as it does today); `SYS_SPAWN` still gives a fresh
     child only the default terminal fds (no inherited parent files); failed
     fork/exec/spawn paths leave both tables and description counts unchanged.
     Keep fs archive/KATFS2 formats and existing filesystem syscall behavior
     intact.

2. **`SYS_DUP` and `SYS_DUP2`**
   - Add syscalls 19 `SYS_DUP(oldfd)` and 20 `SYS_DUP2(oldfd, newfd)` with the
     standard bounded-descriptor semantics:
     - `dup` returns the lowest free fd 0..7 sharing the same description and
       increments its reference count; invalid/closed `oldfd` returns `EBADF`;
       full table returns `EMFILE` (`-24`);
     - `dup2` validates `oldfd`, and when `oldfd == newfd` (and valid) returns
       `newfd` without changing the table; otherwise installs a second
       reference to `oldfd`'s description at `newfd`, closing any previous
       `newfd` reference first. An invalid `oldfd`, self-dup of a closed fd, or
       out-of-range `newfd` leaves the table untouched; `newfd` out of range
       returns `EBADF`.
     - Duplicating a file shares its offset and access mode; duplicating a
       terminal shares the same console endpoint and access; write to a
       read-only descriptor or read from a write-only descriptor returns
       `EBADF`.
   - Add audit counters for descriptor duplication/close/terminal vs file
     operations without changing existing audit field meanings (existing
     `SYS_WRITE`/`SYS_READ`/`SYS_FWRITE` counters must remain stable for
     current tests). Ensure no reference count can overflow or go negative and
     rejected operations never change descriptor counts.

3. **Shell redirection and process fixture**
   - Add a freestanding fixture `/bin/fdprobe` (built into the initramfs)
     exercising the syscall ABI directly: `dup`/`dup2` lowest-free and
     shared-offset behavior, close/reopen fd 1, write-to-file-then-read-back,
     wrong-access/wrong-kind errors, `dup2(old, old)` no-op, invalid fds leave
     state unchanged, fork inheritance, exec preservation, and a child's
     redirect restoring/not disturbing the parent's fd table. It should emit
     deterministic markers and a final success line.
   - Extend `/bin/init` (`tools/fixtures/init.c`) with `SYS_FORK`, `SYS_DUP`,
     and `SYS_DUP2` wrappers and simple stdout redirection syntax
     (`> <path>`) for commands. Use open(`O_WRONLY|O_CREAT|O_TRUNC`) plus
     `dup2`/`dup` to redirect and restore stdout on every success and failure
     path; external `run` redirection uses fork + `dup2` + `exec` + `wait`
     while builtins such as `echo` save/restore fd 1 around the command. Leave
     existing commands and the exact non-redirected shell transcript
     unchanged, and report open/dup/exec errors without leaking a changed fd 1
     into the prompt.
   - Demonstrate redirecting `echo` into a file and running a child with
     redirected output: the redirected bytes must appear in the file (read
     back with `cat`), not on COM1 or the framebuffer, while the prompt and
     unredirected commands still use the terminal normally.

4. **Tests, docs, and milestone closeout**
   - Add `src/fdtest.nim` (or extend existing process tests) with pure/model
     checks for descriptor table init, lowest-free allocation across 0..7,
     dup/dup2/close refcounts, shared file offsets and unlinked lifetime,
     terminal access modes, error paths, fork table copy, exec preservation,
     spawn defaults, and reap cleanup. Add `tools/boot/test-fd.sh` and
     `just test-fd` covering the model and a real shell/COM1 run with
     redirection, file contents, framebuffer/COM1 absence of redirected bytes,
     and `/bin/fdprobe`, while keeping `test-terminal`, `test-shell`,
     `test-fork`, `test-exec`, `test-fs`, `test-fs2`, and `test-all` green.
     Update the initramfs entry count assertions for the added fixture.
   - Update `docs/phase0-contract.md`: descriptor table/kind/access/refcount
     rules, terminal device read/write behavior, new syscall numbers and
     `SYS_WRITE` compatibility meaning, fork/exec/spawn/reap lifecycle, shell
     `>` syntax, fixture, and new test target.
   - Add `docs/tutorial/23-terminal-descriptors.md` from observed serial
     transcripts, fixture output, audit counters, and fd/refcount state.
     Explain the crux (why a console must become a descriptor to be
     composable), draw the per-task table/description/terminal/file refcount
     relationships and fork vs spawn diagrams, list verified/not-verified
     work, and include experiments.
   - Reset this file to `## Next milestone — not yet specified` once complete.

### Reproducible commands

```sh
just build
just test-fd
just test-shell
just test-terminal
just test-fork
just test-exec
just check && just test-all
```

### Acceptance criterion

- Every user task has a bounded per-task descriptor table covering 0..7 with
  default terminal descriptors 0/1/2. The shell reads input from fd 0 and writes
  unredirected output to fd 1 through the descriptor layer, with the existing
  framebuffer/COM1 and serial fallback behavior unchanged.
- `SYS_OPEN` returns the lowest free descriptor; `SYS_CLOSE` works on 0..7;
  `SYS_READ`, `SYS_WRITE`, and `SYS_FWRITE` honor descriptor kind/access;
  `SYS_DUP` and `SYS_DUP2` implement shared-description reference counting and
  documented error cases without corrupting tables.
- Fork shares all descriptor descriptions with correct refcounts, exec keeps
  the table, spawn starts with fresh default terminal descriptors, and
  termination/failed operations release references exactly once. File offsets,
  unlinked-file tombstones, and existing fs/fork/exec behavior are unchanged.
- `/bin/init` supports `> path` redirection using `dup2`, redirects a builtin
  and a forked/execed child, writes only to the target file, and restores the
  terminal prompt on success and error paths. `/bin/fdprobe` passes all direct
  syscall checks.
- `just test-fd`, `just test-shell`, `just test-terminal`, `just test-fork`,
  `just test-exec`, `just check`, and `just test-all` pass; the initramfs count
  and contract/tutorial documentation are updated.

### Verification checks

- Descriptor model: default 0/1/2 terminal access, lowest-free allocation
  across closed low fds, dup/dup2/close refcount transitions, shared file
  offsets and unlinked tombstone lifetime, terminal read/write against wrong
  access, wrong-kind seek/getdents, self-dup no-op, invalid fd errors leaving
  table/refcounts byte-identical, and no overflow at table/description limits.
- Task lifecycle: fork duplicates all open slots and shares descriptions;
  child close does not close parent; exec retains descriptors; spawn has only
  default terminal slots; failed fork/exec/spawn rolls back references; reap
  and termination close all slots once.
- Shell/live: existing COM1/PS2 shell transcript and ANSI/framebuffer pixel
  checks unchanged; `echo ... > /data/...` and a redirected `run` produce no
  redirected bytes on COM1 or framebuffer, `cat` reads the exact file bytes,
  prompt returns with fd 1 restored, and error cases (`> /missing`, closed
  stdout) report errors and keep the shell usable.
- Full regression: `just check`, `just test-fd`, `just test-shell`,
  `just test-terminal`, `just test-fork`, `just test-exec`, `just test-fs`,
  `just test-fs2`, and `just test-all` remain green with updated initramfs
  entry assertions.

### Out of scope (deliberately deferred)

- Pipes, FIFOs, `fcntl`, `O_CLOEXEC`, descriptor flags, nonblocking I/O, and
  shell pipelines (`|`), background jobs, quoting, or job-control syntax.
- Canonical/raw line discipline, kernel echo/line editing, erase/kill chars,
  Ctrl-C/Ctrl-D/Ctrl-Z, signals, process groups, sessions/controlling
  terminals, foreground/background process control, or multiple terminals/pty.
- Full-screen terminal extras (alternate screen, scroll regions,
  insert/delete, query replies, mouse/bracketed paste, UTF-8/wide glyphs),
  256/truecolor, or terminal resize.
- Changing the existing `SYS_WRITE(buf, len)` ABI, fast `SYSCALL`/`SYSRET`,
  FPU/XSAVE/SMP locking, or KATFS/KATFS2 on-disk formats. No `<` stdin or `>>`
  append redirection unless needed for this milestone; those wait for the
  pipe/descriptor-control slice.

## Later

### Terminal follow-up milestones

- **Pipes and descriptor control:** pipes (plus shell `|`/`<` syntax), `fcntl`,
  `O_CLOEXEC`, and descriptor flags on top of the per-task table.
- **Line discipline and terminal signals:** canonical vs raw input buffering,
  kernel echo/line editing, termios-like control, and Ctrl-C/Ctrl-D generating
  signals.
- **Sessions and job control:** controlling terminals, foreground process
  groups, session semantics, and shell job control.
- **Full-screen terminal extras:** alternate screen buffer, scroll regions,
  insert/delete operations, terminal query responses, mouse/bracketed paste,
  and UTF-8/wide-character support as needed after the initial terminal works.

### Other later work

- Fast system-call path, FPU/XSAVE state, and SMP-safe descriptor/task/filesystem
  locking.
- Rename/link/symlink, permissions/ownership/timestamps, `rmdir`, journaling or
  crash-recovery for KATFS2, and block caching.
- Dynamic linking/ELF interpreters; environment strings and `argv[0]` synthesis.
