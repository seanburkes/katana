# 23. From Magic Console to Descriptors

After milestone 22 the screen understood escape sequences, but the kernel still
cheated about what a terminal *is*. `SYS_READ` had an `if fd == 0` branch that
reached straight into the console input ring. `SYS_WRITE` ignored descriptors
and always painted the terminal. The shell could not close stdout, duplicate a
descriptor, or send a child's output to a file, because 0, 1, and 2 were not
real descriptors at all; they were three reserved numbers with hard-coded
meanings.

The crux is indirection. A Unix program does not say “write to the console” or
“read the keyboard.” It says “write to descriptor 1” and lets the kernel decide
what descriptor 1 currently refers to. Once that decision is data rather than
code, ordinary system calls compose: duplicate descriptor 1, replace it with
an open file, run a command, put the original back. This milestone builds that
seam for terminal and file descriptors. It stops before pipes, line
discipline, and signals.

## One table, two kinds of description

`src/fs.nim` already had a fixed per-task table of eight descriptors and a pool
of shared open-file descriptions. The old table started at fd 3 because fds
0..2 were implicit. Now the table covers the whole 0..7 range, and each slot
points to a shared description whose `kind` is either `dkFile` or `dkTerminal`
(`src/fs.nim:102`). A file description stores the node, offset, access mode,
and reference count. A terminal description stores the single console
endpoint's access mode and reference count.

```text
 task 0's fd slots                    shared descriptions
 +----+--------+                      +----------------------------+
 | 0  | desc 0 |--------------------->| dkTerminal access=read     | refs=2
 +----+--------+                  +-->|                            |
 | 1  | desc 2 |------------------+   +----------------------------+
 +----+--------+                      +----------------------------+
 | 2  | desc 0 |------------------->  | dkTerminal access=write    | refs=1
 +----+--------+                      +----------------------------+
 | 3  | desc 3 |--------------------->| dkFile node=42 off=0       | refs=1
 +----+--------+                      +----------------------------+
 | 4..7 empty |
 +------------+
```

Reference counts matter because descriptors, not descriptions, are what a
process owns. When `dup` copies descriptor 1 to descriptor 3, both slots point
to the *same* description and its reference count becomes two. Closing
descriptor 1 decrements the count; descriptor 3 still works. If the description
was a file, both descriptors share one offset, exactly as `fork` already
shared offsets before this milestone. If it was the last reference to a
writable KATFS2 file, the underlying entry is released then—not on the first
close.

The backing store is a static pool of `MaxOpenFilesSystem = MaxTasks *
MaxFdsPerTask = 48` descriptions (`MaxTasks = 6`, eight slots each), so the
table can be completely full without a heap allocation. The old limit of 30
came from only five file slots per task; the new pool matches the full table.

## A terminal is a device, not a branch

`src/tty.nim` wraps the pieces that used to be hard-coded into syscalls. It
defines read/write access bits (`TtyAccessRead = 0`, `TtyAccessWrite = 1`,
`TtyAccessReadWrite = 2`), `ttyWriteBytes` over `consoleWriteTerminalChar`,
and peek/consume/wait helpers over `consoleinput.nim`. The terminal device is
still single and system-wide: there is one framebuffer, one keyboard, and one
COM1 ring. Multiple terminals and a PTY layer are future work.

Keeping the terminal behind `src/tty.nim` is what lets the syscall layer stop
caring which descriptor kind it is looking at. `SYS_WRITE` and `SYS_FWRITE`
ask the descriptor table for the target kind and access, then dispatch to
either the terminal sink or `fsWriteForTask`. `SYS_READ` does the same for
reading. For a terminal read, it peeks into the bounded bounce buffer, blocks
by rewinding RIP to `int $0x80` if no bytes arrived, copies back with
`copyToUser` only after data exists, and consumes only after the copy
succeeds. For a file read, it uses the existing offset and rollback path. A
read on a write-only descriptor returns `EBADF`; a seek or directory listing
on a terminal returns `EINVAL`.

## Defaults, spawn, fork, exec, and close

Every freshly spawned ring-3 task gets three terminal descriptions: fd 0 is
readable, and fds 1 and 2 are writable. `taskSpawnUser()` calls the new
`hookInitFds` hook before publishing the task (`src/tasks.nim:344`), and the
hook lands in `fsInitDefaultFdsForTask()` (`src/fs.nim:841`). If description
allocation fails, the spawn fails with no task left behind.

