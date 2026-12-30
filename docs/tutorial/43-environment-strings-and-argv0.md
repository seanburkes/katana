# 43. Environment Strings and `argv[0]` Synthesis

A freshly loaded process wakes up with no registers pointing at its program, no
caller, and no global variables initialized by a C runtime. Everything it knows
about how it was invoked has to be waiting on its stack. In the last process
milestones Katana put `argc` and `argv` there. That is enough for a probe that
takes a mode word, but not enough for a shell, a tool that wants `HOME` or
`PATH`, or a launcher that expects a conventional `argv[0]` even when the user
typed only a path. Where do those strings come from, who owns them while the
process runs, and how do they survive `fork`, `spawn`, and `exec` without one
task seeing another's changes?

This milestone adds a bounded environment table to every task, new ring-3
syscalls to mutate it, an `envp` vector on the initial stack, and a small
`argv[0]` rule: if a caller supplies zero arguments, the loader synthesizes
`argv[0]` from the executable path; if a caller supplies arguments, they pass
through verbatim. The initramfs shell learns `export`, `unset`, `env`, and
`$NAME`/`${NAME}` expansion on top of the same syscalls.

## Why the environment lives in the task, not the loader

There are two classic designs. In Unix, `execve(path, argv, envp)` takes the
environment from user memory as another NULL-terminated pointer array; the
kernel copies the strings onto the new stack and forgets about them. Processes
edit a user-space `environ` array and pass it back at the next `exec`. That
puts policy in libc and keeps the kernel ABI tiny, but Katana has no libc and
its syscall ABI is three arguments (`rdi`, `rsi`, `rdx`). Adding a fourth
argument convention just for `envp` would disturb every fixture and every
existing probe.

Katana instead treats the environment as per-task state, like credentials or
the working directory. Each task slot has a small fixed table
(`src/tasks.nim:31`):

```text
  TaskEnvMaxVars   = 8
  TaskEnvNameMax   = 24      bytes, [A-Za-z_][A-Za-z0-9_]*
  TaskEnvValueMax  = 64      bytes
  TaskEnvEntryMax  = 24 + 1 + 64 = 89   (stored as NAME=VALUE)
```

`Task` carries an entry count, eight lengths, and eight fixed byte arrays
(`src/tasks.nim:92`). There is no heap, so the representation is deliberately
plain and bounded. Lookup validates the name, scans the live entries for an
exact `NAME=` prefix, and returns the value bytes after it. `taskEnvSet`
(`src/tasks.nim:468`) replaces or appends, shifting nothing; `taskEnvUnset`
(`src/tasks.nim:506`) removes an entry and shifts later entries left so the
enumeration order stays stable. A new task starts with an empty table because
`tasks[slot] = Task()` zeroes the fields.

The inheritance rules are the interesting part:

```text
  kernel task 0 ── spawn ──► user init: copy task 0's table
  parent task  ── spawn ──► child:     copy parent's table at spawn
  parent task  ── fork  ──► child:     copy parent's table at fork
  task         ── exec  ──► same task: table preserved; new image sees envp
  task         ── reap  ──► slot reset: table cleared with fresh Task()
```

`taskSpawnUser` copies the parent's table through `copyTaskEnvUnlocked`
(`src/tasks.nim:637`), and `taskForkCurrent` does the same for the fork child
(`src/tasks.nim:714`). Because `SYS_EXEC` replaces only the address space and
trap frame, the task's environment naturally survives exec. Isolation follows
from copying: a child that calls `setenv` edits its own table, not its
parent's. The kernel-side `spawnInitProcess` path goes through the same copy
rule, so a self-test can seed task 0 and have `/bin/envprobe` inherit it.

Why not let the shell manage a user-memory `environ` and pass it at exec?
Because without a fourth syscall argument or a new `execve`-style ABI there is
no clean place to pass it, and every executor would have to marshal its own
pointer array. The task table makes the syscalls self-contained and lets the
loader always produce the standard SysV stack shape. User-owned `environ`,
`execve(envp)`, and auxv are still future work; the tradeoff is documented in
`docs/phase0-contract.md`.

## Mutating the table from ring 3

Four syscalls expose the table (`src/usermode.nim:82`):

```text
  47 SYS_GETENV(name, dst, cap)        value length, NUL written to dst
  48 SYS_SETENV(name, value, flags)    0; flags 0 keeps existing, 1 overwrites
  49 SYS_UNSETENV(name, 0, 0)          0 even if the name was absent
  50 SYS_ENV_ENTRY(index, dst, cap)    raw NAME=VALUE length for enumeration
```

