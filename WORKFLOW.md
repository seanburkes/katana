# Katana Workflow

## Feature worktrees

Use **one git worktree per scoped feature**, and keep the main checkout
(`/home/sean/src/katana`) on `main` and clean as the integration surface.

Why:

- Each worktree has its own ignored `build/`, `nimcache/`, ELF, image, and smoke
  capture, so parallel features cannot clobber each other's artifacts.
- The main checkout never carries half-finished work or needs a stash to switch tasks.
- Independent slices can build and boot in parallel; the main checkout is only for
  integration and review.

### Flow

Start a feature from current `main`:

```sh
but worktree new <feature-branch>
```

Work from the printed worktree directory, then commit and push there (omit `-b`; the
worktree already has its branch checked out):

```sh
just check
but commit -m "<message>"
but push <feature-branch>
```

When the feature is accepted, land and clean up:

```sh
but merge <feature-branch>
but worktree remove <feature-branch>
but branch delete <feature-branch>
```

Keep one feature in integration at a time. Parallelize worktrees only when the
features are independent and their interfaces/acceptance criteria are agreed.

### Caveats

- `but commit` from a linked worktree may not run the pre-commit hook; run `just check`
  explicitly before committing there.
- `just debug` binds GDB to `127.0.0.1:1234`; run only one debug session at a time.
- A one-line docs or typo fix can stay in the main checkout; use a worktree when the
  change is a scoped feature or may overlap other work.

## Local checks

- `just check` — build, ELF contract checks (`check-elf`), and boot smoke test with
  timings printed per stage.
- `just check-elf` — ELF/segment/request/symbol/map checks only.
- `just test-boot` — boot `build/katana.img` and require exactly one
  `KATANA: BOOT OK` line.
- `just install-hooks` — install the tracked pre-commit hook into this checkout.
