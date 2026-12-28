# 22. A Screen That Understands Escape Sequences

After milestone 21, `/bin/init` could read the PS/2 keyboard and print to both
the framebuffer and COM1. But the framebuffer path only understood printable
characters and a handful of C0 controls. If a program sent the classic
clear-screen sequence `ESC[2J ESC[H`, the bitmap screen ignored ESC, then drew
`[2J` and `[H` as ordinary text. Programs could not move the cursor, erase a
line, or choose colors.

The crux is protocol: the terminal receives a single byte stream in which most
bytes are text and a few introduce commands with numeric parameters. The
terminal has to decide, byte by byte, whether the next byte is something to
draw, part of a command, or payload that must be swallowed. It must make that
decision with bounded memory and time even if a program sends garbage, while
still passing the exact original bytes to COM1 for a serial terminal to
interpret.

## A state machine, not a string parser

`src/ansi.nim` is a pure, allocation-free parser. `ansiFeed(parser, byte)`
returns at most one `AnsiAction` (`src/ansi.nim:159`). The console owns one
parser object and feeds it every framebuffer byte; COM1 gets the same raw byte
separately.

```text
                 ESC                 [                 final 0x40..0x7E
  ground  ------------->  escape --------->  CSI  -------------------> action
    ^  ^                    |  |              |  |
    |  |                    |  |              |  +-- CAN/SUB abort
    |  |                    |  |              +----- ESC restarts escape
    |  |                    |  +--- ] -> OSC (ignore until BEL or ESC \)
    |  |                    +------ P -> DCS (ignore until ESC \)
    |  +--------------------------- printable/C0 -> print/control action
    +------------------------------ ESC c / ESC 7 / ESC 8 actions
```

The parser persists between `ansiFeed` calls, so an escape sequence may be
split across any number of `SYS_WRITE` syscalls. A sequence is also bounded:
CSI accepts at most 8 parameters, saturates each numeric value at 9999, and
allows at most 32 bytes before moving to a discard state that consumes through
the final byte without emitting anything (`src/ansi.nim:11`, `src/ansi.nim:203`).
OSC and DCS payloads are ignored until their terminators. CAN/SUB abort a
sequence, ESC restarts escape state, and unsupported final bytes are consumed
without printing.

The supported CSI actions are deliberately a shell-friendly subset:

- cursor movement/position: `A` up, `B` down, `C` forward, `D` back, `E` next
  line, `F` previous line, `G` column, `d` row, `H`/`f` row+column (one-based,
  defaults 1, clamped to screen bounds);
- erase: `J` display and `K` line, modes 0 (cursor to end), 1 (start to
  cursor), 2 (all);
- SGR `m`: reset (`0`), bold/bright (`1`), bold off (`22`), reverse (`7`),
  reverse off (`27`), standard/bright foreground (`30-37`/`90-97`) and
  background (`40-47`/`100-107`), and defaults (`39`/`49`); unknown parameters
  are ignored;
- save/restore cursor (`CSI s`/`u` and `ESC 7`/`8`), show/hide cursor
  (`CSI ?25h`/`l`), and full reset (`ESC c`).

`src/consoletest.nim:168` tests the parser without touching hardware: every
supported final, split writes, default/clamped values, multi-parameter SGR,
CAN/SUB/ESC recovery, OSC/DCS swallowing, oversized sequences, parameter
overflow, and value saturation.

## Cells with attributes

A parser action is meaningless without state to apply it to. Milestone 21's
cell shadow was one `char` per cell. Now each cell stores a character, a
foreground palette index, a background palette index, and attribute bits for
bold/reverse. The console has a fixed 16-color palette (`src/console.nim:26`):

```text
 0 black   #000000      8  bright black   #555555
 1 red     #AA0000      9  bright red     #FF5555
 2 green   #00AA00     10  bright green   #55FF55
 3 yellow  #AA5500     11  bright yellow  #FFFF55
 4 blue    #0000AA     12  bright blue    #5555FF
 5 magenta #AA00AA     13  bright magenta #FF55FF
 6 cyan    #00AAAA     14  bright cyan    #55FFFF
 7 white   #AAAAAA     15  bright white   #FFFFFF
```

Default state is foreground 15 and background 0, so all previous white-on-black
pixel tests remain valid. Rendering computes effective colors from the cell
(`src/console.nim`): bold maps a standard fg 0..7 to its bright 8..15 variant,
reverse swaps fg/bg, and the cursor swaps the final pair again so the cursor is
still visible over colored or reversed cells. Cells keep their attributes while
scrolling, overwriting, erasing, and redrawing.

Erase operations are background-color erase (BCE): `ED`/`EL` fill spaces using
the current background color and default blank attributes. `ED2` leaves the
cursor position alone; it is the shell's `clear` command that sends
`ESC[2J ESC[H` to also home the cursor. `ESC c` resets parser/attributes/
palette/cursor visibility/save slot and clears the grid to the default state.
DECSC/DECRC saves position, SGR attributes, and cursor visibility.

## Raw serial mirror vs. alphabet

`consoleWriteTerminalChar()` still does two independent things per byte. In
framebuffer mode it feeds the parser and updates pixels; then it writes the
original byte to COM1. If the byte is part of `ESC[31m`, the framebuffer draws
nothing for those bytes while a serial terminal receives `ESC[31m` and changes
its own color. The two consumers must not share parser state because they have
different capabilities and lifetimes. Serial fallback never touches the ANSI
parser; it just writes bytes.

## Seeing it on screen

