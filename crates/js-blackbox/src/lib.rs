//! What the black-box test of the released js-agent judges by.
//!
//! The test is the Buck2 target `//crates/js-blackbox:released_blackbox`, a `blackbox_test` of
//! buildrules (its `rules/blackbox`): the released js-agent `.deb` is unpacked onto the build
//! farm's base image, and the driver (tests/bin/driver.rs) starts it, with the flags of the farm's
//! shape ([`AGENT_FLAGS`]), against this repository's js-lease-server, which the driver runs with
//! the control host's command line ([`SERVER_ARGS`]). It drives both only from outside: the job
//! service's API, the server's metrics, the agent's health route, the files the package ships. This crate is the part of
//! it that decides: the pass conditions as numbers (the constants below), the wait that measures
//! them on an injected clock ([`Watch`]: the driver's is the system's, and it waits for real; the
//! judge's tests move a clock of their own), the reader of the job service's host list
//! ([`host`]) and of how many of the agents' requests the server answered ([`agent_answers`]),
//! the farm's shapes with the values a test fills in ([`render`]), and the readers of where a
//! program under test says it listens ([`health_route`], [`server_listens`]): each of its
//! listeners binds port 0, so no port number is picked for it to bind later.
//!
//! # The pass conditions
//!
//! A scenario's fault starts only after the server has answered the agent: before each, the
//! driver waits until the server answered a hello or heartbeat of the agent after the wait began
//! ([`Heard`], over [`agent_answers`]) and lists the host live. A listing that is still live only
//! because the grace has not run out does not count.
//!
//! | scenario | passes when |
//! |---|---|
//! | J1, the released agent with the farm's flags | the host is in a session (listed live by the server with the package's version, its health route 200) within [`SESSION_WITHIN`] of the agent's start |
//! | the server unreachable for [`OUTAGE`] | the agent is back in a session within [`BACK_WITHIN`] of the server's return |
//! | the server restarted | at least one listing of the hosts is read after the restart and none shows the host lost, until the host is in a session again (within [`SESSION_WITHIN`]) |
//! | the server answers 503, then 404, each for [`ERROR_SPAN`] | through each and until the host is in a session again (within [`SESSION_WITHIN`]: the server answered a hello or heartbeat of the agent after the span, and lists the host live), the agent does not exit, every listing of the hosts answers and none shows the host lost, and the stand-in answered at least one request |
//! | the server busy (503) for [`BUSY_SPAN`], longer than the grace | the agent does not exit, the stand-in answered at least [`BUSY_TRIES`] requests (one for each half of the grace), and the agent is in a session within [`GRACE`] of the server's answering again |
//! | the server's name not found after the first contact, and the server restarted | the agent does not exit, and for [`NAME_SPAN`] (twice the grace) after the restart at least one listing is read and none shows the host lost; then the host is in a session (within [`SESSION_WITHIN`]), the name still not found |
//!
//! # The update hook
//!
//! A third test of the same package, `//crates/js-blackbox:update_hook` (driver
//! tests/bin/update_hook.rs), drives the package's `js-agent update-hook` steps as hostkeeper
//! runs them, against a running agent of the package with a record and a cordon where the step
//! makes them, with a stand-in of systemd's `systemctl`. Its pass conditions are the hook's exit
//! statuses, its report lines, its record and the cordon the server lists; the driver's header
//! says each.
//!
//! # The VM suite
//!
//! Another test of the same package, `//crates/js-blackbox:vm_jobs` (driver
//! tests/bin/vm_jobs.rs), gives it jobs where the farm's containers cannot: in a VM a farm host
//! boots, as the guest's root user, so the agent runs in jobs mode, with crun, from its packaged
//! unit, and takes its jobs from this repository's job service. What it
//! judges by and builds from is the module [`vm`], whose header gives its pass conditions.
//!
//! # The downloads suite, in a VM
//!
//! `job_downloads` (driver tests/bin/job_downloads.rs) runs the released buildrules' `job-build` as a
//! build target's job on the same package's agent, behind its allow-list, with the released
//! tierstore's S3 front as the job's store. What it judges by is the module [`downloads`], whose
//! header gives its pass conditions.
//!
//! # The install smoke
//!
//! A second test of the same package, `//crates/js-blackbox:install_smoke` (driver
//! tests/bin/install_smoke.rs), is a clean install as the install page (`docs/install.md`)
//! has a user make one, on the same bare image:
//!
//! | step | passes when |
//! |---|---|
//! | the package's tmpfiles.d file | it lets a job's ids walk down to the run directory ([`walk_problems`] finds nothing in the file the package put at [`TMPFILES`]) |
//! | the install page's examples | the server, started with the page's command line ([`INSTALL_SERVER_ARGS`], its certificate, key and the hosts' CA minted for the run) and pool file ([`INSTALL_POOL`]), and the released agent, given the page's `--pool` and the host's certificate and key (and `--no-jobs`), are in a session within [`SESSION_WITHIN`] of the agent's start |
//!
//! # The install page, to its end
//!
//! The farm's job cannot run a job (it is an ordinary user, and every runtime of the agent needs
//! root), so the install page's last steps are run elsewhere: `tests/install_page.rs`, run as root
//! on a hosted Linux runner with OpenSSL and a rootful Podman, follows the page from its
//! certificates to a job's result, with this repository's server, agent and client. It reads the
//! page's blocks by their first lines ([`INSTALL_CERTIFICATES`], [`INSTALL_POOL_BLOCK`],
//! [`INSTALL_SERVER`], [`INSTALL_AGENT`], [`INSTALL_PULL`], [`INSTALL_CLIENT`]) with [`block`],
//! splits their commands with [`commands`], and moves their example paths and ports to its own
//! with [`relocate`]; tests/judge.rs holds each block to what the test needs of it.
//!
//! # The host's contract, in a VM
//!
//! Two tests run the same package as a host runs it, as the root of a VM's guest of their own
//! (a `blackbox_test` with `vm_image`): the package's files put onto the guest's root, its job
//! user and subordinate ids made as its postinst makes them, and its own `js-agent-crun.service`
//! started by the guest's systemd in the package's `jobscheduler.slice`. A stand-in in the job
//! service's place (the driver's, on the guest's loopback) welcomes the agent and reads its
//! heartbeats; nothing else of this repository runs beside it.
//!
//! | test | passes when |
//! |---|---|
//! | `memory_reading` (driver tests/bin/memory_reading.rs) | with each of [`FIXTURES`] bound over `/proc/meminfo` in turn while the agent runs, every heartbeat's `host_nonfile_bytes` is exactly that file's [`Meminfo::held_bytes`] (or, before it, the previous file's), and at least [`READINGS_EACH`] carry it ([`reading_problems`]) |
//! | `slice_containment` (driver tests/bin/slice_containment.rs) | with a swap file of [`SWAP_BYTES`] and zswap on, [`JOBS`] jobs of one class, each touching [`TOUCHED_BYTES`], together more than the guest's memory, run while a unit outside the slice with `MemoryMin=` holds [`NEIGHBOUR_BYTES`]: the slice has no memory limit and the leases' zswap writeback is on, the jobs' memory goes to zswap and to the swap file, the kernel kills nothing, every job runs until the test stops it, the agent keeps beating, and the neighbour keeps its memory resident and intact ([`swap_margin_problems`]) |
//!
//! # The agent's jobs-mode suite, in a VM
//!
//! `agent_jobs_mode` (driver tests/bin/agent_jobs_mode.rs) runs the same package's crun unit in
//! jobs mode, with stand-ins of the job service, of a mount provider on the agent's socket and of
//! tierstore's FUSE root, and holds it to the jobs mode's own cases (a job's exit and output, its
//! failure, its stop) and to the mount-provider contract: per-slot ids, a provider that restarts,
//! the classes of a provider's answers, the shapes of the paths it answers, a root that dies and
//! serves again, and a start refused then placed again. What it judges by is the module
//! [`jobs_mode`], whose header gives its pass conditions; the FUSE root's protocol and tree are
//! the module [`fuse`].

