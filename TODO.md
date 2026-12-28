# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone: Terminal control sequences and color rendering (bounded ANSI/VT subset)

**Learning goal:** finish the screen half of the initial terminal. The previous
milestone made bytes arrive from the keyboard/COM1 and made printable text draw
with a cursor on the framebuffer while mirroring to COM1. A real terminal also
has to interpret the control stream that programs send to it: cursor addressing,
erase/clear, attributes/colors, save/restore, and cursor visibility. This needs a
bounded state machine that can accept escape sequences split across writes and
never let malformed or unsupported bytes turn into on-screen garbage, while the
COM1 mirror still receives the exact original byte stream.

### Gaps at `8bd71dc` (post-terminal-foundation milestone)

- `src/console.nim` handles printable ASCII plus `\n`, `\r`, `\t`, and `\b`/DEL.
  An ESC byte is ignored and the following `[2J` / `31m` bytes are printed as
  literal characters on the framebuffer, so `clear`, colored output, or any
  full-screen cursor-addressed program corrupts the screen. There is no parser
  state, numeric parameter storage, or bounded malformed-sequence handling.
- The cell shadow stores only a `char`. There is no foreground/background
  palette, bold/reverse attribute, color lookup, or per-cell attribute
  preservation across cursor erase/overwrite/scroll. The renderer only knows
  white foreground on black background.
- Cursor movement/erase/clear/save/restore/show/hide are not exposed as terminal
  control operations. `consoleClearScreen`/`consoleClearLine` are internal
  foundation primitives used only by tests, and `ED`/`EL` semantics (including
  current-background erase) do not exist.
- The shell has no `clear` builtin, and there is no user fixture emitting a
  deterministic escape-sequence stream to exercise the parser end-to-end.
  Existing terminal tests only cover printable text, cursor movement, Backspace,
  and scroll, with no colored-pixel assertions and no proof that serial mirror
  bytes remain raw/identical while the framebuffer consumes parser bytes.
- The current `test-terminal` screenshot test only compares black/white
  pixel counts/equality; it cannot yet verify exact palette colors at specific
  cells or that an escape sequence did not leak printable characters.

### Ordered checkpoints

