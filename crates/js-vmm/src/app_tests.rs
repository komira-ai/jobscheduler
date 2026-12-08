//! Dispatch: what each command line does with a fake host.

use clap::Parser;
use serde_json::Value;
use std::path::PathBuf;

use crate::app::{run, run_in};
use crate::cli::{Cli, Cmd, Gate, ImageCmd};
use crate::fake::{FakeSystem, host_roots, names_in, tmp, work_with_base};
use crate::matrix::Roots;
use crate::probe::Timing;

fn go(sys: Option<&FakeSystem>, args: &[&str]) -> (String, String, String) {
    let (_host, roots) = host_roots("app");
    go_in(sys, &roots, args)
}

/// Runs `args` with the share matrix's outside directories under `roots`. Without a
/// system it goes through [`run`] itself, which refuses before it uses them.
fn go_in(sys: Option<&FakeSystem>, roots: &Roots, args: &[&str]) -> (String, String, String) {
    let cli = Cli::parse_from(std::iter::once("js-vmm").chain(args.iter().copied()));
    let (mut out, mut err) = (Vec::new(), Vec::new());
    let (input, timing) = (&mut std::io::empty(), Timing::instant());
    let code = match sys {
        None => run(cli, None, timing, input, &mut out, &mut err),
        Some(s) => run_in(cli, Some(s), timing, roots, input, &mut out, &mut err),
    };
    (
        format!("{code:?}"),
        String::from_utf8(out).expect("utf8"),
        String::from_utf8(err).expect("utf8"),
    )
}

const OK: &str = "ExitCode(unix_exit_status(0))";
const FAILED: &str = "ExitCode(unix_exit_status(1))";
const REFUSED: &str = "ExitCode(unix_exit_status(2))";

/// Catches a platform with no hypervisor running a subcommand: each one refuses with
/// status 2 and names itself, and prints nothing on stdout.
#[test]
fn without_a_hypervisor_every_subcommand_refuses() {
    for (args, name) in [
        (vec!["probe", "g1", "--work-dir", "/nonexistent"], "probe"),
        (
            vec!["probe-bench", "--work-dir", "/nonexistent"],
            "probe-bench",
        ),
        (
            vec![
                "image",
                "base",
                "--ipsw",
                "x",
                "--sha256",
                "y",
                "--out",
                "/nonexistent/o",
            ],
            "image",
        ),
        (vec!["vm-run", "--spec", "/nonexistent"], "vm-run"),
    ] {
        let (code, out, err) = go(None, &args);
        assert_eq!(code, REFUSED, "{name}");
        assert!(out.is_empty(), "{name}: {out}");
        assert!(
            err.contains(&format!("`{name}` needs macOS")),
            "{name}: {err}"
        );
    }
}

/// Catches arguments that do not reach the gate: the gate name, the work directory, the
/// base and the user id.
#[test]
fn probe_prints_one_json_object_for_the_gate_asked() {
    let work = work_with_base("app-probe");
    let sys = FakeSystem::new();
    let (code, out, _) = go(
        Some(&sys),
        &[
            "probe",
            "G5",
            "--work-dir",
            work.to_str().expect("path"),
            "--run-as-uid",
            "9",
        ],
    );
    assert_eq!(code, OK);
    assert_eq!(out.lines().count(), 1);
    let v: Value = serde_json::from_str(&out).expect("json");
    assert_eq!(v["probe"], "g5");
    assert_eq!(v["host"]["arch"], "arm64");
    assert_eq!(v["details"]["throwaway_uid"], 9);
}

