# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone: environment strings and argv[0] synthesis

Learning goal: understand how a process receives its initial strings from the
kernel, why the SysV initial stack places `envp` after the terminated `argv`
vector, how a fixed-size per-task environment table is inherited across
spawn/fork and preserved across exec while remaining isolated between tasks,
how ring-3 syscalls mutate that table with bounded fault-safe copies, how the
shell stores and expands variables, and why an exec with no explicit arguments
still needs a synthesized `argv[0]` while explicit probe arguments stay
verbatim.

Checkpoints:

1. Add bounded per-task environment storage in `src/tasks.nim`: up to 8
   entries of `NAME=VALUE` with validated names (letters/digits/underscore,
   first char not a digit, max 24 bytes), values up to 64 bytes, and an empty
   environment by default. Provide task-layer get/set/unset/entry/count and
   copy helpers; inherit the parent environment on user spawn and fork,
   preserve it across exec, reset it on reap, and keep tasks isolated.
2. Extend the ELF64 initial stack builder in `src/elf.nim` with an `envp`
   vector after the NULL-terminated `argv` vector (`[argc][argv...][NULL]
   [envp...][NULL]`) while keeping existing `argc`/`argv` offsets unchanged.
   Validate environment count and length, preserve stack-bounds checks, and
   snapshot the owner task's environment during path loading. Add default
   parameters so existing loader callers remain compatible.
3. Add `argv[0]` synthesis in the path loader: when a caller supplies zero
   arguments, synthesize `argv[0]` from the exec path (bounded to
   `MaxElfArgLen`, error on overlong path); when explicit arguments are
   supplied, keep them verbatim. Kernel init spawning and shell `run`/`exec`
   with no args therefore produce one argument; explicit probe args remain
   unchanged.
4. Add `SYS_GETENV` (47), `SYS_SETENV` (48), `SYS_UNSETENV` (49), and
   `SYS_ENV_ENTRY` (50) with fault-safe name/value/buffer copies, errno rules
   (`ENOENT` missing, `ERANGE` short buffer, `EINVAL` bad name/value/flags,
   `ENOSPC` table full, `EFAULT` bad user pointer), overwrite flag semantics
   for `setenv`, and `getenvs`/`setenvs`/`unsetenvs`/`envEntries`/`envErrors`/
   `envFaults` user audit counters.
5. Extend the initramfs shell (`tools/fixtures/init.c`) with `export
   NAME=value`, `unset NAME`, `env`, and `$NAME`/`${NAME}` expansion using the
   syscalls; update `help` and the shell transcript/audit expectations.
6. Add `src/envtest.nim`, `tools/fixtures/envprobe.c`, `tools/boot/test-env.sh`,
   and `just test-env`: kernel environment model limits/overwrite/unset/entry
   ordering/errors, task isolation and inheritance, synthesized `argv[0]`
   versus explicit args, initial stack `envp` layout, ring-3 getenv/setenv/
   unset/env-entry calls including EFAULT and short buffers, fork isolation,
   spawn inheritance, exec preservation, audit deltas, frame/task/descriptor
   cleanup, and shell `export`/`unset`/`env`/`$VAR` coverage in `test-shell`.
7. Update `docs/phase0-contract.md`, write
   `docs/tutorial/43-environment-strings-and-argv0.md` from observed serial
   and binary evidence, run `just check` and the scoped regression suites
   (`just test-env`, `test-shell`, `test-elf`, `test-exec`, `test-fork`,
   `test-fs`, `test-perm`, and `test-fastsyscall`), then commit, merge, push,
   and clean up.
8. Reset this section to `## Next milestone — not yet specified` when done.

Reproducible commands:

```sh
just check
just test-env
just test-shell && just test-elf && just test-exec && just test-fork && just test-fs && just test-perm && just test-fastsyscall
```

Acceptance criterion: `KATANA: ENV OK` appears once on COM1 with environment
audit counts advancing, kernel and ring-3 environment get/set/unset/list
behavior matching errnos, envp visible on the initial stack for spawned and
execed images, fork/spawn inheritance and parent-child isolation verified,
exec preserving env and replacing the image, synthesized `argv[0]` observed
only when zero args were supplied, shell `export`/`unset`/`env`/`$VAR`
transcript passing, no leaked frames/tasks/descriptors, and all scoped
regression suites green.

Out of scope: dynamic linking/ELF interpreters, auxv/AT_* vectors, `popen`/libc
`environ`, per-process heap or `mmap`, login identity/PATH lookup, env files,
quoting/escapes/command substitution in the shell, `execve`-style user-owned
envp pointers, and XSAVE/AVX, SMP locking, journaling, or block caching.

## Later

### Other later work

- XSAVE/AVX state, and SMP-safe descriptor/task/filesystem locking.
- Journaling or crash-recovery for KATFS2, and block caching.
- Dynamic linking/ELF interpreters.
