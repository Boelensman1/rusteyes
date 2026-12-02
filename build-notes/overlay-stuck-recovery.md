# overlay-stuck-recovery

## Goal

Make it impossible for the macOS break overlay (and its input-blocking
`CGEventTap`) to outlive a break. A user hit a state where the countdown showed
`0:00` but the overlay never disappeared; because the overlay swallows all
keyboard/mouse input, the machine was fully locked and had to be rebooted. Add
layered defensive checks so no single failure can leave input permanently
blocked.

## Root causes investigated

Three independent ways the overlay can get stuck at `0:00`:

1. **Runtime could drop a break without clearing the overlay.**
   `src/runtime.rs::finish_break()` always `take()`s `current_break` but only
   sent `BackendCommand::FinishBreak` when `scheduler.finish_break()` returned
   `true`. `src/scheduler.rs::finish_break()` returns `true` only in the
   `Pending` state. If the scheduler ever left `Pending` while the overlay was
   still up, the runtime forgot the break and never told the helper to clear it.
   (Note: I could not construct a sequence through the public event API where
   `current_break == Some` while the scheduler is not `Pending` — the two are set
   and cleared together today — so this is invariant-hardening, not a proven
   reproduction.)
2. **Wedged IPC with no recovery (the more likely real culprit).**
   `HelperSession::receive()` did a blocking `read_line` with no timeout. A
   wedged/slow helper blocked the backend actor thread forever, so
   `MacOSHelperBackend::drop()` (which shuts down / kills the helper, and the OS
   then removes the tap) never ran. Nothing else could remove the tap.
3. **Zero-countdown cleanup depended on a second runtime round trip.**
   After a later closed-lid/locked-session report, the helper had clearly
   received `updateBreak { remainingMs: 0 }` but did not clear for at least 30s
   after unlock. This means the Swift zero watchdog was not independent enough
   to be the only recovery layer. The macOS backend now finishes the helper
   directly when its break timer reaches zero, before notifying the runtime.

There was also **no watchdog** anywhere: nothing independently guaranteed the
input tap was ever released once a break started.

## Decisions

- **No emergency keyboard escape hatch** (user decision): breaks stay
  unskippable; recovery is automatic only.
- The Rust parent/backend owns the zero-countdown finish path. Swift watchdogs
  remain as secondary helper-local defense, not the primary guarantee.
- Reader-thread + `recv_timeout` chosen for the Rust read timeout over
  `poll(2)`/raw-fd: cross-platform and no new dependency (`flume` already used).

## Changes

- **`src/runtime.rs::finish_break()`** — gate the overlay teardown on
  `current_break` being `Some`, not on `scheduler.finish_break()`. Early-return
  when `current_break` is `None` so a duplicate `BreakFinished` cannot trigger a
  second finish (which would spuriously lock/beep). `scheduler.finish_break()` is
  still called (to reset scheduler state) but now only gates the active-time
  display update. `break_start_failed()` is intentionally left unchanged (the
  helper break never started there).
- **`src/macos_helper.rs` (`MacOSHelperCore`)** — macOS helper session/timer
  state was split out from the process-owning backend so the overlay finish path
  is unit-testable. When an overlay sample reaches zero remaining time, the
  backend now sends `finishBreak` immediately instead of sending
  `updateBreak { remainingMs: 0 }` and waiting for the runtime to send
  `FinishBreak` later. The runtime still receives `BreakFinished` to update
  scheduler state; the later runtime `FinishBreak` is idempotently ignored by the
  backend because the helper has already been cleared.
- **`helpers/macos-helper/.../main.swift`** — two `DispatchSourceTimer`
  watchdogs on `DispatchQueue.main`, owned by `BreakOverlayController` and only
  touched on the main thread. They live on the main run loop (which
  `RunLoop.main.run()` services) so they fire even when the protocol thread is
  blocked on a read, and their handlers call `overlay.clear()` directly (no
  `DispatchQueue.main.sync`, no re-entrancy).
  - **Watchdog A (zero-timer, 1s):** armed once on the first `updateBreak` with
    `remainingMs == 0`; not re-armed on the subsequent stream of zero updates
    (which would prevent it ever firing). Disarmed on finish/clear/new-break or a
    non-zero update. It now exists only as secondary defense because the backend
    normally finishes directly before sending a zero update.
  - **Watchdog B (heartbeat, 10s):** armed while an overlay is active, reset on
    every inbound message (`updateBreak` and the 500ms `pollActivity`). Catches
    "RustEyes alive but backend thread wedged in `receive()`, pipe open, no
    data," which Watchdog A would not (no zero update arrives). Does not falsely
    fire on a paused break because polling continues every 500ms.
  - `RUSTEYES_HELPER_WATCHDOG_MS` overrides both timeouts for manual testing.
    A watchdog firing logs to stderr (mirrored by the Rust side).
