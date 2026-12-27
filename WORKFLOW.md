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

Work from the printed worktree directory. Commit there (omit `-b`; the worktree
already has its branch checked out):

```sh
just check
but commit -m "<message>"
```

When the feature is accepted, land it directly on `origin/main` and clean up from
the main checkout:

```sh
but merge <feature-branch> --yes
but worktree remove <feature-branch>
but branch delete <feature-branch>
but pull
```

Without `--yes`, `but merge` refuses to update `origin/main` without confirmation.
Remove the worktree and delete the branch *before* running `but pull`: pulling
first integrates and removes the feature branch, leaving the worktree on a
synthetic `sb-branch-1` branch that needs separate cleanup. Use `but push
<feature-branch>` / `but pr new` instead of `but merge` when a PR is wanted.

Keep one feature in integration at a time. Parallelize worktrees only when the
features are independent and their interfaces/acceptance criteria are agreed.

### Milestone playbook

Every feature milestone follows the same loop:

1. Scope the milestone in `TODO.md` in the worktree: learning goal, ordered
   checkpoints, reproducible commands, acceptance criterion, verification checks,
   and out-of-scope boundaries. Commit the scope.
2. Implement in small bootable increments, keeping `just check` green.
3. Add a self-test script `tools/boot/test-<name>.sh` and a `just test-<name>`
   target; `just test-all` discovers the scripts automatically. Make the script
   executable.
4. If you add a Limine request, add it to `src/boot/limine.nim`; the structural
   checks in `tools/check/check-elf.sh` cover the request section automatically,
   so verify with `just check-elf`.
5. Update the `docs/phase0-contract.md` Interface Contract for new targets. If
   tool pins change, update `justfile` and the phase0 tool table/hashes together.
6. Write `docs/tutorial/NN-slug.md` from observed serial output, registers, and
   GDB state.
7. Run `just check && just test-all`, commit, then land and clean up as above.
8. Reset `TODO.md` to `## Next milestone — not yet specified` once the milestone
   is complete.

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
- `just test-all` — run every `tools/boot/test-*.sh` suite (builds each variant
  and boots QEMU); use this before landing a milestone.
- `just install-hooks` — install the tracked pre-commit hook into this checkout.
