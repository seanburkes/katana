# 24. Pipes, Descriptor Flags, and Shell Pipelines

Suppose one program has bytes and another program wants them, and neither is a
file. With the descriptor table from milestone 23, the shell can redirect a
single process to a file: open it, `dup2` it onto fd 1 or fd 0, run, restore.
But the shell still cannot say “run program A and feed everything A writes to
program B while both are alive.” There is no kernel object that one process can
write into and another can read from, and there is no way to tell the kernel
that a descriptor should disappear when the program calls `exec`.

That is the crux of this milestone. A POSIX pipe is not a file and not a
terminal; it is a small kernel queue with two distinct ends. Descriptor slots
gain their own close-on-exec flag, the kernel grows a small `fcntl` control
surface, and the shell gets enough syntax to wire a producer to a consumer with
`|` and a file to standard input with `<`. The implementation stays inside the
fixed-capacity, no-heap world of `--mm:none`.

## A pipe is two descriptions and a ring

Open a pipe in Katana and the kernel creates two descriptor slots pointing to
two *different* shared descriptions. One description is the read end, the other
is the write end, and both name the same pipe object. The pipe itself is just a
bounded circular buffer (`src/fs.nim:134`):

```text
                pipes[0]
          +-------------------+
          | buffer[1024]      |
          | head, tail, count |
          | readClosed        |
          | writeClosed       |
          | waitChannel       |
          +-------------------+
              ^          ^
              |          |
   dkPipe[read]         dkPipe[write]
   access=read         access=write
   pipe=0              pipe=0
        ^                    ^
        |                    |
     fd 3                 fd 4
```

`MaxPipes = 8` and `PipeBufferSize = 1024` (`src/fs.nim:34`) are fixed compile
time sizes. `pipes` is a static array beside the existing 48-description pool
(`src/fs.nim:154`). That means a pipe can never fail because the heap is
missing; it fails with `EMFILE` when the descriptor table, description pool,
or pipe pool is exhausted. `fsPipeForTask()` (`src/fs.nim:1157`) finds two
lowest-free descriptor slots, one free pipe object, and two free description
slots before it mutates anything, so a rejected `SYS_PIPE` leaves every count
unchanged.

The read and write endpoints are ordinary reference-counted descriptions. That
decision pays off immediately: `dup`, `dup2`, `F_DUPFD`, and `fork` already
know how to increment a description's reference count, and close already knows
how to release it exactly once. The only pipe-specific release lives in
`releaseDescription()` (`src/fs.nim:888`), which calls
`releasePipeEndpoint()` (`src/fs.nim:874`) when the last descriptor reference
to an endpoint goes away. Closing the last writer sets `writeClosed` and wakes
waiters; a reader that drains the ring then gets 0 bytes, which is EOF. Closing
the last reader sets `readClosed` and wakes waiters; a writer then gets
`-EPIPE`. The pipe object returns to the pool only when both ends are gone.

This is why a forked child cannot make the parent see EOF by closing its copy
of the write end. The child's slot and the parent's slot point at the *same*
write description; the child's close decrements `refs` from two to one. Only
when the parent also closes its slot does the description's `refs` reach zero
and `fsPipeForTask`'s pipe see `writeClosed = true`. `/bin/pipeprobe` tests
exactly this with a duplicated writer in `test_basic()` and with a forked
producer/consumer in `test_fork_blocking()`.

## Bytes move through a bounce buffer, not a spin loop

The syscall layer reads and writes pipes through the same 4 KiB bounce buffers
it uses for terminals and files. Reading is deliberately two-phase:

1. `fsPipePeekForTask()` (`src/fs.nim:1207`) copies up to `maxLen` bytes out of
   the ring into `readBounce` without advancing `head`.
2. `SYS_READ` copies those bytes to the user buffer with `copyToUser()`. Only
   if that succeeds does it call `fsPipeConsumeForTask()` (`src/fs.nim:1238`)
   to advance `head`, update `count`, and wake writers.

If `copyToUser()` faults, the ring has not changed and the syscall returns
`-EFAULT`. That matters for the same reason terminal reads used peek/consume:
user memory is hostile, and a pipe cannot lose bytes because a process passed a
bad pointer.

Writing is simpler because the source was already staged into `writeBounce`.
`fsPipeWriteForTask()` (`src/fs.nim:1257`) copies as much as fits into the ring
and returns the number written. A write larger than the remaining space is
allowed to return a short count; user code loops until everything is written.
When there is no space at all it returns `fsWouldBlock`, and when the read side
is closed it returns `fsBrokenPipe`.

Those two internal results are what turn into Unix behavior in
`src/usermode.nim`:

