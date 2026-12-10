//! `kbf-guest`: runs one command per boot for the host, inside a VM guest.
//!
//! ```text
//! kbf-guest serve --unix-socket <path> --token-file <inputs>/kbf-guest.token \
//!   --inputs <inputs share> --outputs <outputs share>
//! kbf-guest serve --root-guest --vsock-port <port> --token-file <seed disk> \
//!   --inputs-disk <device> --inputs <mount point> \
//!   --outputs-disk <device> --outputs <mount point> --workdir <dir>
//! kbf-guest session
//! ```
//!
//! The first `serve` is the macOS guest's: it binds a Unix socket. The second is the Linux
//! guest's (docs/design/vm-leases-linux.md, sections 2.4 and 2.5): it mounts the inputs disk
//! read-only, formats and mounts the outputs disk, dials the host over virtio sockets,
//! makes the run's mounts (the table `mounts.json` of the inputs disk) when it gets `Run`,
//! serves its one command in `--workdir` and, once that is reported, unmounts them and the
//! outputs and reboots.
//! `--root-guest` lets `serve` run as root, which only that guest's unit passes; no other
//! subcommand has it, and without it `serve` refuses root as every subcommand does. With a
//! Unix socket, or off Linux, `--root-guest` is refused and the exit status is 2.
//!
//! `session` prints the launchd session type and exits; it is how CI checks what a
//! LaunchAgent and a LaunchDaemon see. Every subcommand refuses to run as root except
//! `probe-guest` and `probe-ready`, which record what each user can do in a guest
//! (src/probe.rs), and `mount-share`, the root mount daemon's bounded virtiofs mount
//! (src/mount.rs), and `probe-diag`, which says what a root process sees of the share
//! and which write step is refused (src/diag.rs), and `shutdown-listen`, the root daemon
//! that shuts the guest down when the host asks over virtio-socket (src/shutdown.rs), and
//! `sim`, the root daemon that runs the iOS simulator probe (src/sim.rs), and `mkuser`, the
//! root daemon that creates the guest's user once (src/mkuser.rs).

use std::path::PathBuf;
use std::process::ExitCode;

use clap::{Parser, Subcommand};
use js_guest::diag;
use js_guest::frame::Kind;
use js_guest::mkuser;
use js_guest::mount;
use js_guest::probe;
use js_guest::session;
use js_guest::shutdown;
use js_guest::sim;

#[cfg(target_os = "linux")]
mod guest_system;
mod serve;
#[cfg(target_os = "linux")]
mod serve_linux;

#[cfg(test)]
#[path = "test_dir.rs"]
mod test_dir;

/// The agent inside a VM guest: runs one command per boot for the host.
#[derive(Debug, Parser)]
#[command(name = "kbf-guest", version)]
struct Cli {
    #[command(subcommand)]
    command: Cmd,
}

