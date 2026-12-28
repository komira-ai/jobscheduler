//! The driver of the VM suite of the released js-agent in jobs mode: the program the Buck2
//! target `//crates/js-blackbox:vm_jobs` (a buildrules `blackbox_test` with `vm_image`) runs in a
//! VM a farm host boots, once the blackbox runner has unpacked the released js-agent `.deb` and
//! the `uidmap` its crun runtime needs (and the `xfsprogs` its scratch disk is made with) onto the
//! guest's root. The runner calls it with one
//! argument, the root (`/` in the guest), as the guest's root user; the test is its exit status.
//!
//! What a farm job cannot do, the guest can: the driver is root, systemd is the guest's first
//! process, and the guest is destroyed after the run. So the driver makes the guest a farm host
//! as the package's install script and the farm's config package would (guest/farm_host.rs, over
//! guest/system.rs: the job user and its subordinate ids, the package's directories, the scratch
//! mount point, hostkeeper's files, the farm's flags file), gives it an XFS scratch disk with project
//! quota (guest/disk.rs: a crun agent starts no job without one) and a swap (guest/swap.rs: the job
//! service places no job on a host whose jobs' slice is capped and that reports none), starts the agent with the package's own unit,
//! `js-agent-crun.service`, and gives it jobs through this repository's js-lease-server, run in
//! the driver's process on the guest's loopback (`driver/server.rs`), from a registry of the
//! driver's on the loopback (guest/registry.rs), with a stand-in of tierstore's mount provider
//! (vm_jobs/stand_ins.rs). The scenarios and their pass conditions are vm_jobs/scenarios.rs and
//! the header of `js_blackbox::vm`.
//!
//! It is a `[[bin]]` (Cargo.toml) for the reason the black-box driver is (tests/bin/driver.rs),
//! and it refuses to run anywhere but as root in a VM's guest (guest/system.rs's `install`): it
//! changes the host it runs on, which is what the guest is for.

use std::process::ExitCode;

#[cfg(target_os = "linux")]
#[allow(
    dead_code,
    reason = "the drivers' module; this driver starts the agent with its unit, and reads the program's version alone"
)]
#[path = "driver/agent.rs"]
mod agent;
#[cfg(target_os = "linux")]
#[allow(
    dead_code,
    reason = "the guest's module; this driver mounts no tmpfs of its own"
)]
#[path = "guest/disk.rs"]
mod disk;
#[cfg(target_os = "linux")]
#[path = "guest/farm_host.rs"]
mod farm_host;
#[cfg(target_os = "linux")]
#[allow(
    dead_code,
    reason = "the drivers' module; this driver reads no health route"
)]
#[path = "driver/host.rs"]
mod host;
#[cfg(target_os = "linux")]
#[path = "driver/jobs.rs"]
mod jobs;
#[cfg(target_os = "linux")]
#[allow(
    dead_code,
    reason = "the drivers' module; this driver takes the server's identity as PEM alone"
)]
#[path = "driver/pki.rs"]
mod pki;
#[cfg(target_os = "linux")]
#[path = "guest/registry.rs"]
mod registry;
#[cfg(target_os = "linux")]
#[path = "vm_jobs/scenarios.rs"]
mod scenarios;
#[cfg(target_os = "linux")]
#[allow(
    dead_code,
    reason = "the drivers' module; this driver neither restarts the server nor reads its metrics"
)]
#[path = "driver/server.rs"]
mod server;
#[cfg(target_os = "linux")]
#[path = "vm_jobs/stand_ins.rs"]
mod stand_ins;
#[cfg(target_os = "linux")]
#[path = "guest/swap.rs"]
mod swap;
#[cfg(target_os = "linux")]
#[allow(
    dead_code,
    reason = "the guest's module; this driver binds nothing, reads no cgroup and no unit's properties"
)]
#[path = "guest/system.rs"]
mod system;

/// What a run that is not the blackbox runner's says.
const NOT_THE_RUNNER: &str = "js-blackbox-vm-jobs: usage: js-blackbox-vm-jobs ROOT (an absolute path); the VM suite is the Buck2 target //crates/js-blackbox:vm_jobs, run with `buck2 test` on the build farm, in a VM";

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match args.as_slice() {
        [root] if root.starts_with('/') => drive(std::path::Path::new(root)),
        _ => {
            eprintln!("{NOT_THE_RUNNER}");
            ExitCode::from(2)
        }
    }
}

#[cfg(not(target_os = "linux"))]
fn drive(_root: &std::path::Path) -> ExitCode {
    eprintln!("js-blackbox-vm-jobs: the VM suite runs on Linux only");
    ExitCode::FAILURE
}

#[cfg(target_os = "linux")]
fn drive(root: &std::path::Path) -> ExitCode {
    scenarios::run(root)
}
