//! The guest as a host the package is installed on. The blackbox runner put the package's files
//! onto the guest's root (its data, not its maintainer scripts, and with set-uid bits dropped:
//! buildrules' `rules/blackbox/deb.zig`); [`install`] does what dpkg and the package's postinst
//! do beyond that, and what a host's own setup gives the unit, so the package's
//! `js-agent-crun.service` starts as on a farm host: in `jobscheduler.slice`, with the package's
//! slice drop-in, as root, running jobs with crun as its job user. Everything else here reads
//! the guest: a unit's properties and journal, a cgroup's files.
//!
//! The driver is the guest's root user (the guest's agent runs the test's command as root), and
//! the guest is the test's alone: a VM booted for this run and destroyed after it.

use std::collections::BTreeMap;
use std::fs;
use std::os::unix::fs::PermissionsExt as _;
use std::path::Path;
use std::process::Command;

use nix::mount::{MsFlags, mount};

/// The package's unit that runs jobs with crun.
pub const UNIT: &str = "js-agent-crun.service";

/// The flags file the unit's command line names (`--flags-file`).
pub const FLAGS: &str = "/etc/js-agent/flags";

/// The scratch directory the unit requires to be a mount point (`ConditionPathIsMountPoint=`); a
/// farm host mounts a disk of its own there.
const SCRATCH: &str = "/var/lib/js-agent/scratch";

/// The agent's state root (`--state-root` of the unit's command line). A farm host has it on its
/// root disk and its scratch root on a disk of its own, and the agent refuses a state root on the
/// file system of its scratch root or of a `--mount-root`; the guest has one disk, so the state
/// root is given a tmpfs of its own, mounted with [`STATE_FS`].
const STATE: &str = "/var/lib/js-agent/state";

/// The options of the tmpfs mounted at [`STATE`]: the mode the package's tmpfiles.d file gives the
/// directory, and room for its small files (the taint marker, the hold and hand-over files, the
/// egress store).
const STATE_FS: &str = "size=16m,mode=0700";

/// The package's job user.
const JOB_USER: &str = "jsjob";

/// The range the postinst gives the job user in `/etc/subuid` and `/etc/subgid` on a host that has
/// none: the first block of 65536 ids from 200000 (`packaging/js-agent/deb/postinst`).
const SUBIDS: &str = "jsjob:200000:65536";

/// The programs that map a job's ids, from the `uidmap` package the test puts beside the agent's:
/// set-uid root as that package ships them.
const ID_TOOLS: [&str; 2] = ["/usr/bin/newuidmap", "/usr/bin/newgidmap"];

/// Runs `program` with `args` and gives its standard output.
///
/// # Errors
///
/// A line naming the command, its status and its standard error, when it cannot be run or ends
/// with any status but 0.
pub fn run(program: &str, args: &[&str]) -> Result<String, String> {
    let shown = format!("{program} {}", args.join(" "));
    let out = Command::new(program)
        .args(args)
        .output()
        .map_err(|e| format!("{shown}: {e}"))?;
    if !out.status.success() {
        return Err(format!(
            "{shown}: {}: {}",
            out.status,
            String::from_utf8_lossy(&out.stderr).trim()
        ));
    }
    Ok(String::from_utf8_lossy(&out.stdout).into_owned())
}