All user pointers go through the existing fault-safe string and buffer
helpers. A name or value copied from an unmapped user address becomes
`-EFAULT`; an invalid name, an overlong value, or bad setenv flags returns
`-EINVAL`; a `getenv` or entry buffer too small for the result returns
`-ERANGE`; a full table returns `-ENOSPC`; a missing name or an index past the
end returns `-ENOENT`. `SYS_ENV_ENTRY` copies exactly the stored bytes without a
terminator and returns their count; callers print `len` bytes or add their own
newline, which keeps the shell's `env` output simple.

The dispatch cases live at `src/usermode.nim:1675`. Each successful call bumps
its own audit counter: `getenvs`, `setenvs`, `unsetenvs`, `envEntries`, with
`envErrors` for rejected requests and `envFaults` for bad user pointers (also
counted as `badUserCopies`). The new counters were added to `UserAudit` so
other suites' existing summaries stay unchanged while the environment test can
assert exactly what advanced.

## The initial stack grows an `envp` vector

`src/elf.nim` already built a four-page stack window ending at
`0x8000100000`. It now takes optional environment arguments (default nil/zero,
so existing loader callers keep compiling) and builds the standard SysV layout:

```text
higher addresses
  0x8000100000  top (unmapped)
                "greeting\0"        environment string
                "alpha\0"           argv[1]
                "probe\0"           argv[0]
                padding to 16-byte alignment
  initialRsp -> [argc = 2]
                [argv[0] pointer]
                [argv[1] pointer]
                [NULL]
                [envp[0] pointer]
                [NULL]
lower addresses  ...rest of stack...
```

The argv pointers stay at the same offsets they had before, so every existing
assembly fixture that reads `8(%rsp)` and `16(%rsp)` keeps working. The header
size is now `24 + (argc + envc) * 8`, and the builder validates environment
count and lengths with new `elfTooManyEnv` / `elfEnvTooLong` errors before it
allocates or writes anything (`src/elf.nim:191`). The `envp` NULL terminator
always exists, even when the task has no variables:

```text
  [argc][argv...][NULL][envp...][NULL]
```

`loadElfPathForTask` (`src/usermode.nim:705`) snapshots the owning task's table
into an `array[MaxElfEnvp, ElfArg]` through `snapshotTaskEnv`
(`src/usermode.nim:587`) before loading the image. That gives the new image the
exact environment the task has at load time. The same snapshot works for
`SYS_SPAWN` because the child task copies its parent's table; it works for
`SYS_EXEC` because the task keeps its own table.

### `argv[0]` when there are no arguments

The shell's `run` and `exec` builtins pass the words the user typed after the
command as the child's arguments. Existing probes use the first of those words
as a mode (`execprobe plain ...`, `ttyprobe raw`, and so on), so changing that
interface would have broken every probe at once. The loader instead applies one
rule at `src/usermode.nim:736`: if `argc == 0`, copy the path bytes (bounded by
`MaxElfArgLen`) into a single synthesized `argv[0]`; if `argc > 0`, pass the
caller's array through verbatim. A bare `run /bin/init` or the kernel's
`spawnInitProcess("/bin/init")` therefore enters with
`argc = 1, argv = ["/bin/init"]`, while `/bin/execprobe plain spawned` still
sees `argv = ["plain", "spawned"]`. A path longer than `MaxElfArgLen` that
would need synthesis fails with `-EINVAL`.

## Shell builtins and expansion

`tools/fixtures/init.c` adds three builtins and a pre-tokenizer expansion pass:

- `export NAME=value...` splits each assignment at the first `=`, rejects an
  empty/overlong name locally, and calls `SYS_SETENV` with overwrite flag 1
  (`tools/fixtures/init.c:989`).
- `unset NAME...` calls `SYS_UNSETENV` for each name
  (`tools/fixtures/init.c:1017`).
- `env` walks `SYS_ENV_ENTRY` from index 0 until `-ENOENT`, writing each raw
  entry and a newline (`tools/fixtures/init.c:1028`).
- `expand_vars` (`tools/fixtures/init.c:267`) runs after `read_line` and before
  `tokenize` (`tools/fixtures/init.c:1462`). It recognizes `$NAME` and
  `${NAME}`, asks the kernel for the value with `SYS_GETENV`, substitutes the
  bytes, and leaves malformed `$` sequences literal. An undefined name expands
  to nothing, so `echo [$GREET]` after `unset GREET` prints `[]`. Output is
  bounded to twice the input buffer; an expansion that would overflow reports
  `sh: line too long` instead of corrupting the line.

The shell transcript grows these commands, proving that `export` changes both
the `env` listing and the environment seen by a child process:

