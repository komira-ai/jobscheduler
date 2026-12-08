//! Dispatch: runs the command the line names and prints its JSON.

use std::io::{BufRead, Write};
use std::path::Path;
use std::process::ExitCode;
use std::time::Duration;

use crate::cli::{BenchArgs, Cli, Cmd, Common, Gate, ImageCmd, ProbeArgs};
use crate::image::{BaseArgs, SetupArgs};
use crate::probe::{Ctx, Timing};
use crate::report::{Report, Status};
use crate::system::System;
use crate::{bench, e3, gates, image, matrix, prime};

/// The name the command line gave `cmd`, as the refusal without a `System` says it.
pub(crate) fn name_of(cmd: &Cmd) -> &'static str {
    match cmd {
        Cmd::Probe(_) => "probe",
        Cmd::ProbeBench(_) => "probe-bench",
        Cmd::Image(_) => "image",
        Cmd::VmRun { .. } => "vm-run",
        Cmd::Lease { .. } => "lease",
    }
}

fn context<'a>(
    sys: &'a dyn System,
    common: &Common,
    timing: Timing,
    keep: bool,
    roots: &matrix::Roots,
) -> Result<Ctx<'a>, String> {
    std::fs::create_dir_all(&common.work_dir)
        .map_err(|e| format!("create {}: {e}", common.work_dir.display()))?;
    // Absolute, because a helper started as another user need not share the directory.
    let work = std::path::absolute(&common.work_dir).unwrap_or(common.work_dir.clone());
    let base = common.base.clone().unwrap_or_else(|| work.join("base"));
    Ok(Ctx {
        sys,
        work,
        base,
        guest_binary: common.guest_binary.clone(),
        keep,
        graphics: !common.headless,
        matrix: !common.no_matrix,
        matrix_roots: roots.clone(),
        timing,
    })
}

fn probe(sys: &dyn System, args: &ProbeArgs, timing: Timing, roots: &matrix::Roots) -> Report {
    if args.graphics.is_some() && args.gate != Gate::E3 {
        return Report::error("probe", "--graphics applies to the e3 probe only");
    }
    match context(sys, &args.common, timing, args.keep, roots) {
        Ok(ctx) => match (args.gate, args.graphics) {
            (Gate::E3, Some(mode)) => e3::e3(&ctx, mode),
            _ => gates::run(&ctx, args.gate, args.run_as_uid),
        },
        Err(e) => Report::error("probe", e),
    }
}

/// `image prime`: the base is the work directory, so the share and the frames land inside it.
fn prime_cmd(
    sys: &dyn System,
    base: &Path,
    guest_binary: &Path,
    deadline: Duration,
    timing: Timing,
    roots: &matrix::Roots,
) -> Report {
    let work = std::path::absolute(base).unwrap_or(base.to_owned());
    let ctx = Ctx {
        sys,
        work: work.clone(),
        base: work,
        guest_binary: Some(guest_binary.to_owned()),
        keep: false,
        graphics: true,
        matrix: false,
        matrix_roots: roots.clone(),
        timing,
    };
    prime::prime(&ctx, deadline)
}

fn bench_cmd(sys: &dyn System, args: &BenchArgs, timing: Timing, roots: &matrix::Roots) -> Report {
    match context(sys, &args.common, timing, false, roots) {
        Ok(ctx) => bench::run(&ctx, args.runs),
        Err(e) => Report::error("probe-bench", e),
    }
}

/// Runs the command. `sys` is `None` where there is no hypervisor to drive (a platform
/// other than macOS): everything but `--help` and `--version` then refuses with status 2,
/// except `lease` on Linux, which drives Firecracker and needs no [`System`].
pub fn run(
    cli: Cli,
    sys: Option<&dyn System>,
    timing: Timing,
    input: &mut (dyn BufRead + Send),
    out: &mut dyn Write,
    err: &mut dyn Write,
) -> ExitCode {
    run_in(cli, sys, timing, &matrix::Roots::host(), input, out, err)
}