#[derive(Debug, Subcommand)]
enum Cmd {
    /// Serve the host's one command, on a Unix socket it creates (`--unix-socket`) or on a
    /// connection it makes to the host over virtio sockets (`--vsock-port`, Linux guests).
    Serve {
        /// The socket to create; it must not exist.
        #[arg(
            long,
            conflicts_with = "vsock_port",
            required_unless_present = "vsock_port"
        )]
        unix_socket: Option<PathBuf>,
        /// The port of the host to dial over virtio sockets (Linux guests).
        #[arg(long)]
        vsock_port: Option<u32>,
        /// The per-boot token, 64 hex digits, written by the host: a file, or the seed
        /// block device that holds them followed by a newline and zero bytes.
        #[arg(long)]
        token_file: PathBuf,
        /// The inputs share; the command's working directory is inside it. With
        /// `--inputs-disk`, the mount point of the disk.
        #[arg(long)]
        inputs: PathBuf,
        /// The outputs share; the command's stdout and stderr go there. With
        /// `--outputs-disk`, the mount point of the disk.
        #[arg(long)]
        outputs: PathBuf,
        /// A block device with the inputs as an ext4 file system, mounted read-only at
        /// `--inputs` before the host is served (Linux guests).
        #[arg(long)]
        inputs_disk: Option<PathBuf>,
        /// A block device formatted as ext4 and mounted at `--outputs` before the host is
        /// served (Linux guests).
        #[arg(long)]
        outputs_disk: Option<PathBuf>,
        /// The directory the command's working directory is inside, apart from `--inputs`: an
        /// empty `cwd` is this directory, which the guest makes when no mount gives it. Only
        /// with `--vsock-port` (the Linux guest's unit passes `/work`).
        #[arg(long)]
        workdir: Option<PathBuf>,
        /// Run as root. Only the Linux guest's unit passes it: that guest is destroyed
        /// after one run, so root in it is not root on a machine that outlives the run.
        #[arg(long)]
        root_guest: bool,
    },
    /// Print the launchd session type (`Aqua`, `Background`, `System`; empty off
    /// macOS) and exit.
    Session,
    /// Write what this process can do in the guest (vsock, console ports, a virtiofs
    /// mount, the automount share) to a JSON file. Unlike the other subcommands this
    /// runs as any user, root included.
    ProbeGuest(probe::GuestArgs),
    /// Write a marker file once the guest has reached this point (the share mounted, a
    /// process running). Runs as any user, root included.
    ProbeReady(probe::ReadyArgs),
    /// Mount a virtiofs tag at a mount point, trying a bounded number of times; logs each
    /// failure to stderr and exits non-zero when none worked. Runs as any user, root
    /// included (the guest's mount daemon is root).
    MountShare(mount::MountArgs),
    /// Print, as JSON on stdout, what the process is and sees of the mounted share and
    /// which file operation on it is refused. Runs as any user, root included.
    ProbeDiag(diag::DiagArgs),
    /// Listen on a virtio-socket port for the host's `shutdown` command and shut the guest
    /// down cleanly (`/sbin/shutdown -h now`). Runs as root, as a LaunchDaemon; exits 0
    /// after the shutdown was started and non-zero when the listener fails.
    ShutdownListen {
        /// The guest vsock port to listen on.
        #[arg(long, default_value_t = shutdown::PORT)]
        port: u32,
    },
    /// Run the iOS simulator probe (Xcode first launch, a runtime added, a device created,
    /// booted and photographed) and send one frame per step to the host. Runs as root, as a
    /// LaunchDaemon, once per boot; the steps that need a user session run as the console
    /// user through `launchctl asuser`.
    Sim(sim::SimArgs),
    /// Create the guest's one user (a standard account with auto-login, no sleep or lock),
    /// send the host one frame per step, and power the guest off. Runs as root, as a
    /// LaunchDaemon, once per boot; it does nothing when the user is recorded as ready.
    Mkuser(mkuser::MkUserArgs),
}

/// The hosts the root daemons of the simulator setup run against (`None`: not a macOS guest).
#[derive(Clone, Copy, Default)]
struct Guests<'a> {
    sim: Option<&'a dyn sim::SimHost>,
    mkuser: Option<&'a dyn mkuser::MkUserHost>,
}

fn main() -> ExitCode {
    run(Cli::parse(), session::refuse_root_here())
}

/// Runs the subcommand `cli` names, unless `root` is the refusal to run as root
/// ([`session::refuse_root_here`]): then it says why on stderr and exits 2, with
/// nothing run and nothing created.
fn run(cli: Cli, root: Result<(), String>) -> ExitCode {
    run_with(
        cli,
        root,
        real_probe_host().as_deref(),
        real_mounter().as_deref(),
        real_diagnoser().as_deref(),
        real_shutdown_daemon().as_deref(),
        Guests {
            sim: real_sim_host().as_deref(),
            mkuser: real_mkuser_host().as_deref(),
        },
    )
}

