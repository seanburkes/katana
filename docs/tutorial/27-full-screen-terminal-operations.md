# 27. Full-Screen Terminal Operations

A shell prints a stream of lines and lets the screen scroll. A full-screen
program — a text editor, a pager, a TUI — needs something different: it wants
to take over the whole screen, redraw arbitrary regions, and then leave exactly
as it found the shell's screen and cursor. It also wants to scroll just a
rectangle of the screen (a header stays fixed while the body scrolls), and to
insert or delete characters and lines inside that rectangle.

That is the crux of this milestone. Milestone 22 gave Katana a bounded CSI
parser and cell grid, but the screen had only one buffer, no scroll margins,
and no editing operations. We add an **alternate screen buffer**, **scroll
regions**, and the VT character/line editing commands (`ICH`/`DCH`/`ECH`/
`IL`/`DL`/`SU`/`SD`), all inside the same fixed-capacity, no-heap console.

## Parser actions are still bounded

`src/ansi.nim` already turns raw bytes into one action per call. This slice adds
new action kinds without changing the state machine's boundedness:

| Sequence | Final | Action | Meaning |
| :--- | :--- | :--- | :--- |
| `CSI ?1049h` | `h` (private `?`) | `aaEnterAltScreen` | save state, switch to alt screen |
| `CSI ?1049l` | `l` (private `?`) | `aaLeaveAltScreen` | switch back and restore state |
| `CSI Pt;Pb r` | `r` | `aaSetScrollRegion` | set top/bottom margins (1-based) |
| `CSI n @` | `@` | `aaInsertChars` | insert blank cells (ICH) |
| `CSI n P` | `P` | `aaDeleteChars` | delete cells (DCH) |
| `CSI n X` | `X` | `aaEraseChars` | erase cells in place (ECH) |
| `CSI n L` | `L` | `aaInsertLines` | insert blank lines at cursor (IL) |
| `CSI n M` | `M` | `aaDeleteLines` | delete lines at cursor (DL) |
| `CSI n S` | `S` | `aaScrollUp` | scroll region up (SU) |
| `CSI n T` | `T` | `aaScrollDown` | scroll region down (SD) |

The private-mode branch in `finishCsi` (`src/ansi.nim:128`) now recognizes
`?1049h/l` alongside the existing `?25h/l` cursor visibility. Unknown private
modes and multi-parameter private mode sequences still return `aaNone`, so
existing malformed-sequence tests remain unchanged. All counts use
`ansiCountParam` (missing/zero means 1) and coordinates use `ansiCoordParam`,
and the 32-byte/8-parameter/9999-value caps apply unchanged. `ESC c` reset and
CAN/SUB/ESC recovery still work.

The raw COM1 mirror is untouched: `consoleWriteTerminalChar` still sends every
original byte to the serial port while the framebuffer consumes parser actions.
A serial terminal sees the exact escape stream once.

## Two static grids and an active selector

To enter an alternate screen without losing the shell's screen, the console
needs a second cell grid. `src/console.nim` now has:

```text
             mainCells[MaxConsoleCells]      altCells[MaxConsoleCells]
                    ^                                ^
                    |                                |
                    +-------- usingAltScreenValue ---+
                               |
                    cellAt/setCell/clearCellGrid
                               |
                    rendering + parser actions
```

Both grids are static arrays in BSS; no heap allocation is needed. All cell
helpers (`cellAt`, `setCell`, `clearCellGrid`, `scrollRegionCellsUp`,
`scrollRegionCellsDown`, erase rectangles) operate on the active grid.

Entering the alternate screen (`aaEnterAltScreen`, `src/console.nim:599`) is a
small save/switch operation:

1. save cursor column/row, SGR foreground/background/attributes, cursor
   visibility, and current scroll margins in `AltReturnState`;
2. set `usingAltScreenValue = true`;
3. clear the alt grid to default cells, home the cursor, reset margins to full
   screen, and fill the framebuffer black.

If the application is already on the alternate screen, a second enter is a
no-op. Leaving (`aaLeaveAltScreen`) switches back to the main grid, restores
the saved cursor/SGR/visibility/margins, and calls `redrawAllCells`
(`src/console.nim:328`) to fill the framebuffer and draw every main cell. The
main grid itself was never modified while the alt screen was active, so the
shell prompt, its output, and the saved cursor position/attributes reappear
exactly.

The console self-test proves this with pixels: it writes `MAIN` on the main
screen with a red attribute, enters the alt screen (verifying the alt row is
blank and the cursor is homed), writes green `ALT`, leaves, checks `MAIN` is
back, and writes `R` at the restored cursor to prove the saved red SGR attribute
returned too.