- **`src/macos_helper.rs` (`HelperSession`)** — line reads moved onto a
  dedicated reader thread that forwards each `Result<String, _>` over a `flume`
  channel; `receive()` uses `recv_timeout(HELPER_READ_TIMEOUT = 5s)`. A timeout
  returns an "unresponsive" error that propagates to `run_actor`, which emits
  `RuntimeEvent::Shutdown` and returns → `drop` → `shutdown_helper_process` →
  kill after the existing 2s wait. Killing the helper closes the pipe and the OS
  removes the tap. The struct is now generic only over the writer
  (`HelperSession<W>`); the reader is owned by the thread. Cursor-based unit
  tests are unaffected (lines flow through the same channel with the default
  timeout).

## Coverage of the failure modes

- Runtime forgets the break → fixed at the source (change 1).
- Helper wedged but Rust alive, no zero update → Watchdog B clears.
- Stuck at `0:00`, healthy helper, finish never sent → backend-owned zero finish
  avoids the zero update in normal operation; Watchdog A remains a last-resort
  helper-local clear if a zero update is ever observed.
- Helper wedged so the Rust read blocks forever → read timeout kills the helper;
  OS removes the tap. This is the only layer that also covers a wedged Swift
  **main** thread (where the watchdogs themselves cannot fire).

## Tests

- `src/runtime/tests.rs::duplicate_break_finished_finishes_overlay_exactly_once`
  — two `BreakFinished` events yield exactly one `FinishBreak`.
- `src/macos_helper.rs::tests::receive_reports_timeout_when_helper_is_silent` —
  a reader that blocks (pipe open, no data) makes `receive()` return the
  "did not respond" timeout error within a short deadline.
- `src/macos_helper.rs::tests::finished_overlay_sample_finishes_helper_without_zero_update`
  — a finishing overlay sample sends `pollActivity` followed directly by
  `finishBreak`; the later runtime `FinishBreak` command is ignored.
- `src/macos_helper.rs::tests::finished_overlay_sample_preserves_lock_request`
  — a lock-after request discovered in the finishing sample is preserved in the
  direct `finishBreak` command and still queues the sync/runtime lock event
  before `BreakFinished`.
- Existing `break_start_failure_skips_pending_break_without_finishing_backend_break`
  still passes (no `FinishBreak` on a failed start).

## Verification

- `nix develop --command cargo test --lib macos_helper` passes (27 tests).
- `make check` passes (fmt-check, clippy `-D warnings`, 277 tests).
- `make macos-helper-build` passes (`swift build`).
- Manual macOS verification pending on a machine with Accessibility/Input
  Monitoring granted:
  - Normal short break: overlay shows, counts to `0:00`, disappears with the
    finish beep, no early watchdog firing (check stderr).
  - Closed-lid/locked break: start a short break, close/lock until it expires,
    unlock, and confirm the overlay clears immediately through backend-owned
    finish instead of sitting at `0:00`.
  - Stuck-at-zero fallback: with `RUSTEYES_HELPER_WATCHDOG_MS` short, force a
    zero update and confirm Watchdog A clears the overlay and restores input.
  - Wedge: `kill -STOP <helper pid>` mid-break and confirm the Rust read timeout
    fires, the helper is killed, and input returns within the deadline + 2s.
  - Paused break: stay active during a break and confirm neither watchdog fires.

## Deadline watchdog (closed-lid lock-after-break hang)

- Report: during a 5-minute long break with locking enabled, the lid was
  closed for ~10 minutes (Power Nap on, "require password after 5 minutes",
  no external display). After opening, the black overlay showed `0:00`/`0:01`
  and the Mac needed a reboot.
- The user's `rusteyes.err.log` (WARN and up only; INFO goes to the out log)
  has no entries for that incident. The only helper failures in it
  (2026-09-16, 2026-10-01) are "helper did not respond within 5000 ms"
  followed by a late `activitySample`. That path worked as designed: the helper
  exited in under 0.2s, which released input. But `RuntimeEvent::Shutdown`
  then quits RustEyes entirely.
- Likely cause: the `macos-locked-break-finish` deferred finish has no time
  bound. Once the deadline passes while `CGSSessionScreenIsLocked` is true,
  Rust stops sending `updateBreak` (the display freezes at its last value) and
  waits for an unlocked sample. Meanwhile it keeps polling every 500ms, so
  Watchdog B never fires, and no zero update is sent, so Watchdog A never arms.
  If the user cannot unlock (the overlay covers the lock screen, or the input
  tap swallows its input), the overlay and tap stay up indefinitely. This
  matches the report but was not reproduced; there is no Mac in the dev
  container.
