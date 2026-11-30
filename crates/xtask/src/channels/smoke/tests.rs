use std::cell::{Cell, RefCell};
use std::collections::BTreeMap;
use std::os::unix::fs::PermissionsExt as _;
use std::path::PathBuf;

use clap::Parser as _;

use super::asset::tests::{archive, closed_scratch, deb_with, write_assets};
use super::*;
use js_testkit::dir::TestDir;

fn scratch(name: &str) -> TestDir {
    TestDir::under(std::env::temp_dir(), &format!("xtask-smoke-{name}"))
}

const PACKAGED: &str = include_str!("../../../../../packaging/js-agent/deb/tmpfiles.conf");

/// The answer of `js --json host list` with the host in `state` at `version`.
fn listed(state: &str, version: &str) -> Answer {
    ok(&format!(
        "{{\"hosts\":[{{\"id\":\"other\"}},{{\"id\":\"{HOST_ID}\",\"state\":\"{state}\",\"agentVersion\":\"{version}\"}}]}}\n"
    ))
}

fn ok(stdout: &str) -> Answer {
    Answer {
        ok: true,
        stdout: stdout.to_owned(),
        stderr: String::new(),
    }
}

fn refused(stderr: &str) -> Answer {
    Answer {
        ok: false,
        stdout: String::new(),
        stderr: stderr.to_owned(),
    }
}

/// A machine that answers for the programs the run calls and does to a scratch root what each
/// would do to a real one: `dpkg --install` puts the package's tmpfiles.d file in place and
/// `systemd-tmpfiles --create` makes the directories it declares with their modes.
struct Fake {
    root: PathBuf,
    calls: RefCell<Vec<String>>,
    /// The program (by file name) whose run is refused, with what it says.
    refuse: Option<(&'static str, &'static str)>,
    /// The program (by file name) that cannot be started, run or started.
    missing: Option<&'static str>,
    /// What `js host list` answers; the last answer is given again once the others are used.
    hosts: RefCell<Vec<Answer>>,
    /// Whether the health route answers 200.
    healthy: bool,
    /// What `journalctl` answers.
    journal: Answer,
    /// Does `systemd-tmpfiles` make the directories?
    tmpfiles: bool,
    /// A directory below the root set to this mode after `systemd-tmpfiles`, as a mount root that
    /// kept its own.
    reset: Option<(&'static str, u32)>,
    clock: Cell<Duration>,
    /// What the started processes were given: program, arguments, log.
    started: RefCell<Vec<(PathBuf, Vec<String>, PathBuf)>>,
}

impl Fake {
    fn new(root: &Path) -> Fake {
        Fake {
            root: root.to_path_buf(),
            calls: RefCell::new(Vec::new()),
            refuse: None,
            missing: None,
            hosts: RefCell::new(vec![listed(LIVE, "1.2.3")]),
            healthy: true,
            journal: ok("js-agent: path permissions: ...\n"),
            tmpfiles: true,
            reset: None,
            clock: Cell::new(Duration::ZERO),
            started: RefCell::new(Vec::new()),
        }
    }

    fn calls(&self) -> Vec<String> {
        self.calls.borrow().clone()
    }

    fn name(program: &Path) -> String {
        program
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_default()
    }

    fn apply_tmpfiles(&self, file: &Path) {
        let text = std::fs::read_to_string(file).expect("the package's tmpfiles file");
        for (path, mode) in asset::directories(&text) {
            let dir = self.root.join(path.trim_start_matches('/'));
            std::fs::create_dir_all(&dir).expect("dir");
            let mode = mode.expect("octal");
            std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(mode)).expect("mode");
        }
    }
}

