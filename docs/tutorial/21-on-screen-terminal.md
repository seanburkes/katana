# 21. From Serial Shell to Screen Terminal

At the end of milestone 17 Katana had an interactive shell: you could type
commands over COM1, `fork`/`exec` programs, and read a filesystem. It also had
a framebuffer text console from milestone 13. But those two facts did not meet.
Normal boot never initialized the framebuffer console, `SYS_WRITE` wrote bytes
straight to the UART, and the only input interrupt was the 16550 receive line.
Typing at the machine itself did nothing.

The crux of a terminal is not one driver. A terminal is a *bidirectional byte
stream attached to a screen and a keyboard*: keyboard hardware produces scan
codes that become characters; characters enter one blocking queue next to any
serial bytes; the shell reads from that queue; and the shell's writes must
paint glyphs, move a cursor, erase on Backspace, scroll, and still emit the
same bytes to COM1 so the existing serial workflow and tests keep working.

This milestone builds that seam. It deliberately stops before ANSI escape
sequences and process-level tty semantics, which are the next milestones.

## Two input sources, one queue

COM1 was already a simple input source. Its UART raises a receive interrupt,
the IRQ top half in `src/consoleinput.nim:114` drains up to 64 bytes into a
256-byte ring, and `SYS_READ` on fd 0 peeks/consumes from that ring, blocking
by rewinding `rip` to `int $0x80` when it is empty. A second keyboard interrupt
must feed the same logical stream without adding a second blocking mechanism.

The hardware is the legacy i8042 PS/2 controller on ports `0x60` (data) and
`0x64` (status/command). `src/keyboard.nim:97` initializes it with bounded
status polls: disable the port, flush stale bytes, read/modify/write the
controller config to set IRQ1 and scan-code translation, enable the port, and
send `0xF4` (enable scanning) waiting for `0xFA`. Failure disables the port and
returns a status; serial input still works. That matters because not every
future machine is guaranteed to have a working legacy keyboard controller.

The keyboard interrupt line is routed through the same IRQ ownership and I/O
APIC machinery as COM1. On Q35 the legacy keyboard IRQ is ISA IRQ1 -> GSI1.
A real ACPI table can contain an *Interrupt Source Override* that maps an ISA
IRQ to a different GSI and changes polarity or trigger mode. `src/acpi.nim`
now retains up to 16 override records, validates their flags, and exposes
`madtResolveLegacyIrq` (`src/acpi.nim:433`) and `madtDecodeIrqTrigger`
(`src/acpi.nim:450`). `src/ioapic.nim:89` programs the redirection entry with
the decoded active-low/level flags instead of assuming active-high edge for
everything. On this Q35 target the resolved keyboard route is still GSI1 and
the serial route is still GSI4, but the code no longer silently ignores an
override if firmware supplies one.

```text
 PS/2 keyboard --IRQ1/GSI1--> i8042 data (0x60) --> translate scancodes
                                                     |
 COM1 UART ----IRQ4/GSI4--> 16550 RX FIFO -----------+--> one 256-byte ring
                                                              |
                                                              v
                                                     SYS_READ fd 0 blocks,
                                                     peeks, consumes
```

The top half for the keyboard (`src/consoleinput.nim:130`) does only bounded
work: it drains at most 64 output-buffer bytes, feeds them to the pure scan-code
state machine (`src/keyboard.nim:246`), and pushes resulting ASCII/control
bytes into the shared ring. It never prints and never allocates. Both top halves
wake the same `consoleWaitChannel`, so a blocked shell wakes on either source.
The ring audit now separates COM1 (`rxIrqs`, `rxBytes`) from keyboard
(`keyboardIrqs`, `keyboardBytes`, `keyboardScancodes`, `keyboardDrops`,
`keyboardReady`, `keyboardError`, `keyboardGsi`, `keyboardIrqVector`); a COM1-only
transcript still sees the exact old counters.

The translator is a pure state machine because scan-code bugs are easy to test
without a controller. It consumes single-byte prefixes (`0xE0` extended, `0xE1`
Pause), tracks left/right Shift, Caps Lock, Ctrl, and Alt across make/break
codes, maps scan-code set 1 to US-layout characters, and turns Ctrl+A..Z into
control bytes. A key release releases modifier state but emits no character.
Modifiers are why a terminal cannot be a stateless lookup table: `1` vs `!`,
`a` vs `A`, and Caps Lock XOR Shift all depend on state carried from earlier
make/break bytes.

## One output path, two sinks

