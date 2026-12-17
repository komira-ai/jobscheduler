//! `--supervisor-memory-min` where it lands: the `memory.min` of the agent's leaf cgroup
//! (`<unit>/supervisor`), written when the crun runtime sets the agent's cgroups up, on a tree
//! of files that stands for a cgroup version 2 mount; and the lines the agent says of it at
//! start. Its parsing and its refusals are `supervisor_memory_min`'s. Also the jobs' zswap
//! writeback, which the same set-up turns off in `<unit>/actions`, and the warning of a kernel
//! that has no such setting.

use std::fs;
use std::path::{Path, PathBuf};
use std::time::Duration;

use js_agent::cli_runtime::Settings;
use js_agent::crun::{CgroupSource, Seams};
use js_agent::{Backend, Machine as _, Platform, RuntimeBuild, System};

use super::crun_e2e::{NODE_IN_USE, Rig, crun_flags, crun_settings, node, seams};
use super::crun_machine::CrunMachine;
use crate::server::POOL_RUNS_QUICK_TOML;
use crate::support::code;

/// A fresh tree named `name` in the node's directory: a unit whose cgroup offers cpu, memory
/// and pids and holds the process 4242, the agent in its leaf `supervisor`, and the unit's
/// `memory.min` when `unit_min` is given. Returns the mount and the file in the form of
/// `/proc/self/cgroup`.
fn tree(name: &str, unit_min: Option<&str>) -> (PathBuf, PathBuf) {
    let dir = node().dir.path();
    let mount = dir.join(name);
    fs::create_dir_all(mount.join("unit")).expect("the unit's cgroup");
    for cgroup in ["", "unit"] {
        let file = mount.join(cgroup).join("cgroup.controllers");
        fs::write(file, "cpu memory pids\n").expect("controllers");
    }
    fs::write(mount.join("unit/cgroup.procs"), "4242\n").expect("procs");
    if let Some(min) = unit_min {
        fs::write(mount.join("unit/memory.min"), min).expect("the unit's memory.min");
    }
    let own = dir.join(format!("{name}-own"));
    fs::write(&own, "0::/unit/supervisor\n").expect("own cgroup");
    (mount, own)
}

/// The seams of the node with the agent's cgroups set up from the tree at `mount`.
fn delegated(mount: &Path, own: &Path) -> Seams {
    let cgroups = CgroupSource::Delegate {
        mount: mount.to_owned(),
        own: own.to_owned(),
    };
    Seams { cgroups, ..seams() }
}

/// Opens the crun runtime of `settings` over the tree at `mount`; returns the lines it says.
fn open(mount: &Path, own: &Path, settings: &Settings) -> Vec<String> {
    let platform = Platform {
        os: "linux".to_owned(),
        arch: std::env::consts::ARCH.to_owned(),
    };
    let backend = Backend::Container(settings.clone());
    let build = RuntimeBuild {
        backend: &backend,
        host_id: "h1",
        platform: &platform,
        stop_grace: Duration::from_secs(1),
    };
    let machine = System::new().with_crun(delegated(mount, own));
    let (_, lines) = machine.runtime(&build).expect("it opens");
    lines
}

/// The leaf's `memory.min` in the tree at `mount`.
fn leaf_min(mount: &Path) -> String {
    fs::read_to_string(mount.join("unit/supervisor/memory.min")).expect("memory.min written")
}

/// The line of the start that says what is kept for the agent.
fn kept(bytes: u64) -> String {
    format!(
        "--supervisor-memory-min: {bytes} bytes kept for the agent (/unit/supervisor/memory.min)"
    )
}

/// Asserts what opening the crun runtime writes to the leaf's `memory.min` and says of it. By
/// default 0 is written and nothing said. A reserve is written as given and said once; with no
/// `memory.min` above the leaf, or one that holds as much, there is no warning; a unit that
/// holds less (1 byte less too) is named with what it holds in one warning, which says what to
/// set. Catches a reserve that does not reach the cgroup, a start that says nothing of it, and
/// a unit that silently bounds the protection.
#[test]
fn the_runtime_writes_the_reserve_to_the_leaf_and_names_a_unit_that_holds_less() {
    let _own = NODE_IN_USE.lock().unwrap_or_else(|e| e.into_inner());
    let mib = 1 << 20;
    let reserve = crun_settings().with_supervisor_memory_min(mib);
    let said = |lines: &[String]| {
        lines
            .iter()
            .filter(|line| line.contains("--supervisor-memory-min"))
            .cloned()
            .collect::<Vec<_>>()
    };

    let (mount, own) = tree("smm-default", None);
    let lines = open(&mount, &own, &crun_settings());
    assert_eq!(leaf_min(&mount), "0");
    assert_eq!(said(&lines), Vec::<String>::new());

    let (mount, own) = tree("smm-free", None);
    let lines = open(&mount, &own, &reserve);
    assert_eq!(leaf_min(&mount), mib.to_string());
    assert_eq!(said(&lines), vec![kept(mib)]);

    let (mount, own) = tree("smm-enough", Some("1048576\n"));
    let lines = open(&mount, &own, &reserve);
    assert_eq!(leaf_min(&mount), mib.to_string());
    assert_eq!(said(&lines), vec![kept(mib)]);

    let (mount, own) = tree("smm-capped", Some("1048575\n"));
    let lines = open(&mount, &own, &reserve);
    assert_eq!(leaf_min(&mount), mib.to_string());
    let warning = "warning: --supervisor-memory-min: /unit holds a memory.min of 1048575 bytes, \
                   below the 1048576 of /unit/supervisor, and the kernel keeps no more than that \
                   for the agent: set MemoryMin= to at least 1048576 on the agent's unit and on \
                   its slice";
    assert_eq!(said(&lines), vec![kept(mib), warning.to_owned()]);
}

