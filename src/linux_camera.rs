//! Linux camera-in-use detection, used to tell when the user is in a call.
//!
//! A camera counts as in use while any process holds a `/dev/videoN` device
//! open. Processes are found by scanning `/proc/<pid>/fd`, which only lists
//! the descriptors of processes this user may inspect; call apps run as the
//! desktop user, so that is enough.

use std::fs;
use std::path::Path;
use std::time::{Duration, Instant};

const PROC_ROOT: &str = "/proc";
const VIDEO_DEVICE_PREFIX: &str = "/dev/video";
/// Scanning every process's descriptors costs more than an activity sample,
/// and a call starting a few seconds late does not matter.
const CAMERA_POLL_INTERVAL: Duration = Duration::from_secs(5);

#[derive(Debug, Default)]
pub(crate) struct CameraProbe {
    last_checked_at: Option<Instant>,
}

impl CameraProbe {
    /// Returns the camera state when a check is due, or `None` when the last
    /// check is still recent.
    pub(crate) fn poll(&mut self, now: Instant) -> Option<bool> {
        if self.last_checked_at.is_some_and(|checked_at| {
            now.saturating_duration_since(checked_at) < CAMERA_POLL_INTERVAL
        }) {
            return None;
        }

        self.last_checked_at = Some(now);
        Some(video_device_open_under(Path::new(PROC_ROOT)))
    }
}

fn video_device_open_under(proc_root: &Path) -> bool {
    let Ok(entries) = fs::read_dir(proc_root) else {
        return false;
    };

    entries.flatten().any(|entry| {
        let name = entry.file_name();
        let is_pid = name
            .to_str()
            .is_some_and(|name| !name.is_empty() && name.bytes().all(|byte| byte.is_ascii_digit()));

        is_pid && process_has_video_device_open(&entry.path().join("fd"))
    })
}

fn process_has_video_device_open(fd_dir: &Path) -> bool {
    let Ok(fds) = fs::read_dir(fd_dir) else {
        return false;
    };

    fds.flatten()
        .any(|fd| fs::read_link(fd.path()).is_ok_and(|target| is_video_device(&target)))
}

fn is_video_device(path: &Path) -> bool {
    path.to_str()
        .and_then(|path| path.strip_prefix(VIDEO_DEVICE_PREFIX))
        .is_some_and(|number| {
            !number.is_empty() && number.bytes().all(|byte| byte.is_ascii_digit())
        })
}

#[cfg(test)]
mod tests;