/// Catches `--base` ignored, and a work directory that cannot be made going unreported
/// (exit status 1 with the error as JSON).
#[test]
fn probe_takes_a_base_elsewhere_and_reports_an_unusable_work_directory() {
    let work = work_with_base("app-base");
    let elsewhere = tmp("app-elsewhere");
    let sys = FakeSystem::new();
    let (code, out, _) = go(
        Some(&sys),
        &[
            "probe",
            "p6",
            "--work-dir",
            elsewhere.to_str().expect("p"),
            "--base",
            work.join("base").to_str().expect("p"),
        ],
    );
    assert_eq!(code, OK);
    assert_eq!(
        serde_json::from_str::<Value>(&out).expect("json")["details"]["boot"]["booted"],
        true
    );
    let file = elsewhere.join("afile");
    std::fs::write(&file, "x").expect("file");
    let blocked = file.join("sub");
    let blocked = blocked.to_str().expect("p");
    for args in [
        vec!["probe", "g1", "--work-dir", blocked],
        vec!["probe-bench", "--work-dir", blocked],
    ] {
        let (code, out, _) = go(Some(&sys), &args);
        assert_eq!(code, FAILED, "{args:?}");
        let v: Value = serde_json::from_str(&out).expect("json");
        assert_eq!(v["status"], "error");
        assert!(
            v["reason"].as_str().expect("text").contains("create"),
            "{v}"
        );
    }
}

/// Catches `--runs` ignored.
#[test]
fn probe_bench_takes_the_run_count() {
    let work = work_with_base("app-bench");
    let sys = FakeSystem::new();
    for _ in 0..4 {
        sys.script(
            crate::fake::Script::booted()
                .with_guest_file(crate::guest::READY_SYSTEM, "{}")
                .with_guest_file(crate::guest::READY_LOGIN, "{}"),
        );
    }
    let (code, out, _) = go(
        Some(&sys),
        &[
            "probe-bench",
            "--work-dir",
            work.to_str().expect("p"),
            "--runs",
            "2",
        ],
    );
    assert_eq!(code, OK);
    let v: Value = serde_json::from_str(&out).expect("json");
    assert_eq!(v["details"]["warm"]["runs"], 2);
    assert_eq!(sys.starts.borrow().len(), 4);
}

/// Catches the image arguments not reaching the builder, and a refused image exiting 0.
#[test]
fn image_base_passes_its_arguments_and_a_refusal_exits_1() {
    let dir = tmp("app-image");
    let ipsw = dir.join("r.ipsw");
    std::fs::write(&ipsw, "hello").expect("ipsw");
    let sys = FakeSystem::new();
    let sha = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824";
    let out_dir = dir.join("b");
    let (code, out, _) = go(
        Some(&sys),
        &[
            "image",
            "base",
            "--ipsw",
            ipsw.to_str().expect("p"),
            "--sha256",
            sha,
            "--out",
            out_dir.to_str().expect("p"),
            "--disk-gib",
            "80",
            "--offline-setup",
            "--guest-binary",
            ipsw.to_str().expect("p"),
        ],
    );
    assert_eq!(code, OK, "{out}");
    assert_eq!(sys.installs.borrow()[0].2.disk_gib, 80);
    assert_eq!(sys.offline_calls.borrow().len(), 1);
    let other = dir.join("c");
    let (code, out, _) = go(
        Some(&sys),
        &[
            "image",
            "base",
            "--ipsw",
            ipsw.to_str().expect("p"),
            "--sha256",
            &"0".repeat(64),
            "--out",
            other.to_str().expect("p"),
        ],
    );
    assert_eq!(code, FAILED);
    assert_eq!(
        serde_json::from_str::<Value>(&out).expect("json")["status"],
        "error"
    );
    assert!(!other.exists());
}

