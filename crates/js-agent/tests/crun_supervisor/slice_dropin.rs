//! The js-agent package's drop-in for `jobscheduler.slice`, applied by real systemd: the packaged
//! file, byte for byte, is installed as the drop-in of a slice of this test's own (so the runner's
//! own slices are left alone) in place of an older package's, a process is started in that slice,
//! and what systemd puts on the slice's cgroup is read back from systemd and from the kernel,
//! before and after the postinst's clear of the slice's limit. Needs root and systemd; the
//! crun-runtime workflow runs it.

use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

/// The drop-in the package installs at `/usr/lib/systemd/system/jobscheduler.slice.d/`.
const PACKAGED_DROPIN: &str = "../../packaging/js-agent/deb/jobscheduler-slice.conf";
const UNIT_DIR: &str = "/run/systemd/system";
/// Where `systemctl set-property --runtime` writes its drop-ins.
const CONTROL_DIR: &str = "/run/systemd/system.control";
/// The slice drop-in of the packages before this one: a limit of 85% of the host's memory on the
/// jobs together, at which the kernel ended a job.
const OLD_DROPIN: &str = "[Slice]\nMemoryMax=85%\nMemoryMin=512M\n";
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

/// Stops the probe and the slice, removes the drop-ins and reloads systemd.
struct Slice {
    names: Vec<String>,
    dropins: Vec<PathBuf>,
}

impl Drop for Slice {
    fn drop(&mut self) {
        for name in &self.names {
            let _ = Command::new("systemctl").args(["stop", name]).status();
            let _ = Command::new("systemctl")
                .args(["reset-failed", name])
                .status();
        }
        for dir in &self.dropins {
            let _ = fs::remove_dir_all(dir);
        }
        let _ = Command::new("systemctl").arg("daemon-reload").status();
    }
}

/// What systemd and the kernel say of `slice`'s memory: `MemoryMax` and `MemoryMin` as
/// `systemctl show` gives them, and the cgroup's `memory.max` and `memory.min`.
fn memory_of(slice: &str, cgroup: &str) -> [String; 4] {
    let shown = |key: &str| {
        output(
            "systemctl",
            &["show", &format!("--property={key}"), "--value", slice],
        )
    };
    let dir = Path::new(MOUNT).join(cgroup.trim_start_matches('/'));
    let kernel = |file: &str| {
        fs::read_to_string(dir.join(file))
            .unwrap_or_else(|e| panic!("read {}: {e}", dir.join(file).display()))
            .trim()
            .to_owned()
    };
    [
        shown("MemoryMax"),
        shown("MemoryMin"),
        kernel("memory.max"),
        kernel("memory.min"),
    ]
}

/// Proves, in real systemd, that the packaged drop-in keeps the slice's floor and sets it no
/// limit, on a slice that ran under an older package's limit: with that older drop-in in the
/// slice's `.d` directory and a process started in the slice, its `memory.max` is the 85% of the
/// host; then, with the packaged file in its place and the postinst's two calls made
/// (`systemctl daemon-reload`, then `systemctl set-property --runtime <slice> MemoryMax=infinity`),
/// systemd's `MemoryMax` is `infinity` and the cgroup's `memory.max` reads `max`, while
/// `MemoryMin` and `memory.min` are the drop-in's bytes, the process still running in the slice.
/// Catches a drop-in systemd does not read or rejects (the floor is then 0), a setting systemd
/// reads as another number than the package's tests take it to mean, and an upgrade that leaves
/// the running slice's limit in place.
#[test]
#[ignore = "real systemd slice, as root: run by the crun-runtime workflow"]
fn the_packaged_slice_dropin_keeps_the_floor_and_the_upgrade_clears_the_limit() {
    let pid = std::process::id();
    // A dash in a slice's name nests it under another slice: this name has none.
    let slice = format!("jsslicecapprobe{pid}.slice");
    let probe = format!("js-slice-cap-probe-{pid}.service");
    let dropins = Path::new(UNIT_DIR).join(format!("{slice}.d"));
    let _slice = Slice {
        names: vec![probe.clone(), slice.clone()],
        dropins: vec![
            dropins.clone(),
            Path::new(CONTROL_DIR).join(format!("{slice}.d")),
        ],
    };

    fs::create_dir_all(&dropins).expect("make the slice's drop-in directory");
    let installed = dropins.join("10-js-agent.conf");
    fs::write(&installed, OLD_DROPIN).expect("install the older drop-in");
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
    let in_slice = || {
        output(
            "systemctl",
            &["show", "--property=ControlGroup", "--value", &probe],
        )
    };
    assert_eq!(
        in_slice(),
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
    let pages = total_kib * 1024 / page;
    let old_max = bytes("85%", pages, page).to_string();
    let min = bytes(&value(&packaged_dropin(), "MemoryMin"), pages, page).to_string();
    assert_eq!(
        memory_of(&slice, &cgroup),
        [old_max.clone(), min.clone(), old_max, min.clone()],
        "the slice under the older drop-in"
    );

    fs::write(&installed, packaged_dropin()).expect("install the packaged drop-in");
    output("systemctl", &["daemon-reload"]);
    output(
        "systemctl",
        &[
            "set-property",
            "--runtime",
            &slice,
            "MemoryMax=infinity",
        ],
    );
    assert_eq!(
        memory_of(&slice, &cgroup),
        ["infinity".to_owned(), min.clone(), "max".to_owned(), min],
        "the slice after the upgrade"
    );
    assert_eq!(in_slice(), format!("/{slice}/{probe}"), "the process left the slice");
}

/// The packaged drop-in's text.
fn packaged_dropin() -> String {
    fs::read_to_string(Path::new(env!("CARGO_MANIFEST_DIR")).join(PACKAGED_DROPIN))
        .expect("read the packaged drop-in")
}