impl Machine for Fake {
    fn run(&self, program: &Path, args: &[String]) -> Result<Answer, Error> {
        let name = Fake::name(program);
        self.calls
            .borrow_mut()
            .push(format!("{name} {}", args.join(" ")));
        if self.missing == Some(name.as_str()) {
            return Err(Error::Spawn {
                what: program.display().to_string(),
                why: "No such file or directory (os error 2)".to_owned(),
            });
        }
        if let Some((_, says)) = self.refuse.filter(|(refused, _)| *refused == name) {
            return Ok(refused(says));
        }
        match name.as_str() {
            "dpkg" => {
                let bytes = std::fs::read(&args[1]).expect("the package");
                let text = crate::channels::apt::deb::data_file_of(&bytes, asset::TMPFILES)
                    .expect("tmpfiles");
                let at = self.root.join(asset::TMPFILES.trim_start_matches('/'));
                std::fs::create_dir_all(at.parent().expect("dir")).expect("dir");
                std::fs::write(at, text).expect("tmpfiles");
            }
            "systemd-tmpfiles" if self.tmpfiles => {
                self.apply_tmpfiles(Path::new(&args[1]));
                if let Some((rel, mode)) = self.reset {
                    std::fs::set_permissions(
                        self.root.join(rel),
                        std::fs::Permissions::from_mode(mode),
                    )
                    .expect("reset");
                }
            }
            "js" => {
                let mut hosts = self.hosts.borrow_mut();
                let answer = if hosts.len() > 1 {
                    hosts.remove(0)
                } else {
                    let last = &hosts[0];
                    Answer {
                        ok: last.ok,
                        stdout: last.stdout.clone(),
                        stderr: last.stderr.clone(),
                    }
                };
                return Ok(answer);
            }
            "journalctl" => {
                return Ok(Answer {
                    ok: self.journal.ok,
                    stdout: self.journal.stdout.clone(),
                    stderr: self.journal.stderr.clone(),
                });
            }
            _ => {}
        }
        Ok(ok(""))
    }

    fn start(&self, program: &Path, args: &[String], log: &Path) -> Result<Started, Error> {
        let name = Fake::name(program);
        self.calls
            .borrow_mut()
            .push(format!("start {name} {}", args.join(" ")));
        if self.missing == Some(name.as_str()) {
            return Err(Error::Spawn {
                what: program.display().to_string(),
                why: "No such file or directory (os error 2)".to_owned(),
            });
        }
        self.started
            .borrow_mut()
            .push((program.to_path_buf(), args.to_vec(), log.to_path_buf()));
        Ok(Started::none())
    }

    fn healthy(&self, addr: &str) -> bool {
        assert_eq!(addr, HEALTH_LISTEN);
        self.healthy
    }

    fn now(&self) -> Duration {
        self.clock.get()
    }

    fn pause(&self, how_long: Duration) {
        self.clock.set(self.clock.get() + how_long);
    }
}

/// The scratch directories of one run: the machine's root, the assets, the work directory.
struct Run {
    dir: TestDir,
}

impl Run {
    fn new(name: &str) -> Run {
        let dir = scratch(name);
        for sub in ["root", "assets", "work"] {
            std::fs::create_dir_all(dir.join(sub)).expect("dir");
        }
        // A clean machine's /var and /var/lib.
        for sub in ["root/var", "root/var/lib"] {
            std::fs::create_dir_all(dir.join(sub)).expect("dir");
            std::fs::set_permissions(dir.join(sub), std::fs::Permissions::from_mode(0o755))
                .expect("mode");
        }
        Run { dir }
    }

    fn root(&self) -> PathBuf {
        self.dir.join("root")
    }

    fn assets(&self) -> PathBuf {
        self.dir.join("assets")
    }

    fn work(&self) -> PathBuf {
        self.dir.join("work")
    }

    fn status(&self) -> PathBuf {
        self.dir.join("status/install-smoke.json")
    }

    /// The assets of release 1.2.3 for Linux amd64, the package's tmpfiles.d file `tmpfiles`.
    fn linux_assets(&self, tmpfiles: &str) {
        let target = Platform::LinuxAmd64.target();
        write_assets(
            &self.assets(),
            &[
                ("js-agent_1.2.3_amd64.deb".to_owned(), deb_with(tmpfiles)),
                (
                    format!("js-1.2.3-{target}.tar.gz"),
                    archive(&format!("js-1.2.3-{target}"), &[("js", b"client")]),
                ),
                (
                    format!("js-lease-server-1.2.3-{target}.tar.gz"),
                    archive(
                        &format!("js-lease-server-1.2.3-{target}"),
                        &[("js-lease-server", b"server")],
                    ),
                ),
            ],
            &[format!("js-agent-1.2.3-{target}.tar.gz")],
        );
    }