- Fix: **Watchdog C** in the Swift helper, a `DispatchSourceTimer` scheduled
  with `wallDeadline` at `remainingMs + 15s`. It is armed in `show`, re-armed
  on every `updateBreak` (so replaced breaks move it), and disarmed in
  `clear`. Wall time counts sleep, so a break that ends during closed-lid
  sleep is released within 15s of wake whatever the lock state or Rust's
  behavior. `RUSTEYES_HELPER_WATCHDOG_MS` overrides the grace period too.
  Rust's later deferred `finishBreak` remains harmless: `clear` on an empty
  overlay is a no-op, apart from the finish beep.
- Rust now logs at INFO when a finish is deferred because the session is
  locked, and when the deferred finish completes after unlock.
- Verification: `swiftc -parse` passes on Linux. `make check` passes but does
  not compile the macOS-only Rust module; the INFO logs were compile-checked
  later with a macOS-target clippy run (see `macos-helper-restart`). `make macos-helper-build` and the manual closed-lid test are still
  pending on a Mac.

## Follow-up

- Done in `macos-helper-restart`: a helper timeout no longer makes RustEyes
  exit.
- Manual check for Watchdog C: start a long break with lock-after-break, close
  the lid past the break end for longer than the password delay, then open.
  Input should be released within ~15s, and the helper stderr should log
  `watchdog fired (break overlay outlived its deadline)` if the deferred path
  was hit.

- Consider surfacing watchdog firings as a user-visible notification so a
  recovered stuck overlay is diagnosable without reading stderr.

## Root cause: window teardown is ignored while the display is asleep (2026-12-02)

Everything above treated the symptom. The overlay stuck again on 2026-12-02 and
this time the cause was reproduced.

- Incident (macOS 26.6.2, 5-minute long break, no lock requested, times local):
  overlay shown 13:05:26; lid closed 13:06:46; the countdown's last drawn frame
  was about `0:05`, in a dark wake that ended 13:10:16; at the 13:10:57 dark
  wake the deadline had passed with display off and session locked, Rust
  deferred the finish and the deadline watchdog ran `clear()`; lid opened
  13:12:59, unlocked 13:13:00, Rust sent the deferred `finishBreak` and the
  helper had no windows left to close. The overlay window was still on screen.
  Pointer, right-click and Touch ID lock all worked: the event tap was released
  and nothing was hung. Both processes considered the break over.
- Reproduction with a standalone Swift tool that mimics the overlay window
  (no event tap) and logs `CGWindowListCopyWindowInfo` for its own pid:
  - `orderOut` + `close` + dropping all references, with display asleep and
    session locked (`pmset displaysleepnow`, and separately lid closed with a
    dark wake): the window stayed listed for the pid at layer 1000,
    `onscreen=1`, frozen on its last frame. 2 of 2 runs.
  - Killing the process removed it immediately; nothing orphaned remained.
  - `exit(0)` with display asleep and session locked removed it.
  - Not established: whether display sleep or the lock alone is enough, and
    exit inside a dark wake (two attempts got no dark wake before lid open).
- So the helper cannot trust `clear()` to remove windows. The deferred finish
  (`macos-locked-break-finish`) and all three watchdogs ended in that same
  call.

### Fix

- `src/macos_helper.rs`: `MacOSHelperCore::recycle_requested` is set whenever a
  break overlay ends (`finish_active_break_with_effective_lock` with an active
  break, and `clear_break`). `run_actor` then calls `recycle_helper`: clean
  `shutdown` (kill after 2s), `start_helper`, swap the session. `finishBreak` /
  `clearBreak` are still sent first so the tap is released, the beep plays and
  the lock request runs. A recycle does not count against the restart budget;
  if the new helper fails to start, the error goes to `restart_helper`. A
  recorded failure takes the restart path, which kills the helper anyway.
- Deferred finish removed (`DeferredFinish` and its plumbing). A break that
  reaches its deadline finishes at once whatever the lock state; if the sample
  says the session is locked, the lock request is dropped.
- Swift helper: zero-timer and deadline watchdogs removed. The heartbeat
  watchdog stays as the one guard for "RustEyes alive but silent while input
  is blocked", and now exits the helper instead of calling `clear()`; Rust
  sees the closed pipe, restarts the helper and re-shows a running break.
  `clear()` documents that window removal is best effort.
- Also fixed two macOS-target lint errors that Linux `make check` cannot see
  (unused `WarningColor` import in `macos_helper.rs`, `WarningColor::scaled`
  unused off Linux).

### Verification

- `make check` passes (340 tests).
- macOS-only code, from Linux as in `macos-helper-restart`: un-gated
  `cargo test --lib macos_helper` passes (42 tests);
  `cargo +1.96.0 clippy --target aarch64-apple-darwin --all-targets -- -D warnings`
  is clean; `swiftc -parse` on `main.swift` passes.