/// Installs the package the runner put onto `root` as a host has it: checks the driver is the
/// guest's root user on the guest's own root (the units name absolute paths), in a VM that never
/// had the package's flags file; gives the id tools
/// back their set-uid bit; makes the job user with the package's sysusers.d file and gives it the
/// postinst's subordinate ids; makes the package's directories with its tmpfiles.d file; mounts a
/// tmpfs of its own at the state root, which a farm host keeps off its scratch disk; and binds the
/// scratch directory onto itself, so it is the mount point the unit requires.
///
/// # Errors
///
/// A line naming the step that failed.
pub fn install(root: &Path) -> Result<(), String> {
    if !nix::unistd::geteuid().is_root() {
        return Err(
            "the driver is not the guest's root user: it installs the package as dpkg does"
                .to_owned(),
        );
    }
    if root != Path::new("/") {
        return Err(format!(
            "the packages were put onto {}, not the guest's own root: the package's units name absolute paths",
            root.display()
        ));
    }
    // The drivers bind over /proc/meminfo, write /etc and start units: only on the guest booked for
    // the run, a VM, where the package was never installed before.
    run("systemd-detect-virt", &["--vm"]).map_err(|why| {
        format!("{why}: the driver runs only as the root of the VM guest its test books")
    })?;
    if Path::new(FLAGS).exists() {
        return Err(format!(
            "{FLAGS} is there already: the driver installs the package on a guest that never had it, not on a host"
        ));
    }
    for tool in ID_TOOLS {
        fs::set_permissions(tool, fs::Permissions::from_mode(0o4755))
            .map_err(|e| format!("chmod 4755 {tool}: {e}"))?;
    }
    run("systemd-sysusers", &["/usr/lib/sysusers.d/js-agent.conf"])?;
    for file in ["/etc/subuid", "/etc/subgid"] {
        let text = fs::read_to_string(file).unwrap_or_default();
        if !text
            .lines()
            .any(|line| line.starts_with(&format!("{JOB_USER}:")))
        {
            let sep = if text.is_empty() || text.ends_with('\n') {
                ""
            } else {
                "\n"
            };
            fs::write(file, format!("{text}{sep}{SUBIDS}\n"))
                .map_err(|e| format!("write {file}: {e}"))?;
        }
    }
    run(
        "systemd-tmpfiles",
        &["--create", "/usr/lib/tmpfiles.d/js-agent-crun.conf"],
    )?;
    mount(
        Some("tmpfs"),
        STATE,
        Some("tmpfs"),
        MsFlags::MS_NOSUID | MsFlags::MS_NODEV | MsFlags::MS_NOEXEC,
        Some(STATE_FS),
    )
    .map_err(|e| format!("mount a tmpfs at {STATE}: {e}"))?;
    bind(Path::new(SCRATCH), Path::new(SCRATCH))
}

/// Binds `source` (a file or a directory) over `target`.
///
/// # Errors
///
/// A line naming both, when the kernel refuses.
pub fn bind(source: &Path, target: &Path) -> Result<(), String> {
    mount(
        Some(source),
        target,
        None::<&str>,
        MsFlags::MS_BIND,
        None::<&str>,
    )
    .map_err(|e| format!("bind {} over {}: {e}", source.display(), target.display()))
}

/// Writes the agent's flags file (one flag a line, as a farm host's) and starts the package's
/// unit through the guest's systemd.
///
/// # Errors
///
/// A line naming the step that failed.
pub fn start_agent(flags: &[String]) -> Result<(), String> {
    let mut text = flags.join("\n");
    text.push('\n');
    fs::write(FLAGS, text).map_err(|e| format!("write {FLAGS}: {e}"))?;
    fs::set_permissions(FLAGS, fs::Permissions::from_mode(0o600))
        .map_err(|e| format!("chmod {FLAGS}: {e}"))?;
    run("systemctl", &["daemon-reload"])?;
    run("systemctl", &["start", UNIT]).map(|_| ())
}

/// The properties `names` of `unit`, as `systemctl show` gives them.
///
/// # Errors
///
/// A line, when systemctl fails.
pub fn show(unit: &str, names: &[&str]) -> Result<BTreeMap<String, String>, String> {
    let list = names.join(",");
    let out = run("systemctl", &["show", "--property", &list, unit])?;
    Ok(out
        .lines()
        .filter_map(|line| line.split_once('='))
        .map(|(k, v)| (k.to_owned(), v.to_owned()))
        .collect())
}

/// The last lines `unit` logged, for a failure's message.
pub fn journal(unit: &str) -> String {
    run(
        "journalctl",
        &[
            "--unit",
            unit,
            "--no-pager",
            "--lines",
            "200",
            "--output",
            "cat",
        ],
    )
    .unwrap_or_else(|why| why)
}

/// The file `name` of the cgroup `group` (a path below `/sys/fs/cgroup`, as `/x.slice`).
///
/// # Errors
///
/// A line naming the file, when it cannot be read.
pub fn cgroup_file(group: &str, name: &str) -> Result<String, String> {
    let at = format!("/sys/fs/cgroup{group}/{name}");
    fs::read_to_string(&at).map_err(|e| format!("read {at}: {e}"))
}