    /// The assets of release 1.2.3 for macOS.
    fn macos_assets(&self) {
        let target = Platform::MacosArm64.target();
        write_assets(
            &self.assets(),
            &[
                (
                    format!("js-agent-1.2.3-{target}.tar.gz"),
                    archive(
                        &format!("js-agent-1.2.3-{target}"),
                        &[("js-agent", b"agent")],
                    ),
                ),
                (
                    format!("js-1.2.3-{target}.tar.gz"),
                    archive(&format!("js-1.2.3-{target}"), &[("js", b"client")]),
                ),
            ],
            &[],
        );
    }

    fn smoke<'a>(
        &self,
        platform: Platform,
        paths: &'a (PathBuf, PathBuf, PathBuf, PathBuf),
        server_bin: Option<&'a Path>,
    ) -> Smoke<'a> {
        Smoke {
            platform,
            assets: &paths.0,
            work: &paths.1,
            root: &paths.2,
            server_bin,
            status: &paths.3,
        }
    }

    fn paths(&self) -> (PathBuf, PathBuf, PathBuf, PathBuf) {
        (self.assets(), self.work(), self.root(), self.status())
    }

    fn status_json(&self) -> BTreeMap<String, Value> {
        let text = std::fs::read_to_string(self.status()).expect("status");
        assert!(text.ends_with("}\n"), "{text}");
        serde_json::from_str(&text).expect("json")
    }
}

/// The status file of a run on `platform` of release `version` that ended at `step`.
fn status(platform: &str, version: &str, step: &str, detail: &str) -> BTreeMap<String, Value> {
    let passed = step == "done";
    BTreeMap::from([
        ("platform".to_owned(), Value::from(platform)),
        ("version".to_owned(), Value::from(version)),
        ("passed".to_owned(), Value::from(passed)),
        ("exit".to_owned(), Value::from(i32::from(!passed))),
        ("step".to_owned(), Value::from(step)),
        ("detail".to_owned(), Value::from(detail)),
    ])
}

fn mode_of(path: &Path) -> u32 {
    std::fs::metadata(path).expect("meta").permissions().mode() & 0o7777
}

#[test]
fn the_platforms_name_their_target_package_and_arch() {
    // Catches: a platform that downloads or books another platform's files.
    let table: Vec<_> = [
        Platform::LinuxAmd64,
        Platform::LinuxArm64,
        Platform::MacosArm64,
    ]
    .map(|p| (p.name(), p.target(), p.deb_arch(), p.arch()))
    .to_vec();
    assert_eq!(
        table,
        [
            (
                "linux-amd64",
                "x86_64-unknown-linux-musl",
                Some("amd64"),
                "x86_64"
            ),
            (
                "linux-arm64",
                "aarch64-unknown-linux-musl",
                Some("arm64"),
                "arm64"
            ),
            ("macos-arm64", "aarch64-apple-darwin", None, "arm64"),
        ]
    );
}

