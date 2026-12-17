//! The tests of the subcommand dispatch in `main.rs`: the root refusal, and each
//! subcommand's host (a fake in every test; nothing reaches a real guest).

use super::*;

/// A command line of `kbf-guest` with `args`.
fn cli(args: &[&str]) -> Cli {
    Cli::parse_from(std::iter::once("kbf-guest").chain(args.iter().copied()))
}

/// A `serve` whose token file does not exist, so that it fails (exit 1) if it runs
/// at all.
const SERVE_WITHOUT_A_TOKEN: [&str; 5] = [
    "serve",
    "--unix-socket=/nonexistent/kbf-guest.sock",
    "--token-file=/nonexistent/kbf-guest.token",
    "--inputs=/nonexistent/inputs",
    "--outputs=/nonexistent/outputs",
];

/// Catches a root process that goes on to run its subcommand (defects: the refusal
/// dropped, or answered with another status): given the refusal, `session` and
/// `serve` both exit 2, where without it `session` exits 0 and a `serve` with no
/// token file exits 1, so the status shows the subcommand did not run.
#[test]
fn a_process_that_is_root_exits_2_before_running_its_subcommand() {
    let refusal = || Err("kbf-guest refuses to run as root".to_owned());
    let serve = &SERVE_WITHOUT_A_TOKEN;
    assert_eq!(run(cli(&["session"]), refusal()), ExitCode::from(2));
    assert_eq!(run(cli(serve), refusal()), ExitCode::from(2));
    assert_eq!(run(cli(&["session"]), Ok(())), ExitCode::SUCCESS);
    assert_eq!(run(cli(serve), Ok(())), ExitCode::FAILURE);
}

/// Proves `--root-guest` with a Unix socket is refused with exit 2 and the message, even as
/// root and with the refusal to run as root lifted, and without root too: the flag is not
/// the Mac guest's. Catches a Unix-socket `serve` that runs as root because the flag was
/// given, where the token file would have failed it with 1.
#[test]
fn root_guest_with_a_unix_socket_exits_2() {
    let mut line = vec!["serve", "--root-guest"];
    line.extend(&SERVE_WITHOUT_A_TOKEN[1..]);
    for root in [Err("kbf-guest refuses to run as root".to_owned()), Ok(())] {
        assert_eq!(run(cli(&line), root), ExitCode::from(2));
    }
}

/// The words of the `ExecStart=` line of the Linux guest's unit as the image installs it
/// (`images/vm-guest/files/kbf-guest.service`), its program first: the committed file, read
/// as the test runs, so the line the test parses is the one the guest boots with.
fn unit_line() -> Vec<String> {
    unit_words("ExecStart=")
}

/// The words of the first line of the committed unit that starts with `key`, after it.
fn unit_words(key: &str) -> Vec<String> {
    let unit = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../images/vm-guest/files/kbf-guest.service");
    let text = std::fs::read_to_string(&unit).unwrap();
    let line = text.lines().find_map(|line| line.strip_prefix(key));
    line.unwrap()
        .split_whitespace()
        .map(str::to_owned)
        .collect()
}

/// The guest's device of the fixed drive `id`: its place in `js_guest::mounts::DRIVES`, the
/// order the host lists the drives in `vm.json`.
fn fixed_device(id: &str) -> PathBuf {
    let drives = js_guest::mounts::DRIVES;
    js_guest::mounts::device(drives.iter().position(|d| *d == id).unwrap())
}