/// Catches the helper mode failing silently: a spec it cannot read or parse, and a
/// helper that errors, exit 1 with the reason on stderr; a good spec reaches the helper.
#[test]
fn vm_run_reads_the_spec_file_and_reports_failures_on_stderr() {
    let dir = tmp("app-vmrun");
    let sys = FakeSystem::new();
    let spec = dir.join("s.json");
    std::fs::write(
        &spec,
        serde_json::to_vec(&crate::spec::VmSpec::minimal("/b".into())).expect("json"),
    )
    .expect("spec");
    let (code, out, err) = go(Some(&sys), &["vm-run", "--spec", spec.to_str().expect("p")]);
    assert_eq!((code.as_str(), out.as_str(), err.as_str()), (OK, "", ""));
    assert_eq!(sys.helper_specs.borrow()[0].bundle.to_str(), Some("/b"));
    *sys.helper.borrow_mut() = Err("config invalid".into());
    let (code, _, err) = go(Some(&sys), &["vm-run", "--spec", spec.to_str().expect("p")]);
    assert_eq!(code, FAILED);
    assert!(err.contains("config invalid"), "{err}");
    let (code, _, err) = go(
        Some(&sys),
        &["vm-run", "--spec", dir.join("none").to_str().expect("p")],
    );
    assert_eq!(code, FAILED);
    assert!(err.contains("read"), "{err}");
    std::fs::write(&spec, "{").expect("bad");
    let (code, _, err) = go(Some(&sys), &["vm-run", "--spec", spec.to_str().expect("p")]);
    assert_eq!(code, FAILED);
    assert!(err.contains("s.json"), "{err}");
}

/// Catches gate names that the parser does not accept in either case, the `p5` alias,
/// and a default run count other than twenty.
#[test]
fn the_command_line_parses_gates_in_any_case_and_defaults_to_twenty_runs() {
    for (name, gate) in [
        ("g1", Gate::G1),
        ("G2", Gate::G2),
        ("g3", Gate::G3),
        ("P5", Gate::G5),
        ("g5", Gate::G5),
        ("E1", Gate::E1),
        ("p0", Gate::P0),
        ("P2", Gate::P2),
        ("p6", Gate::P6),
    ] {
        let cli = Cli::parse_from(["js-vmm", "probe", name, "--work-dir", "w"]);
        assert!(
            matches!(&cli.command, Cmd::Probe(a) if a.gate == gate),
            "{name}"
        );
    }
    assert!(Cli::try_parse_from(["js-vmm", "probe", "g4", "--work-dir", "w"]).is_err());
    let cli = Cli::parse_from(["js-vmm", "probe-bench", "--work-dir", "w"]);
    assert!(matches!(&cli.command, Cmd::ProbeBench(a) if a.runs == 20));
    let cli = Cli::parse_from([
        "js-vmm", "image", "base", "--ipsw", "a", "--sha256", "b", "--out", "c",
    ]);
    assert!(matches!(
        &cli.command,
        Cmd::Image(ImageCmd::Base {
            disk_gib: 64,
            offline_setup: false,
            ..
        })
    ));
}

/// Catches `image setup` not reaching the setup step (it needs root, so as a user it says
/// what is missing and exits 0), a `--disk-gib` outside the range the parser accepts, and
/// the subcommand not parsing.
#[test]
fn image_setup_runs_the_offline_write_and_disk_size_is_bounded() {
    let work = work_with_base("app-setup");
    let base = work.join("base");
    let sys = FakeSystem::new();
    let args = ["image", "setup", "--base", base.to_str().expect("p")];
    let (code, out, _) = go(Some(&sys), &args);
    assert_eq!(code, OK);
    assert_eq!(
        serde_json::from_str::<Value>(&out).expect("json")["status"],
        "needs-manual"
    );
    sys.uid.set(0);
    // Without the guest binary nothing is written: the mount daemon would have nothing to run.
    let (code, out, _) = go(Some(&sys), &args);
    assert_eq!(code, OK, "{out}");
    let v: Value = serde_json::from_str(&out).expect("json");
    assert!(
        v["reason"].as_str().expect("r").contains("--guest-binary"),
        "{out}"
    );
    assert!(sys.offline_calls.borrow().is_empty());
    let bin = work.join("guest-src");
    std::fs::write(&bin, "bin").expect("bin");
    let with = [
        "image",
        "setup",
        "--base",
        base.to_str().expect("p"),
        "--guest-binary",
        bin.to_str().expect("p"),
    ];
    let (code, out, _) = go(Some(&sys), &with);
    assert_eq!(code, OK, "{out}");
    assert_eq!(sys.offline_calls.borrow()[0].0, base.join("disk.img"));
    assert!(
        sys.offline_calls.borrow()[0]
            .1
            .contains(&"usr/local/libexec/kbf-guest".to_owned())
    );
    for bad in ["0", "31", "4097", "-1"] {
        assert!(
            Cli::try_parse_from([
                "js-vmm",
                "image",
                "base",
                "--ipsw",
                "a",
                "--sha256",
                "b",
                "--out",
                "c",
                "--disk-gib",
                bad,
            ])
            .is_err(),
            "{bad}"
        );
    }
    for good in ["32", "4096"] {
        assert!(
            Cli::try_parse_from([
                "js-vmm",
                "image",
                "base",
                "--ipsw",
                "a",
                "--sha256",
                "b",
                "--out",
                "c",
                "--disk-gib",
                good,
            ])
            .is_ok(),
            "{good}"
        );
    }
}

