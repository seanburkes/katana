# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone — terminal query replies and input modes

### Learning goal

Understand how a full-screen terminal answers the program that is driving it.
Apps ask for the cursor position and device attributes (DSR/DA) and expect the
reply bytes to appear on their *input* stream, not on the screen. They also
switch terminal input reporting modes (bracketed paste and mouse protocols) and
expect the terminal to encode input events in those protocols. This slice adds
bounded DSR/DA replies injected into the tty input path, mode state for
bracketed paste and X10/SGR mouse reporting, and pure encoders for those input
modes, while keeping raw/canonical reads and the COM1 mirror unchanged.

### Ordered checkpoints

1. Extend `src/ansi.nim` with bounded query/mode actions:
   - DSR `CSI 5 n` (status), `CSI 6 n` / `CSI n` default cursor position;
   - primary DA `CSI c` / `CSI 0 c`, secondary DA `CSI > c` / `CSI > 0 c`;
   - private modes `CSI ?2004h/l` (bracketed paste), `?1000h/l` (normal mouse),
     `?1002h/l` (button-event mouse), `?1003h/l` (any-event mouse), and
     `?1006h/l` (SGR mouse coordinates); unknown/multi-parameter private modes
     remain ignored.
2. Add terminal input-mode state and response output:
   - new pure `src/terminput.nim` with `TerminalInputModes`,
     `MouseEvent`, X10/SGR mouse event encoding (button/release/motion/modifier
     bits, coordinate clamping/bounds), and bounded bracketed-paste framing
     (`CSI 200~` ... `CSI 201~`);
   - `src/console.nim` stores input modes, exposes mode getters, resets modes on
     `ESC c`, formats exact DSR/DA reply bytes (1-based cursor position,
     `CSI ?1;2c`, `CSI >1;10;0c`) and invokes a registered response hook without
     drawing reply bytes; query actions do not move the cursor.
3. Add a tty response ring (`src/tty.nim`):
   - register the console response hook in `ttyInit`; queue reply bytes in a
     bounded ring, wake blocked readers, and serve reply bytes before raw ring
     or canonical line input without echo/editing;
   - preserve fault-safe peek/consume with an explicit reply source in
     `ttyPeekInput`/`ttyConsumeInput` so a failed `copyToUser` does not consume a
     reply; raw/canonical modes and existing read/tty tests stay unchanged.
4. Extend tests:
   - `src/consoletest.nim` parser cases for all query/mode actions and ignored
     modes; framebuffer response-hook capture for CPR/DSR/DA1/DA2; mode
     getter/reset checks; pure `terminput` model checks for X10/SGR press,
     release, motion, modifiers, coordinate bounds, and bracketed-paste framing;
   - add `/bin/queryprobe` (`tools/fixtures/queryprobe.c`) that switches to raw
     mode, verifies exact DSR/CPR/DA replies read from stdin, toggles all input
     modes without leaking glyphs, restores terminal flags, and prints a marker;
     raise the initramfs to 21 entries;
   - add `tools/boot/test-query.sh` / `just test-query`: drives `/bin/queryprobe`
     through the normal shell over COM1, asserts exact raw COM1 stream once,
     markers/status, clean shutdown, and QEMU monitor screendump blank cells for
     mode/query sequences plus the marker cell. Update
     `docs/phase0-contract.md` and write
     `docs/tutorial/28-terminal-query-replies-and-input-modes.md` from observed
     output.

### Reproducible commands

```sh
just check
just test-console
just test-query
just test-terminal
just test-all
```

### Acceptance criterion

`just check` is green; `just test-console` passes parser, response-hook, mode
state, pure mouse/paste encoder, layout, and exact framebuffer pixel checks;
`just test-query` runs `/bin/queryprobe` through the normal shell, observes exact
CPR/DSR/DA replies read back in ring 3, exact raw COM1 escape stream once, no
leaked query/mode glyphs on the framebuffer, and clean shutdown; `just test-all`
passes with existing suites unchanged except the documented 21-entry initramfs
count.

### Verification checks

- Parser model: DSR 5/6/default, DA1/DA2, all new private input modes, reset,
  unknown/multi-param/oversized/malformed recovery.
- Console response/state model: response hook receives exact
  `ESC[5;7R`, `ESC[0n`, `ESC[?1;2c`, `ESC[>1;10;0c`; queries leave cursor
  unchanged; bracketed/mouse mode getters toggle and `ESC c` resets them.
- Input-mode model: X10 press/release/filters, SGR press/release/motion and
  modifiers, coordinate bounds/zero returns on overflow/unsupported modes,
  bracketed-paste framing exact bytes and capacity failure.
- TTY response ring: replies returned before raw/canonical input, no echo,
  blocked reader wakeup, fault-safe consume, raw/canonical reads unchanged.
- Live `/bin/queryprobe`: raw mode query replies exact, mode toggles invisible
  (blank row cells), marker and raw COM1 stream exact, no failure diagnostics,
  terminal flags restored for the shell prompt.
- Regression: existing `test-console`, `test-terminal`, `test-fullscreen`,
  `test-tty`, `test-jobs`, shell and full `test-all` suites stay green.

### Out of scope

- There is no PS/2/other mouse hardware driver or clipboard/paste source yet:
  mouse and bracketed-paste mode state and encoders are model-verified only;
  no synthetic mouse/paste input device is exposed to user space.
- UTF-8 decoding, combining/wide-character cells, grapheme width, and wide
  glyph rendering remain for a later slice;
- mouse protocols other than X10-compatible/SGR (`?1005`, `?1015`, pixel mouse),
  focus events (`?1004`), DSR with extended parameters, and terminal query
  replies in serial fallback (the host serial terminal answers itself).

## Later

### Terminal follow-up milestones

- **UTF-8 and wide characters:** UTF-8 decoding, combining/wide-character cell
  width, bounded multi-byte parsing, and font/rendering rules.

### Other later work

- Fast system-call path, FPU/XSAVE state, and SMP-safe descriptor/task/filesystem
  locking.
- Rename/link/symlink, permissions/ownership/timestamps, `rmdir`, journaling or
  crash-recovery for KATFS2, and block caching.
- Dynamic linking/ELF interpreters; environment strings and `argv[0]` synthesis.