/// [`run`] with the host the probe subcommands ask (`None`: not a macOS guest).
fn run_with(
    cli: Cli,
    root: Result<(), String>,
    host: Option<&dyn probe::Host>,
    mounter: Option<&dyn mount::Mounter>,
    diagnoser: Option<&dyn diag::DiagHost>,
    daemon: Option<&dyn shutdown::Daemon>,
    guests: Guests<'_>,
) -> ExitCode {
    if let Cmd::Serve {
        root_guest,
        vsock_port,
        ..
    } = &cli.command
        && let Err(e) =
            serve::root_allowed(cfg!(target_os = "linux"), *root_guest, vsock_port.is_some())
    {
        eprintln!("{e}");
        return ExitCode::from(2);
    }
    if let Cmd::Serve {
        workdir,
        vsock_port,
        ..
    } = &cli.command
        && let Err(e) = serve::workdir_allowed(workdir.is_some(), vsock_port.is_some())
    {
        eprintln!("{e}");
        return ExitCode::from(2);
    }
    if !matches!(
        cli.command,
        Cmd::Serve {
            root_guest: true,
            ..
        } | Cmd::ProbeGuest(_)
            | Cmd::ProbeReady(_)
            | Cmd::MountShare(_)
            | Cmd::ProbeDiag(_)
            | Cmd::ShutdownListen { .. }
            | Cmd::Sim(_)
            | Cmd::Mkuser(_)
    ) && let Err(e) = root
    {
        eprintln!("{e}");
        return ExitCode::from(2);
    }
    match cli.command {
        Cmd::Session => {
            println!("{}", session::manager_name());
            ExitCode::SUCCESS
        }
        Cmd::Serve {
            unix_socket,
            vsock_port,
            token_file,
            inputs,
            outputs,
            inputs_disk,
            outputs_disk,
            workdir,
            root_guest: _,
        } => serve::serve_exit(
            serve::Transport::from_flags(unix_socket, vsock_port).and_then(|transport| {
                serve::serve(serve::ServeArgs {
                    transport,
                    token_file,
                    inputs,
                    outputs,
                    inputs_disk,
                    outputs_disk,
                    workdir,
                })
            }),
        ),
        Cmd::ProbeGuest(args) => probe_cmd(host, &args.out, Kind::Result, args.vsock_port, |h| {
            probe::probe_guest(h, &args)
        }),
        Cmd::ProbeReady(args) => probe_cmd(host, &args.out, Kind::Ready, args.vsock_port, |h| {
            probe::probe_ready(h, &args)
        }),
        Cmd::MountShare(args) => mount_cmd(mounter, &args),
        Cmd::ProbeDiag(args) => diag_cmd(diagnoser, &args),
        Cmd::ShutdownListen { port } => shutdown_cmd(daemon, port),
        Cmd::Sim(args) => sim_cmd(guests.sim, &args),
        Cmd::Mkuser(args) => mkuser_cmd(guests.mkuser, &args),
    }
}

/// Runs the iOS simulator probe with `host` (`None`: not a macOS guest, refuse with 2).
/// Exits 0 when the run ended and the host got its summary, whatever the steps' verdicts
/// (the host reads them from the frames), 1 when it was not root or the summary never
/// arrived.
fn sim_cmd(host: Option<&dyn sim::SimHost>, args: &sim::SimArgs) -> ExitCode {
    let Some(host) = host else {
        eprintln!("kbf-guest: sim runs inside a macOS guest");
        return ExitCode::from(2);
    };
    let summary = sim::run(host, &sim::Config::from(args), &mut std::io::stderr());
    let sent = !summary.undelivered.iter().any(|n| n == sim::SUMMARY_NAME);
    if summary.steps.is_empty() || !sent {
        eprintln!(
            "kbf-guest: sim: no run to report ({})",
            summary
                .note
                .as_deref()
                .unwrap_or("the summary frame did not reach the host")
        );
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}

/// Creates the guest's user with `host` (`None`: not a macOS guest, refuse with 2). Exits 0
/// when the host got the summary and the user is ready (made now, or before), 1 when a step
/// failed, the run could not start or the summary never arrived.
fn mkuser_cmd(host: Option<&dyn mkuser::MkUserHost>, args: &mkuser::MkUserArgs) -> ExitCode {
    let Some(host) = host else {
        eprintln!("kbf-guest: mkuser runs inside a macOS guest");
        return ExitCode::from(2);
    };
    let done = mkuser::run(
        host,
        &mkuser::Config::from(args),
        &args.name,
        &mut std::io::stderr(),
    );
    let sent = !done
        .summary
        .undelivered
        .iter()
        .any(|n| n == mkuser::SUMMARY_NAME);
    if done.summary.ok && sent {
        return ExitCode::SUCCESS;
    }
    eprintln!(
        "kbf-guest: mkuser: the user is not ready ({})",
        done.summary
            .note
            .as_deref()
            .unwrap_or("see the step frames the host received")
    );
    ExitCode::FAILURE
}

/// The host `mkuser` uses: the real guest on macOS, nothing elsewhere.
#[cfg(target_os = "macos")]
fn real_mkuser_host() -> Option<Box<dyn mkuser::MkUserHost>> {
    Some(Box::new(js_guest::mkuser_host::RealMkUserHost::new()))
}

#[cfg(not(target_os = "macos"))]
fn real_mkuser_host() -> Option<Box<dyn mkuser::MkUserHost>> {
    None
}

/// The host `sim` uses: the real guest on macOS, nothing elsewhere.
#[cfg(target_os = "macos")]
fn real_sim_host() -> Option<Box<dyn sim::SimHost>> {
    Some(Box::new(js_guest::sim_host::RealSimHost::new()))
}

#[cfg(not(target_os = "macos"))]
fn real_sim_host() -> Option<Box<dyn sim::SimHost>> {
    None
}

/// Runs the shutdown listener with `daemon` (`None`: not a macOS guest, refuse with 2).
fn shutdown_cmd(daemon: Option<&dyn shutdown::Daemon>, port: u32) -> ExitCode {
    let Some(daemon) = daemon else {
        eprintln!("kbf-guest: shutdown-listen runs inside a macOS guest");
        return ExitCode::from(2);
    };
    match daemon.run(port, &mut std::io::stderr()) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("kbf-guest: {e}");
            ExitCode::FAILURE
        }
    }
}