The shell writes through `SYS_WRITE`. In milestone 19 that syscall looped over
the copied user buffer and called `serial.writeByte()` directly. Now it calls
`consoleWriteTerminalChar()` (`src/usermode.nim:552`, defined at
`src/console.nim:293`). The terminal sink has two cases:

```text
consoleWriteTerminalChar(ch)
  mode == cmFramebuffer:
      render ch   -> framebuffer glyph/cursor/scroll state
      serial.writeByte(ch)      // byte-exact COM1 mirror
  mode == cmUninitialized or cmSerial:
      serial.writeByte(ch)      // once, no duplicate
```

Normal boot calls `consoleInit()` before spawning `/bin/init`
(`src/kernel.nim:204`), so `/bin/init`'s prompt and every command result appear
on both the framebuffer and COM1. When a test runs before normal boot, or the
framebuffer is unavailable, the mode is not `cmFramebuffer` and the same
syscall emits exactly the old serial bytes. That is why the existing shell
test's byte-accurate serial transcript did not change.

Kernel boot/panic output still goes directly to COM1. The terminal mirror is
for ring-3 console output; mixing kernel diagnostics into the framebuffer
console and then mirroring them could double-print and would need its own
policy later.

## Cursor, Backspace, and a cell shadow

The milestone-13 console was a printer: it tracked `(col, row)` for the next
glyph, drew 8x16 cells, and scrolled pixels. It could not move a cursor, erase
a previous character, or make the shell's line-editing sequence work. Look at
what `tools/fixtures/init.c` sends for a Backspace: `"\b \b"`. On COM1, the
serial terminal interprets backspace and moves its cursor. On a bitmap screen,
the kernel has to interpret `\b` itself and remember what is in each cell so
moving the cursor does not leave inverted or stale pixels behind.

`src/console.nim` now keeps a bounded cell shadow (`320 x 128` characters,
clamped from the framebuffer geometry) alongside the glyph renderer. The
visible cursor is the current write cell drawn with foreground/background
swapped. Every write does the same dance:

```text
erase old cursor  -> redraw that cell in normal colors from the shadow
advance layout    -> printable draw / wrap / scroll grid+screen / control
draw new cursor   -> invert the new current cell from the shadow
```

`consolePutCharLayout` (`src/console.nim:47`) now handles `\b` and DEL by
moving `col` left (clamped at zero) with no wrap, while `consoleWriteChar`
(`src/console.nim:255`) scrolls both the cell grid and the framebuffer together
when a line or tab wraps past the bottom. `consoleClearLine` and
`consoleClearScreen` are the first explicit terminal operations for the next
milestone. The cell shadow is why Backspace can restore the *exact* previous
pixels: the space character overwrites the old glyph's cell and the cursor is
redrawn in the new position rather than being painted over stale content.

The verifiable proof is a pixel comparison. In the terminal test, type
`echo `, then type `xxxxxx`, then press Backspace six times:

```text
PPM frame 1: prompt + "echo " with cursor       non-black pixels = 317
PPM frame 2: prompt + "echo xxxxxx"              non-black pixels = 401
PPM frame 3: prompt + "echo " after 6 Backspace  byte-identical to frame 1
```

The test asserts frames 1 and 3 are the same bytes and frame 2 is different
with more visible pixels. A cursor-only bug or a missing cell erase would make
frame 3 differ. The model and live pixel tests in `src/consoletest.nim` check
the same property in guest memory via `readPixel`, including cursor movement,
CR, clear-line, and scroll.

## Driving it deterministically

QEMU normally runs here with `-display none -monitor none`, which is excellent
for boot tests and useless for sending a keypress. `tools/boot/run-qemu.sh` now
honors an optional `KATANA_QEMU_MONITOR` URL; when unset the default remains
`-monitor none`. The test sets a Unix socket:

```sh
KATANA_QEMU_MONITOR="unix:build/term-monitor.sock,server=on,wait=off" \
    tools/boot/run-qemu.sh
```

`tools/boot/qemu_monitor.py:14` is a small dependency-free HMP client. It sends
`sendkey <key> 5` commands and `screendump <path>` to capture a P6 PPM of the
Q35 display surface. `just test-terminal` has three parts:

1. **Model:** scan-code make/break, modifiers, prefix consumption, Ctrl, and
   mixed COM1/keyboard ring ordering, with no hardware.