The process operations now have distinct, testable meanings:

- `SYS_SPAWN` creates a fresh child with only its default terminal 0/1/2.
  This preserves the old child behavior—`run /bin/child` does not inherit the
  shell's open files—and means unredirected `run` can keep its existing path.
- `SYS_FORK` duplicates the parent's entire 0..7 slot table and retains every
  description, so the child sees the same terminal bindings and shared file
  offsets. A child closing fd 1 only drops its own reference.
- `SYS_EXEC` keeps the table untouched, including any redirected stdout and
  open files with their offsets. There is still no `O_CLOEXEC`.
- Terminating or reaping a task closes all 0..7 slots. Closing a terminal
  slot only drops one description reference; the global terminal device stays
  available through every other slot.

`SYS_OPEN` now searches the whole 0..7 table for the lowest free slot. With the
default 0/1/2 occupied, the first file still appears at fd 3 and existing
programs keep working. If a program closes fd 1 and opens a file, the new file
gets fd 1, which is exactly the old shell idiom `close(1); open(path, ...)`
that `dup2` later made more explicit.

## dup and dup2

Two new syscalls complete the descriptor manipulation toolbox:

```text
 SYS_DUP(oldfd)        -> lowest free fd, same description, refcount +1
 SYS_DUP2(oldfd,newfd) -> newfd = oldfd's description (closing old newfd first)
```

`fsDupForTask()` (`src/fs.nim:960`) validates `oldfd`, finds the lowest free
slot, retains the description, and installs the alias. `fsDup2ForTask()`
(`src/fs.nim:975`) validates both descriptors, treats a valid `oldfd == newfd`
as a no-op, retains the source description, and releases whatever occupied
`newfd`. Invalid descriptors return `EBADF`; a full table returns `EMFILE`.
The implementation checks errors before mutating and keeps handle and
description counts unchanged on rejected operations.

## Redirection in the shell

`tools/fixtures/init.c` gets tiny wrappers for `SYS_FORK`, `SYS_DUP`, and
`SYS_DUP2`, a token parser for a trailing `> <path>`, and two redirection
paths. For a builtin such as `echo`, `begin_redirect()` (`init.c:312`) opens
the path with `O_WRONLY|O_CREAT|O_TRUNC`, saves fd 1 with `dup`, installs the
file on fd 1 with `dup2`, and closes the temporary file descriptor. The command
runs normally; `end_redirect()` restores the saved fd with `dup2` and closes
it. If the open or `dup2` fails, the command is skipped and fd 1 is left alone.

For an external command, `cmd_run_redirect()` (`init.c:345`) forks. The child
opens the file, `dup2`s it onto fd 1, closes the original, and `exec`s the
target; the parent `wait`s and prints the exit status on its own restored
terminal. On exec failure the child prints the error and exits 127, so the
parent still returns to a usable prompt. Unredirected `run` remains on
`SYS_SPAWN`, preserving the existing shell transcript and audit counts.

## Seeing it work

The new model/fixture suite is `just test-fd`
(`src/fdtest.nim` + `tools/boot/test-fd.sh`). The model checks defaults,
lowest-free allocation across 0..7, dup/dup2/close reference counts, shared
offsets, unlinked tombstones, wrong-access/wrong-kind errors, full-table
`EMFILE`, fork table duplication, and cleanup. It then boots `/bin/fdprobe`,
which drives the real syscall ABI:

```text
FD: model ok
FD: terminal dup ok
FD: redirect ok
FD: fork fds ok
FD: probe ok
FD: summary dups=4 dup2s=6 dupFaults=3
KATANA: FD OK
```

`/bin/fdprobe` checks the corners that are easy to get subtly wrong:
`dup(1)` returns fd 3 and writes through the alias; `dup2(1, 1)` is a no-op;
invalid fds leave counts unchanged; closing fd 1 makes `SYS_WRITE` return
`EBADF` and the next `open` returns fd 1; a duplicated file shares its offset;
after `unlink`, the duplicated reference still reads the tombstone until the
last close; fork shares the file offset while the child's close leaves the
parent's terminal intact; and an exec'd copy of the probe (`checkexec` mode)
observes the redirected fd 1 and an inherited file at fd 3.