1. **Pure bounded ANSI/VT parser model**
   - Add `src/ansi.nim` (or equivalent) as a pure, allocation-free byte-fed
     state machine that does not import the framebuffer/console. It emits small
     action/event values (or fills a fixed action object) for the console to
     apply: printable character, execute C0 control, cursor move/position,
     erase display/line, set attributes, save/restore cursor, show/hide cursor,
     reset. Feed one byte at a time so a sequence may be split arbitrarily
     across `SYS_WRITE` calls.
   - Ground state: pass through printable ASCII; preserve existing `\n`/`\r`/
     `\t`/`\b`/DEL semantics; ignore BEL and other unsupported C0 controls. ESC
     enters escape state. Support:
     - CSI (`ESC [`): digits, `;` separators, private prefix `?`, intermediate
       bytes, final byte `0x40..0x7E`; cap parameters (for example 8), cap
       parameter digits/values with saturation, and cap total sequence length
       (for example 32 bytes) so a stream of garbage cannot stay stuck forever.
     - Supported CSI finals: `A` CUU, `B` CUD, `C` CUF, `D` CUB, `E` CNL,
       `F` CPL, `G` CHA, `d` VPA, `H`/`f` CUP (one-based, default 1, clamped to
       screen), `J` ED (0 cursor-to-end, 1 start-to-cursor, 2 whole screen),
       `K` EL (0/1/2), `m` SGR (empty = 0; 0 reset, 1 bold/bright, 22
       bold off, 7 reverse, 27 reverse off, 30-37/90-97 fg, 39 default fg,
       40-47/100-107 bg, 49 default bg; unknown params ignored), `s`/`u`
       save/restore cursor, and private `?25h`/`?25l` show/hide cursor.
     - ESC finals: `7`/`8` DECSC/DECRC save/restore cursor, `c` RIS reset
       (default colors/attributes, cursor visibility/position, clear screen
       state), and `ESC ]` OSC / `ESC P` DCS ignore-until-terminator modes
       (`BEL` or `ESC \` for OSC; `ESC \` for DCS) that never render payload
       bytes and remain bounded/safe if unterminated.
     - Unsupported finals/prefixes/intermediates are consumed and ignored
       without printing. CAN/SUB abort a sequence; a fresh ESC restarts escape
       state; malformed/truncated/oversized sequences return to ground without
       leaking payload bytes or wedging the parser.
   - Keep the parser independent of serial mirroring: the framebuffer path
     feeds it, while `consoleWriteTerminalChar` still writes the original raw
     byte to COM1 exactly once (escape bytes included). Add pure model tests in
     `consoletest`/`ansitest` covering every supported sequence, default and
     clamped parameters, multiple SGR parameters, split writes, unknown and
     malformed inputs, ESC/CAN/SUB recovery, OSC/DCS ignore, and bounded
     parameter/length limits.

2. **Cell attributes, 16-color palette, and parser-driven rendering**
   - Replace the char-only cell shadow with bounded `ConsoleCell` records
     holding the character plus palette foreground/background indices and
     attribute bits (bold/reverse, optionally underline reserved for later).
     Keep the existing `MaxConsoleCols = 320` / `MaxConsoleRows = 128` bounded
     grid and no heap. Define a fixed 16-color palette (document exact RGB
     values; standard 0..7 + bright 8..15; default fg = white 15, default bg =
     black 0 so all existing white-on-black pixel tests remain valid).
   - Apply SGR state to the current attribute and stamp it into each written
     cell. Bold maps standard fg 0..7 to bright 8..15 (or documented equivalent)
     and reverse swaps effective fg/bg at render time; cursor inversion applies
     after cell attributes so a visible cursor is always distinguishable on
     colored/reverse cells. Erase operations (`ED`/`EL`) fill spaces with the
     current background color and default/normal attributes for blank cells;
     `ED2` leaves the cursor position unchanged (the shell `clear` command
     emits `ESC[2J ESC[H` itself). `consoleClear` keeps its existing default
     black reset behavior for foundation tests. All grid scroll/erase/clear/
     cursor-draw paths must preserve per-cell colors/attributes and exact
     cursor restoration.
   - Keep cursor visibility state (`?25l`/`?25h`): hidden cursor retains its
     logical position but draws no inverse cell; showing it redraws the current
     cell. DECSC/DECRC (`ESC 7/8`, CSI `s/u`) saves/restores cursor position
     and SGR attributes (document whether visibility is included), and `ESC c`
     resets parser/console state. Add pixel tests in `consoletest` for every
     supported CSI/ESC operation, exact palette RGB values, bold/reverse/
     cursor-on-color interactions, `ED`/`EL` modes, save/restore, hide/show,
     split sequences, reset, and unknown sequences not changing pixels.

3. **Shell, fixture, and normal terminal integration**
   - Add a `clear` builtin to `tools/fixtures/init.c` that writes `ESC[2J ESC[H`
     via the existing `SYS_WRITE` ABI and update `help`; keep all existing shell
     output/prompt bytes unchanged for the current serial-shell test.
   - Add a freestanding fixture `tools/fixtures/termprobe.c` (existing
     `-mcmodel=large -mgeneral-regs-only` fixture contract, packed into the
     initramfs; update entry count/archive expectations from 14 to 15 in
     `src/fstest.nim`, `tools/boot/test-fs.sh`, and any contract/tutorial
     count). It emits a deterministic ANSI stream split across multiple
     `SYS_WRITE` calls: color/bold/reverse text at known cursor positions,
     cursor movement and clamping, erase line/display modes, save/restore,
     cursor hide/show, `ESC c` or home/clear, unknown/malformed sequences
     interleaved so failures would leave visible garbage, and a final
     `TERM: ansi ok` marker. The fixture should also allow the test to verify
     that control bytes are not rendered as printable `[`, `m`, `J`, etc.
   - Route framebuffer writes through the parser while preserving raw COM1
     mirroring and the existing fallback behavior when the framebuffer is
     unavailable/uninitialized. Ensure parser state resets appropriately on
     console init/clear/RIS and tests for sequences split across writes.

4. **End-to-end terminal tests**
   - Extend `tools/boot/test-terminal.sh` (keep its model/live/integrated
     variants green) to drive normal `/bin/init` via COM1/keyboard with:
     - `clear` command: serial transcript contains the raw escape bytes once,
       framebuffer screendump shows blank screen/prompt at top-left with no
       leaked `[2J` glyphs;
     - `run /bin/termprobe`: serial transcript contains the fixture's raw
       escape stream byte-for-byte plus `TERM: ansi ok`; host PPM analysis
       verifies exact palette colors at expected cells, bold/reverse pixels,
       cursor movement/erase results, hidden cursor absence, and no stray
       control-sequence glyphs;
     - existing keyboard/COM1/Backspace screenshot equality checks and
       `test-shell` exact serial summary remain unchanged.
   - Keep `src/consoletest.nim` model/pixel checks comprehensive for parser,
     attributes, palette, erase/scroll, save/restore, and bounds; keep
     `just check && just test-all` green without disturbing DMA/queue/lease
     baselines.

5. **Documentation, contract, and cleanup**
   - Update `docs/phase0-contract.md`: bounded ANSI/VT parser states/actions and
     supported final bytes, parameter/length bounds, SGR/palette mapping and
     erase/BCE/cursor-visibility/save-restore/reset semantics, parser state vs
     raw COM1 mirroring, `clear`/`termprobe` integration, initramfs entry count
     (15), and updated `test-console`/`test-terminal` target rows.
   - Add `docs/tutorial/22-ansi-terminal.md` from observed serial bytes,
     framebuffer pixels/PPM colors, parser state/model outputs, and test runs.
     Explain the crux (how does a byte stream tell a screen what/where/how to
     draw without turning escape bytes into text or letting malformed input
     wedge the machine?), diagram the parser state machine, cell attributes and
     palette, parser→console action flow, and raw serial mirror path; include
     reproducible commands, verified/not-verified list, summary, experiments.
   - Reset this file to `## Next milestone — not yet specified` once complete.

### Reproducible commands

```sh
just build
just test-console
just test-terminal
just test-shell
just check && just test-all
```

### Acceptance criterion

- A framebuffer terminal can render bounded ANSI/VT control sequences from
  `SYS_WRITE` output: cursor addressing/movement, erase/clear, 16-color SGR
  foreground/background with bold/reverse, save/restore cursor, show/hide
  cursor, and reset. Control-sequence bytes never appear as literal glyphs on
  the framebuffer; malformed/oversized/truncated sequences are consumed safely
  and the parser recovers for subsequent printable text.
- The COM1 mirror receives the exact original byte stream, including escape
  bytes, exactly once, while serial-only fallback and existing shell transcripts
  are unchanged.
- `clear` and `/bin/termprobe` work through the real shell over COM1 and PS/2
  input; framebuffer pixel/PPM checks prove exact palette colors at expected
  cells, erase/scroll/cursor behavior, and absence of leaked sequence text.
- `just test-console`, `just test-terminal`, `just test-shell`, `just check`,
  and the full `just test-all` suite pass with the initramfs entry count updated.

### Verification checks

- Parser model: ground printable/C0 handling, every supported ESC/CSI final,
  default/clamped coordinates and SGR parameters, multiple SGR params, split
  writes, CAN/SUB/ESC recovery, unknown prefixes/intermediates/finals ignored,
  OSC/DCS ignore terminators and unterminated bounds, max params/digits/length
  saturation, no output leaked for consumed escape payload.
- Pixel/model: exact 16-color palette RGB values, bold/reverse calculations,
  cursor inversion over colored/reverse cells, ED/EL modes with current
  background, scroll preserving attributes, save/restore position+attributes,
  cursor hide/show, `ESC c` reset, `consoleClear` compatibility, no stale
  cursor pixels.
- Integration: serial raw mirror equals expected escape bytes; PPM palette and
  cell checks for `termprobe`; `clear` leaves blank screen/top-left cursor;
  existing `test-terminal` Backspace screenshot equality and `test-shell`
  exact audit summary remain green; all existing tests/ELF checks stay clean.

### Out of scope (deliberately deferred)

- TTY/process integration: making fds 0/1/2 true terminal devices,
  `dup2`/redirection/pipes, `O_CLOEXEC`/`fcntl`, canonical/raw line discipline,
  Ctrl-C/Ctrl-D signals, job control, controlling terminal/sessions, multiple
  terminals/pty.
- Alternate screen buffer, scroll regions (`DECSTBM`), insert/delete line/char,
  custom tab stops, DEC line-drawing charset, OSC title/hyperlink handling
  beyond ignoring payloads, terminal query replies (DSR/DA), mouse reporting,
  bracketed paste, Unicode/UTF-8/wide characters, font scaling/fallback,
  cursor blinking, or hardware scrolling.
- 256-color/truecolor SGR, underline/italic/blink rendering (attribute bits may
  be reserved but not rendered), or colored prompt changes that would alter
  existing serial tests.
- Shell command-language changes beyond `clear`/help and the test fixture;
  KATFS/KATFS2 format changes; fast syscalls/FPU/SMP.

## Later

### Terminal follow-up milestones

- **TTY and process integration:** promote console fds 0/1/2 to a real terminal
  device abstraction, add `dup2`/redirection and pipes, `O_CLOEXEC`/`fcntl`,
  canonical vs raw line discipline, Ctrl-C/Ctrl-D signal generation, foreground
  process groups/controlling terminal/session semantics, and job control.
- **Full-screen terminal extras:** alternate screen buffer, scroll regions,
  insert/delete operations, terminal query responses, mouse/bracketed paste,
  and UTF-8/wide-character support as needed after the initial terminal works.

### Other later work

- Fast system-call path, FPU/XSAVE state, and SMP-safe descriptor/task/filesystem
  locking.
- Rename/link/symlink, permissions/ownership/timestamps, `rmdir`, journaling or
  crash-recovery for KATFS2, and block caching.
- Dynamic linking/ELF interpreters; environment strings and `argv[0]` synthesis.