/// Proves that `--root-guest` lifts the root refusal for `serve` and for nothing else: a
/// root `serve` with the flag and `--vsock-port` runs on Linux (a missing token file then
/// fails it with 1, not 2), the same without the flag exits 2 with nothing run, and no other
/// subcommand takes the flag, so `session` as root still exits 2. Catches a refusal lifted
/// for every subcommand or by default, a flag that is accepted and ignored, and a flag
/// that lifts the refusal of a subcommand it does not belong to.
#[test]
fn root_guest_lifts_the_root_refusal_for_serve_alone() {
    let refusal = || Err("kbf-guest refuses to run as root".to_owned());
    assert_eq!(
        run(cli(&SERVE_WITHOUT_A_TOKEN), refusal()),
        ExitCode::from(2)
    );

    let vsock = |flag: Option<&'static str>| {
        let mut args = vec!["serve", "--vsock-port=5002"];
        args.extend(flag);
        args.extend(&SERVE_WITHOUT_A_TOKEN[2..]);
        cli(&args)
    };
    let proceeds = if cfg!(target_os = "linux") {
        ExitCode::FAILURE
    } else {
        ExitCode::from(2)
    };
    assert_eq!(run(vsock(Some("--root-guest")), refusal()), proceeds);
    assert_eq!(run(vsock(None), refusal()), ExitCode::from(2));

    assert!(Cli::try_parse_from(["kbf-guest", "session", "--root-guest"]).is_err());
    assert_eq!(run(cli(&["session"]), refusal()), ExitCode::from(2));
}

/// Proves `--workdir` with a Unix socket is refused with exit 2 before anything runs, as
/// root and not, and that the same flag with the dial is not refused (a missing token file
/// then fails it with 1 on Linux). Catches a Mac guest that takes the flag and works
/// somewhere other than the inputs share, where the token file would have failed it with 1.
#[test]
fn workdir_with_a_unix_socket_exits_2() {
    let mut line = vec!["serve", "--workdir=/work"];
    line.extend(&SERVE_WITHOUT_A_TOKEN[1..]);
    for root in [Err("kbf-guest refuses to run as root".to_owned()), Ok(())] {
        assert_eq!(run(cli(&line), root), ExitCode::from(2));
    }
    let mut dialed = vec![
        "serve",
        "--root-guest",
        "--vsock-port=5002",
        "--workdir=/work",
    ];
    dialed.extend(&SERVE_WITHOUT_A_TOKEN[2..]);
    let proceeds = if cfg!(target_os = "linux") {
        ExitCode::FAILURE
    } else {
        ExitCode::from(2)
    };
    assert_eq!(run(cli(&dialed), Ok(())), proceeds);
}

/// Proves the committed unit's own command line runs the program the image installs and
/// parses, with every flag landing in its own field (`--workdir` giving `/work`), and names
/// the seed, inputs and outputs disks by their places among the drives the host attaches.
/// Catches a flag renamed or dropped in the unit or in the program alone (the unit would then
/// fail at boot, in a guest no test sees), a disk named under `/dev/disk/by-id` (Firecracker
/// gives no drive id as a serial, so the agent would wait for a device that never comes), and
/// the two transports being accepted together or neither being required.
#[test]
fn the_units_command_line_parses_and_one_transport_is_required() {
    let line = unit_line();
    assert_eq!(line[0], "/usr/local/bin/kbf-guest");
    let Cmd::Serve {
        unix_socket,
        vsock_port,
        token_file,
        inputs,
        outputs,
        inputs_disk,
        outputs_disk,
        workdir,
        root_guest,
    } = Cli::parse_from(&line).command
    else {
        panic!("not serve");
    };
    assert_eq!(unix_socket, None);
    assert_eq!(vsock_port, Some(5002));
    assert_eq!(token_file, fixed_device("seed"));
    assert_eq!(token_file, PathBuf::from("/dev/vdc"));
    assert_eq!(inputs, PathBuf::from("/inputs"));
    assert_eq!(outputs, PathBuf::from("/outputs"));
    assert_eq!(inputs_disk, Some(fixed_device("inputs")));
    assert_eq!(outputs_disk, Some(fixed_device("outputs")));
    assert_eq!(workdir, Some(PathBuf::from("/work")));
    assert!(root_guest);

    let both = ["kbf-guest", "serve", "--unix-socket=/s", "--vsock-port=1"];
    let neither = ["kbf-guest", "serve"];
    let rest = ["--token-file=/t", "--inputs=/i", "--outputs=/o"];
    for head in [&both[..], &neither[..]] {
        let args = head.iter().chain(&rest).copied();
        assert!(Cli::try_parse_from(args).is_err(), "{head:?}");
    }
}