2. **Live keyboard:** boots the keyboard self-test, waits for `KB: READY`,
   injects `h e l l o ret` through the monitor, and verifies the kernel read
   the line from the PS/2 IRQ path:
   ```text
   KB: READY
   KB: rx=hello
   KB: audit ready=1 irqs=11 bytes=6 scancodes=11 drops=0 gsi=1 vector=65
   KATANA: KEYBOARD OK
   ```
   `vector=65` is IDT vector `0x41`, allocated by the existing IRQ ownership
   layer; GSI1 was routed to it on the I/O APIC.
3. **Integrated terminal:** boots normal `/bin/init`, checks a COM1 `pwd`
   command still works, then drives the shell with PS/2 keys. The serial
   transcript (mirrored output) contains:
   ```text
   katana:/> pwd
   /
   katana:/> echo xxxxxx<six Backspace edit sequences>ok
   ok
   katana:/> echo A!
   A!
   katana:/> 
   ```
   The `A!` line proves Shift+a and Shift+1 traversed the scan-code model and
   the IRQ path. Screendumps prove the framebuffer and cursor received the same
   keystrokes and that Backspace erased them cleanly.

Run the tests yourself:

```sh
just build
just test-console
just test-terminal
just test-shell
just check && just test-all
```

## What was verified and what was not

Verified under QEMU/OVMF (`q35`, `qemu64`, single CPU):

- MADT Interrupt Source Override parsing/validation, identity fallback, and
  decoding of active-low/level flags, with synthetic parser tests and existing
  interrupt self-tests green;
- pure scan-code set 1 translation for letters/digits/punctuation, Shift,
  Caps Lock, Ctrl, Enter/Backspace/Tab/Esc, E0/E1 prefixes, unknown codes, and
  mixed serial+keyboard FIFO ordering;
- live i8042 initialization, IRQ1/GSI1 ownership/routing, bounded top half
  delivery into the ring, and the exact `hello` line/audit output above;
- normal-boot `/bin/init` on the framebuffer console with COM1 input still
  working, mirrored serial output, Shift symbols, cursor/Backspace/clear/scroll
  pixels, and QEMU `screendump` equality after Backspace;
- existing `test-shell` serial transcript/audit counters, `test-console`,
  `test-interrupts`, `test-memory`, `test-fork`, and the full `test-all` suite.

Not implemented or verified:

- ANSI/VT100 CSI sequences, colors, cursor addressing, clear/erase protocol,
  scroll regions, Unicode fonts, or terminal resize;
- keyboard LEDs, key repeat tuning, layout selection, USB HID, PS/2 mouse,
  blinking cursor, or keyboard input while an IRQ is masked/unavailable beyond
  the serial fallback audit;
- console fds as genuine VFS/terminal devices, `dup2`/redirection/pipes,
  canonical/raw line discipline, signals/Ctrl-C, job control, sessions,
  controlling terminals, or multiple terminals;
- running on real PS/2 hardware with a non-Q35 firmware MADT.

## Summary

1. `src/acpi.nim`/`src/ioapic.nim` resolve legacy ISA IRQs through MADT
   overrides and program the correct I/O APIC polarity/trigger flags.
2. `src/keyboard.nim` initializes the i8042 with bounded polls and translates
   scan-code set 1 with modifier state; `src/consoleinput.nim` owns one ring,
   two IRQ top halves, source-specific audit counters, and the shared wake
   channel.
3. `src/console.nim` adds a bounded cell shadow, inverse-video cursor, Backspace
   erase, clear-line/screen, scroll-aware redraw, and a terminal output sink
   that mirrors COM1 exactly once. `SYS_WRITE` and normal boot use it.
4. `tools/boot/qemu_monitor.py` + `just test-terminal` inject real PS/2 events
   and compare framebuffer screendumps while preserving COM1 behavior.

## Things to try

- Add an `e0`-extended key mapping (for example keypad Enter or arrows) and
  watch which existing tests change. Why did the model deliberately ignore
  extended keys in this milestone?
- Remove the `drawCursorAtCurrent()` call after `consoleWriteChar(' ')` and run
  `just test-console`. Which pixel assertion fails first?
- Change `consoleWriteTerminalChar` to mirror serial only when the framebuffer
  write fails. Which `test-shell` assertion or `test-terminal` screendump
  check fails, and why does the serial transcript become incomplete?
- Inject a Shift+a press followed by a missing Shift release (`0x2A`, `0x1E`)
  and type another key. What state remains, and where does the break-code path
  clear it?
- Inspect the I/O APIC redirection entry for GSI1 after `just test-terminal`.
  What polarity/trigger/vector bits do you expect, and what would a MADT
  override change?
