# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone — not yet specified

## Later

### Terminal follow-up milestones

- **Terminal control sequences and rendering:** add a small, explicit VT/ANSI
  control-state machine on top of the terminal core: CSI cursor movement,
  erase line/display, clear screen, CR/LF/backspace interactions, save/restore
  cursor, SGR foreground/background colors (16-color palette) with bounded
  parser state, and scroll-region handling if needed. Extend model/pixel tests
  and use it for colored prompts/diagnostics.
- **TTY and process integration:** promote console fds 0/1/2 to a real terminal
  device abstraction, add `dup2`/redirection and pipes, `O_CLOEXEC`/`fcntl`,
  canonical vs raw line discipline, Ctrl-C/Ctrl-D signal generation, foreground
  process groups/controlling terminal/session semantics, and job control.

### Other later work

- Fast system-call path, FPU/XSAVE state, and SMP-safe descriptor/task/filesystem
  locking.
- Rename/link/symlink, permissions/ownership/timestamps, `rmdir`, journaling or
  crash-recovery for KATFS2, and block caching.
- Dynamic linking/ELF interpreters; environment strings and `argv[0]` synthesis.