/// Proves the unit waits for, and is bound to, the systemd device units of exactly the three
/// disks its command line reads: the seed, inputs and outputs disks at their places among the
/// drives. Catches a unit bound to a device that never appears, which leaves the agent
/// unstarted (`inactive (dead)`) and the host waiting for the guest until its ready timeout,
/// with nothing on the console.
#[test]
fn the_unit_waits_for_the_devices_of_the_disks_it_reads() {
    let units: Vec<String> = ["seed", "inputs", "outputs"]
        .iter()
        .map(|id| {
            let device = fixed_device(id);
            format!(
                "dev-{}.device",
                device.file_name().unwrap().to_str().unwrap()
            )
        })
        .collect();
    assert_eq!(
        units,
        ["dev-vdc.device", "dev-vdd.device", "dev-vde.device"]
    );
    assert_eq!(unit_words("BindsTo="), units);
    let mut after = units.clone();
    after.push("local-fs.target".to_owned());
    assert_eq!(unit_words("After="), after);
}

fn h() -> H {
    H(std::cell::Cell::new(false), false)
}

/// A host whose vsock acknowledges every frame.
fn h_acking() -> H {
    H(std::cell::Cell::new(false), true)
}

/// A host that answers every question; the flag is whether its vsock works.
struct H(std::cell::Cell<bool>, bool);

impl probe::Host for H {
    fn ids(&self) -> (u32, u32) {
        (1, 1)
    }
    fn session(&self) -> String {
        "System".to_owned()
    }
    fn exists(&self, _: &std::path::Path) -> bool {
        self.0.get()
    }
    fn process_running(&self, _: &str) -> bool {
        true
    }
    fn vsock(&self, _: u32) -> serde_json::Value {
        serde_json::json!(null)
    }
    fn send_frame(
        &self,
        _: u32,
        _: &js_guest::frame::Frame,
    ) -> Result<(), js_guest::frame::SendError> {
        if self.1 {
            Ok(())
        } else {
            Err(js_guest::frame::SendError::Unavailable("no device".into()))
        }
    }
    fn console(&self, _: &str) -> serde_json::Value {
        serde_json::json!(null)
    }
    fn mount_tag(&self, _: &str, _: &std::path::Path) -> serde_json::Value {
        serde_json::json!(null)
    }
    fn automount(&self, _: &std::path::Path) -> serde_json::Value {
        serde_json::json!(null)
    }
    fn pause(&self, _: std::time::Duration) {
        self.0.set(true);
    }
}

/// Catches a probe whose answer is not written, and a failed probe or write that
/// exits 0.
#[test]
fn probe_cmd_writes_the_answer_or_fails() {
    let dir = crate::test_dir::TestDir::under(std::env::temp_dir(), "kbf-guest-main-ok");
    let out = dir.join("r.json");
    let ok = |_: &dyn probe::Host| Ok(serde_json::json!({"k": 1}));
    let go = |host: Option<&dyn probe::Host>,
              out: &std::path::Path,
              run: fn(&dyn probe::Host) -> Result<serde_json::Value, String>| {
        probe_cmd(host, out, Kind::Result, 5000, run)
    };
    assert_eq!(go(Some(&h()), &out, ok), ExitCode::SUCCESS);
    assert!(out.exists());
    assert_eq!(
        go(Some(&h()), &out, |_| Err("no".into())),
        ExitCode::FAILURE
    );
    assert_eq!(go(Some(&h()), &dir.join("x/r.json"), ok), ExitCode::FAILURE);
    assert_eq!(go(None, &out, ok), ExitCode::from(2));
}