#[test]
fn a_linux_run_installs_the_released_package_starts_its_unit_and_passes_once_the_host_is_live() {
    // Catches: a run that installs anything but the published package, skips the mount or the
    // tmpfiles step a host's boot makes, starts another unit, or passes before the host is heard.
    let run = Run::new("linux");
    run.linux_assets(PACKAGED);
    let mut machine = Fake::new(&run.root());
    *machine.hosts.get_mut() = vec![
        refused("connection refused"),
        listed("HOST_STATE_AWAITING", ""),
        listed(LIVE, "1.2.3"),
    ];
    let paths = run.paths();
    let lines =
        install_smoke(&machine, &run.smoke(Platform::LinuxAmd64, &paths, None)).expect("passes");

    assert_eq!(
        lines,
        [
            "linux-amd64 1.2.3: js-agent_1.2.3_amd64.deb, js-1.2.3-x86_64-unknown-linux-musl.tar.gz, js-lease-server-1.2.3-x86_64-unknown-linux-musl.tar.gz checked against SHA256SUMS",
            "/usr/lib/tmpfiles.d/js-agent-crun.conf: the walk to the run directory is searchable",
            "js-agent_1.2.3_amd64.deb installed",
            "the lease server is started on 127.0.0.1:7300",
            "install-smoke is live with js-agent 1.2.3 and http://127.0.0.1:7311/healthz answers 200",
        ]
    );
    let work = run.work();
    let root = run.root();
    let server = work.join("server");
    let image = work.join("scratch.xfs").display().to_string();
    let mount_point = root.join(SCRATCH).display().to_string();
    let token = server.join("client-token").display().to_string();
    let host_list =
        format!("js --server http://127.0.0.1:7301 --token-file {token} --json host list");
    assert_eq!(
        machine.calls(),
        [
            format!("truncate --size 4G {image}"),
            format!("mkfs.xfs -q {image}"),
            format!("mount -o loop,prjquota {image} {mount_point}"),
            format!(
                "dpkg --install {}",
                run.assets().join("js-agent_1.2.3_amd64.deb").display()
            ),
            format!(
                "systemd-tmpfiles --create {}",
                root.join("usr/lib/tmpfiles.d/js-agent-crun.conf").display()
            ),
            format!(
                "start js-lease-server --listen 127.0.0.1:7300 --job-listen 127.0.0.1:7301 --state-file {} --boot initialise --token-file {token} --agent-pool-config {} --agent-token-file {}",
                server.join("state").display(),
                server.join("pool.toml").display(),
                server.join("join-tokens").display()
            ),
            "systemctl daemon-reload".to_owned(),
            "systemctl start js-agent-crun.service".to_owned(),
            host_list.clone(),
            host_list.clone(),
            host_list,
        ]
    );
    // The server is the release's, unpacked; its log is the run's.
    let started = machine.started.borrow();
    assert_eq!(
        started[0].0,
        work.join("unpacked/js-lease-server-1.2.3-x86_64-unknown-linux-musl/js-lease-server")
    );
    assert_eq!(started[0].2, work.join("server.log"));
    // The unit's join token and flags, owner-only, as the agent requires.
    let etc = root.join("etc/js-agent");
    assert_eq!(
        std::fs::read_to_string(etc.join("token")).expect("token"),
        format!("{JOIN_TOKEN}\n")
    );
    assert_eq!(
        std::fs::read_to_string(etc.join("flags")).expect("flags"),
        "--server=http://127.0.0.1:7300\n--pool=install-smoke\n--host-id=install-smoke\n"
    );
    assert_eq!(
        (mode_of(&etc.join("token")), mode_of(&etc.join("flags"))),
        (0o600, 0o600)
    );
    assert_eq!(
        (
            mode_of(&server.join("client-token")),
            mode_of(&server.join("join-tokens"))
        ),
        (0o600, 0o600)
    );
    // The walk the tmpfiles file made, down to the scratch root.
    assert_eq!(mode_of(&root.join("var/lib/js-agent/scratch/runs")), 0o711);
    assert_eq!(
        run.status_json(),
        status("linux-amd64", "1.2.3", "done", "")
    );
    assert_eq!(mode_of(&run.status()), 0o644);
}

#[test]
fn the_package_of_1013_fails_the_run_before_anything_is_installed() {
    // Catches: komira-ai/jobscheduler#1013's package (its tmpfiles.d file gave the scratch mount
    // point 0700) passing the run: it is refused by what its own bytes declare.
    let run = Run::new("closed");
    run.linux_assets(&closed_scratch());
    let machine = Fake::new(&run.root());
    let paths = run.paths();
    let err = install_smoke(&machine, &run.smoke(Platform::LinuxAmd64, &paths, None)).unwrap_err();
    let why = "/usr/lib/tmpfiles.d/js-agent-crun.conf gives /var/lib/js-agent/scratch mode 0700: a job's ids cannot search it on the way to the run directory (others need x)";
    assert_eq!(err, Error::Failed(format!("install-smoke package: {why}")));
    assert_eq!(machine.calls(), Vec::<String>::new());
    assert_eq!(
        run.status_json(),
        status("linux-amd64", "1.2.3", "package", why)
    );
}

