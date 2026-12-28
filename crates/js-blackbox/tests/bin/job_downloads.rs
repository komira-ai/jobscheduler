//! The driver of the downloads suite: the program the Buck2 target
//! `//crates/js-blackbox:job_downloads` (a buildrules `blackbox_test` with `vm_image`) runs in a VM
//! a farm host boots, once the blackbox runner has put the released js-agent, buildrules and
//! tierstore, and the tools the agent needs that the guest lacks, onto the guest's root. The runner
//! calls it with one argument, the root (`/` in the guest), as the guest's root user; the test is
//! its exit status.
//!
//! The suite holds the three releases together to what a build target's download promises: the job
//! reaches only what its host's allow-list admits, only the pinned bytes are stored, and a download
//! that is stored is not made again. Every program on the way is the released one or this
//! repository's: the agent, started by its own unit with crun, nftables and an XFS scratch disk;
//! this repository's js-lease-server in the driver's process (`driver/server.rs`), which the agent
//! reaches over TLS with its host certificate; `buildrules job-build` as the job's command; and
//! tierstore's S3 front as its store (job_downloads/store.rs). The hosts the jobs download from
//! are the driver's, with the store in a network namespace of their own
//! (job_downloads/network.rs). The cases are job_downloads/scenarios.rs, their pass conditions the
//! header of `js_blackbox::downloads`.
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
    reason = "the drivers' module; this driver starts no program whose log it reads from its end"
)]
#[path = "driver/host.rs"]
mod host;
#[cfg(target_os = "linux")]
#[path = "driver/jobs.rs"]
mod jobs;
#[cfg(target_os = "linux")]
#[path = "job_downloads/network.rs"]
mod network;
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
#[path = "job_downloads/scenarios.rs"]
mod scenarios;
#[cfg(target_os = "linux")]
#[allow(
    dead_code,
    reason = "the drivers' module; this driver neither restarts the server nor reads its metrics"
)]
#[path = "driver/server.rs"]
mod server;
#[cfg(target_os = "linux")]
#[path = "job_downloads/store.rs"]
mod store;
#[cfg(target_os = "linux")]
#[path = "guest/swap.rs"]
mod swap;
#[cfg(target_os = "linux")]
#[allow(
    dead_code,
    reason = "the guest's module; this driver reads no cgroup and no unit's properties"
)]
#[path = "guest/system.rs"]
mod system;

/// What a run that is not the blackbox runner's says.
const NOT_THE_RUNNER: &str = "js-blackbox-job-downloads: usage: js-blackbox-job-downloads ROOT (an absolute path); the downloads suite is the Buck2 target //crates/js-blackbox:job_downloads, run with `buck2 test` on the build farm, in a VM";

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
    eprintln!("js-blackbox-job-downloads: the downloads suite runs on Linux only");
    ExitCode::FAILURE
}

#[cfg(target_os = "linux")]
fn drive(root: &std::path::Path) -> ExitCode {
    scenarios::run(root)
}