The live part of `just test-fd` drives the normal framebuffer shell over COM1
and the QEMU monitor. It clears the screen, redirects `cat` into
`/work/fbcheck.txt`, and asserts that the redirected `KATANA initramfs` bytes
never appear on COM1 or in framebuffer rows below the command/prompt lines. It
then reads the file back, redirects builtin `echo`, redirects a
fork+exec `run /bin/execprobe`, checks an open error leaves fd 1 usable, and
runs `/bin/fdprobe` through the shell. Observed transcript:

```text
katana:/> mkdir work
katana:/> clear
<ESC>[2J<ESC>[Hkatana:/> cat /data/hello.txt > /work/fbcheck.txt
katana:/> cat /work/fbcheck.txt
KATANA initramfs
katana:/> echo SECRET_TOKEN > /work/redir.txt
katana:/> cat /work/redir.txt
SECRET_TOKEN
katana:/> run /bin/execprobe plain redir > /work/execout.txt
run: exit status 0
katana:/> cat /work/execout.txt
EXEC: probe argc=2 argv=plain,redir cwd=/
katana:/> echo ERR > /missing/out
>: no such file or directory: /missing/out (errno 2)
katana:/> echo alive
alive
katana:/> run /bin/fdprobe
FD: terminal dup ok
FD: redirect ok
FD: fork fds ok
FD: probe ok
run: exit status 0
katana:/> exit
bye
```

The real command output above shows the crucial shape: after a redirected
command, the next line is the prompt, not the command's output. `<ESC>[2J` is
shown literally here for readability; the test compares the raw `0x1b` bytes.

Observed suite result:

```text
$ just test-fd
  ok    model: descriptor table, dup/dup2, fork/exec audit, fdprobe (...)
  ok    live: shell > redirection, COM1/framebuffer absence, fdprobe (...)
fd: all variants passed
```

The initramfs now packs 16 entries (`mkinitramfs: build/initramfs.img 128757
bytes, 16 entries`); `test-fs` assertions were updated accordingly.

## What was verified and what was not

Verified under QEMU/OVMF:

- descriptor model defaults, lowest-free allocation, reference counts,
  shared offsets, unlinked tombstones, argument/range errors, and full-table
  `EMFILE`;
- ring-3 `SYS_DUP`/`SYS_DUP2`/`SYS_CLOSE` behavior and audit counters through
  `/bin/fdprobe`, including fork sharing and exec inheritance/redirection;
- shell `>` redirection for builtins and forked/execed children, exact file
  contents, COM1 absence of redirected output, framebuffer absence below the
  command line, and recovery after an open error;
- existing `test-shell`, `test-terminal`, `test-fs`, `test-fs2`, `test-exec`,
  `test-fork`, `test-user`, `test-uaccess`, `just check`, and the full
  `just test-all` suite.

Not implemented or verified:

- pipes, `<` stdin redirection, `>>` append, `fcntl`, `O_CLOEXEC`, or
  descriptor flags;
- canonical/raw line discipline, kernel echo, Ctrl-C/Ctrl-D signals, process
  groups, sessions, controlling terminals, job control, or multiple
  terminals/PTY;
- real hardware beyond Q35/OVMF/QEMU.

## Summary

1. `src/fs.nim` now keeps one bounded 0..7 descriptor table per task with
   reference-counted terminal/file descriptions and lowest-free `SYS_OPEN`.
2. `src/tty.nim` presents the single console as a read/write device; syscalls
   validate kind/access through it and block terminal reads on the existing
   input ring wait channel.
3. `SYS_DUP`/`SYS_DUP2` (19/20) share descriptions, and fork/exec/spawn/reap
   maintain the table with rollback and single-release cleanup.
4. `/bin/init` adds `>` redirection, `/bin/fdprobe` exercises the ABI, and
   `just test-fd` proves the model, files, serial/framebuffer isolation, and
   process inheritance end to end.

## Things to try

- Run `dup2(1, 0)` and then `SYS_READ` from a shell prompt; which error do you
  expect and why? Try `dup2(0, 1)` and check whether `SYS_WRITE` reaches the
  framebuffer.
- Close fd 1 and open `/work/out.txt`; what descriptor number does `SYS_OPEN`
  return, and what happens if a later `dup(1)` fails because all slots are full?
- Redirect `run /bin/fdprobe > /work/probe.txt` and then `cat` the file. Which
  lines that appear in the unredirected transcript disappear from COM1?
- Change `fsForkForTask()` to copy only fds 1..7 and run `just test-fd` or
  `just test-fork`; which check fails first?
- Remove `--Oz` from the `fdprobe` build and run `just build`; why does the
  128 KiB initramfs limit reject the archive?