#[test]
fn a_directory_left_closed_on_the_disk_fails_the_install_step() {
    // Catches: a host whose mount root or parent stays closed after boot's tmpfiles step (the
    // agent's start check would then refuse to run jobs) read as installed.
    let run = Run::new("disk-closed");
    run.linux_assets(PACKAGED);
    let mut machine = Fake::new(&run.root());
    machine.reset = Some(("var/lib", 0o700));
    let paths = run.paths();
    let err = install_smoke(&machine, &run.smoke(Platform::LinuxAmd64, &paths, None)).unwrap_err();
    let why = format!(
        "{} has mode 0700 after the install: a job's ids cannot search it (others need x)",
        run.root().join("var/lib").display()
    );
    assert_eq!(err, Error::Failed(format!("install-smoke install: {why}")));
    assert_eq!(
        run.status_json(),
        status("linux-amd64", "1.2.3", "install", &why)
    );

    let run = Run::new("disk-missing");
    run.linux_assets(PACKAGED);
    let mut machine = Fake::new(&run.root());
    machine.tmpfiles = false;
    let paths = run.paths();
    let Err(Error::Failed(why)) =
        install_smoke(&machine, &run.smoke(Platform::LinuxAmd64, &paths, None))
    else {
        panic!("failed");
    };
    // The mount point is made before the mount; nothing makes the scratch root.
    assert_eq!(
        why,
        format!(
            "install-smoke install: {}: No such file or directory (os error 2)",
            run.root().join("var/lib/js-agent/scratch/runs").display()
        )
    );
}

#[test]
fn a_program_of_the_install_that_fails_names_itself_and_ends_the_run() {
    // Catches: a failed mount or package install read as a pass, or reported without the command.
    let run = Run::new("refused");
    run.linux_assets(PACKAGED);
    let mut machine = Fake::new(&run.root());
    machine.refuse = Some(("mount", "mount: /dev/loop0: not a block device"));
    let paths = run.paths();
    let err = install_smoke(&machine, &run.smoke(Platform::LinuxAmd64, &paths, None)).unwrap_err();
    let why = format!(
        "mount -o loop,prjquota {} {} failed: mount: /dev/loop0: not a block device",
        run.work().join("scratch.xfs").display(),
        run.root().join(SCRATCH).display()
    );
    assert_eq!(err, Error::Failed(format!("install-smoke install: {why}")));
    assert_eq!(machine.calls().len(), 3);

    let run = Run::new("missing-dpkg");
    run.linux_assets(PACKAGED);
    let mut machine = Fake::new(&run.root());
    machine.missing = Some("dpkg");
    let paths = run.paths();
    let err = install_smoke(&machine, &run.smoke(Platform::LinuxAmd64, &paths, None)).unwrap_err();
    assert_eq!(
        err,
        Error::Failed(
            "install-smoke install: dpkg: No such file or directory (os error 2)".to_owned()
        )
    );
}

#[test]
fn a_unit_or_a_server_that_cannot_be_started_ends_the_run_at_its_step() {
    // Catches: a run that goes on to wait for a host whose agent or server never started.
    let run = Run::new("no-unit");
    run.linux_assets(PACKAGED);
    let mut machine = Fake::new(&run.root());
    machine.refuse = Some(("systemctl", "Unit js-agent-crun.service not found."));
    let paths = run.paths();
    let err = install_smoke(&machine, &run.smoke(Platform::LinuxAmd64, &paths, None)).unwrap_err();
    assert_eq!(
        err,
        Error::Failed(
            "install-smoke agent: systemctl daemon-reload failed: Unit js-agent-crun.service not found."
                .to_owned()
        )
    );

    let run = Run::new("no-server");
    run.linux_assets(PACKAGED);
    let mut machine = Fake::new(&run.root());
    machine.missing = Some("js-lease-server");
    let paths = run.paths();
    let Err(Error::Failed(why)) =
        install_smoke(&machine, &run.smoke(Platform::LinuxAmd64, &paths, None))
    else {
        panic!("failed");
    };
    assert!(why.starts_with("install-smoke server: "), "{why}");
    assert_eq!(run.status_json()["step"], "server");
}

