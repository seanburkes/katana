# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone — not yet specified

## Later

### Terminal follow-up milestones

- **TTY and process integration:** promote console fds 0/1/2 to a real terminal
  device abstraction, add `dup2`/redirection and pipes, `O_CLOEXEC`/`fcntl`,
  canonical vs raw line discipline, Ctrl-C/Ctrl-D signal generation, foreground
  process groups/controlling terminal/session semantics, and job control.
- **Full-screen terminal extras:** alternate screen buffer, scroll regions,
  insert/delete operations, terminal query responses, mouse/bracketed paste,
  and UTF-8/wide-character support as needed after the initial terminal works.

### Other later work

- Fast system-call path, FPU/XSAVE state, and SMP-safe descriptor/task/filesystem
  locking.
- Rename/link/symlink, permissions/ownership/timestamps, `rmdir`, journaling or
  crash-recovery for KATFS2, and block caching.
- Dynamic linking/ELF interpreters; environment strings and `argv[0]` synthesis.