```text
katana:/work> export GREET=hello
katana:/work> echo $GREET
hello
katana:/work> env
GREET=hello
katana:/work> run /bin/envprobe show
ENV: GREET=hello
run: exit status 0
katana:/work> export GREET=later
katana:/work> echo ${GREET}
later
katana:/work> unset GREET
katana:/work> echo [$GREET]
[]
katana:/work> env
katana:/work>
```

`/bin/envprobe show` reads the `envp` vector that the loader placed on its
initial stack, not the shell's syscall table, so the output proves the whole
chain: shell `setenv` → task table → loader snapshot → stack `envp` → child
parser.

## What the tests actually demonstrate

`src/envtest.nim` runs a kernel model test against a synthetic task slot, seeds
task 0 with `KATANA=enved` and `MODE=alpha`, and spawns `/bin/envprobe` with no
explicit arguments. The probe's default mode is reached through the synthesized
`argv[0] == "/bin/envprobe"`, so the test covers synthesis as well as the
environment.

The model test (`src/envtest.nim:84`) checks the empty default, insertion,
overwrite flag 0 preserving the old value, overwrite flag 1 replacing it,
entry ordering, rejection of empty/digit-leading/`=`-containing/overlong names
and overlong values, filling all eight slots, `teNoSpace` on the ninth, unset
shifting survivors left, absent unset reporting `teNoEnt`, short-buffer
`teTooBig`, and past-end `teNoEnt`. After spawning the probe it verifies the
parent's task 0 table is unchanged, the probe exited 0, and the frames, task
slots, descriptors, stack canaries, and TSS `rsp0` are clean.

`tools/fixtures/envprobe.c` runs in ring 3 and checks the opposite side:

1. The initial stack has `argc == 1`, `argv[0] == "/bin/envprobe"` (synthesized)
   and exactly the two inherited `envp` entries.
2. `SYS_GETENV` returns lengths/values, `-ENOENT` for missing names, `-ERANGE`
   for a short buffer, `-EINVAL` for an invalid name, and `-EFAULT` for bad name
   and destination pointers.
3. `SYS_SETENV` preserves an existing value with flags 0, overwrites with
   flags 1, validates flags/name/value, returns `-ENOSPC` on the ninth entry,
   and reports `-EFAULT` on bad name/value pointers.
4. `SYS_UNSETENV` removes entries, is idempotent for absent names, and rejects
   invalid names/pointers.
5. `SYS_ENV_ENTRY` enumerates `KATANA=enved` and `MODE=alpha`, returns
   `-ENOENT` past the end, `-ERANGE` on a short buffer, and `-EFAULT` on a bad
   destination.
6. A forked child changes `INHERIT` and adds `CHILD`; after `SYS_WAIT` the
   parent still sees `INHERIT=yes` and no `CHILD`.
7. `SYS_SPAWN /bin/envprobe ["spawned"]` inherits the environment and keeps
   the explicit argument verbatim; the child exits 23 and prints its marker.
8. `SYS_EXEC /bin/envprobe ["after", "arg"]` preserves environment entries and
   explicit arguments across the image replacement, then exits 0.

The observed run was:

```sh
$ just test-env
  ok    environment model + ring-3 syscalls + fork/spawn/exec inheritance + argv[0] synthesis (build/serial-env.bin)
env: all variants passed
```

The serial capture shows the phase markers and the audit deltas:

```text
KATANA: BOOT OK
ENV: model ok
ENVPROBE: stack ok
ENVPROBE: fork ok
ENVPROBE: spawned ok
ENVPROBE: spawn ok
ENVPROBE: exec ok
ENV: summary getenvs=8 setenvs=13 unsets=7 entries=2 errors=17 faults=6 forks=1 spawns=1 execs=1
KATANA: ENV OK
```

`just test-shell` drives the new builtins and checks the shell-side counters as
well:

```text
SHELL: summary rxBytes=760 rxIrqs=601 ringOverflows=0 waitBlocks=61 wakeups=61 consumed=760 chdirs=4 spawns=5 waits=5 fsErrors=2 execs=1 execFaults=1
KATANA: SHELL OK
```

The shell audit asserts exactly two successful `getenv` calls (`echo $GREET`
and `echo ${GREET}`, with the post-unset expansion incrementing `envErrors`
instead), two `setenv` calls, one `unsetenv`, one `env` entry, no environment
faults, and the extra spawn/wait from `/bin/envprobe show`.

Adding the probe pushed the initramfs over its old 256 KiB cap, so the archive
limit was raised together in `src/fs.nim` (`MaxFsArchiveBytes`, line 20),
`src/fstest.nim` (`ArchiveTestBufferSize`), `tools/boot/mkinitramfs.py`, and
`tools/boot/build-initramfs.sh` to 512 KiB. The embedded archive now has 27
entries and is 271,773 bytes; `just test-fs` was updated to expect `entries=27`
and still validates all 21 malformed-archive mutations.