/// Catches the default dropping the graphics device (a headless guest crash-loops its
/// window server), `--headless` not reaching the pair (E1's first arm is headless either
/// way), `--keep` not reaching the probe context (the clones would be removed), the
/// matrix roots not reaching it (its shared-place variants would not be made, or would
/// be kept), and a harvest whose two paths are swapped on the way to the system.
#[test]
fn e1_flags_and_the_harvest_verb_reach_their_steps() {
    let work = work_with_base("app-e1");
    let (_host, roots) = host_roots("app-e1");
    let sys = FakeSystem::new();
    let bin = work.join("guest-src");
    std::fs::write(&bin, "bin").expect("bin");
    let (code, out, _) = go_in(
        Some(&sys),
        &roots,
        &[
            "probe",
            "e1",
            "--work-dir",
            work.to_str().expect("p"),
            "--guest-binary",
            bin.to_str().expect("p"),
            "--keep",
        ],
    );
    assert_eq!(code, OK, "{out}");
    let v: Value = serde_json::from_str(&out).expect("json");
    assert_eq!(v["probe"], "e1");
    assert_eq!(v["details"]["clones_kept"], true);
    let graphics: Vec<bool> = sys
        .starts
        .borrow()
        .iter()
        .map(|(s, _)| s.graphics)
        .collect();
    assert_eq!(graphics, [false, true]);
    // The share matrix is on by default, with its shared-place variants made under the
    // roots it was given and removed at the end even under `--keep`.
    assert!(sys.starts.borrow().iter().all(|(s, _)| s.tagged.len() > 2));
    for root in [&roots.tmp, &roots.shared] {
        let attached = sys
            .starts
            .borrow()
            .iter()
            .flat_map(|(s, _)| s.tagged.iter().map(|t| t.path.clone()))
            .filter(|p| p.starts_with(root))
            .count();
        assert_eq!(attached, 2, "one per guest under {}", root.display());
        assert!(names_in(root).is_empty(), "{}", root.display());
    }
    assert!(work.join("e1-x").is_dir());
    let cli = Cli::parse_from(["js-vmm", "probe", "e1", "--work-dir", "w"]);
    assert!(matches!(&cli.command, Cmd::Probe(a) if !a.common.headless && !a.keep));
    let cli = Cli::parse_from(["js-vmm", "probe", "e1", "--work-dir", "w", "--headless"]);
    assert!(matches!(&cli.command, Cmd::Probe(a) if a.common.headless));
    assert!(
        Cli::try_parse_from(["js-vmm", "probe", "e1", "--work-dir", "w", "--graphics"]).is_err()
    );
    // `--headless` reaches the context of every command that builds one.
    let work2 = work_with_base("app-headless");
    let sys2 = FakeSystem::new();
    let (code, out, _) = go(
        Some(&sys2),
        &[
            "probe",
            "e1",
            "--work-dir",
            work2.to_str().expect("p"),
            "--guest-binary",
            bin.to_str().expect("p"),
            "--headless",
            "--no-matrix",
        ],
    );
    assert_eq!(code, OK, "{out}");
    assert!(sys2.starts.borrow().iter().all(|(s, _)| !s.graphics));
    assert!(
        sys2.starts
            .borrow()
            .iter()
            .all(|(s, _)| s.tagged.len() == 2),
        "no matrix"
    );
    let bundle = work.join("e1-x");
    let harvested = work.join("h");
    sys.uid.set(0);
    let (code, out, _) = go(
        Some(&sys),
        &[
            "image",
            "harvest",
            "--bundle",
            bundle.to_str().expect("p"),
            "--out",
            harvested.to_str().expect("p"),
        ],
    );
    assert_eq!(code, OK, "{out}");
    assert_eq!(
        sys.harvest_calls.borrow()[0],
        (bundle.join("disk.img"), harvested)
    );
}