pub mod downloads;
pub mod fuse;
pub mod jobs_mode;
mod meminfo;
mod page;
mod read;
mod render;
mod said;
mod slice;
pub mod vm;
mod walk;
mod watch;

use std::time::Duration;

pub use meminfo::{
    FIXTURES, Fixture, GIB_KIB, Meminfo, READINGS_EACH, Reading, SLAB_KIB, reading_problems,
};
pub use page::{block, commands, relocate};
pub use read::{AGENT_ROUTES, Heard, HostSeen, REQUESTS, agent_answers, host};
pub use render::{arguments, render};
pub use said::{Listens, health_route, server_listens};
pub use slice::{
    ACTIONS, BOOKED_BYTES, INTACT, JOBS, JobEnd, NEIGHBOUR_BYTES, NEIGHBOUR_MIN_BYTES, Neighbour,
    OomKill, PAGES_IN_A_ROUND, RANDOM_PAGES, SLICE, SWAP_BYTES, SYSTEM_ALLOWANCE_BYTES, SwapMargin,
    TOUCHED_BYTES, VM_CPUS, VM_MEMORY_GIB, VMM_ALLOWANCE_MIB, memory_events, oom_kill,
    swap_margin_problems,
};
pub use walk::{TMPFILES, WALK, directories, walk_problems};
pub use watch::{Held, Seen, Waited, Watch};