#[test]
fn a_macos_run_starts_the_archives_agent_with_no_jobs_against_the_given_server() {
    // Catches: a macOS run that looks for a package or a release lease server macOS does not
    // have, or starts its agent with flags of another platform.
    let run = Run::new("macos");
    run.macos_assets();
    let machine = Fake::new(&run.root());
    let server = run.dir.join("built/js-lease-server");
    let paths = run.paths();
    let lines = install_smoke(
        &machine,
        &run.smoke(Platform::MacosArm64, &paths, Some(&server)),
    )
    .expect("passes");
    assert_eq!(
        lines,
        [
            "macos-arm64 1.2.3: js-agent-1.2.3-aarch64-apple-darwin.tar.gz, js-1.2.3-aarch64-apple-darwin.tar.gz checked against SHA256SUMS",
            "the lease server is started on 127.0.0.1:7300",
            "install-smoke is live with js-agent 1.2.3 and http://127.0.0.1:7311/healthz answers 200",
        ]
    );
    let work = run.work();
    let started = machine.started.borrow();
    assert_eq!(started.len(), 2);
    assert_eq!(started[0].0, server);
    assert_eq!(
        started[1].0,
        work.join("unpacked/js-agent-1.2.3-aarch64-apple-darwin/js-agent")
    );
    assert_eq!(
        started[1].1,
        [
            "--server",
            "http://127.0.0.1:7300",
            "--pool",
            "install-smoke",
            "--host-id",
            "install-smoke",
            "--token-file",
            &work.join("agent-token").display().to_string(),
            "--health-listen",
            "127.0.0.1:7311",
            "--no-jobs",
        ]
    );
    assert_eq!(started[1].2, work.join("agent.log"));
    assert_eq!(mode_of(&work.join("agent-token")), 0o600);
    // Nothing is installed into the system on macOS.
    assert_eq!(
        machine
            .calls()
            .iter()
            .filter(|c| !c.starts_with("js ") && !c.starts_with("start "))
            .count(),
        0
    );
    assert_eq!(
        run.status_json(),
        status("macos-arm64", "1.2.3", "done", "")
    );
}

/// The detail of a run on `platform` whose host list always answers `answer`, the health route
/// `healthy`, and `journalctl` `journal`.
fn never_live(
    name: &str,
    platform: Platform,
    answer: Option<Answer>,
    healthy: bool,
    journal: Answer,
) -> String {
    let run = Run::new(name);
    let server = run.dir.join("built/js-lease-server");
    let server_bin = match platform {
        Platform::MacosArm64 => {
            run.macos_assets();
            Some(server.as_path())
        }
        _ => {
            run.linux_assets(PACKAGED);
            None
        }
    };
    let mut machine = Fake::new(&run.root());
    match answer {
        Some(answer) => *machine.hosts.get_mut() = vec![answer],
        None => machine.missing = Some("js"),
    }
    machine.healthy = healthy;
    machine.journal = journal;
    let paths = run.paths();
    let Err(Error::Failed(why)) = install_smoke(&machine, &run.smoke(platform, &paths, server_bin))
    else {
        panic!("a host never live fails");
    };
    // It looked for the whole wait and no longer.
    assert_eq!(machine.now(), LIVE_WITHIN);
    assert_eq!(run.status_json()["step"], "live");
    why
}

#[test]
fn a_host_never_live_fails_the_run_with_what_was_last_seen() {
    // Catches: a run that passes on a host listed but not live, at another version, or live with
    // a health route that refuses; or one that fails without saying what it saw.
    let none = || refused("");
    let mac = Platform::MacosArm64;
    let lead = "install-smoke live: not live within 180s of the agent's start; last seen: ";
    assert_eq!(
        never_live(
            "lost",
            mac,
            Some(listed("HOST_STATE_LOST", "1.2.3")),
            true,
            none()
        ),
        format!("{lead}install-smoke is listed \"HOST_STATE_LOST\" with agent version \"1.2.3\"")
    );
    assert_eq!(
        never_live("older", mac, Some(listed(LIVE, "1.2.2")), true, none()),
        format!("{lead}install-smoke is listed \"HOST_STATE_LIVE\" with agent version \"1.2.2\"")
    );
    assert_eq!(
        never_live("unhealthy", mac, Some(listed(LIVE, "1.2.3")), false, none()),
        format!(
            "{lead}install-smoke is live, but http://127.0.0.1:7311/healthz does not answer 200"
        )
    );
    assert_eq!(
        never_live("unlisted", mac, Some(ok("{\"hosts\":[]}\n")), true, none()),
        format!("{lead}install-smoke is not listed: {{\"hosts\":[]}}")
    );
    assert_eq!(
        never_live(
            "refused",
            mac,
            Some(refused("js: connection refused\n")),
            true,
            none()
        ),
        format!("{lead}js host list failed: js: connection refused")
    );
    let Some(client) = never_live("no-client", mac, None, true, none())
        .strip_prefix(lead)
        .map(str::to_owned)
    else {
        panic!("the lead");
    };
    assert!(
        client.ends_with("/js: No such file or directory (os error 2)"),
        "{client}"
    );
}