/// Catches sizing and staging flags that do not parse, bounds that let a nonsense size
/// through (the installer would then fail hours in), a repeatable `--sim-runtime` that
/// keeps only one value, and a default that changed.
#[test]
fn the_sizing_and_staging_flags_parse_with_bounds() {
    let base = |extra: &[&str]| {
        let mut v = vec![
            "js-vmm", "image", "base", "--ipsw", "a", "--sha256", "b", "--out", "c",
        ];
        v.extend_from_slice(extra);
        Cli::try_parse_from(v)
    };
    let cli = base(&["--cpus", "6", "--memory-mib", "16384", "--disk-gib", "200"]).expect("parse");
    assert!(matches!(
        &cli.command,
        Cmd::Image(ImageCmd::Base {
            cpus: Some(6),
            memory_mib: Some(16384),
            disk_gib: 200,
            ..
        })
    ));
    let cli = base(&[]).expect("parse");
    assert!(matches!(
        &cli.command,
        Cmd::Image(ImageCmd::Base {
            cpus: None,
            memory_mib: None,
            disk_gib: 64,
            ..
        })
    ));
    for bad in [
        ["--cpus", "0"],
        ["--cpus", "1"],
        ["--cpus", "65"],
        ["--memory-mib", "0"],
        ["--memory-mib", "4095"],
        ["--memory-mib", "524289"],
        ["--cpus", "x"],
    ] {
        assert!(base(&bad).is_err(), "{bad:?}");
    }
    let cli = Cli::try_parse_from([
        "js-vmm",
        "image",
        "setup",
        "--base",
        "b",
        "--xcode",
        "/x/Xcode.app",
        "--sim-runtime",
        "a.dmg",
        "--sim-runtime",
        "b.dmg",
        "--allow-external-links",
    ])
    .expect("parse");
    match &cli.command {
        Cmd::Image(ImageCmd::Setup {
            xcode,
            sim_runtimes,
            allow_external_links,
            guest_binary,
            ..
        }) => {
            assert_eq!(xcode.as_deref(), Some(std::path::Path::new("/x/Xcode.app")));
            assert_eq!(
                sim_runtimes,
                &[PathBuf::from("a.dmg"), PathBuf::from("b.dmg")]
            );
            assert!(*allow_external_links && guest_binary.is_none());
        }
        other => panic!("{other:?}"),
    }
}