- Not yet run on a Mac (`make macos-helper-build` and the real behaviour):
  1. Normal short break: clears at `0:00`, beep is heard (the helper exits
     right after `NSSound.beep()`; if the beep is cut off, move it), the out
     log shows `replaced macOS helper after the break ended`, the next break
     still shows.
  2. Start a short break, `pmset displaysleepnow`, wake after the break has
     ended: no overlay. This failed before the fix.
  3. Lid closed across the deadline, opened minutes later: no overlay.
  4. Lock-after-break still locks; a break ending while locked does not lock
     again.

### Follow-up

- Pre-break warning windows are cleared with the same `orderOut`/`close`.
  They are click-through and now disappear at the next break's recycle, but a
  warning cleared while the display is asleep can stay visible until then.
- Recovery without a reboot on an old build: input still works, so
  `pkill -f rusteyes-macos-helper` removes a stuck overlay.

## If the overlay sticks again

Short record of the 2026-12-02 investigation, for whoever picks this up.

### Facts established

- Break input blocking is the `CGEventTap`; the black window is only a picture.
  Disabling the tap worked in the incident. Only the window removal failed.
- In the stuck state both processes were healthy and considered the break
  over. No hang, no crash report, no helper restart, no missed finish.
- The countdown froze at the last frame drawn before the Mac went back to
  sleep (`0:05`), not at the value when the lid closed. The helper keeps
  drawing during dark wakes (Power Nap on, several dark wakes per 5 minutes).
- The leftover window stays listed for the helper pid in
  `CGWindowListCopyWindowInfo` at layer 1000, `onscreen=1`. It covers the Dock
  and menu bar; the Dock shows only through Mission Control. It survives
  lock and unlock. Killing the helper removes it.
- When the overlay was created, AppKit logged `NSCGS` errors and
  `cannot add handler to 2 from 2 - dropping` (QuartzCore) with a backtrace
  through `_NSCGSTransaction` from the helper's `RunLoop.main.run()`. Not
  shown to be related, but the helper is not a normal `NSApplication` (no
  `NSApp.run()`, window work from GCD blocks), which is the first thing to
  look at if window operations misbehave in an awake state too.
- In the unified log the helper's `UIIntelligenceSupport` XPC session opens
  when a window is shown and is cancelled when AppKit closes it. That gives
  the time of every show and clear without RustEyes logging.

### Ruled out

- Helper or backend wedged (5s read timeout and restart path never triggered).
- Runtime dropping the break, or a sync peer replacing it (peer was connected
  and idle; no `ReplaceActiveBreak`).
- An old build (helper binary contained all three watchdog strings).
- Two RustEyes instances (one launchd job, one helper).
- WindowServer or lock screen hang.

### Not established

- Whether display sleep alone or the lock alone makes `orderOut`/`close` a
  no-op, and whether a retry after wake would work.
- Whether process exit inside a dark wake removes the window (it does with
  display asleep and locked; dark-wake timing could not be forced).
- Whether running the helper as a proper `NSApplication` changes any of this.

### What to check first

1. Is it the same symptom? Pointer moves and typing blind works: leftover
   window. Input dead: the tap is still installed, a different bug.
2. `pgrep -fl rusteyes-macos-helper` and compare the pid's start time with the
   break end. With the fix the helper is replaced at every break end, so a
   helper older than the break end means the recycle did not happen. The out
   log should say `replaced macOS helper after the break ended`.
3. Dump windows at layer >= 1000 with their owner pid (the test tool does
   this). An owner that is not the current helper means the old process did
   not exit, or its window outlived it.
4. `pkill -f rusteyes-macos-helper` to recover; note whether the window goes.

### Data to collect

- `~/Library/Logs/rusteyes.out.log` (INFO) and `rusteyes.err.log` (WARN and
  helper stderr). Timestamps are UTC. The job is the launchd agent
  `org.nix-community.home.rusteyes` with `RUST_LOG=info`.
- `pmset -g log | grep -E "DarkWake|Wake from|Entering Sleep|Display is turned"`
  for the period.
- `log show --info --predicate 'process == "rusteyes-macos-helper" OR process == "loginwindow"'`
  for the period. Unified log and both RustEyes logs survive a reboot.
- `build-notes/overlay-ghost-window-test.md` is the prompt for the standalone
  reproduction tool (close vs exit, logs the window list). Reproduction that
  worked every time: run it in `close` mode, `pmset displaysleepnow` at once,
  wake after the deadline.

### Next options if the recycle is not enough

- Take the overlay and tap down when the system is about to sleep or the
  session locks, and show it again on wake if the break is still running, so
  no window operation ever happens with the display off.
- Give the overlay its own short-lived process per break, separate from the
  long-lived activity helper.
- Run the helper as a real `NSApplication`.
