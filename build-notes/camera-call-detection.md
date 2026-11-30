# camera-call-detection

## Goal

- No breaks while the user is in a call. A camera in use is the call signal.

## Decisions

- Pause, don't skip: while a camera is in use the scheduler stops counting
  active time and no scheduled break comes due (`BreakScheduler::set_paused`).
  Partial active time is kept, so the countdown resumes where it left off.
  This matches how other break tools pause for do-not-disturb. The
  alternative (keep counting and fire the overdue break right after the call)
  was rejected as too abrupt.
- A break already on screen is left to finish: input is blocked during a
  break, so a call can't really start mid-break, and cutting a break short
  would be an easy way around it.
- Manual breaks still start during a call.
- Backends report the camera state; `ActivityPoller::observe_camera` queues
  `RuntimeEvent::CameraInUse(bool)` only when it changes, starting from
  "off", so normal sampling produces no extra events.
- Runtime, during a call:
  - status line shows `StatusDisplay::InCall` ("In a call, breaks paused");
  - the pre-break notice is cleared, and shown again after the call if the
    break is still within the notice window;
  - local active time is not broadcast, so idle peers don't count call time
    and start a break elsewhere;
  - inbound synced break starts (and active breaks in scheduler state) are
    not shown, but their scheduler position is merged so this machine does
    not repeat that break after the call.
  - The in-call state is local and not synced.
- Linux (`src/linux_camera.rs`): a camera is in use when any process holds
  `/dev/videoN` open, found by scanning `/proc/<pid>/fd` symlinks. Only
  processes this user may inspect are visible, which covers desktop call
  apps (including Flatpak). Scans run at most every 5 seconds, from the X11
  activity sample. No new dependency.
- macOS: the Swift helper reads CoreMediaIO
  `kCMIODevicePropertyDeviceIsRunningSomewhere` for every device and sends
  `cameraInUse` in each `activitySample`. This needs no camera (TCC)
  permission. Helper protocol bumped 12 → 13; the Rust side defaults the
  field to `false` when missing.

## Caveats

- Anything that holds a camera open counts as a call: OBS virtual camera
  (`v4l2loopback`), a camera preview app, a browser tab with camera access.
- On Linux, PipeWire may be the process holding `/dev/videoN` (for example
  with libcamera-based cameras), which still counts. Not checked on real
  hardware: whether PipeWire/WirePlumber ever keeps a device open while
  idle, which would read as a permanent call.

## Open follow-up

- Verify on a Linux desktop with a real webcam (Firefox/Chrome/Zoom) and on
  macOS (FaceTime, Zoom, browser), including that the helper builds with the
  Nix and SwiftPM toolchains (`kCMIOObjectPropertyElementMain` needs the
  macOS 12+ SDK).

## Commands

- `make check` passes (334 tests). The macOS Rust and Swift code was not
  compiled here.