/// Catches the sizing flags and the recorded sizes not reaching the installer: the
/// installer must get exactly what was asked, and the base must record what it settled on.
#[test]
fn image_base_passes_the_sizes_to_the_installer_and_records_them() {
    let work = crate::fake::tmp("app-sizing");
    let ipsw = work.join("r.ipsw");
    std::fs::write(&ipsw, "hello").expect("ipsw");
    let sys = FakeSystem::new();
    *sys.install.borrow_mut() =
        Ok(serde_json::json!({"macos_version": "27.0.0", "cpus": 6, "memory_mib": 16384}));
    let out = work.join("out");
    let (code, text, _) = go(
        Some(&sys),
        &[
            "image",
            "base",
            "--ipsw",
            ipsw.to_str().expect("p"),
            "--sha256",
            "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824",
            "--out",
            out.to_str().expect("p"),
            "--cpus",
            "6",
            "--memory-mib",
            "16384",
            "--disk-gib",
            "200",
        ],
    );
    assert_eq!(code, OK, "{text}");
    let sizing = sys.installs.borrow()[0].2;
    assert_eq!(
        (sizing.cpus, sizing.memory_mib, sizing.disk_gib),
        (Some(6), Some(16384), 200)
    );
    let recorded = crate::bundle::recorded_sizing(&out).expect("recorded");
    assert_eq!(
        (recorded.cpus, recorded.memory_mib, recorded.disk_gib),
        (6, 16384, 200)
    );
    // Without flags the installer is told to keep the restore image's needs.
    let out2 = work.join("out2");
    let (code, text, _) = go(
        Some(&sys),
        &[
            "image",
            "base",
            "--ipsw",
            ipsw.to_str().expect("p"),
            "--sha256",
            "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824",
            "--out",
            out2.to_str().expect("p"),
        ],
    );
    assert_eq!(code, OK, "{text}");
    let sizing = sys.installs.borrow()[1].2;
    assert_eq!(
        (sizing.cpus, sizing.memory_mib, sizing.disk_gib),
        (None, None, 64)
    );
}

/// Catches a size record that cannot be read back, one that parses garbage, and a base
/// without a record being treated as an error (bases built before the record exist).
#[test]
fn a_bases_recorded_sizes_round_trip_and_an_old_base_has_none() {
    let dir = crate::fake::tmp("app-recorded");
    assert_eq!(crate::bundle::recorded_sizing(&dir), None);
    let r = crate::bundle::Recorded {
        cpus: 4,
        memory_mib: 8192,
        disk_gib: 120,
    };
    crate::bundle::record_sizing(&dir, &r).expect("write");
    assert_eq!(crate::bundle::recorded_sizing(&dir), Some(r));
    std::fs::write(dir.join(crate::bundle::SIZING), "{\"cpus\": \"many\"}").expect("bad");
    assert_eq!(crate::bundle::recorded_sizing(&dir), None);
}

/// Asserts that the lease mode refuses where no driver exists (neither macOS nor Linux),
/// saying why, with status 2 and nothing on stdout. Catches a host that would answer the
/// agent with a driver that boots nothing.
#[cfg(not(any(target_os = "macos", target_os = "linux")))]
#[test]
fn the_lease_mode_refuses_where_no_driver_exists() {
    let sys = FakeSystem::new();
    let (code, out, err) = go(Some(&sys), &["lease", "--store", "/nonexistent"]);
    assert_eq!(code, REFUSED);
    assert_eq!(out, "");
    assert_eq!(err, "js-vmm lease: VM leases run on macOS only\n");
}

/// Asserts that on Linux the lease mode is served without a `System`: `run` with none
/// answers a `leftovers` line from the store's own runs and jails, and ends with status 0
/// when its input ends. Catches a Linux helper that refuses the lease mode like every other
/// command, or one that serves the Mac's stub.
#[cfg(target_os = "linux")]
#[test]
fn the_lease_mode_serves_the_linux_driver_without_a_system() {
    let store = tmp("app-lease");
    std::fs::create_dir_all(store.join("runs").join("run-7")).expect("run");
    std::fs::create_dir_all(store.join("jail").join("firecracker").join("run-3")).expect("jail");
    let cli = Cli::parse_from(["js-vmm", "lease", "--store", store.to_str().expect("path")]);
    let (mut out, mut err) = (Vec::new(), Vec::new());
    let mut input = std::io::Cursor::new(b"{\"op\":\"leftovers\"}\n".to_vec());
    let code = run(cli, None, Timing::instant(), &mut input, &mut out, &mut err);
    assert_eq!(format!("{code:?}"), OK);
    assert_eq!(String::from_utf8(err).expect("utf8"), "");
    let reply: Value = serde_json::from_slice(&out).expect("one json line");
    assert_eq!(reply["names"], serde_json::json!(["run-3", "run-7"]));
}