/// Catches a probe that writes into the share although the host acknowledged its
/// answer over vsock (both markers and results), and one that exits non-zero then.
#[test]
fn probes_deliver_over_vsock_and_leave_the_share_alone() {
    let dir = crate::test_dir::TestDir::under(std::env::temp_dir(), "kbf-guest-main-vsock");
    let refusal = || Err("kbf-guest refuses to run as root".to_owned());
    let guest = dir.join("g.json");
    let ready = dir.join("r.json");
    let g = ["probe-guest", "--out", guest.to_str().expect("p")];
    let r = ["probe-ready", "--out", ready.to_str().expect("p")];
    for args in [&g[..], &r[..]] {
        assert_eq!(
            run_with(
                cli(args),
                refusal(),
                Some(&h_acking()),
                None,
                None,
                None,
                Guests::default()
            ),
            ExitCode::SUCCESS
        );
    }
    assert!(!guest.exists());
    assert!(!ready.exists());
}

/// Catches a probe subcommand refused as root (it must run as any user: the root
/// control arm of the mount question is root), one that does not reach its probe, and
/// one that runs where there is no guest.
#[test]
fn probes_run_as_root_and_write_their_answer_to_the_file_asked() {
    let dir = crate::test_dir::TestDir::under(std::env::temp_dir(), "kbf-guest-main-run");
    let refusal = || Err("kbf-guest refuses to run as root".to_owned());
    let guest = dir.join("g.json");
    let ready = dir.join("r.json");
    let g = [
        "probe-guest",
        "--out",
        guest.to_str().expect("p"),
        "--wait-path",
        "/w",
    ];
    assert_eq!(
        run_with(
            cli(&g),
            refusal(),
            Some(&h()),
            None,
            None,
            None,
            Guests::default()
        ),
        ExitCode::SUCCESS
    );
    let r = [
        "probe-ready",
        "--out",
        ready.to_str().expect("p"),
        "--wait-process",
        "p",
    ];
    assert_eq!(
        run_with(
            cli(&r),
            refusal(),
            Some(&h()),
            None,
            None,
            None,
            Guests::default()
        ),
        ExitCode::SUCCESS
    );
    let text = std::fs::read_to_string(&guest).expect("guest result");
    assert!(text.contains("\"uid\": 1"), "{text}");
    assert!(
        std::fs::read_to_string(&ready)
            .expect("ready result")
            .contains("\"session\"")
    );
    assert_eq!(
        run_with(
            cli(&r),
            refusal(),
            None,
            None,
            None,
            None,
            Guests::default()
        ),
        ExitCode::from(2)
    );
}

/// A mounter that works or fails as told.
struct M(bool);

impl mount::Mounter for M {
    fn mount(&self, _: &str, _: &std::path::Path) -> Result<(), String> {
        if self.0 { Ok(()) } else { Err("busy".into()) }
    }
    fn pause(&self, _: std::time::Duration) {}
}

/// Catches `mount-share` refused as root (the mount daemon is root), a failed mount
/// that exits 0 (the ready marker would then never come and nothing would say why),
/// and a run where there is no guest that does not exit 2.
#[test]
fn mount_share_runs_as_root_and_fails_loud() {
    let refusal = || Err("kbf-guest refuses to run as root".to_owned());
    let args = [
        "mount-share",
        "--tag=t",
        "--mountpoint=/m",
        "--attempts=2",
        "--delay-ms=0",
    ];
    let go = |m: Option<&dyn mount::Mounter>| {
        run_with(
            cli(&args),
            refusal(),
            None,
            m,
            None,
            None,
            Guests::default(),
        )
    };
    assert_eq!(go(Some(&M(true))), ExitCode::SUCCESS);
    assert_eq!(go(Some(&M(false))), ExitCode::FAILURE);
    assert_eq!(go(None), ExitCode::from(2));
}

/// A diagnoser that answers everything with null.
struct D;