## Scoped regression run

```sh
just check
just test-env && just test-elf && just test-exec && just test-fork &&
just test-fs && just test-perm && just test-fastsyscall && just test-shell
```

All passed. In particular:

- `just check` passed the ELF contract (no FP/SIMD operands, W^X, no
  relocations, no undefined symbols) and one `KATANA: BOOT OK`.
- `just test-elf` still sees the existing `argc`/`argv` stacks unchanged; the
  new `envp` NULL follows the argv NULL without moving any existing pointer.
- `just test-exec` still verifies explicit probe args, writable-file loading,
  and two-boot persistence.
- `just test-fork` verifies fork/COW plus inherited state; the new child copies
  the environment table alongside cwd, fds, and FPU state.
- `just test-fs` passes with the enlarged archive cap and 27 entries.
- `just test-perm` verifies credentials and metadata still follow the same
  inheritance spine.
- `just test-fastsyscall` covers both `int 0x80` and `SYSCALL` return paths
  for the loader/exec changes.

## What was verified and what was not

Verified under QEMU/OVMF and the kernel model tests:

- per-task environment defaults, limits, validation, overwrite semantics,
  ordering-preserving unset, entry enumeration, and error returns;
- inheritance through spawn/fork, preservation through exec, isolation of
  child mutations, and reset when a slot is reaped;
- initial stack layout with `argc/argv/NULL/envp/NULL` and unchanged argv
  offsets for existing fixtures;
- synthesized `argv[0]` when zero args are supplied and verbatim explicit args
  for existing probes;
- ring-3 `SYS_GETENV`/`SYS_SETENV`/`SYS_UNSETENV`/`SYS_ENV_ENTRY` including
  short-buffer, invalid-name, full-table, missing-name, and EFAULT cases;
- shell `export`/`unset`/`env`/`$NAME`/`${NAME}` and child-visible `envp`;
- audit counters, no leaked frames/tasks/descriptors, stack canaries, and TSS
  reset; all scoped regression suites green.

Not implemented or verified:

- no user-owned `envp`/`environ`, `execve`-style replacement, `putenv`
  semantics, `PATH` search, login identity, or default shell environment;
- no auxv/`AT_*` vector, no heap or `mmap` for dynamically sized environments,
  and environment values are capped at 64 bytes with eight entries;
- shell expansion is deliberately simple: no quoting, escapes, command
  substitution, parameter defaults, or word splitting after expansion;
- no environment persistence in KATFS2 and no hash-table lookup; the fixed
  table is linear-scanned on a single CPU;
- no XSAVE/AVX, SMP-safe locking, journaling/crash recovery, or block caching.

## Summary

1. `src/tasks.nim` gives every task a fixed eight-entry `NAME=VALUE` table with
   validated names, bounded values, get/set/unset/entry/count operations, and
   copy helpers used by user spawn, fork, and kernel init spawning; exec keeps
   the same task's table.
2. `src/elf.nim` builds `[argc][argv...][NULL][envp...][NULL]` with the same
   stack-bounds and 16-byte alignment rules, and `src/usermode.nim` snapshots
   the owner's environment and synthesizes `argv[0]` only when `argc == 0`.
3. `SYS_GETENV`/`SYS_SETENV`/`SYS_UNSETENV`/`SYS_ENV_ENTRY` expose bounded,
   fault-safe environment mutation with audit counters; `/bin/init` adds
   `export`/`unset`/`env` and variable expansion, and `src/envtest.nim` plus
   `/bin/envprobe` prove model, ring-3, inheritance, and cleanup behavior.

## Things to try

- Run `just test-env`, then temporarily change `loadElfPathForTask` to always
  synthesize `argv[0]` even when `argc > 0`. Which probe mode checks fail first
  in `just test-shell` or `just test-exec`, and why?
- Add a ninth variable with `export` in the shell. Which syscall errno comes
  back, and where does `cmd_export` print it?
- Set `GREET=hello` in one child, then `fork` and change it in the forked
  child. Verify the parent still sees `hello`; where in `taskForkCurrent` is
  the copy made?
- What happens if `SYS_GETENV` is called with a buffer of exactly the value
  length (not length + 1)? Trace `taskEnvGet`'s `cap < valueLen + 1` check and
  explain why the extra byte is required.
- Change the `$VAR` expansion to skip undefined variables vs. expanding them to
  empty. Which shell transcript lines change, and what would `echo [$GREET]`
  print?
