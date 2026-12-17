//! The driver of the mount-provider contract test of the released js-agent: the program the Buck2
//! target `//crates/js-blackbox:mount_provider_contract` (a buildrules `blackbox_test` with
//! `vm_image`) runs as the root user of a VM's guest of its own, once the blackbox runner has put
//! the js-agent `.deb` (with the `uidmap` its crun runtime needs and the `xfsprogs` its scratch
//! disk is made with) onto the guest's root. The runner calls it with one argument, the root the
//! packages were put onto (`/`); the test is its exit status.
//!
//! The contract: given a mount provider that speaks the documented protocol
//! (`jobscheduler.provider.v1`) and presents its trees as tierstore does, the agent starts the
//! jobs that name its trees, asks it again after it restarts, classes its answers as the protocol
//! says (a refused or retryable answer is never the job's fault), gives every slot's job a tree
//! and a put directory owned by the job's one id, and starts jobs again once a root that died
//! serves again. The scenarios and their pass conditions are the header of
//! `js_blackbox::contract`.
//!
//! The driver installs the package as a host has it (guest/system.rs), gives its scratch root an
//! XFS disk with project quota as a farm host's (a crun agent starts no job without one), and
//! starts in its own process the stand-ins of every other program the agent talks to
//! (mount_provider/rig.rs): a FUSE root at `/trees` in tierstore's place, that refuses to be
//! listed and answers `EIO` while the test says it is dead (mount_provider/fuse_root.rs, over
//! `js_blackbox::fuse`); a stand-in mount provider on the agent's socket (js-testkit's
//! `FakeProvider`, scripted); a registry on the loopback serving the jobs' image, built from this
//! program (guest/image.rs); and a stand-in in the job service's place that places the jobs over
//! the agent's wire (guest/standin.rs). It starts the package's own unit, then runs the scenarios
//! (mount_provider/scenarios.rs).
//!
//! The jobs' program is this one, in its `job` mode: it opens the FIFO `go` of its put directory,
//! writes `started` there, waits on the FIFO until the driver lets it go, then reads its tree's
//! file, writes what it read into its put directory and prints it.
//!
//! It is a `[[bin]]` (Cargo.toml) for the reason the other drivers are, and it refuses to run
//! anywhere but as root in a VM's guest (guest/system.rs's `install`): it changes the host it runs
//! on, which is what the guest is for.

use std::process::ExitCode;

#[cfg(target_os = "linux")]
#[path = "guest/agent.rs"]
mod agent;
#[cfg(target_os = "linux")]
#[path = "mount_provider/fuse_root.rs"]
mod fuse_root;
#[cfg(target_os = "linux")]
#[path = "guest/image.rs"]
mod image;
#[cfg(target_os = "linux")]
#[path = "mount_provider/rig.rs"]
mod rig;
#[cfg(target_os = "linux")]
#[path = "mount_provider/scenarios.rs"]
mod scenarios;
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
const NOT_THE_RUNNER: &str = "js-blackbox-mount-provider: usage: js-blackbox-mount-provider ROOT (an absolute path); the test is the Buck2 target //crates/js-blackbox:mount_provider_contract, run with `buck2 test` on the build farm in a VM";

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match args.as_slice() {
        [mode, tree, out] if mode == "job" => job(tree, std::path::Path::new(out)),
        [root] if root.starts_with('/') => drive(std::path::Path::new(root)),
        _ => {
            eprintln!("{NOT_THE_RUNNER}");
            ExitCode::from(2)
        }
    }
}

/// A job: opens the FIFO `go` in its put directory `out` (the driver holds it open to write, so
/// the open does not wait), writes `started` beside it, waits until the driver writes to the FIFO
/// or closes it, then reads the file `tree`, writes what it read to `seen` in `out`, and prints
/// it. A read of `tree` that fails ends it 1; a step on `out` that fails ends it 3.
fn job(tree: &str, out: &std::path::Path) -> ExitCode {
    use std::io::Read as _;
    let step = |what: &str, result: std::io::Result<()>| {
        result.map_err(|e| eprintln!("job: {what} in {}: {e}", out.display()))
    };
    let mut go = None;
    let opened = std::fs::File::open(out.join("go")).map(|file| go = Some(file));
    if step("open go", opened)
        .and_then(|()| {
            step(
                "write started",
                std::fs::write(out.join("started"), "started\n"),
            )
        })
        .is_err()
    {
        return ExitCode::from(3);
    }
    let mut byte = [0_u8; 1];
    if let Some(mut go) = go {
        // Returns once the driver writes a byte, or closes the FIFO (end of file).
        let _ = go.read(&mut byte);
    }
    let text = match std::fs::read_to_string(tree) {
        Ok(text) => text,
        Err(e) => {
            eprintln!("job: read {tree}: {e}");
            return ExitCode::FAILURE;
        }
    };
    if step("write seen", std::fs::write(out.join("seen"), &text)).is_err() {
        return ExitCode::from(3);
    }
    print!("{text}");
    ExitCode::SUCCESS
}

#[cfg(not(target_os = "linux"))]
fn drive(_root: &std::path::Path) -> ExitCode {
    eprintln!("js-blackbox-mount-provider: the test runs in a Linux guest only");
    ExitCode::FAILURE
}

#[cfg(target_os = "linux")]
fn drive(root: &std::path::Path) -> ExitCode {
    scenarios::run(root)
}