/// Asserts the whole path from the command line: an agent started with
/// `--supervisor-memory-min 1048576` registers, its leaf's `memory.min` reads 1048576, and its
/// log says so once. Catches a flag that parses and is dropped before the cgroup is written
/// (the leaf then holds 0).
#[test]
fn the_flag_reaches_the_leafs_memory_min() {
    let _own = NODE_IN_USE.lock().unwrap_or_else(|e| e.into_inner());
    let (mount, own) = tree("smm-agent", None);
    let machine = CrunMachine::with_system(System::new().with_crun(delegated(&mount, &own)));
    let flags = crun_flags("h-smm", &["--supervisor-memory-min", "1048576"]);
    let rig = Rig::on_flags("jobs_crun_smm", flags, (POOL_RUNS_QUICK_TOML, machine));
    assert_eq!(leaf_min(&mount), "1048576");
    let ran = rig.agent.stop();
    assert_eq!(ran.status(), code(0), "{}", ran.err);
    let line = format!("js-agent: {}", kept(1 << 20));
    let said = ran.err.lines().filter(|said| *said == line).count();
    assert_eq!(said, 1, "{}", ran.err);
}

/// The start's lines that speak of the jobs' zswap writeback.
fn of_zswap(lines: &[String]) -> Vec<String> {
    lines
        .iter()
        .filter(|line| line.contains("memory.zswap.writeback"))
        .cloned()
        .collect()
}

/// Asserts that opening the crun runtime turns the jobs' zswap writeback off: the tree's
/// `unit/actions/memory.zswap.writeback` reads 0 and nothing is said of it, and a restart of
/// the agent over the same tree writes it again after a 1 was put there. Then, on a tree
/// where that file cannot be opened (`ENOENT`, as on a kernel before Linux 6.8), the runtime
/// still opens and says one warning, word for word, naming the file and what is lost. Catches
/// the setting not reaching the jobs' cgroup or lost at a restart, a start refused on an older
/// kernel, and an older kernel passed over in silence.
#[test]
fn the_runtime_turns_the_jobs_zswap_writeback_off_and_warns_where_the_kernel_has_none() {
    let _own = NODE_IN_USE.lock().unwrap_or_else(|e| e.into_inner());

    let (mount, own) = tree("zwb-on", None);
    let lines = open(&mount, &own, &crun_settings());
    let file = mount.join("unit/actions/memory.zswap.writeback");
    assert_eq!(fs::read_to_string(&file).expect("written"), "0");
    assert_eq!(of_zswap(&lines), Vec::<String>::new());

    // A restart of the agent in the same unit (its cgroups and the jobs' left where they
    // are) writes it again, whatever was written there in between.
    fs::write(&file, "1\n").expect("set back on");
    let lines = open(&mount, &own, &crun_settings());
    assert_eq!(fs::read_to_string(&file).expect("written again"), "0");
    assert_eq!(of_zswap(&lines), Vec::<String>::new());

    let (mount, own) = tree("zwb-none", None);
    let actions = mount.join("unit/actions");
    fs::create_dir_all(&actions).expect("actions");
    // A link to a directory that does not exist: opening it is ENOENT, as the kernel's
    // answer for a file it does not have.
    let file = actions.join("memory.zswap.writeback");
    std::os::unix::fs::symlink(mount.join("absent/file"), &file).expect("link");
    let lines = open(&mount, &own, &crun_settings());
    let warning = "warning: /unit/actions has no memory.zswap.writeback (the kernel needs Linux \
                   6.8 or later, with zswap): the jobs' pages in zswap can be written back to the \
                   swap disk in reclaim, which charges them past the jobs' memory limit and takes \
                   memory the rest of the host was left";
    assert_eq!(of_zswap(&lines), vec![warning.to_owned()]);
    assert!(!mount.join("absent").exists());
}