/// J1: how long after the agent starts the host must be in a session; also how long a restarted
/// server has to list the host in a session again.
pub const SESSION_WITHIN: Duration = Duration::from_secs(60);

/// How long after the server is reachable again the agent must be back in a session.
pub const BACK_WITHIN: Duration = Duration::from_secs(30);

/// How long the server is unreachable.
pub const OUTAGE: Duration = Duration::from_secs(60);

/// The grace of the test's pool (it names none, so the server's default): a host not heard for
/// longer is listed lost.
pub const GRACE: Duration = Duration::from_secs(15);

/// How long the server answers the agent with one error (503, then 404): shorter than the
/// grace by more than a heartbeat on each side and the agent's longest wait between two tries.
/// That holds for one span from a host the server has just heard, so each span starts from one
/// (the driver waits for the server to answer the agent before it), never from the end of the
/// other: two spans back to back are longer than the grace.
pub const ERROR_SPAN: Duration = Duration::from_secs(6);

/// How long the server is busy (503 to every request): longer than the grace, and long enough
/// that an agent whose wait between two tries grows with each failure waits longer than half
/// the grace before the span ends.
pub const BUSY_SPAN: Duration = Duration::from_secs(90);

/// The fewest requests the agent makes while the server is busy: one for each half of the grace
/// in [`BUSY_SPAN`], so it says hello again inside the grace whenever the server answers again.
pub const BUSY_TRIES: u32 = 12;

/// How long, after the server's restart with its name not found, no listing may show the host
/// lost: twice the grace, so an agent that cannot reach the server is listed lost inside it.
pub const NAME_SPAN: Duration = Duration::from_secs(30);

/// How often a wait or a hold probes.
pub const PROBE_EVERY: Duration = Duration::from_secs(1);

/// The job service's word for a host it hears.
pub const LIVE: &str = "HOST_STATE_LIVE";

/// The job service's word for a host it has not heard within its grace.
pub const LOST: &str = "HOST_STATE_LOST";

/// The shape of the connection and identity flags of the farm's Linux hosts' flags file, which
/// the driver passes. The file's header says what it mirrors.
pub const AGENT_FLAGS: &str = include_str!("../farm/js-agent.flags");

/// The shape of the rest of the farm's flags file: the job runtime's flags, which an agent that
/// runs no job refuses, so the driver does not pass them yet. The file's header says why.
pub const AGENT_JOB_FLAGS: &str = include_str!("../farm/js-agent-jobs.flags");

/// The shape of the control host's js-server command line, one argument a line, with
/// placeholders for the addresses and directories. The file's header says what it mirrors.
pub const SERVER_ARGS: &str = include_str!("../farm/js-server.args");

/// The shape of the farm's Linux pool file, which the server's first `--agent-pool-config`
/// names.
pub const FARM_POOL: &str = include_str!("../farm/pool.toml");

/// The shape of the farm's Mac pool file, which the server's second `--agent-pool-config` names.
pub const MAC_POOL: &str = include_str!("../farm/pool-mac.toml");

/// The shape of the lease server's command line on the install page (`install/js-server.args`),
/// one argument a line, with placeholders for the ports and the files.
pub const INSTALL_SERVER_ARGS: &str = include_str!("../install/js-server.args");

/// The install page's pool file, as the page prints it (`install/agent-pool.toml`).
pub const INSTALL_POOL: &str = include_str!("../install/agent-pool.toml");

/// The pool of [`INSTALL_POOL`]: the pool the install page's agent joins.
pub const INSTALL_POOL_NAME: &str = "hosts";

/// The first line of the install page's certificates' recipe, a block run whole by a shell.
pub const INSTALL_CERTIFICATES: &str = "umask 077";

/// The first line of the install page's pool file.
pub const INSTALL_POOL_BLOCK: &str = "# agent-pool.toml: the pool the agents join";

/// The start of the first line of the install page's server command line.
pub const INSTALL_SERVER: &str = "js-lease-server ";

/// The start of the first line of the install page's agent command line.
pub const INSTALL_AGENT: &str = "/usr/bin/js-agent ";

/// The start of the first line of the install page's pull of the job's image.
pub const INSTALL_PULL: &str = "podman pull ";

/// The start of the first line of the install page's client commands: the host list, the
/// submit, the wait and the result.
pub const INSTALL_CLIENT: &str = "js --server ";
