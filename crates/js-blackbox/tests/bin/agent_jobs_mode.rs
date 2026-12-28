//! The driver of the agent's jobs-mode suite: the program the Buck2 target
//! `//crates/js-blackbox:agent_jobs_mode` (a buildrules `blackbox_test` with `vm_image`) runs as
//! the root user of a VM's guest of its own, once the blackbox runner has put the js-agent `.deb`
//! (with the `uidmap` its crun runtime needs and the `xfsprogs` its scratch disk is made with)
//! onto the guest's root. The runner calls it with one argument, the root the packages were put
//! onto (`/`); the test is its exit status.
//!
//! The suite holds the released agent in jobs mode to what a job gets from it (its exit and
//! output, its failure, its stop) and to the mount-provider contract: given a mount provider that
//! speaks the documented protocol (`jobscheduler.provider.v1`) and presents its trees as
//! tierstore does, the agent starts the jobs that name its trees, asks it again after it
//! restarts, classes its answers as the protocol says (a refused or retryable answer is never the
//! job's fault), gives every slot's job a tree and a put directory owned by the job's one id,
//! and starts jobs again once a root that died serves again. The cases and their pass conditions
//! are the header of `js_blackbox::jobs_mode`.
//!
//! Two parts, kept apart so another suite in a VM can build on the first:
//!
//! - The harness, guest/: the package installed as a host has it (guest/system.rs), the agent's
//!   identity, flags and unit (guest/agent.rs), and a jobs-mode host (guest/jobs_host.rs) with an
//!   XFS scratch disk and the stand-ins of every other program the agent talks to: a FUSE root
//!   at `/trees` in tierstore's place (guest/fuse_root.rs, over `js_blackbox::fuse`), a stand-in
//!   mount provider on the agent's socket (js-testkit's `FakeProvider`), a registry on the
//!   loopback serving the jobs' image, built from this program (guest/image.rs), and a stand-in
//!   in the job service's place that places the jobs over the agent's wire (guest/standin.rs).
//!   The jobs' program is this one, in its `job` mode (guest/job.rs).
//! - The cases, agent_jobs_mode/cases.rs, which drive the harness and judge by
//!   `js_blackbox::jobs_mode`.
//!
//! It is a `[[bin]]` (Cargo.toml) for the reason the other drivers are, and it refuses to run
//! anywhere but as root in a VM's guest (guest/system.rs's `install`): it changes the host it runs
//! on, which is what the guest is for.

use std::process::ExitCode;

#[cfg(target_os = "linux")]
#[path = "guest/agent.rs"]
mod agent;
#[cfg(target_os = "linux")]
#[path = "agent_jobs_mode/cases.rs"]
mod cases;
#[cfg(target_os = "linux")]
#[path = "guest/disk.rs"]
mod disk;
#[cfg(target_os = "linux")]
#[path = "guest/fuse_root.rs"]
mod fuse_root;
#[cfg(target_os = "linux")]
#[path = "guest/image.rs"]
mod image;
#[path = "guest/job.rs"]
mod job;
#[cfg(target_os = "linux")]
#[path = "guest/jobs_host.rs"]
mod jobs_host;
#[cfg(target_os = "linux")]
#[allow(
    dead_code,
    reason = "the stand-in's module; this driver binds no fixture, so it sets no mark"
)]
#[path = "guest/standin.rs"]
mod standin;
#[cfg(target_os = "linux")]
#[allow(
    dead_code,
    reason = "the guest's module; this driver reads no cgroup and no unit's properties"
)]
#[path = "guest/system.rs"]
mod system;

/// What a run that is not the blackbox runner's or a job's says.
const NOT_THE_RUNNER: &str = "js-blackbox-agent-jobs-mode: usage: js-blackbox-agent-jobs-mode ROOT (an absolute path); the test is the Buck2 target //crates/js-blackbox:agent_jobs_mode, run with `buck2 test` on the build farm in a VM";

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match args.as_slice() {
        [mode, tree, out] if mode == job::MODE => job::main(tree, std::path::Path::new(out)),
        [root] if root.starts_with('/') => drive(std::path::Path::new(root)),
        _ => {
            eprintln!("{NOT_THE_RUNNER}");
            ExitCode::from(2)
        }
    }
}

#[cfg(not(target_os = "linux"))]
fn drive(_root: &std::path::Path) -> ExitCode {
    eprintln!("js-blackbox-agent-jobs-mode: the suite runs in a Linux guest only");
    ExitCode::FAILURE
}

#[cfg(target_os = "linux")]
fn drive(root: &std::path::Path) -> ExitCode {
    cases::run(root)
}