/// The daemon `shutdown-listen` runs: the real guest on macOS, nothing elsewhere.
#[cfg(target_os = "macos")]
fn real_shutdown_daemon() -> Option<Box<dyn shutdown::Daemon>> {
    Some(Box::new(js_guest::shutdown_host::SystemDaemon))
}

#[cfg(not(target_os = "macos"))]
fn real_shutdown_daemon() -> Option<Box<dyn shutdown::Daemon>> {
    None
}

/// Diagnoses the share with `diagnoser` (`None`: not a macOS guest, refuse with 2).
fn diag_cmd(diagnoser: Option<&dyn diag::DiagHost>, args: &diag::DiagArgs) -> ExitCode {
    let Some(diagnoser) = diagnoser else {
        eprintln!("kbf-guest: probe-diag runs inside a macOS guest");
        return ExitCode::from(2);
    };
    let report = diag::diagnose(diagnoser, args);
    diag::emit(&report, &args.share, &mut std::io::stdout());
    diag::deliver(diagnoser, args.vsock_port, &report, &mut std::io::stderr());
    ExitCode::SUCCESS
}

/// The diagnoser `probe-diag` uses: the real guest on macOS, nothing elsewhere.
#[cfg(target_os = "macos")]
fn real_diagnoser() -> Option<Box<dyn diag::DiagHost>> {
    Some(Box::new(js_guest::probe_host::SystemHost))
}

#[cfg(not(target_os = "macos"))]
fn real_diagnoser() -> Option<Box<dyn diag::DiagHost>> {
    None
}

/// Mounts the share `args` names with `mounter` (`None`: not a macOS guest, refuse with 2).
fn mount_cmd(mounter: Option<&dyn mount::Mounter>, args: &mount::MountArgs) -> ExitCode {
    let Some(mounter) = mounter else {
        eprintln!("kbf-guest: mount-share runs inside a macOS guest");
        return ExitCode::from(2);
    };
    match mount::mount_share(mounter, args, &mut std::io::stderr()) {
        Ok(_) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("kbf-guest: {e}");
            ExitCode::FAILURE
        }
    }
}

/// The mounter `mount-share` uses: the real guest on macOS, nothing elsewhere.
#[cfg(target_os = "macos")]
fn real_mounter() -> Option<Box<dyn mount::Mounter>> {
    Some(Box::new(js_guest::probe_host::SystemHost))
}

#[cfg(not(target_os = "macos"))]
fn real_mounter() -> Option<Box<dyn mount::Mounter>> {
    None
}

/// The host the probes ask: the real guest on macOS, nothing elsewhere.
#[cfg(target_os = "macos")]
fn real_probe_host() -> Option<Box<dyn probe::Host>> {
    Some(Box::new(js_guest::probe_host::SystemHost))
}

#[cfg(not(target_os = "macos"))]
fn real_probe_host() -> Option<Box<dyn probe::Host>> {
    None
}

/// Runs a probe against `host` and delivers its answer as `kind`: over vsock `port` first,
/// into `out` in the share when that fails (every attempt is logged on stderr); `None` for
/// the host means this is not a macOS guest: refuse with 2.
fn probe_cmd(
    host: Option<&dyn probe::Host>,
    out: &std::path::Path,
    kind: Kind,
    port: u32,
    run: impl FnOnce(&dyn probe::Host) -> Result<serde_json::Value, String>,
) -> ExitCode {
    let Some(host) = host else {
        eprintln!("kbf-guest: the probe subcommands run inside a macOS guest");
        return ExitCode::from(2);
    };
    eprintln!("{}", probe::started_line(host, out));
    let written = run(host).and_then(|v| {
        probe::deliver(host, port, kind, out, &v, &mut std::io::stderr())
            .map_err(|e| format!("write {}: {e}", out.display()))
    });
    match written {
        Ok(_) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("kbf-guest: {e}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
#[path = "main_tests.rs"]
mod tests;