impl diag::DiagHost for D {
    fn run(&self, _: &str, _: &[&str]) -> serde_json::Value {
        serde_json::json!(null)
    }
    fn ids(&self) -> serde_json::Value {
        serde_json::json!(null)
    }
    fn exists(&self, _: &std::path::Path) -> bool {
        true
    }
    fn pause(&self, _: std::time::Duration) {}
    fn vsock_round_trip(&self, _: u32) -> serde_json::Value {
        serde_json::json!(null)
    }
    fn mount_cycle(
        &self,
        _: &str,
        _: &std::path::Path,
        _: &dyn Fn(&std::path::Path) -> serde_json::Value,
    ) -> serde_json::Value {
        serde_json::json!(null)
    }
    fn send_frame(
        &self,
        _: u32,
        _: &js_guest::frame::Frame,
    ) -> Result<(), js_guest::frame::SendError> {
        Ok(())
    }
}

/// Catches `probe-diag` refused as root (it is run by a root daemon), a diagnosis that
/// fails the process (the report is the answer, a refused write is not an error), and
/// a run where there is no guest that does not exit 2.
#[test]
fn probe_diag_runs_as_root_and_always_reports() {
    let dir = crate::test_dir::TestDir::under(std::env::temp_dir(), "kbf-guest-main-diag");
    let refusal = || Err("kbf-guest refuses to run as root".to_owned());
    let share = format!("--share={}", dir.join("none").display());
    let control = format!("--control-dir={}", dir.join("none").display());
    let args = ["probe-diag", share.as_str(), control.as_str()];
    let go = |d: Option<&dyn diag::DiagHost>| {
        run_with(
            cli(&args),
            refusal(),
            None,
            None,
            d,
            None,
            Guests::default(),
        )
    };
    assert_eq!(go(Some(&D)), ExitCode::SUCCESS);
    assert_eq!(go(None), ExitCode::from(2));
}

