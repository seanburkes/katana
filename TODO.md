# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone: On-screen terminal foundation (PS/2 input, unified console, framebuffer terminal output)

**Learning goal:** turn the existing fancier output primitives and serial shell
into a real interactive terminal without skipping the hardware and kernel seams.
A person at the machine should see `/bin/init`'s prompt on the framebuffer, type
on a PS/2 keyboard, edit with Backspace, run commands, and see the same output
mirrored to COM1. The two input sources (PS/2 keyboard and COM1) share one
blocking character stream, and the framebuffer renderer gets a pixel-correct
cursor/backspace/scroll model. ANSI terminal control and process-level tty
semantics are deliberately the next milestones, not bundled into this one.

### Gaps at `6b48757` (post-`fork` milestone)

- **Output is serial-only in normal use.** `consoleInit()` runs only in the
  console self-test; normal boot never initializes the framebuffer console.
  `SYS_WRITE` (`src/usermode.nim`) writes bytes straight to `serial.writeByte`,
  so `/bin/init` is invisible on the framebuffer. The shell explicitly notes
  that COM1 is its terminal.
- **Input is COM1-only.** `src/consoleinput.nim` owns one 256-byte ring fed by
  the COM1 UART RX interrupt. There is no keyboard controller initialization,
  no scancode translation, no modifier state, and no IRQ route for the legacy
  keyboard.
- **Framebuffer console is a text printer, not a terminal.** `console.nim` has
  wrap, tab, CR, LF, and scroll, but no visible cursor, no `\b`/erase handling,
  and no cell-shadow/redraw mechanism; the shell's `\b \b` editing sequence
  only works on the serial terminal. There is no clear-line/clear-screen
  terminal operation yet.
- **No keyboard injection path in tests.** `tools/boot/run-qemu.sh` boots with
  `-display none -monitor none`, so existing tests can only drive COM1. There
  is no harness for sending PS/2 key events to the guest or checking the
  framebuffer/terminal surface deterministically.

### Ordered checkpoints

1. **Legacy IRQ resolution and PS/2 i8042 keyboard driver**
   - Extend MADT parsing in `src/acpi.nim` to retain a bounded table of
     Interrupt Source Override entries (bus, source IRQ, GSI, polarity/trigger
     flags) and expose a lookup for the legacy ISA IRQs used by COM1 (IRQ4) and
     the keyboard (IRQ1). Identity-map (source == GSI) only when no override
     exists; fail closed on malformed/unsupported override encodings rather
     than programming the wrong I/O APIC pin. Keep the existing Q35 COM1 route
     working; add parser tests for override/no-override cases.
   - Add `src/keyboard.nim` with a bounded i8042/PS-2 controller driver using
     ports 0x60/0x64: flush stale output, disable/enable ports as needed, set
     the controller configuration to enable IRQ1 and translation (or select
     scan-code set 1 explicitly), enable scanning with bounded waits for ACK
     (`0xFA`) and timeouts, and expose a deterministic `keyboardInit()` status.
     No unbounded loops, no allocations, no serial output, and no FP/SIMD.
     Keyboard absence/failure must leave the COM1 shell usable and be reported
     in audit state rather than halting normal boot.
   - Add a pure, testable scan-code translation model (`ScancodeState` or
     equivalent) for scan-code set 1: make/break detection, Shift/Caps Lock
     state, letter/digit/punctuation/space/Enter/Backspace/Tab/Esc mapping,
     E0/E1 prefix consumption, ignored/unknown-code handling, and bounded
     input enqueue results. Define the bytes sent to the shell (`\r` for
     Enter, `\b`/DEL for Backspace, etc.) so COM1 and PS/2 produce the same
     shell-visible characters.
   - Add `irqOwnerKeyboard` to `src/irq.nim`. Allocate an owned vector, route
     the resolved keyboard GSI through `src/ioapic.nim` with the correct
     polarity/trigger and a mask hook, enable the i8042 IRQ, and unmask only
     after the handler and state are ready. The IRQ top half must stay bounded:
     drain at most a fixed number of `0x60` bytes while status bit 0 is set,
     update modifier state, push translated bytes into the shared input ring,
     and call `taskWakeChannelFromIrq` when bytes arrive. No serial output or
     allocation in the top half. Add keyboard IRQ/scancode/byte/overrun audit
     counters without changing the existing COM1 audit meanings.