#[test]
fn a_linux_host_never_live_adds_the_units_journal_when_it_can_be_read() {
    // Catches: a red run on Linux that leaves out why the agent did not start.
    let lead = "install-smoke live: not live within 180s of the agent's start; last seen: install-smoke is not listed: {\"hosts\":[]}";
    let empty = || ok("{\"hosts\":[]}\n");
    assert_eq!(
        never_live(
            "journal",
            Platform::LinuxAmd64,
            Some(empty()),
            true,
            ok("js-agent: path permissions: x\n")
        ),
        format!("{lead}\njournalctl --unit js-agent-crun.service:\njs-agent: path permissions: x")
    );
    assert_eq!(
        never_live(
            "no-journal",
            Platform::LinuxAmd64,
            Some(empty()),
            true,
            refused("no journal")
        ),
        lead
    );
}

#[test]
fn assets_that_do_not_hold_the_release_fail_the_first_step_and_still_write_the_status() {
    // Catches: a run that installs bytes the release's sums do not vouch for, or that leaves no
    // status for the recorder when it fails early.
    let run = Run::new("no-assets");
    let machine = Fake::new(&run.root());
    let paths = run.paths();
    let Err(Error::Failed(why)) =
        install_smoke(&machine, &run.smoke(Platform::LinuxAmd64, &paths, None))
    else {
        panic!("failed");
    };
    assert!(why.starts_with("install-smoke assets: read "), "{why}");
    assert_eq!(run.status_json()["version"], "");

    let run = Run::new("tampered");
    run.linux_assets(PACKAGED);
    let target = Platform::LinuxAmd64.target();
    std::fs::write(
        run.assets().join(format!("js-1.2.3-{target}.tar.gz")),
        b"other",
    )
    .expect("tamper");
    let machine = Fake::new(&run.root());
    let paths = run.paths();
    let Err(Error::Failed(why)) =
        install_smoke(&machine, &run.smoke(Platform::LinuxAmd64, &paths, None))
    else {
        panic!("failed");
    };
    assert!(
        why.starts_with(&format!(
            "install-smoke assets: js-1.2.3-{target}.tar.gz: sha256 "
        )),
        "{why}"
    );
    assert_eq!(run.status_json()["version"], "1.2.3");
    assert_eq!(machine.calls(), Vec::<String>::new());

    // An archive the sums vouch for that does not unpack.
    let run = Run::new("broken-archive");
    run.macos_assets();
    let client = format!("js-1.2.3-{}.tar.gz", Platform::MacosArm64.target());
    let agent = format!("js-agent-1.2.3-{}.tar.gz", Platform::MacosArm64.target());
    let agent_bytes = std::fs::read(run.assets().join(&agent)).expect("agent");
    write_assets(
        &run.assets(),
        &[(agent, agent_bytes), (client, b"not gzip".to_vec())],
        &[],
    );
    let machine = Fake::new(&run.root());
    let paths = run.paths();
    let server = run.dir.join("built/js-lease-server");
    let Err(Error::Failed(why)) = install_smoke(
        &machine,
        &run.smoke(Platform::MacosArm64, &paths, Some(&server)),
    ) else {
        panic!("failed");
    };
    assert!(why.starts_with("install-smoke unpack: unpack "), "{why}");
}