/// A writer whose every write fails.
#[cfg(target_os = "linux")]
struct Closed;

#[cfg(target_os = "linux")]
impl std::io::Write for Closed {
    fn write(&mut self, _: &[u8]) -> std::io::Result<usize> {
        Err(std::io::Error::other("the agent closed the pipe"))
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

/// Asserts that on Linux a lease mode whose replies cannot be written ends with status 1
/// and one line on standard error naming the cause. Catches a helper that exits 0 when its
/// agent has gone, or one that fails without saying why.
#[cfg(target_os = "linux")]
#[test]
fn the_lease_mode_fails_when_its_replies_cannot_be_written() {
    let store = tmp("app-lease-closed");
    let cli = Cli::parse_from(["js-vmm", "lease", "--store", store.to_str().expect("path")]);
    let mut err = Vec::new();
    let mut input = std::io::Cursor::new(b"{\"op\":\"leftovers\"}\n".to_vec());
    let code = run(
        cli,
        None,
        Timing::instant(),
        &mut input,
        &mut Closed,
        &mut err,
    );
    assert_eq!(format!("{code:?}"), FAILED);
    assert_eq!(
        String::from_utf8(err).expect("utf8"),
        "js-vmm lease: the agent closed the pipe\n"
    );
}

/// Asserts that on Linux the other commands still refuse without a `System`. Catches the
/// lease mode's early return swallowing every command.
#[cfg(target_os = "linux")]
#[test]
fn on_linux_only_the_lease_mode_runs_without_a_system() {
    let (code, out, err) = go(None, &["vm-run", "--spec", "/nonexistent"]);
    assert_eq!(code, REFUSED);
    assert_eq!(out, "");
    assert!(err.contains("`vm-run` needs macOS"), "{err}");
}

/// Asserts that on Linux the lease mode is served the same when the caller passes a
/// `System` as when it passes none: input that ends at once ends with status 0 and nothing
/// on either stream. Catches a dispatch that serves the lease mode only for a helper
/// without a `System`, or one that refuses it with the Mac's stub.
#[cfg(target_os = "linux")]
#[test]
fn the_lease_mode_serves_the_linux_driver_when_a_system_is_given() {
    let store = tmp("app-lease-system");
    let sys = FakeSystem::new();
    let (code, out, err) = go(
        Some(&sys),
        &["lease", "--store", store.to_str().expect("path")],
    );
    assert_eq!(code, OK);
    assert_eq!(out, "");
    assert_eq!(err, "");
}

/// Asserts that every command line names its command as the refusal says it, the lease
/// mode included. Catches a refusal that names the wrong command.
#[test]
fn each_command_names_itself() {
    for (args, name) in [
        (vec!["lease", "--store", "/s"], "lease"),
        (vec!["vm-run", "--spec", "/s"], "vm-run"),
        (vec!["probe", "g1", "--work-dir", "/w"], "probe"),
        (vec!["probe-bench", "--work-dir", "/w"], "probe-bench"),
        (
            vec![
                "image", "base", "--ipsw", "x", "--sha256", "y", "--out", "/o",
            ],
            "image",
        ),
    ] {
        let cli = Cli::parse_from(std::iter::once("js-vmm").chain(args.iter().copied()));
        assert_eq!(crate::app::name_of(&cli.command), name);
    }
}
