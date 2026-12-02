# RustEyes ghost-window test (prompt for the local Claude on the Mac)

## Background

RustEyes shows a full-screen black break overlay through a small Swift helper.
On 2026-12-02 the helper closed that overlay window (`orderOut` + `close`, then
dropped its references) at 13:10:57 while the lid was shut, the display was off and
the session was locked (a dark wake). After the lid was opened the window was still
on screen, frozen on its last frame, and nothing owned it any more.

This test checks whether closing a window in that state leaves it behind in the
window server, and whether exiting the process removes it. It installs no event
tap, so keyboard and mouse keep working throughout.

## What to build

Write `~/rusteyes-ghost-test.swift` and compile it with
`swiftc -O ~/rusteyes-ghost-test.swift -o ~/rusteyes-ghost-test`.

Usage: `~/rusteyes-ghost-test <close|exit> <seconds-until-teardown>`

Behaviour, matching the real helper as closely as possible:

- `NSApplication.shared`, `setActivationPolicy(.accessory)`, `finishLaunching()`.
  Do NOT call `NSApplication.run()`. The main thread runs `RunLoop.main.run()`.
- All window work happens inside `DispatchQueue.main` blocks or main-queue
  `DispatchSourceTimer` handlers.
- One window per `NSScreen.screens` entry:
  - `NSWindow(contentRect: NSRect(origin: .zero, size: screen.frame.size),
    styleMask: .borderless, backing: .buffered, defer: false, screen: screen)`,
    then `setFrame(screen.frame, display: false)`
  - `backgroundColor = .black`, `isOpaque = true`, `hasShadow = false`,
    `ignoresMouseEvents = false`, `isReleasedWhenClosed = false`
  - `level = .screenSaver`
  - `collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]`
  - content view: an `NSView` subclass whose `draw(_:)` fills black and draws
    white text `GHOST TEST <mode>` plus the remaining seconds
  - `orderFrontRegardless()`
- A main-queue timer every 500 ms sets `needsDisplay = true` on the views with the
  new remaining time.
- Teardown at the wall-clock deadline, using
  `DispatchSource.makeTimerSource(queue: .main)` with
  `schedule(wallDeadline: .now() + seconds)`:
  - mode `close`: for each window `orderOut(nil)` then `close()`, then empty the
    array that holds them so no reference remains. Keep the process running.
  - mode `exit`: call `exit(0)`.
- Logging to `~/rusteyes-ghost-test.log` (append, flush each line), every 2 s on a
  wall-clock timer, and additionally right before and right after teardown:
  - ISO timestamp with milliseconds, mode, phase (`running`, `pre-teardown`,
    `post-teardown`)
  - `CGDisplayIsAsleep(CGMainDisplayID())`
  - `CGSSessionScreenIsLocked` from `CGSessionCopyCurrentDictionary()`
  - `NSScreen.screens.count`
  - every entry of `CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID)`
    whose `kCGWindowOwnerPID` is this process: `kCGWindowNumber`,
    `kCGWindowLayer`, `kCGWindowIsOnscreen`, `kCGWindowAlpha`, `kCGWindowBounds`
- In `close` mode keep logging for 5 more minutes after teardown, then exit.
  In any mode exit unconditionally 10 minutes after start.
- Start each run with a log line `=== run <mode> <seconds> pid <pid> ===`.

## Runs

Do them in this order. Tell me exactly when to do each physical step, and write
down what I report seeing. Before each run note the current time.

1. `close 30`. Immediately run `pmset displaysleepnow`. I wait 60 seconds, then
   wake the display with the trackpad (and unlock if asked).
2. `close 150`. I close the lid immediately and open it again after 4 minutes.
3. `exit 150`. Same as run 2.

After each run ask me:

- Is a black "GHOST TEST" window still visible? What number does it show?
- Does the Dock or menu bar appear on top of it?

If a window is still visible: first save the output of the window listing for the
test's pid (the log already has it), then `kill` the test process and ask me
whether the window disappeared.

## What to hand back

Write `~/rusteyes-ghost-result.txt` containing, per run: the start time, the
relevant part of `~/rusteyes-ghost-test.log`, my answers, and whether killing the
process removed a leftover window. At the end add the output of

    pmset -g log | grep -E "DarkWake|Wake from|Entering Sleep|Display is turned"

limited to the test period, plus `sw_vers`. Print the path of the finished file.