#[test]
fn a_status_file_that_cannot_be_written_is_an_error_of_its_own() {
    // Catches: a run that reports a pass the recorder never sees.
    let run = Run::new("no-status");
    run.macos_assets();
    std::fs::create_dir_all(run.status()).expect("a directory where the file goes");
    let machine = Fake::new(&run.root());
    let paths = run.paths();
    let server = run.dir.join("built/js-lease-server");
    let Err(Error::Spawn { what, .. }) = install_smoke(
        &machine,
        &run.smoke(Platform::MacosArm64, &paths, Some(&server)),
    ) else {
        panic!("a spawn error");
    };
    assert_eq!(what, format!("write {}", run.status().display()));
}

#[test]
fn the_files_the_run_writes_are_ones_the_released_programs_take() {
    // Catches: a pool file the server refuses, a server command line it does not parse, or a
    // flags file the agent's command line refuses: the run would fail on a sound release.
    let run = Run::new("taken");
    run.macos_assets();
    let machine = Fake::new(&run.root());
    let paths = run.paths();
    let server = run.dir.join("built/js-lease-server");
    install_smoke(
        &machine,
        &run.smoke(Platform::MacosArm64, &paths, Some(&server)),
    )
    .expect("passes");
    let started = machine.started.borrow();

    let mut server_args = vec!["js-lease-server".to_owned()];
    server_args.extend(started[0].1.iter().cloned());
    let cli = js_lease_server::Cli::try_parse_from(&server_args).expect("the server's flags");
    js_lease_server::Config::from_cli(cli).expect("the server takes its files");
    for platform in [Platform::LinuxAmd64, Platform::LinuxArm64] {
        let pool = run.work().join(format!("pool-{}.toml", platform.name()));
        std::fs::write(&pool, pool_toml(platform)).expect("pool");
        let mut args = server_args.clone();
        let at = args
            .iter()
            .position(|a| a == "--agent-pool-config")
            .expect("pool flag")
            + 1;
        args[at] = pool.display().to_string();
        let cli = js_lease_server::Cli::try_parse_from(&args).expect("flags");
        js_lease_server::Config::from_cli(cli).expect("the server takes the pool");
    }

    let mut agent_args = vec!["js-agent".to_owned()];
    agent_args.extend(started[1].1.iter().cloned());
    js_agent::Cli::try_parse_from(&agent_args).expect("the macOS agent's flags");
}

#[cfg(target_os = "linux")]
#[test]
fn the_flags_file_the_run_writes_completes_the_packaged_units_command_line() {
    // Catches: a flags file whose words the Linux agent refuses beside the unit's own flags (a
    // flag given twice, one it does not know): the unit would exit 2 on a sound release.
    let unit = crate::release::deb::FILES
        .iter()
        .find(|f| f.path.ends_with(UNIT))
        .and_then(|f| f.text)
        .expect("the unit");
    let exec = unit
        .lines()
        .find_map(|l| l.strip_prefix("ExecStart="))
        .expect("ExecStart");
    let mut words: Vec<String> = exec.split_whitespace().map(str::to_owned).collect();
    let at = words
        .iter()
        .position(|w| w == "--flags-file")
        .expect("--flags-file");
    words.splice(
        at..at + 2,
        js_agent::flags_file::words(&unit_flags()).expect("the flags file's words"),
    );
    js_agent::Cli::try_parse_from(&words).expect("the unit's command line");
}

#[test]
fn the_host_list_is_read_for_this_host_alone() {
    // Catches: another host's state read as this one's, or an answer that is not a list taken.
    assert_eq!(
        host_seen(&listed(LIVE, "1.2.3").stdout),
        Some((LIVE.to_owned(), "1.2.3".to_owned()))
    );
    assert_eq!(
        host_seen(&format!("{{\"hosts\":[{{\"id\":\"{HOST_ID}\"}}]}}")),
        Some((String::new(), String::new()))
    );
    assert_eq!(
        host_seen("{\"hosts\":[{\"id\":\"other\",\"state\":\"HOST_STATE_LIVE\"}]}"),
        None
    );
    assert_eq!(host_seen("{}"), None);
    assert_eq!(host_seen("{\"hosts\":{}}"), None);
    assert_eq!(host_seen("not json"), None);
}

mod real;
