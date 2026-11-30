# break-type-warning-style

## Goal

- Make it obvious which break is coming up (for example a long break) by
  giving each break type its own pre-break warning colour.
- Let each break type have its own pre-break warning lead times instead of
  sharing `breaks.pre_break_notice`.

## Config

```yaml
breaks:
  pre_break_notice: ['30s', '5s']   # global default leads
  types:
    short:
      interval: 1
      duration: '20s'
      messages: ['Rest your eyes']
      warning_color: '#ff8c00'
    long:
      interval: 2
      duration: '5m'
      messages: ['Take a longer break']
      autolock: true
      warning_color: '#bf5af2'
      pre_break_notice: ['2m', '30s', '5s']
```

- `breaks.types.<name>.warning_color`: `"#rrggbb"` (case-insensitive, `#`
  required). Colours the edge glow, the card border, and the countdown digits.
- `breaks.types.<name>.pre_break_notice`: optional list of leads for that
  break type. Omitted means use `breaks.pre_break_notice`; `[]` disables the
  warning for that break type only. Same rules as the global list: order does
  not matter, zero and duplicate leads are rejected
  (`ZeroBreakTypePreBreakNotice`, `DuplicateBreakTypePreBreakNotice`), and the
  first lead is capped at half of `breaks.after_active`.

## Decisions

- Defaults: short is amber `#ff8c00` (the previous X11 colour), long is violet
  `#bf5af2`. The generated default config writes both colours explicitly.
  Per-type `pre_break_notice` is left unset by default, so it is omitted from
  the generated file.
- A break type with no `warning_color` takes a colour from
  `WarningColor::PALETTE` (amber, violet, teal, pink), picked by interval rank
  with the shortest interval first and cycling. That way a user-written
  `types:` map that omits colours still shows short and long breaks in
  different colours. The scheduler resolves this when it builds the schedule.
- `BackendCommand::ShowPreBreakWarning` now carries `color`. The runtime looks
  up both the leads and the colour by the upcoming break's name.
- Both settings are local presentation only. They are not part of the sync
  compatibility fingerprint, so peers may use different colours and leads.
- The fast pulse still starts at 5 s on both backends, whatever leads are
  configured.

## X11

- The strips pulse between the colour and a dim copy of it
  (`WarningColor::scaled(85)`, about a third as bright). The card's border and
  digits use the colour.
- If a show arrives for a different break or colour while a warning is up,
  the warning is rebuilt instead of refreshed, so its title and colour stay
  correct. That rebuild rings the bell again.

## macOS

- Helper protocol version 11 -> 12: `showPreBreakWarning` gains `colorRgb`
  (`0xRRGGBB` as a number). The helper turns it into an sRGB `NSColor` and
  applies it to the glow layer, the card border, and the countdown label. It
  replaces `systemOrange`. A repeated show with a different colour recolours
  the existing windows.

## Commands

- `make check` passes (345 tests), after rebasing onto `fixed-pre-break-countdown`; the runtime tests drive the countdown with wall-clock ticks.
- `nix shell nixpkgs#swift -c swiftc -parse` on the helper passes. This is a
  syntax check only: AppKit is not available on Linux, so the helper and
  `src/macos_helper.rs` were not compiled.

## Pending verification

- X11 and macOS: with `test-configs/forty-second-break.yaml`, check that the
  short-break warning is amber and the long-break warning is violet (glow,
  card border, digits), and that a per-type `pre_break_notice` changes when
  the warning appears.
- macOS: rebuild the helper (`make macos-helper-build`), because the protocol
  version changed.
