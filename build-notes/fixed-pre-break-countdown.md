# fixed-pre-break-countdown

## Goal

- Once the pre-break warning (center card and edge glow) is shown, the break
  always starts when its countdown reaches zero, even if the user stops being
  active right away.

## Decisions

- The countdown is "running" while the runtime holds `pre_break_notice` state
  (`DaemonRuntime::pre_break_countdown_running`). Anything that clears the
  notice (break start, disable, manual break, synced break, peer
  `SchedulerReset`) also ends the countdown.
- While it runs, the scheduler advances on local `WallClockElapsed` ticks
  instead of active time. Local and synced `ActiveTimeElapsed` events still
  reset idle tracking and are still broadcast to peers, but do not advance the
  scheduler, so a wall-clock tick plus an active sample in the same poll do not
  double-count.
- Local `IdleTimeElapsed` is ignored during the countdown, so neither
  `reset_after_idle` nor `reset_count_after_idle` can cancel it. Idle counters
  resume from where they were once the countdown ends.
- A break started by a countdown wall-clock tick is broadcast like any other
  locally started scheduled break.
- No backend or sync protocol changes: activity pollers already emit a
  fixed-size `WallClockElapsed(poll_interval)` per sample. A sleep gap shows up
  as unobserved idle time, which the countdown ignores, so sleep pauses the
  countdown rather than skipping it. After waking, the remaining seconds run
  out and the break starts.
- Peers with different lead times can be out of step: a peer that is not yet
  counting down still advances on active time. Whichever peer starts the break
  first broadcasts it and the others join.

## Tests

- Pre-break runtime tests now feed `WallClockElapsed` after the warning is
  shown. `pre_break_countdown_runs_on_wall_clock_and_ignores_idle_and_activity`
  replaces the old "idle reset clears the pre-break notification" test.
- `wall_clock_ticks_before_the_countdown_do_not_advance_breaks` checks that
  wall-clock time only counts once the countdown has started.
- The idle-reset test config helpers turn off pre-break notices so those tests
  keep exercising plain active-time accounting.

## Commands

- `make test` (335 tests)
- `make check`

## Follow-up

- Manual desktop check (macOS and X11): let the card appear, stop touching
  input, and confirm the break starts when the card reaches 0:00.
