# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone — full-screen terminal operations

### Learning goal

Understand how full-screen terminal programs (editors, pagers, TUIs) manage the
screen without destroying the shell: an alternate screen buffer they can enter
and leave with the main screen/cursor intact, a scroll region that confines
line scrolling and line insert/delete to a rectangle, and the character/line
editing CSI operations (`ICH`/`DCH`/`ECH`/`IL`/`DL`/`SU`/`SD`). Keep the parser
bounded and allocation-free, preserve the raw COM1 mirror, and verify exact
framebuffer pixels through the existing console self-test and a live
`/bin/fullprobe` fixture.

### Ordered checkpoints

1. Extend `src/ansi.nim` with bounded actions for:
   - private modes `CSI ?1049h` / `CSI ?1049l` (enter/leave alternate screen);
   - scroll-region margins `CSI Pt ; Pb r` (defaults full screen, validated and
     clamped by the console);
   - character operations `CSI n @` (insert chars), `CSI n P` (delete chars),
     `CSI n X` (erase chars);
   - line operations `CSI n L` (insert lines), `CSI n M` (delete lines), and
     scroll-up/down `CSI n S` / `CSI n T`, all parameter-defaulted and bounded.
2. Extend `src/console.nim`/`src/framebuffer.nim`:
   - add a second static cell grid for the alternate screen, active-grid
     helpers, and full redraw on enter/leave; `CSI ?1049h` saves cursor
     position/attributes/visibility/scroll margins, clears the alt grid, homes
     the cursor, and uses full-screen margins; `?1049l` restores the main screen
     and saved state without disturbing main-grid cells;
   - add scroll margins to `ConsoleLayout` so newline/tab/wrap scrolling is
     confined to `marginTop..marginBottom`; shift cells and scroll pixels only
     inside the pixel rectangle for that region;
   - implement ICH/DCH/ECH/IL/DL/SU/SD with BCE blank cells, bounded counts,
     region-aware line shifting, and row/region redraws; reset restores main
     screen, full margins, and clears transient state;
   - add a framebuffer `scrollUpRectPixels` (or equivalent) bounded helper so
     scroll-region pixel movement does not touch rows outside the region.
3. Extend `src/consoletest.nim`:
   - parser model cases for all new actions/finals, defaults, private-mode
     rejection cases (unknown/multi-param modes remain ignored), and params;
   - pure layout model cases for top/bottom margins across newline/tab/wrap;
   - live framebuffer pixel checks for alt-screen preservation, scroll-region
     scrolling/newline isolation, ICH/DCH/ECH, IL/DL, SU/SD, and reset.
4. Add `/bin/fullprobe` (`tools/fixtures/fullprobe.c`) emitting a deterministic
   split-write stream exercising alt-screen enter/leave, scroll regions,
   insert/delete chars and lines, scroll up/down, and a final marker; raise the
   initramfs to 20 entries.
5. Add `tools/boot/test-fullscreen.sh` / `just test-fullscreen`: boots the
   normal shell, runs `/bin/fullprobe` over COM1, asserts the raw COM1 stream
   exactly once, captures the framebuffer with QEMU monitor `screendump`, and
   checks cells for each operation and the final marker. Update
   `docs/phase0-contract.md` and write
   `docs/tutorial/27-full-screen-terminal-operations.md` from observed output.

### Reproducible commands

```sh
just check
just test-console
just test-fullscreen
just test-terminal
just test-all
```

### Acceptance criterion

`just check` is green; `just test-console` passes parser/layout and exact
framebuffer pixel checks for alternate screen, scroll regions, insert/delete
characters/lines, and scroll up/down; `just test-fullscreen` boots the normal
shell, runs `/bin/fullprobe`, sees the exact raw escape stream on COM1, and
passes PPM cell checks for every operation plus the final marker; `just test-all`
passes with existing suites unchanged except the documented 20-entry initramfs
count.

### Verification checks

- Parser model: every new CSI final/action, private mode handling (`?1049h/l`,
  existing `?25h/l`, unknown/multi-param modes ignored), scroll-region params,
  default/count clamping, and malformed/oversized sequence recovery.
- Layout model: margins restrict newline/tab/wrap scroll to the region; rows
  outside the region stay put; reset margins restore full-screen behavior.
- Framebuffer pixels: main screen content/cursor/attrs restored after alt-screen
  exit; alt screen cleared on entry; region scroll moves only rows inside
  margins and preserves rows above/below; ICH/DCH/ECH/IL/DL shift/erase exactly
  with BCE backgrounds; SU/SD move cells/pixels within margins; cursor position
  and visibility remain consistent; reset restores defaults.
- Live `fullprobe`: exact COM1 byte stream once, no leaked glyphs, expected
  cells for alt restoration, scroll-region rows, character edits, line
  edits, scroll up/down, and final marker; no failure diagnostics.
- Regression: existing `just test-console`, `just test-terminal`, shell/tty/job
  suites and clean shutdown remain green.

### Out of scope

- Terminal query replies (DSR cursor position, DA device attributes), mouse
  reporting, bracketed paste, focus events, and terminal-initiated input;
- UTF-8 decoding, combining/wide-character cells, grapheme width, and alternate
  fonts/DEC graphics charset;
- 256-color/true-color SGR, custom tab stops, origin mode, autowrap mode toggles
  (`?7h/l`), save/restore of full screen stack, sixel/kitty graphics;
- multiple terminals/PTYs, resize/ioctl, scrollback buffer, and kernel heap
  allocation.

## Later

### Terminal follow-up milestones

- **Terminal query and input modes:** DSR/DA query replies injected into the
  terminal input stream, bracketed paste/mouse reporting, and UTF-8/
  wide-character support as needed.

### Other later work

- Fast system-call path, FPU/XSAVE state, and SMP-safe descriptor/task/filesystem
  locking.
- Rename/link/symlink, permissions/ownership/timestamps, `rmdir`, journaling or
  crash-recovery for KATFS2, and block caching.
- Dynamic linking/ELF interpreters; environment strings and `argv[0]` synthesis.