2. **Unified blocking console input stream**
   - Generalize `src/consoleinput.nim` so the bounded ring holds bytes from
     both COM1 and the PS/2 keyboard, with source accounting (`serialBytes`,
     `keyboardBytes`, `keyboardIrqs`, scancode/drop counts) while preserving
     the existing `consoleInputPeek`/`Consume`/`WaitBlocked` semantics and the
     existing serial-focused `rxBytes`/`rxIrqs`/`waitBlocks`/`wakeups`
     contract. Both IRQ top halves use the same `irqLock` discipline and the
     same wait channel; `SYS_READ` on fd 0 blocks until either source has a
     byte, with no lost wakeup between peek and block.
   - Initialize keyboard input from `consoleInputInit()` alongside COM1:
     COM1 remains required for normal boot as today; keyboard init is attempted
     and made ready if present, or reported as unavailable while serial input
     still boots. Ensure failure paths mask/release the keyboard IRQ and do
     not leak IRQ handles or leave the controller producing interrupts.
   - Extend the input model tests with injected keyboard scancode sequences,
     modifier transitions, mixed serial+keyboard FIFO ordering, ring
     exhaustion, and wake behavior. Keep the existing shell-compatible
     serial test transcript unchanged.

3. **Framebuffer terminal core: output routing, cursor, backspace, and scroll**
   - Extend `src/console.nim` with terminal state beyond the current printer:
     a visible cursor cell rendered without corrupting glyph pixels, reliable
     erase/redraw when the cursor moves, `\b` (and DEL) handling that moves the
     cell/cursor left and allows overwriting/erasing with the shell's
     `\b \b` sequence, clear-current-line / clear-screen primitives for later
     terminal control work, and correct interaction with wrapping, `\r`, `\n`,
     `\t`, and scrolling. Scrolling must move content and cursor state
     together and never leave stale cursor pixels. Keep the console
     allocation-free and bounded (use a bounded cell shadow/redraw scheme sized
     to the supported console geometry rather than a heap).
   - Add an explicit terminal output path (for example `consoleWriteTerminal*`
     or a console mirror policy) that renders printable/control characters to
     the framebuffer when available and mirrors the original bytes to COM1
     exactly once; when the framebuffer is unavailable it must fall back to
     serial without duplicating bytes. Keep the existing low-level
     `consoleWriteChar`/`consoleWriteString` test behavior available, and keep
     kernel boot/panic diagnostics direct to serial.
   - Route ring-3 `SYS_WRITE` through the terminal output path, preserving the
     existing syscall ABI and `MaxUserWriteBytes` bounce-buffer safety. Ensure
     writes are bounded/task-context only and do not introduce console or
     serial output from IRQ top halves. Do not change `SYS_FWRITE`/file fd
     semantics or pretend fds 1/2 are full VFS console devices yet.
   - Call the console initialization in normal boot before spawning
     `/bin/init` (after paging/VA setup), with serial fallback if the
     framebuffer is unavailable. Add live pixel tests in `src/consoletest.nim`
     for glyph rendering, cursor placement and move/erase, Backspace editing,
     overwrite, CR/LF/Tab/wrap/scroll, and serial mirror/fallback behavior.

4. **QEMU keyboard injection seam and terminal self-tests**
   - Add an opt-in QEMU monitor path to `tools/boot/run-qemu.sh` (for example
     via an environment variable that replaces `-monitor none` with a Unix
     monitor socket, keeping the default headless behavior unchanged) plus a
     small helper such as `tools/boot/qemu-monitor.py` that connects to the
     monitor and sends HMP `sendkey`/`screendump` commands with bounded
     timeouts and clean shutdown. Do not add new host dependencies; use the
     pinned Python/QEMU already checked by `just doctor`.
   - Add `src/keyboardtest.nim` or a compile-selected keyboard/terminal test
     variant covering the scancode model, i8042 init/IRQ/GSI route audit,
     keyboard-to-ring delivery, and live framebuffer cursor/backspace pixels.
     Add `tools/boot/test-terminal.sh` and `just test-terminal` that:
     - boots normal `/bin/init` with the framebuffer console and optional
       monitor socket;
     - injects a deterministic key sequence through `sendkey` (typing a
       command, Backspace editing, Shift/punctuation, Enter, another command)
       while optionally sending COM1 bytes too;
     - verifies the shell executes/reaps commands and the mirrored serial
       transcript matches expected prompt/output;
     - obtains a framebuffer screen check via QEMU `screendump` PPM analysis
       and/or the guest `readPixel` test variant, asserting prompt glyphs,
       cursor movement/erase, and no stale Backspace glyphs;
     - preserves the existing COM1-only `test-shell` transcript and all
       current tests. Make the script executable and compatible with
       `just test-all` auto-discovery.

5. **Documentation, contract, and cleanup**
   - Update `docs/phase0-contract.md`: console/tty architecture, keyboard
     i8042 ports/scan-code/IRQ/GSI and MADT override rules, input-ring source
     and wake semantics, terminal output mirroring/cursor/backspace/scroll
     behavior, normal-boot console init, QEMU monitor test seam, and the
     `just test-terminal` target row.
   - Add `docs/tutorial/21-on-screen-terminal.md` from observed serial output,
     keyboard injection commands, framebuffer pixels/screendumps, IRQ/IOAPIC
     registers, and scancode traces. Explain the crux (what turns a printer and
     a serial shell into a terminal?), draw the i8042→I/O APIC→ring→`SYS_READ`
     and `SYS_WRITE`→framebuffer+serial paths, cell/cursor state, and failure
     fallback; list verified/not-verified work and experiments.
   - Reset this file to `## Next milestone — not yet specified` once complete.

