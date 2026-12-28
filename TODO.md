# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone — pipes and descriptor control

### Learning goal

Understand how Unix composes processes without copying data through user space:
a bounded kernel pipe object with reference-counted read/write endpoints, a
wait/block contract for full/empty pipes, close-on-exec descriptor flags, and a
small `fcntl` control surface on top of the existing per-task descriptor table.
Then use those kernel pieces in the freestanding shell to support `<` stdin
redirection and `|` pipelines.

### Ordered checkpoints

1. Extend the descriptor model in `src/fs.nim`:
   - add per-slot descriptor flags (`FD_CLOEXEC`), `O_CLOEXEC`/`O_NONBLOCK`
     open flags, and `fcntl` operations (`F_DUPFD`, `F_DUPFD_CLOEXEC`,
     `F_GETFD`, `F_SETFD`, `F_GETFL`, `F_SETFL`);
   - add a fixed pool of bounded pipe objects (`MaxPipes`, 1 KiB ring each) with
     read/write endpoint descriptions, reference-counted endpoint lifetime,
     EOF on last writer close, `EPIPE` on last reader close, and blocking retry
     channels;
   - close `FD_CLOEXEC` slots on successful `SYS_EXEC` only, clear
     `FD_CLOEXEC` on `dup`/`dup2`/`F_DUPFD`, and preserve slot flags across
     `fork`.
2. Add `SYS_PIPE` (21) and `SYS_FCNTL` (22) in `src/usermode.nim`; route pipe
   reads/writes through syscall read/write paths with nonblocking `EAGAIN` and
   blocking via `taskBlockOnChannelInTrap`.
3. Extend the shell fixture `tools/fixtures/init.c` with `<` stdin redirection,
   `|` pipelines, and stdin-capable `cat`; preserve existing single-command
   `>`/`run`/`exec` transcripts and `SYS_SPAWN` behavior.
4. Add model self-tests (`src/pipetest.nim`) and a ring-3 `/bin/pipeprobe`
   fixture exercising pipes, blocking, EOF/EPIPE, fcntl flags, `O_CLOEXEC`
   across exec, and fork-shared pipe ends. Raise the initramfs archive cap from
   128 KiB to 256 KiB for the extra fixture.
5. Add `tools/boot/test-pipe.sh` / `just test-pipe` covering the model boot and
   the live shell transcript for `<`, `|`, multi-stage pipelines, external
   commands in pipelines, redirection on a pipeline stage, and error recovery.
6. Update `docs/phase0-contract.md` (syscall/FLAGS/pipe contract, mount list,
   targets, initramfs entry count) and write `docs/tutorial/24-pipes-and-descriptor-control.md`
   from observed output.

### Reproducible commands

```sh
just check
just test-pipe
just test-fd
just test-shell
just test-all
```

### Acceptance criterion

`just check` is green; `just test-pipe` boots the model variant to
`KATANA: PIPE OK` and drives the normal shell to produce exact `<`/`|` output
with no leaked descriptors, frames, tasks, or pipe objects; `just test-all`
passes with the existing descriptor/shell suites unchanged except for the
documented archive entry count.

### Verification checks

- Model: pipe ring FIFO/wrap/partial/EOF/`EPIPE`, `fsWouldBlock`, endpoint
  reference counts, `fcntl` flags, `dup`/`dup2`/`F_DUPFD` flag rules,
  `O_CLOEXEC` close on exec, fork flag/pipe inheritance, pipe-pool exhaustion,
  audit counters, cleanup counts.
- Ring 3: `/bin/pipeprobe` ABI behavior for `SYS_PIPE`/`SYS_FCNTL`, nonblocking
  `EAGAIN`, blocking writer/reader wakeups across fork, `EPIPE`, `O_CLOEXEC`
  across `exec`, `dup` clearing `FD_CLOEXEC`, invalid fd/command errors.
- Live shell: `<` for builtins and `run`, `|` for builtin and external stages,
  multi-stage pipeline, pipeline stage `>` redirection, file content verification,
  error diagnostics and prompt recovery, COM1 transcript, and no failure markers.
- Audit: `pipes`, `pipeReads`, `pipeWrites`, `fcntls`, and fault counters
  advance; `fsOpenHandleCount`/`fsOpenDescriptionCount`/`fsOpenPipeCount` return
  to zero; no frame/task leaks.

### Out of scope

- Line discipline, terminal signals, `SIGPIPE` delivery (broken pipe returns
  `EPIPE` directly), process groups, sessions, job control, and PTYs.
- `>>` append, `O_APPEND`, file locking (`F_SETLK`), and non-file `ioctl`.
- Multiple consoles, kernel heap allocation, dynamic pipe sizing, and SMP
  locking.