## Scroll regions confine scrolling

Real terminals have a scroll region: the rows between a top and bottom margin.
Newlines and wraps at the bottom margin scroll only those rows, leaving a
header above or a status line below fixed. Katana's pure `ConsoleLayout`
gains zero-based inclusive fields:

```text
  marginTop    = 0        (default)
  marginBottom = rows - 1
```

`consoleSetScrollMargins` (`src/console.nim:78`) validates `top <= bottom <
rows`. `advanceLineLayout` (`src/console.nim:87`) is the single transition used
by newline, tab-wrap, and printable-wrap: if the cursor is on `marginBottom` it
increments `layout.scrolls` and remains on that row (returning a scroll result);
otherwise it moves down one screen row if possible. A cursor below the margin
clamps at the screen bottom without scrolling.

`CSI Pt;Pb r` (`aaSetScrollRegion`, `src/console.nim:634`) parses one-based
parameters with defaults `top = 1`, `bottom = rows`, clamps the bottom to the
screen, requires `top < bottom`, sets the zero-based margins, and homes the
cursor to row 0/column 0. `CSI r` with no parameters restores full-screen
margins and homes. `ESC c` reset also restores defaults.

Scrolling must move both the cell grid and the pixels inside the region, and
must not touch the pixels above or below it. `scrollRegionCellsUp/Down`
(`src/console.nim:191`) shifts only rows inside the region and fills exposed
rows with BCE blanks (current background, default attributes). On the
framebuffer, `consoleScrollScreen` (`src/console.nim:337`) calls
`scrollUpRectPixels` (`src/framebuffer.nim:269`) with the region's pixel
rectangle and height, which shifts only pixels inside that rectangle and fills
the exposed bottom strips with the active background. Rows outside the margins
keep their exact pixel bytes.

## Character and line edits

The new CSI operations follow a few simple rules and are all clamped by the
screen geometry:

- **ICH `CSI n @`** inserts `n` blank cells at the cursor column, shifting the
  rest of the row right (cells past the right edge are truncated). The cursor
  does not move.
- **DCH `CSI n P`** deletes `n` cells at the cursor, shifting the rest of the
  row left and filling the right end with BCE blanks. The cursor does not move.
- **ECH `CSI n X`** erases `n` cells starting at the cursor without shifting
  the row.
- **IL `CSI n L`** inserts `n` blank lines at the cursor row, but only when the
  cursor row is inside `marginTop..marginBottom`: rows from cursor to
  `marginBottom` shift down, bottom rows are lost, and the newly exposed rows
  are BCE blanks. Rows above the cursor and above the top margin are untouched.
- **DL `CSI n M`** deletes `n` lines at the cursor row inside the margins,
  shifting lower region rows up and filling the bottom of the region with BCE
  blanks.
- **SU `CSI n S`** and **SD `CSI n T`** scroll the whole `marginTop..marginBottom`
  region up or down by `n` lines regardless of cursor row, filling exposed
  rows with BCE blanks.

Each edit shifts cells first and then redraws the affected row or region from
the active grid (`redrawRow`/`redrawRegion`), so the cell shadow and pixels
stay in sync. Blank cells use the current background color, matching the BCE
rule established for `EL`/`ED`.

## Seeing it work

Two layers of tests cover the new operations.

`src/consoletest.nim` extends the pure parser model with every new final and
rejects unknown private modes, extends the layout model with margin scrolling
(inside, at the bottom, wrap, above, below), and extends the live framebuffer
test with `checkFullscreenFramebuffer` (`src/consoletest.nim:506`). That pixel
test checks exact glyphs and colors for scroll-region newline isolation,
DCH/ICH/ECH rows, IL/DL inside a region, SU/SD, alt-screen clear/restore, and
the restored red attribute. Observed result:

```text
$ just test-console
  ok    model: 'CONSOLE: model ok' and KATANA: CONSOLE OK once (build/serial-console-0.bin)
  ok    framebuffer-console: 'CONSOLE: fb ok' and KATANA: CONSOLE OK once (build/serial-console-1.bin)
  ok    serial-fallback: 'CONSOLE: serial fallback ok!' and KATANA: CONSOLE OK once (build/serial-console-2.bin)
console: all variants passed
```

`tools/fixtures/fullprobe.c` emits a deterministic split-write stream through
the normal shell. Its sequence is:

```text
clear + hide cursor
row 1..4: AAAA/BBBB/CCCC/DDDD
scroll region rows 2..4, newline at row 4 -> row0 AAAA, row1 CCCC, row2 DDDD, row3 blank
reset margins
row5 ABCDE, DCH 2 at col2 -> A D E
row6 ABCDE, ICH 2 at col2 -> A _ _ B C D E
row7 ABCDE, ECH 2 at col2 -> A _ _ D E
rows 8..11: AAAA/BBBB/CCCC/DDDD; region rows 9..11; IL then DL
rows 12..14: U1/U2/U3; region rows 13..14; SU then SD
row16 MAIN; cursor row17 col5 red; enter alt; green ALT; leave alt; write red R
row18 marker FULL: fullscreen ok; show cursor
```

`tools/boot/test-fullscreen.sh` drives `run /bin/fullprobe` over COM1, checks
that the exact raw escape stream appears once between the echoed command and
`run: exit status 0`, and then captures a QEMU monitor screendump and checks
cells as pixels. Observed output:

```text
$ just test-fullscreen
  ok    live: /bin/fullprobe raw stream, alt screen, scroll region, ICH/DCH/ECH/IL/DL/SU/SD (build/serial-fullscreen.bin)
fullscreen: all variants passed
```

The PPM cell checks confirm the screen shape described above: repeated `A`,
`B`, `C`, `D`, `E`, and `U` glyphs match other cells with the same letter,
blank cells are exactly black, the `R` on row 16 is red, the main `MAIN` content
survives the alternate-screen round trip, and the final marker is present.
COM1 received the complete escape stream exactly once with no shell noise
inside it.

The initramfs now packs 20 entries including `/bin/fullprobe` (`mkinitramfs:
build/initramfs.img 174469 bytes, 20 entries`); the filesystem test's expected
entry count moved from 19 to 20.

## What was verified and what was not

Verified under QEMU/OVMF:

- parser model: all new CSI finals (`?1049h/l`, `r`, `@`, `P`, `X`, `L`, `M`,
  `S`, `T`), defaults, private-mode rejection cases, and existing malformed/
  oversize recovery;
- pure layout model: margin validation and newline/tab/wrap scrolling inside,
  at the bottom of, above, and below a scroll region;
- live framebuffer pixel checks: scroll-region newline isolation, ICH/DCH/ECH,
  IL/DL, SU/SD, alternate-screen clear/entry/leave, main-grid preservation,
  cursor/attribute restoration, and reset;
- live `/bin/fullprobe` through the normal shell: exact raw COM1 escape stream
  once, PPM cell checks for every operation and the marker, no leaked glyphs or
  failure diagnostics, clean shell shutdown;
- existing `just test-console`, `just test-terminal`, `just test-shell`,
  `just test-tty`, `just test-jobs`, and the full `just test-all` suite.

Not implemented or verified:

- terminal query replies (DSR cursor position, DA device attributes), mouse
  reporting, bracketed paste, focus events, and terminal input injection;
- UTF-8 decoding, combining/wide-character cells, grapheme width, alternate
  fonts, and DEC graphics charset;
- 256-color/true-color SGR, custom tab stops, origin mode, autowrap mode
  toggles, scrollback buffer, multiple terminals/PTYs, and resize/ioctl.

## Summary

1. `src/ansi.nim` adds bounded parser actions for `?1049h/l` alt-screen
   switching, `CSI Pt;Pb r` scroll margins, ICH/DCH/ECH, IL/DL, and SU/SD
   while preserving the existing caps and ignore rules.
2. `src/console.nim` adds a static alternate cell grid with save/restore/full
   redraw, margin-aware layout transitions, region-confined cell scrolling, and
   BCE editing operations; `src/framebuffer.nim` adds the bounded rectangle
   scroll helper so region scrolling never touches pixels outside the margins.
3. `src/consoletest.nim` checks the parser/layout models and exact framebuffer
   pixels for every operation.
4. `/bin/fullprobe` and `tools/boot/test-fullscreen.sh` exercise the whole path
   from a ring-3 program through `SYS_WRITE`/COM1 mirror to PPM screendump cell
   checks.

## Things to try

- Change `scrollRegionCellsUp` to clear rows with `defaultCell()` instead of
  `blankCell(currentBg)` and run `just test-console`; which BCE background
  expectation breaks?
- Set a scroll region with top equal to bottom (`CSI 2;2 r`); our parser passes
  the action but the console rejects `top < bottom`. Why does requiring a
  non-empty region avoid ambiguity in newline scrolling?
- Enter the alt screen twice, then leave once; trace `usingAltScreenValue` and
  `altReturn.valid`. Why is the second enter a no-op, and what would happen if
  it overwrote the saved main state?
- Remove `redrawAllCells()` from `aaLeaveAltScreen`; what remains on screen
  after leaving, and why do the cell shadow and pixels disagree even though the
  main grid is intact?
