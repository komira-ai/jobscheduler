//! The js-agent package's drop-in for `jobscheduler.slice`, applied by real systemd: the packaged
//! file, byte for byte, is installed as the drop-in of a slice of this test's own (so the runner's
//! own slices are left alone), a process is started in that slice, and the limits systemd puts on
//! the slice's cgroup are read back from systemd and from the kernel. Needs root and systemd; the
//! crun-runtime workflow runs it.

use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

/// The drop-in the package installs at `/usr/lib/systemd/system/jobscheduler.slice.d/`.
const PACKAGED_DROPIN: &str = "../../packaging/js-agent/deb/jobscheduler-slice.conf";
const UNIT_DIR: &str = "/run/systemd/system";
const MOUNT: &str = "/sys/fs/cgroup";

/// What `program args` printed, failing the test, with what it said, when it fails.
fn output(program: &str, args: &[&str]) -> String {
    let out = Command::new(program)
        .args(args)
        .output()
        .unwrap_or_else(|e| panic!("run {program}: {e}"));
    assert!(
        out.status.success(),
        "{program} {args:?}: {}: {}",
        out.status,
        String::from_utf8_lossy(&out.stderr)
    );
    String::from_utf8_lossy(&out.stdout).trim().to_owned()
}

/// The value of the one `key=` line of `text`.
fn value(text: &str, key: &str) -> String {
    let found: Vec<&str> = text
        .lines()
        .filter_map(|line| line.strip_prefix(&format!("{key}=")))
        .collect();
    assert_eq!(found.len(), 1, "{key}: {found:?}");
    found[0].trim().to_owned()
}

/// The bytes systemd makes of a memory setting: a percentage is that share of the host's pages
/// (`physical_memory_scale`: whole pages, rounded down), a size is its number with a `K`, `M`,
/// `G` or `T` suffix of 1024s.
fn bytes(setting: &str, pages: u64, page: u64) -> u64 {
    if let Some(percent) = setting.strip_suffix('%') {
        let percent: u64 = percent.parse().unwrap_or_else(|e| panic!("{setting}: {e}"));
        return pages * percent / 100 * page;
    }
    let (digits, shift) = match setting.as_bytes().last() {
        Some(b'K') => (&setting[..setting.len() - 1], 10),
        Some(b'M') => (&setting[..setting.len() - 1], 20),
        Some(b'G') => (&setting[..setting.len() - 1], 30),
        Some(b'T') => (&setting[..setting.len() - 1], 40),
        _ => (setting, 0),
    };
    let n: u64 = digits.parse().unwrap_or_else(|e| panic!("{setting}: {e}"));
    n << shift
}

/// Stops the probe and the slice, removes the drop-in and reloads systemd.
struct Slice {
    names: Vec<String>,
    dropins: PathBuf,
}

impl Drop for Slice {
    fn drop(&mut self) {
        for name in &self.names {
            let _ = Command::new("systemctl").args(["stop", name]).status();
            let _ = Command::new("systemctl")
                .args(["reset-failed", name])
                .status();
        }
        let _ = fs::remove_dir_all(&self.dropins);
        let _ = Command::new("systemctl").arg("daemon-reload").status();
    }
}

/// Proves, in real systemd, that the packaged drop-in caps the slice it is installed for: with
/// the file in the slice's `.d` directory and a process started in the slice, systemd's
/// `MemoryMax` and `MemoryMin` of the slice, and the `memory.max` and `memory.min` of its cgroup,
/// are the bytes the drop-in's settings make on this host (its `MemoryMax=` percentage of the
/// host's pages), and that limit is below the host's memory. Catches a drop-in systemd does not
/// read or rejects (the slice then has no limit, `infinity` and `max`), a setting systemd reads
/// as another number than the package's tests take it to mean, and a process started in the
/// slice that is not under the slice's cgroup.
#[test]
#[ignore = "real systemd slice, as root: run by the crun-runtime workflow"]
fn the_packaged_slice_dropin_caps_the_slice_it_is_installed_for() {
    let pid = std::process::id();
    // A dash in a slice's name nests it under another slice: this name has none.
    let slice = format!("jsslicecapprobe{pid}.slice");
    let probe = format!("js-slice-cap-probe-{pid}.service");
    let dropins = Path::new(UNIT_DIR).join(format!("{slice}.d"));
    let _slice = Slice {
        names: vec![probe.clone(), slice.clone()],
        dropins: dropins.clone(),
    };

    let packaged = fs::read_to_string(Path::new(env!("CARGO_MANIFEST_DIR")).join(PACKAGED_DROPIN))
        .expect("read the packaged drop-in");
    fs::create_dir_all(&dropins).expect("make the slice's drop-in directory");
    fs::write(dropins.join("10-js-agent.conf"), &packaged).expect("install the drop-in");
    output("systemctl", &["daemon-reload"]);

    // A process in the slice, holding it until the guard stops it.
    output(
        "systemd-run",
        &[
            "--quiet",
            &format!("--unit={probe}"),
            &format!("--slice={slice}"),
            "--property=Type=exec",
            "/usr/bin/tail",
            "-f",
            "/dev/null",
        ],
    );
    let cgroup = output(
        "systemctl",
        &["show", "--property=ControlGroup", "--value", &slice],
    );
    assert_eq!(cgroup, format!("/{slice}"), "the slice's cgroup");
    let probe_cgroup = output(
        "systemctl",
        &["show", "--property=ControlGroup", "--value", &probe],
    );
    assert_eq!(
        probe_cgroup,
        format!("/{slice}/{probe}"),
        "the process is not in the slice"
    );

    let meminfo = fs::read_to_string("/proc/meminfo").expect("read /proc/meminfo");
    let total_kib: u64 = meminfo
        .lines()
        .find_map(|line| line.strip_prefix("MemTotal:"))
        .and_then(|rest| rest.trim().strip_suffix("kB"))
        .and_then(|kib| kib.trim().parse().ok())
        .expect("MemTotal in /proc/meminfo");
    let page: u64 = output("getconf", &["PAGESIZE"])
        .parse()
        .expect("a page size");
    let total = total_kib * 1024;
    let pages = total / page;

    let dir = Path::new(MOUNT).join(cgroup.trim_start_matches('/'));
    for (key, file) in [("MemoryMax", "memory.max"), ("MemoryMin", "memory.min")] {
        let want = bytes(&value(&packaged, key), pages, page);
        let shown = output(
            "systemctl",
            &["show", &format!("--property={key}"), "--value", &slice],
        );
        assert_eq!(shown, want.to_string(), "systemd's {key} of the slice");
        let kernel = fs::read_to_string(dir.join(file))
            .unwrap_or_else(|e| panic!("read {}: {e}", dir.join(file).display()));
        assert_eq!(kernel.trim(), want.to_string(), "the slice's {file}");
    }
    let max = bytes(&value(&packaged, "MemoryMax"), pages, page);
    assert!(
        max < total,
        "the packaged MemoryMax= {max} does not limit a host of {total} bytes"
    );
}