/// [`run`] with the share matrix's directories outside the work directory made under
/// `roots` (the host's own in a real run; a test's scratch directory in a test).
pub(crate) fn run_in(
    cli: Cli,
    sys: Option<&dyn System>,
    timing: Timing,
    roots: &matrix::Roots,
    input: &mut (dyn BufRead + Send),
    out: &mut dyn Write,
    err: &mut dyn Write,
) -> ExitCode {
    let Some(sys) = sys else {
        // Linux serves the lease mode without a `System`: its VMs are Firecracker's, not
        // Virtualization.framework's.
        #[cfg(target_os = "linux")]
        if let Cmd::Lease { store } = &cli.command {
            return lease(store, input, out, err);
        }
        let _ = writeln!(
            err,
            "js-vmm: `{}` needs macOS with Virtualization.framework (the commands that touch a VM run on macOS only)",
            name_of(&cli.command)
        );
        return ExitCode::from(2);
    };
    let report = match &cli.command {
        Cmd::VmRun { spec } => return vm_run(sys, spec, err),
        Cmd::Lease { store } => return lease(store, input, out, err),
        Cmd::Probe(args) => probe(sys, args, timing, roots),
        Cmd::ProbeBench(args) => bench_cmd(sys, args, timing, roots),
        Cmd::Image(ImageCmd::Base {
            ipsw,
            sha256,
            out,
            disk_gib,
            cpus,
            memory_mib,
            offline_setup,
            guest_binary,
        }) => image::base(
            sys,
            &BaseArgs {
                ipsw: ipsw.clone(),
                sha256: sha256.clone(),
                out: out.clone(),
                disk_gib: *disk_gib,
                cpus: *cpus,
                memory_mib: *memory_mib,
                offline_setup: *offline_setup,
                guest_binary: guest_binary.clone(),
            },
        ),
        Cmd::Image(ImageCmd::Setup {
            base,
            guest_binary,
            xcode,
            sim_runtimes,
            sim_app,
            sim_tests,
            allow_external_links,
            guest_user,
        }) => image::setup(
            sys,
            base,
            &SetupArgs {
                guest_binary: guest_binary.clone(),
                xcode: xcode.clone(),
                sim_runtimes: sim_runtimes.clone(),
                sim_app: sim_app.clone(),
                sim_tests: sim_tests.clone(),
                allow_external_links: *allow_external_links,
                guest_user: guest_user.clone(),
            },
        ),
        Cmd::Image(ImageCmd::Prime {
            base,
            guest_binary,
            deadline_secs,
            shutdown_secs,
        }) => prime_cmd(
            sys,
            base,
            guest_binary,
            Duration::from_secs(*deadline_secs),
            Timing {
                shutdown_timeout: Duration::from_secs(*shutdown_secs),
                ..timing
            },
            roots,
        ),
        Cmd::Image(ImageCmd::Harvest { bundle, out }) => image::harvest(sys, bundle, out),
    };
    let failed = report.status == Status::Error;
    let _ = writeln!(out, "{}", report.on_host(sys.host_facts()).to_line());
    if failed {
        ExitCode::FAILURE
    } else {
        ExitCode::SUCCESS
    }
}

/// The helper mode: its events go to stdout as the VM runs.
fn vm_run(sys: &dyn System, spec: &Path, err: &mut dyn Write) -> ExitCode {
    let parsed = std::fs::read_to_string(spec)
        .map_err(|e| format!("read {}: {e}", spec.display()))
        .and_then(|t| serde_json::from_str(&t).map_err(|e| format!("{}: {e}", spec.display())));
    match parsed.and_then(|s| sys.run_vm_helper(&s)) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            let _ = writeln!(err, "js-vmm vm-run: {e}");
            ExitCode::FAILURE
        }
    }
}

/// The lease mode: serves the driver of the VMs of `store` (over this machine's own
/// [`System`], whose VM helper is this binary) until `input` ends. It first puts a nice below
/// 0, the agent's, back at 0 ([`crate::real::behind_the_agent`]), for itself and the helpers.
#[cfg(target_os = "macos")]
fn lease(
    store: &Path,
    input: &mut (dyn BufRead + Send),
    out: &mut dyn Write,
    err: &mut dyn Write,
) -> ExitCode {
    if let Err(e) = crate::real::behind_the_agent() {
        let _ = writeln!(err, "js-vmm lease: the nice: {e}");
        return ExitCode::FAILURE;
    }
    let real = crate::real::RealSystem::new();
    let driver = crate::lease_system::SystemDriver::new(real, store.to_owned());
    match js_vm_lease::protocol::serve(&driver, input, out) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            let _ = writeln!(err, "js-vmm lease: {e}");
            ExitCode::FAILURE
        }
    }
}

/// The lease mode on Linux: serves the driver of the VMs of `store` over this machine's own
/// host (the jailer, Firecracker and the disk tools) until `input` ends. The helper runs as
/// root, as the agent does; it does not change its nice.
#[cfg(target_os = "linux")]
fn lease(
    store: &Path,
    input: &mut (dyn BufRead + Send),
    out: &mut dyn Write,
    err: &mut dyn Write,
) -> ExitCode {
    let driver = crate::lease_linux::LinuxDriver::new(
        crate::lease_linux_host::RealVmHost::new(),
        store.to_owned(),
    );
    match js_vm_lease::protocol::serve(&driver, input, out) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            let _ = writeln!(err, "js-vmm lease: {e}");
            ExitCode::FAILURE
        }
    }
}

/// The lease mode on a platform with neither: reached only with a test's [`System`], there
/// is no real VM to serve.
#[cfg(not(any(target_os = "macos", target_os = "linux")))]
fn lease(
    _store: &Path,
    _input: &mut (dyn BufRead + Send),
    _out: &mut dyn Write,
    err: &mut dyn Write,
) -> ExitCode {
    let _ = writeln!(err, "js-vmm lease: VM leases run on macOS only");
    ExitCode::from(2)
}