/// A shutdown daemon that works or fails as told, recording the port it was given.
struct Dm(Option<&'static str>, std::cell::Cell<u32>);

impl shutdown::Daemon for Dm {
    fn run(&self, port: u32, _: &mut dyn std::io::Write) -> Result<(), String> {
        self.1.set(port);
        self.0.map_or(Ok(()), |e| Err(e.to_owned()))
    }
}

/// Catches `shutdown-listen` refused as root (it is a root daemon: `shutdown` needs
/// root), a listener failure that exits 0 (launchd would not restart it and the host
/// would never get an ack), the port flag ignored, and a run where there is no guest
/// that does not exit 2.
#[test]
fn shutdown_listen_runs_as_root_on_its_port_and_fails_loud() {
    let refusal = || Err("kbf-guest refuses to run as root".to_owned());
    let go = |args: &[&str], d: Option<&dyn shutdown::Daemon>| {
        run_with(cli(args), refusal(), None, None, None, d, Guests::default())
    };
    let ok = Dm(None, std::cell::Cell::new(0));
    assert_eq!(go(&["shutdown-listen"], Some(&ok)), ExitCode::SUCCESS);
    assert_eq!(ok.1.get(), 5001);
    assert_eq!(
        go(&["shutdown-listen", "--port=6000"], Some(&ok)),
        ExitCode::SUCCESS
    );
    assert_eq!(ok.1.get(), 6000);
    let bad = Dm(Some("bind failed"), std::cell::Cell::new(0));
    assert_eq!(go(&["shutdown-listen"], Some(&bad)), ExitCode::FAILURE);
    assert_eq!(go(&["shutdown-listen"], None), ExitCode::from(2));
}

/// A simulator host with nothing staged: every command succeeds, the screenshot is a
/// few bytes, and the vsock acknowledges (or not).
struct S {
    root: bool,
    up: bool,
}

impl sim::SimHost for S {
    fn ready_user(&self) -> Option<String> {
        None
    }
    fn wanted_user(&self) -> sim::Wanted {
        sim::Wanted::No
    }
    fn is_root(&self) -> bool {
        self.root
    }
    fn runtime_images(&self) -> Vec<String> {
        Vec::new()
    }
    fn app_bundles(&self) -> Vec<String> {
        Vec::new()
    }
    fn xctest_entries(&self) -> Vec<String> {
        Vec::new()
    }
    fn clear_result_bundle(&self) -> Result<(), String> {
        Ok(())
    }
    fn result_bundle_present(&self) -> bool {
        true
    }
    fn console_user(&self) -> Option<sim::ConsoleUser> {
        Some(sim::ConsoleUser {
            uid: 501,
            name: "u".to_owned(),
        })
    }
    fn prepare_out_dir(&self) -> Result<(), String> {
        Ok(())
    }
    fn read_screenshot(&self, _: usize) -> Result<Vec<u8>, String> {
        Ok(vec![1, 2, 3])
    }
    fn run(&self, argv: &[String], _: std::time::Duration) -> sim::Outcome {
        let line = argv.join(" ");
        let stdout = if line.contains("list runtimes") {
            r#"{"runtimes":[{"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-27-0","version":"27.0","isAvailable":true}]}"#
        } else if line.contains("list devicetypes") {
            r#"{"devicetypes":[{"identifier":"t","name":"iPhone 16"}]}"#
        } else if line.contains("simctl create") {
            "6F3A1B2C-0D4E-4F5A-8B6C-7D8E9F0A1B2C\n"
        } else {
            ""
        };
        sim::Outcome {
            ended: sim::Ended::Exited(0),
            stdout: stdout.as_bytes().to_vec(),
            stderr: Vec::new(),
            cut: false,
            ms: 1,
        }
    }
    fn send(&self, _: u32, _: &js_guest::frame::Frame) -> Result<(), js_guest::frame::SendError> {
        if self.up {
            Ok(())
        } else {
            Err(js_guest::frame::SendError::Unavailable("no".into()))
        }
    }
    fn pause(&self, _: std::time::Duration) {}
    fn read_file(&self, _: &str, _: usize) -> Result<Vec<u8>, String> {
        Err("no files".to_owned())
    }
}

/// Catches `sim` being refused as root (it is a root daemon, so the refusal that guards
/// the agent must not apply), run off macOS, or reporting success without a summary the
/// host received or when it was not root.
#[test]
fn sim_runs_as_root_and_exits_by_whether_the_host_got_its_summary() {
    let root = || Err("kbf-guest refuses to run as root".to_owned());
    let go = |host: Option<&dyn sim::SimHost>| {
        run_with(
            cli(&["sim"]),
            root(),
            None,
            None,
            None,
            None,
            Guests {
                sim: host,
                mkuser: None,
            },
        )
    };
    assert_eq!(
        go(Some(&S {
            root: true,
            up: true
        })),
        ExitCode::SUCCESS
    );
    assert_eq!(
        go(Some(&S {
            root: true,
            up: false
        })),
        ExitCode::FAILURE
    );
    assert_eq!(
        go(Some(&S {
            root: false,
            up: true
        })),
        ExitCode::FAILURE
    );
    assert_eq!(go(None), ExitCode::from(2));
}
/// A `mkuser` host on which every command works.
struct Mk {
    root: bool,
    up: bool,
    ready: Option<String>,
}

impl mkuser::MkUserHost for Mk {
    fn is_root(&self) -> bool {
        self.root
    }
    fn user_exists(&self, _: &str) -> bool {
        false
    }
    fn ready_user(&self) -> Option<String> {
        self.ready.clone()
    }
    fn random_bytes(&self, n: usize) -> Result<Vec<u8>, String> {
        Ok(vec![7; n])
    }
    fn write_file(&self, _: &str, _: &[u8], _: u32) -> Result<(), String> {
        Ok(())
    }
    fn give_to_user(&self, _: &str, _: &str, _: u32, _: bool) -> Result<(), String> {
        Ok(())
    }
    fn run(&self, argv: &[String], _: std::time::Duration) -> sim::Outcome {
        let ioreg = argv.first().is_some_and(|a| a.ends_with("/ioreg"));
        sim::Outcome {
            ended: sim::Ended::Exited(0),
            stdout: if ioreg {
                b"\"IOPlatformUUID\" = \"1A2B3C4D-0000-4EEF-8123-ABCDEF012345\"\n".to_vec()
            } else {
                Vec::new()
            },
            stderr: Vec::new(),
            cut: false,
            ms: 1,
        }
    }
    fn stream(
        &self,
        _: &[String],
        _: std::time::Duration,
        _: &mut dyn FnMut(&[u8]),
    ) -> sim::Streamed {
        sim::Streamed {
            ended: sim::Ended::Exited(0),
            ms: 1,
        }
    }
    fn send(&self, _: u32, _: &js_guest::frame::Frame) -> Result<(), js_guest::frame::SendError> {
        if self.up {
            Ok(())
        } else {
            Err(js_guest::frame::SendError::Unavailable("no".into()))
        }
    }
    fn pause(&self, _: std::time::Duration) {}
    fn read_file(&self, _: &str, _: usize) -> Result<Vec<u8>, String> {
        Err("no files".to_owned())
    }
    fn ask(
        &self,
        _: u32,
        _: &js_guest::frame::Frame,
    ) -> Result<String, js_guest::frame::SendError> {
        Err(js_guest::frame::SendError::Unavailable("no".into()))
    }
    fn remove_file(&self, _: &str) -> Result<(), String> {
        Ok(())
    }
}

/// The fakes below answer every method of their host trait, but the commands under test
/// reach only some of them. This calls the rest once, so no line of a fake is left
/// unrun and the ratchet in `coverage-baseline` counts none of them as missed.
#[test]
fn the_fakes_answer_the_host_methods_no_command_reaches() {
    use diag::DiagHost as _;
    use mkuser::MkUserHost as _;
    use sim::SimHost as _;
    assert!(D.exists(std::path::Path::new("/")));
    D.pause(std::time::Duration::ZERO);
    let sim = S {
        root: false,
        up: true,
    };
    assert!(sim.clear_result_bundle().is_ok());
    assert!(sim.result_bundle_present());
    let mk = Mk {
        root: false,
        up: true,
        ready: None,
    };
    assert!(mk.remove_file("f").is_ok());
    assert!(
        mk.ask(1, &js_guest::frame::Frame::new(Kind::Log, "n", ""))
            .is_err()
    );
}

/// Catches `mkuser` refused as root (it is a root daemon), run off macOS without the
/// refusal, a run with no `--name`, and an exit status that does not follow whether the
/// user is ready and the host got the summary (launchd and the host both read it).
#[test]
fn mkuser_runs_as_root_and_exits_by_whether_the_user_is_ready_and_reported() {
    let root = || Err("kbf-guest refuses to run as root".to_owned());
    let go = |args: &[&str], host: Option<&dyn mkuser::MkUserHost>| {
        run_with(
            cli(args),
            root(),
            None,
            None,
            None,
            None,
            Guests {
                sim: None,
                mkuser: host,
            },
        )
    };
    let args = ["mkuser", "--name", "kbfuser"];
    let m = |root, up, ready: Option<&str>| Mk {
        root,
        up,
        ready: ready.map(str::to_owned),
    };
    assert_eq!(go(&args, Some(&m(true, true, None))), ExitCode::SUCCESS);
    assert_eq!(
        go(&args, Some(&m(true, true, Some("kbfuser")))),
        ExitCode::SUCCESS
    );
    assert_eq!(go(&args, Some(&m(true, false, None))), ExitCode::FAILURE);
    assert_eq!(go(&args, Some(&m(false, true, None))), ExitCode::FAILURE);
    assert_eq!(
        go(&["mkuser", "--name", "Root"], Some(&m(true, true, None))),
        ExitCode::FAILURE
    );
    assert_eq!(go(&args, None), ExitCode::from(2));
}
