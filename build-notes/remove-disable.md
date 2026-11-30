# remove-disable

## Goal

- RustEyes must not be switchable off. Remove every way to disable breaks.

## Decisions

- Removed the tray "Disable for …", "Disable until restart", and "Enable"
  items. The tray now holds the status line, manual break starts, and Quit.
  Quitting is still possible.
- Removed `Config::disable_presets` and its validation errors. The generated
  default config file used to contain `disable_presets`, so the key is still
  accepted (as `serde::de::IgnoredAny`) and logs a warning instead of failing
  `deny_unknown_fields`.
- Removed the scheduler's `Disabled` mode, `disable()`, and `enable()`. The
  scheduler state is now just `Ready` or `Pending`.
- Removed the runtime `DisableMode`, the timed disable expiry check on
  wall-clock ticks, and `StatusDisplay::DisabledFor`/`DisabledUntilRestart`.
- Removed the `disableFor`, `disableUntilRestart`, and `enable` sync events
  and `disablePresetMs` from the compatibility fingerprint. Sync protocol
  version bumped 6 → 7 so an older peer cannot disable an upgraded one; mixed
  versions do not pair.
- Removed the test-only shared clock (`Clock::Shared`) and clock-stepping test
  helpers, which only the timed-disable tests used.

## Commands

- `make check` passes (318 tests).
