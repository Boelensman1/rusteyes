use super::{CAMERA_POLL_INTERVAL, CameraProbe, is_video_device, video_device_open_under};
use std::error::Error;
use std::fs;
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

struct FakeProc {
    root: PathBuf,
}

impl FakeProc {
    fn new(name: &str) -> Result<Self, Box<dyn Error>> {
        static NEXT_ID: AtomicUsize = AtomicUsize::new(0);
        let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
        let root = std::env::temp_dir().join(format!(
            "rusteyes-camera-{name}-{}-{id}",
            std::process::id()
        ));
        fs::create_dir_all(&root)?;
        Ok(Self { root })
    }

    fn add_fd(&self, pid: &str, fd: &str, target: &str) -> Result<(), Box<dyn Error>> {
        let fd_dir = self.root.join(pid).join("fd");
        fs::create_dir_all(&fd_dir)?;
        symlink(target, fd_dir.join(fd))?;
        Ok(())
    }

    fn path(&self) -> &Path {
        &self.root
    }
}

impl Drop for FakeProc {
    fn drop(&mut self) {
        _ = fs::remove_dir_all(&self.root);
    }
}

#[test]
fn recognizes_only_numbered_video_devices() {
    assert!(is_video_device(Path::new("/dev/video0")));
    assert!(is_video_device(Path::new("/dev/video12")));
    assert!(!is_video_device(Path::new("/dev/video")));
    assert!(!is_video_device(Path::new("/dev/video0-old")));
    assert!(!is_video_device(Path::new("/dev/null")));
    assert!(!is_video_device(Path::new("socket:[1234]")));
}

#[test]
fn finds_a_process_holding_a_video_device() -> Result<(), Box<dyn Error>> {
    let proc = FakeProc::new("open")?;
    proc.add_fd("100", "0", "/dev/null")?;
    proc.add_fd("200", "0", "socket:[1]")?;
    proc.add_fd("200", "7", "/dev/video0")?;

    assert!(video_device_open_under(proc.path()));
    Ok(())
}

#[test]
fn reports_no_camera_without_video_descriptors() -> Result<(), Box<dyn Error>> {
    let proc = FakeProc::new("closed")?;
    proc.add_fd("100", "0", "/dev/null")?;
    proc.add_fd("100", "1", "/dev/dri/card0")?;

    assert!(!video_device_open_under(proc.path()));
    Ok(())
}

#[test]
fn ignores_non_process_entries() -> Result<(), Box<dyn Error>> {
    let proc = FakeProc::new("self")?;
    proc.add_fd("self", "3", "/dev/video0")?;

    assert!(!video_device_open_under(proc.path()));
    Ok(())
}

#[test]
fn missing_proc_root_reports_no_camera() {
    assert!(!video_device_open_under(Path::new(
        "/nonexistent/rusteyes-camera-proc"
    )));
}

#[test]
fn probe_checks_at_most_once_per_interval() {
    let mut probe = CameraProbe::default();
    let start = Instant::now();

    assert!(probe.poll(start).is_some());
    assert!(probe.poll(start + Duration::from_secs(1)).is_none());
    assert!(
        probe
            .poll(start + CAMERA_POLL_INTERVAL.saturating_sub(Duration::from_millis(1)))
            .is_none()
    );
    assert!(probe.poll(start + CAMERA_POLL_INTERVAL).is_some());
}