```text
 empty pipe read / full pipe write
        |
        +-- O_NONBLOCK set? ---------> return -EAGAIN
        |
        +-- blocking -----------------> rewind RIP to int $0x80
                                        frame.rax = syscall number
                                        taskBlockOnChannelInTrap(pipe channel)
```

There is no polling loop and no kernel thread per pipe. The task immediately
before the blocking check is running with interrupts disabled inside the
interrupt gate, and the single CPU cannot schedule another task behind its
back. The handler marks the task blocked on `&pipes[i].waitChannel`, asks the
trap-return path to schedule, and returns. When the peer reads or writes, it
wakes every waiter on that channel with `taskWakeAll()` under an `irqLock`
(`wakePipeWaiters()` at `src/fs.nim:867`) and requests a trap schedule. When
the blocked task is resumed, the restored `rip` points at the original
`int $0x80`, so the same syscall runs again and observes the new ring state.
The retry pattern is identical to `SYS_WAIT` and console input from earlier
milestones.

EOF and `EPIPE` are deliberately explicit states rather than special
descriptor values:

- `writeClosed` and an empty ring means `SYS_READ` returns 0.
- `readClosed` means `SYS_WRITE`/`SYS_FWRITE` return `-EPIPE` (`-32`). The
  fixture checks this without needing a signal mechanism yet; `SIGPIPE` is
  part of the later session/signal milestone.
- Nonblocking reads and writes return `-EAGAIN` (`-11`) instead of blocking.
  The audit/syscall layer prints `-EIO` as `-5` now too; the old `SysErrIo`
  constant had accidentally reused `-11`, which is Linux's `EAGAIN`.

## Descriptor flags are per slot; status flags are per description

Unix makes a subtle split between two kinds of flags, and the implementation
keeps that split literally in two different structs.

`OpenSlot` (`src/fs.nim:113`) owns the descriptor itself, so it stores
`FD_CLOEXEC`. `OpenDescription` (`src/fs.nim:123`) is shared by duplicates and
copies after `fork`, so it stores the status bit `nonblock` and the access mode.
That is why `dup(1)` gives the new slot `FD_CLOEXEC = 0` while both descriptors
still share the same nonblocking setting. The open flags extend the existing
bitfield in `src/fs.nim`:

```text
 O_RDONLY 0   O_WRONLY 1   O_RDWR 2
 O_CREAT  4   O_TRUNC  8
 O_CLOEXEC 16 O_NONBLOCK 32
 FD_CLOEXEC 1
```

`SYS_FCNTL` (22) exposes the smallest control surface that makes those bits
useful (`src/usermode.nim:1191`, `src/fs.nim:1099` onward):

| Command | Value | Effect |
| :--- | :--- | :--- |
| `F_DUPFD` | 0 | duplicate to lowest free fd `>= arg`, clear `FD_CLOEXEC` |
| `F_GETFD` | 1 | return `FD_CLOEXEC` bit for the slot |
| `F_SETFD` | 2 | set/clear `FD_CLOEXEC`, reject unknown bits |
| `F_GETFL` | 3 | return access mode plus `O_NONBLOCK` from the description |
| `F_SETFL` | 4 | toggle `O_NONBLOCK` without changing access mode |
| `F_DUPFD_CLOEXEC` | 5 | like `F_DUPFD`, but set `FD_CLOEXEC` on the new slot |

The flag rules are the ones Unix programmers rely on, and each is a one-line
policy in `src/fs.nim`:

- `SYS_OPEN` with `O_CLOEXEC` sets the slot flag, not the description.
- `dup`, `dup2` (when replacing another fd), and `F_DUPFD` clear the new slot's
  `FD_CLOEXEC`; `dup2(fd, fd)` is a no-op and leaves the existing flag alone.
- `fork` copies the parent's slot table including each slot's flag; the child
  gets its own flags but shares the underlying descriptions.
- `SYS_EXEC` does not close anything until the new ELF has loaded and its
  address space has successfully replaced the old one. Then
  `fsCloseOnExecForTask()` (`src/fs.nim:1146`) walks the table and closes only
  slots with `FD_CLOEXEC`. A failed `exec` therefore leaves the process's open
  descriptors untouched, just as it leaves the old image untouched.

The terminal gets `O_NONBLOCK` for free as well: a terminal read that would
block checks `fsFdNonblockingForTask()` first and returns `-EAGAIN` instead of
rewinding. That makes it possible to probe the console without trapping in the
kernel.

## The shell wires `<` and `|` with the pieces it already had

The shell fixture (`tools/fixtures/init.c`) did not need a new execution
model. It already had `fork`, `dup2`, `exec`, `close`, and `wait` from the
previous milestones. This milestone adds two pieces of syntax and a small
parser.

