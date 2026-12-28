# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone — not yet specified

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