The framebuffer pixel test in `src/consoletest.nim:334` checks exact glyph and
background pixels using `readPixel`: red `R`, bold bright-red `B`, reverse
yellow `Y`, blue background cells, cursor show/hide, cursor movement/clamping,
`EL`/`ED`, save/restore, malformed/OSC recovery, and `ESC c`. The full host
test adds two integration checks:

1. The shell now has a `clear` builtin (`tools/fixtures/init.c:393`). Typing
   `clear` over PS/2 keys puts raw `ESC[2J ESC[H` on COM1 and produces a
   framebuffer screendump byte-identical to the initial prompt screenshot.
2. `/bin/termprobe` (`tools/fixtures/termprobe.c`) emits a deterministic,
   split-write sequence through `SYS_WRITE`. Its raw byte stream appears on COM1
   exactly once; on the framebuffer, cell-color analysis gives (observed
   1280x800 PPM, cell size 8x16):

```text
termprobe cell        observed pixel counts (RGB)
row0 col0 R           black 106, red (170,0,0) 22
row0 col2 B           black 106, bright red (255,85,85) 22
row0 col4 blue bg     blue (0,0,170) 128
row1 col1 G           black 108, green (0,170,0) 20
row1 col4 reverse Y   black 13, yellow (170,85,0) 115
row2 col0 J           black 118, yellow (170,85,0) 10
row2 col2 erased      black 128
row3 col0 saved S     black 111, magenta (170,0,170) 17
row4 col0 M           black 100, cyan (0,170,170) 28
row4 col1 recovered   black 128
row5 col0 marker T    black 116, white (255,255,255) 12
```

The `M` is printed after an overlong malformed sequence, an unknown CSI, and
an OSC title sequence; it lands at the expected cell with no leaked `[`, `m`,
or OSC payload glyphs. The `S` shows save/restore restoring magenta attributes
and position, and the reverse `Y` has more yellow than black pixels because the
background/glyph colors were swapped. `/bin/termprobe` leaves COM1 with the
complete raw stream once and the shell prints `run: exit status 0`.

Observed test output:

```text
$ just test-console
  ok    model: 'CONSOLE: model ok' and KATANA: CONSOLE OK once (...)
  ok    framebuffer-console: 'CONSOLE: fb ok' and KATANA: CONSOLE OK once (...)
  ok    serial-fallback: 'CONSOLE: serial fallback ok!' and KATANA: CONSOLE OK once (...)
console: all variants passed

$ just test-terminal
  ok    model: scan-code and mixed input ring checks (...)
  ok    live: PS/2 i8042 IRQ/GSI and ring delivery checks (...)
  ok    terminal: PS/2 shell, COM1 mix, cursor/Backspace screendumps (...)
terminal: all variants passed
```

The initramfs now packs 15 entries (`mkinitramfs: build/initramfs.img 115061
bytes, 15 entries`), and `test-fs` asserts the updated count; the existing
serial `test-shell` transcript and audit summary are unchanged.

## What was verified and what was not

Verified under QEMU/OVMF:

- pure parser model for all supported ESC/CSI finals, defaults, clamping,
  split writes, multiple SGR params, CAN/SUB/ESC recovery, unknown sequences,
  OSC/DCS ignore, oversize/parameter-overflow discard, and saturation;
- exact framebuffer pixels for palette colors, bold/reverse, cursor inversion
  over colored cells, cursor hide/show, cursor movement/clamping, EL/ED modes,
  BCE background erase, save/restore cursor/attributes/visibility, and reset;
- shell `clear` and `/bin/termprobe` over real shell input, raw COM1 mirror
  byte equality, PPM palette cells, and absence of leaked sequence glyphs;
- existing `test-shell` serial transcript, `test-console`, `test-terminal`,
  `test-fs` entry count, and the full `test-all` suite.

Not implemented or verified:

- TTY/process integration: fds 0/1/2 as terminal devices, `dup2`/redirection/
  pipes, raw/canonical line discipline, signals, job control, sessions/pty;
- alternate screen buffer, scroll regions, insert/delete line/char, custom tab
  stops, DEC graphics charset, terminal query replies (DSR/DA), mouse/bracketed
  paste, UTF-8/wide glyphs, cursor blinking, 256/truecolor SGR;
- real hardware beyond Q35/OVMF/QEMU.

## Summary

1. `src/ansi.nim` implements a bounded split-write ANSI/VT parser returning
   actions for cursor movement, erase/clear, SGR, save/restore, visibility,
   and reset while swallowing malformed/unknown sequences.
2. `src/console.nim` stores per-cell character/palette/attributes, renders the
   16-color palette with bold/reverse/cursor inversion, applies parser actions
   to a bounded cell grid, and preserves exact pixel erase/scroll behavior.
3. `src/usermode.nim` keeps `SYS_WRITE` on `consoleWriteTerminalChar`: raw bytes
   go to COM1 once while the framebuffer consumes parser actions.
4. `clear`, `termprobe.c`, `consoletest`, and `test-terminal` prove the
   behavior with model, pixel, serial, and PPM evidence.

## Things to try

- Send `ESC[2J` while the cursor is at row 10 and confirm it stays on row 10.
  Then send `ESC[H`; what changes in the PPM?
- Comment out the `consoleAttrBold` mapping in `cellEffectiveColors()` and run
  `just test-console`; which pixel assertion fails, and what bytes does the
  terminal receive for `ESC[1;31m`?
- Feed `ESC[31` (no final) then text `HELLO`; which state is the parser in, and
  why does no text appear until a final byte or timeout?
- Change the CSI length cap from 32 to 4 and run `just test-terminal`; which
  sequence in `termprobe` is discarded, and how does the screen differ?
- Remove the raw COM1 write from `consoleWriteTerminalChar` while keeping the
  framebuffer parser intact; which `test-terminal` serial assertions fail?