First, tokenization treats `|`, `<`, and `>`, when written as separate tokens,
as operators. `parse_pipeline()` (`tools/fixtures/init.c:600`) splits a line
into up to `MAX_STAGES = 4` `Stage` records; each stage has an argv, an optional
input path, and an optional output path. Duplicate redirections, empty stages,
and a trailing `|` produce a diagnostic and leave the prompt usable.

The single-stage path in `run_single()` (`tools/fixtures/init.c:795`) keeps the
existing fast paths intact so earlier shell transcripts do not change:
unredirected `run` still calls `SYS_SPAWN`, `run` with redirection forks, sets
up the file descriptors, calls `SYS_EXEC`, and waits while printing
`run: exit status N`, and builtins save and restore fds 0/1 around their work.
`begin_redirect2()` / `end_redirect2()` generalize the old `>` helper to both
`<` and `>`, restoring in reverse order and rolling back fd 0 if opening the
output path fails. The `cat` builtin now reads fd 0 when no path is given and
loops on short writes (`write_all_stdout()`, `tools/fixtures/init.c:520`), which
is exactly what a pipe consumer needs.

A pipeline takes the multi-stage path in `cmd_pipeline()`
(`tools/fixtures/init.c:690`). It builds the plumbing one boundary at a time:

```text
 parent shell                         child stage i
 ------------                         -------------
 prev_read ----+                      dup2(prev_read, 0)
               |                      dup2(next_write, 1)
 create pipe --+--> next_read ------> close unused pipe ends
                    next_write        open stage < / > overrides
 fork -----------------------------> exec target OR run builtin
 close prev_read, next_write          exit
 keep next_read for stage i+1
```

The parent closes the write end of each new pipe immediately after forking, so
the only remaining writer for a stage is its child. It keeps only the read end
needed by the next stage and closes that after the next fork. When the last
stage is forked, the parent has no pipe descriptors left; it waits for every
child and returns to the prompt. If any stage exits nonzero, it prints one
`sh: pipeline exit status N` line. External stages (`run <path> ...` or `exec
<path> ...`) call `SYS_EXEC` directly in the child so the pipeline process is
the target program itself; builtins run in the forked child and then call
`SYS_EXIT`.

Backpressure comes from the kernel pipe for free. If the producer writes faster
than the consumer reads, `write_all` eventually calls `SYS_FWRITE`, gets
`fsWouldBlock`, and blocks on the pipe's wait channel. The consumer reads,
wakes the producer, and both continue. In the test probe, a 4096-byte producer
necessarily fills the 1024-byte ring and blocks several times; the test asserts
the exact byte count and checksum on the reader side.

## Seeing it work

The new suite is `just test-pipe` (`src/pipetest.nim` + `tools/fixtures/pipeprobe.c`
+ `tools/boot/test-pipe.sh`). The model half exercises `fsPipeForTask`,
`fsPipePeek/Consume/WriteForTask`, slot flags, `fcntl` operations, close-on-exec,
fork copying, and pool exhaustion directly in the kernel. Then it boots
`/bin/pipeprobe`, which drives the real `int $0x80` ABI: pipe basics, wrong-end
`EBADF`, EOF, `EPIPE`, nonblocking `EAGAIN` and a full ring, `fcntl` flags and
`F_DUPFD`, `O_CLOEXEC` across `SYS_EXEC`, and a forked blocking producer and
consumer. Observed serial output:

```text
PIPE: model ok
PIPE: basic ok
PIPE: fcntl ok
PIPE: cloexec ok
PIPE: blocking ok
PIPE: exhaustion ok
PIPE: probe ok
PIPE: summary pipes=9 pipeReads=41 pipeWrites=25 pipeFaults=1 fcntls=21 fcntlFaults=5
KATANA: PIPE OK
```

The live half builds the normal kernel and drives `/bin/init` over COM1:

```text
katana:/> cat < /data/hello.txt
KATANA initramfs
katana:/> cat /data/hello.txt | cat
KATANA initramfs
katana:/> echo PIPE_TOKEN | cat
PIPE_TOKEN
katana:/> cat /data/hello.txt | cat | cat
KATANA initramfs
katana:/> cat /data/hello.txt | cat > /work/piped.txt
katana:/> cat /work/piped.txt
KATANA initramfs
katana:/> run /bin/execprobe plain piped | cat
EXEC: probe argc=2 argv=plain,piped cwd=/
katana:/> run /bin/pipeprobe catstdin < /data/hello.txt
KATANA initramfs
run: exit status 0
katana:/> cat < /missing/in
<: no such file or directory: /missing/in (errno 2)
katana:/> echo alive
alive
katana:/> exit
bye
```

The transcript shows the important shape: after each pipeline the next line is
the prompt, not stale output from a previous stage; the multi-stage pipeline
runs three processes; a stage’s `>` redirection can override its pipe stdout;
an external command in a pipeline is replaced by `SYS_EXEC` and its output
flows through the pipe; `<` works for both a builtin and a redirected `run`;
and an input-open error leaves fd 0 usable for `echo alive`.