### Reproducible commands

```sh
just build
just test-console
just test-shell
just test-terminal
just check && just test-all
```

### Acceptance criterion

- Normal boot shows `/bin/init`'s prompt and output on the framebuffer while
  mirroring the same byte stream once to COM1; the existing serial shell test
  transcript is unchanged.
- PS/2 keyboard input (injected via QEMU monitor in tests, or typed in an
  interactive QEMU session) reaches `SYS_READ` fd 0, edits a line including
  Backspace, executes commands, and does not prevent simultaneous COM1 input
  from working. The keyboard IRQ is owned/routed through the existing IRQ and
  I/O APIC layers, with top-half audit counters and bounded work.
- The framebuffer terminal renders a visible cursor and Backspace/erase/scroll
  correctly by pixel checks; moving the cursor or scrolling leaves no stale
  pixels, and serial-only fallback does not duplicate output.
- `just test-terminal`, `just test-console`, `just test-shell`,
  `just check`, and `just test-all` pass; `just test-all` discovers the new
  terminal suite without disturbing DMA/queue/lease baselines.

### Verification checks

- MADT override parser tests cover identity, source-1 override, malformed
  entry length, and unsupported polarity/trigger encodings; Q35 keyboard and
  COM1 routes still target the expected GSI/pin and allocated vector.
- Keyboard model tests cover make/break, Shift/Caps Lock, letters/digits/
  punctuation, Enter/Backspace/Tab/Esc, E0/E1 prefixes, unknown codes, and
  bounded queue/overflow behavior. i8042 tests verify bounded waits, ACK
  handling, IRQ enable, and clean failure when the controller is unavailable.
- Input ring tests prove mixed serial+keyboard FIFO ordering, exact source
  counters, no overrun in normal transcripts, and no lost wakeup between
  `SYS_READ` peek and block.
- Framebuffer tests read back pixels for glyphs, cursor, cursor move/erase,
  Backspace, overwrite, CR/LF/Tab/wrap/scroll, clear-line/screen, and serial
  fallback; boot diagnostics remain single-count on serial; all existing
  console/shell/exec/fork/fs tests stay green.

### Out of scope (deliberately deferred)

- ANSI/VT100 escape sequences, CSI cursor addressing, colors/SGR, erase-line/
  erase-display protocol, scroll regions, Unicode fonts, font scaling, windowing,
  splash/branding, or framebuffer modesetting/hotplug.
- Blinking cursor timers, configurable keymaps, keyboard LED control, key repeat
  policy tuning, international keyboard layouts, USB HID/PS-2 mouse.
- Making descriptors 0/1/2 genuine VFS console devices, `dup2`/redirection,
  pipes, `O_CLOEXEC`/`fcntl`, canonical/raw line discipline, signals/Ctrl-C,
  job control, sessions/controlling terminal, or multiple terminals/pty.
- Shell command-language changes beyond what the existing `/bin/init` needs;
  no shell history, tab completion, quoting, or job syntax in this milestone.
- fast `SYSCALL`/`SYSRET`, FPU/XSAVE, SMP locking, or changing KATFS2/KATFS1
  formats.

## Later

### Terminal follow-up milestones

- **Terminal control sequences and rendering:** add a small, explicit VT/ANSI
  control-state machine on top of the terminal core: CSI cursor movement,
  erase line/display, clear screen, CR/LF/backspace interactions, save/restore
  cursor, SGR foreground/background colors (16-color palette) with bounded
  parser state, and scroll-region handling if needed. Extend model/pixel tests
  and use it for colored prompts/diagnostics. This should reuse the cell model
  from the foundation without changing the input ring or process ABI.
- **TTY and process integration:** promote console fds 0/1/2 to a real terminal
  device abstraction, add `dup2`/redirection and pipes, `O_CLOEXEC`/`fcntl`,
  canonical vs raw line discipline, Ctrl-C/Ctrl-D signal generation, foreground
  process groups/controlling terminal/session semantics, and job control. This
  is the milestone that turns the on-screen terminal into a composable Unix
  terminal, and it will need signals/job control work coordinated with process
  groups.

### Existing later queue

- Fast system-call path, FPU/XSAVE state, and SMP-safe descriptor/task/filesystem
  locking.
- Rename/link/symlink, permissions/ownership/timestamps, `rmdir`, journaling or
  crash-recovery for KATFS2, and block caching.
- Dynamic linking/ELF interpreters; environment strings and `argv[0]` synthesis.