Observed suite result:

```text
$ just test-pipe
  ok    model: pipe rings, fcntl/flags, blocking, cloexec, fork, pipeprobe (build/serial-pipe-model.bin)
  ok    live: shell < redirection, | pipelines, external stages, recovery (build/serial-pipe-live.bin)
pipe: all variants passed
```

The initramfs now packs 17 entries including `/bin/pipeprobe`
(`mkinitramfs: build/initramfs.img 142437 bytes, 17 entries`). Because the
previous 128 KiB limit was nearly full, the validated archive cap is now
256 KiB in `src/fs.nim`, `tools/boot/mkinitramfs.py`,
`tools/boot/build-initramfs.sh`, and the filesystem test buffer. One fixture
detail changed with the new flag bits: `fsprobe.S` and `fs2probe.c` used to
pass flags `16` to prove an unknown flag returns `EINVAL`; `16` is now
`O_CLOEXEC`, so those negative cases pass `64` instead.

## What was verified and what was not

Verified under QEMU/OVMF:

- descriptor-slot `FD_CLOEXEC` and description `O_NONBLOCK` model rules,
  `F_DUPFD`/`F_DUPFD_CLOEXEC`/`F_GETFD`/`F_SETFD`/`F_GETFL`/`F_SETFL`,
  `dup2` clearing, `fork` flag copying, and close-on-exec closing only marked
  slots;
- bounded pipe ring FIFO/wrap/partial write/would-block/broken-pipe behavior,
  endpoint reference counts across `dup` and `fork`, pipe-pool exhaustion, and
  no leaked handles/descriptions/pipes;
- `/bin/pipeprobe` ring-3 `SYS_PIPE`/`SYS_FCNTL`, wrong-end `EBADF`, EOF,
  `EPIPE`, `EAGAIN`, blocking producer/consumer across `fork`, `O_CLOEXEC`
  across `SYS_EXEC`, and audit counters (`pipes`, `pipeReads`, `pipeWrites`,
  `pipeFaults`, `fcntls`, `fcntlFaults`);
- shell `<` input redirection for builtins and `run`, single and multi-stage
  pipelines over builtins and external `SYS_EXEC` commands, stage `>` output
  redirection, file contents, error recovery, and clean shutdown;
- the existing `test-fs`, `test-shell`, and `test-fd` suites plus
  `just check` and the full `just test-all` suite.

Not implemented or verified:

- `SIGPIPE` delivery, canonical/raw line discipline, Ctrl-C/Ctrl-D signals,
  sessions, process groups, job control, or PTYs;
- `>>` append/`O_APPEND`, file locking (`F_SETLK`), `ioctl`, dynamic pipe
  resizing, or SMP locking;
- real hardware beyond Q35/OVMF/QEMU.

## Summary

1. `src/fs.nim` adds a fixed pool of eight 1024-byte ring pipes whose read and
   write endpoints are ordinary reference-counted descriptions (`dkPipe`), so
   `dup`, `fork`, close, and cleanup need no special ownership tables.
2. Blocking pipe I/O uses the existing syscall-retry contract: peek or write,
   return `fsWouldBlock`/`fsBrokenPipe`, then either `-EAGAIN` (nonblocking) or
   rewind `rip` to `int $0x80` and block on the pipe's wait channel; EOF and
   `EPIPE` are the two endpoint-closed states.
3. `SYS_PIPE` (21) and `SYS_FCNTL` (22) expose pipes and `O_CLOEXEC`/
   `O_NONBLOCK`; `FD_CLOEXEC` lives in the slot while status flags live in the
   shared description, and successful `SYS_EXEC` closes only marked slots.
4. `/bin/init` parses `<` and `|` into up to four stages, wires pipes with
   `pipe`/`fork`/`dup2`/`exec`/`wait`, and `just test-pipe` proves the model,
   ring-3 ABI, live shell transcript, and clean resource accounting.

## Things to try

- Change `PipeBufferSize` to 64 and run `just test-pipe`; which probe check
  fails first and why does the shell `cat` still finish the 17-byte file?
- Remove the `fsPipePeek`/`fsPipeConsume` split and drain in one step; how could
  a faulting user buffer lose bytes?
- Run `cat < /data/hello.txt | cat` with the shell writing `stdout` to a pipe
  whose consumer has been closed; which syscall returns `-EPIPE`, and where
  would a future `SIGPIPE` change the shell’s exit status?
- Set `FD_CLOEXEC` on fd 1 with `fcntl` and then `run /bin/execprobe plain
  closed`; what does the child see when it writes to fd 1, and why does the
  parent still see its own terminal afterwards?
