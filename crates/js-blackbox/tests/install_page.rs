//! The install page (`docs/install.md`) followed to its end, as a newcomer follows it on one
//! machine: the certificates' recipe, the server, an agent that takes jobs, and a job submitted
//! with `js`, waited for and its result read. Every step is the page's own block, read from the
//! page when the test runs (`js_blackbox::block`); a page whose step no longer works fails here.
//!
//! The farm's install smoke (tests/bin/install_smoke.rs) cannot do this: its job is an ordinary
//! user, and every runtime of the agent needs root. This test is `#[ignore]`d, and needs what the
//! page's reader has: root, OpenSSL, a rootful Podman, a user with a subordinate id range, and the
//! agent this checkout built (`cargo build -p js-agent --bin js-agent`, which puts it beside the
//! directory of this test's binary). The `agent-privilege` job of `.github/workflows/ci.yml` makes
//! them and runs it under `sudo`, with two variables: `JS_INSTALL_SUBUID_USER`, the user whose
//! range the agent maps the jobs onto, in the place of the page's `jsjob`, which only the package
//! makes; and `JS_B_BUSYBOX`, the runner's static busybox. The page's image is served by a registry
//! in this process on the loopback (js-testkit's `oci-registry`), so the run needs no network: an
//! image of one layer, the busybox and its `echo`, which the page's own `podman pull` fetches. A
//! missing piece is a failure, never a skip.
//!
//! Each step, and what passes it:
//!
//! 1. the certificates: the page's recipe, run whole by `sh -eu` in a directory of the test's,
//!    exits 0;
//! 2. the server: the page's pool file and command line, run in this process (as the install
//!    smoke runs it), start;
//! 3. the agent: the page's command line, with the program this checkout built, starts, and the
//!    page's `js ... host list` lists it live within [`js_blackbox::SESSION_WITHIN`];
//! 4. the job: the page's `podman pull` of the image exits 0, and the page's `submit`, `wait` and
//!    `result` each exit 0; `wait` prints
//!    `job <id> succeeded`, and `result` prints a line that is the job's last argument (the
//!    page's `echo` prints it).
//!
//! What the page writes as a path under `/etc/jobscheduler`, `/etc/js-agent`,
//! `/var/lib/jobscheduler` or `/var/lib/js-agent`, and its ports 7300 and 7301, are moved to the
//! test's own ([`js_blackbox::relocate`]): the recipe's directory, a scratch directory, and, for
//! the ports, port 0 in the server's command line (the server binds each listener itself) and the
//! driver's relays in front of it in the agent's and the client's, so no port number is picked for
//! the server to bind later; the page's image, to the same repository and the digest of the image
//! the registry serves. The scratch root is a tmpfs mounted for the run, so it is on a file system of
//! its own, as the page's step 2 has it.
#![cfg(target_os = "linux")]

use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::mpsc;
use std::time::Duration;

use js_blackbox::{
    INSTALL_AGENT, INSTALL_CERTIFICATES, INSTALL_CLIENT, INSTALL_POOL_BLOCK, INSTALL_PULL,
    INSTALL_SERVER, SESSION_WITHIN, Seen, block, commands, relocate,
};
use js_oci::Digest;
use js_testkit::oci_registry::{Artifact, Fixture};
use nix::mount::{MntFlags, MsFlags, mount, umount2};

#[allow(
    dead_code,
    reason = "the black-box driver's module; this test uses its files and watch alone"
)]
#[path = "bin/driver/host.rs"]
mod host;
#[allow(
    dead_code,
    reason = "the black-box driver's module; this test starts a server of Files::new alone"
)]
#[path = "bin/driver/server.rs"]
mod server;

/// The page's subordinate-id user, which the package makes and the runner has not.
const PAGE_SUBUID_USER: &str = "jsjob";

/// The program of the job the page submits, which the image must hold beside its busybox.
const JOB_PROGRAM: &str = "echo";

/// How long the page's pull may run before the test gives up on it. The registry is in this
/// process and the image one small layer: a pull still running then has hung, and the test
/// fails naming what the registry was asked, rather than running until the job's own limit.
const PULL_WITHIN: Duration = Duration::from_secs(300);

/// How long the page's `job wait` may run before the test gives up on it: past the page's
/// wall limit of the job (five minutes), so a job still not ended then has hung, and the test
/// fails with the job's state and the agent's log.
const JOB_WITHIN: Duration = Duration::from_secs(600);

/// Says which step of the page the test is at, on standard error (the job runs the test with
/// `--nocapture`), so a run cut short shows the step it was cut in.
fn at_step(step: &str) {
    eprintln!("install page: {step}");
}

fn need(name: &str) -> String {
    std::env::var(name).unwrap_or_else(|_| panic!("{name} must be set: see the module docs"))
}

/// `moves` as [`relocate`] takes them.
fn as_pairs(moves: &[(String, String)]) -> Vec<(&str, &str)> {
    moves
        .iter()
        .map(|(from, to)| (from.as_str(), to.as_str()))
        .collect()
}

/// The install page's block that starts with `first`.
fn page_block(page: &str, first: &str) -> Vec<String> {
    block(page, first)
        .unwrap_or_else(|e| panic!("the install page: {e}"))
        .into_iter()
        .map(str::to_owned)
        .collect()
}

/// The install page's commands of the block that starts with `first`, each word moved by
/// `moves`.
fn page_commands(page: &str, first: &str, moves: &[(&str, &str)]) -> Vec<Vec<String>> {
    let lines = page_block(page, first);
    let lines: Vec<&str> = lines.iter().map(String::as_str).collect();
    commands(&lines)
        .unwrap_or_else(|e| panic!("the install page's block {first:?}: {e}"))
        .into_iter()
        .map(|c| c.iter().map(|w| relocate(w, moves)).collect())
        .collect()
}

/// A tmpfs mounted at a directory until it is dropped.
struct Tmpfs(PathBuf);

impl Tmpfs {
    fn mount(at: &Path) -> Tmpfs {
        host::directory(at, 0o700);
        mount(
            Some("tmpfs"),
            at,
            Some("tmpfs"),
            MsFlags::MS_NOSUID | MsFlags::MS_NODEV,
            Some("mode=0700,size=256m"),
        )
        .unwrap_or_else(|e| panic!("mount a tmpfs at {}: {e}", at.display()));
        Tmpfs(at.to_owned())
    }
}

impl Drop for Tmpfs {
    fn drop(&mut self) {
        let _ = umount2(&self.0, MntFlags::MNT_DETACH);
    }
}

/// The agent's process, killed when it is dropped.
struct Agent {
    child: Child,
    log: PathBuf,
}

impl Agent {
    /// The last lines of its standard error, and whether it has exited.
    fn log(&mut self) -> String {
        let text = std::fs::read_to_string(&self.log).unwrap_or_default();
        let tail: Vec<&str> = text.lines().rev().take(40).collect();
        let mut lines: Vec<String> = tail.into_iter().rev().map(str::to_owned).collect();
        lines.push(match self.child.try_wait() {
            Ok(Some(status)) => format!("the agent exited: {status}"),
            Ok(None) => "the agent is running".to_owned(),
            Err(e) => format!("the agent's state: {e}"),
        });
        lines.join("\n")
    }
}

impl Drop for Agent {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

/// What `js` printed and its exit status.
struct Said {
    status: u8,
    stdout: String,
    stderr: String,
}

/// Runs `js` with `words` (`js` first) in this process.
fn js(words: &[String]) -> Said {
    let (mut stdout, mut stderr) = (Vec::new(), Vec::new());
    let services = js_cli::Services::new(Box::new(|_| Ok(())));
    let status = js_cli::run_with(
        words.iter().map(Into::into).collect(),
        &mut stdout,
        &mut stderr,
        services,
    );
    Said {
        status,
        stdout: String::from_utf8_lossy(&stdout).into_owned(),
        stderr: String::from_utf8_lossy(&stderr).into_owned(),
    }
}

/// A tar of the image's one layer: `bin/busybox`, the runner's static busybox, and `bin/echo`,
/// a link to it (busybox runs the program its name says), all owned by root of the image.
fn busybox_layer(busybox: &[u8]) -> Vec<u8> {
    let mut tar = tar::Builder::new(Vec::new());
    let header = |kind: tar::EntryType, mode: u32, size: u64| {
        let mut h = tar::Header::new_gnu();
        h.set_entry_type(kind);
        h.set_mode(mode);
        h.set_size(size);
        h.set_uid(0);
        h.set_gid(0);
        h.set_mtime(0);
        h
    };
    let mut dir = header(tar::EntryType::Directory, 0o755, 0);
    tar.append_data(&mut dir, "bin/", std::io::empty())
        .expect("the layer's bin/");
    let mut file = header(tar::EntryType::Regular, 0o755, busybox.len() as u64);
    tar.append_data(&mut file, "bin/busybox", busybox)
        .expect("the layer's busybox");
    let mut link = header(tar::EntryType::Symlink, 0o777, 0);
    tar.append_link(&mut link, format!("bin/{JOB_PROGRAM}"), "busybox")
        .expect("the layer's echo");
    tar.into_inner().expect("the layer")
}

/// The image of `layer` for this machine: an OCI manifest, its config (with the layer's digest
/// as its one diff id, the layer being uncompressed) and the layer.
fn image_of(layer: Vec<u8>) -> Artifact {
    let architecture = match std::env::consts::ARCH {
        "x86_64" => "amd64",
        "aarch64" => "arm64",
        other => other,
    };
    let config = format!(
        r#"{{"architecture":"{architecture}","os":"linux","config":{{"Env":["PATH=/bin"]}},"rootfs":{{"type":"layers","diff_ids":["{}"]}}}}"#,
        Digest::of(&layer)
    );
    Artifact::build(
        "application/vnd.oci.image.manifest.v1+json",
        None,
        "application/vnd.oci.image.config.v1+json",
        config.into_bytes(),
        "application/vnd.oci.image.layer.v1.tar",
        vec![layer],
    )
}

/// The page's `job wait`, given up on at [`JOB_WITHIN`] with what `job get` says of the job and
/// the agent's log.
fn wait_bounded(wait: &[String], agent: &mut Agent) -> Said {
    let (sent, said) = mpsc::channel();
    let words = wait.to_vec();
    std::thread::spawn(move || {
        let _ = sent.send(js(&words));
    });
    let mut answer = None;
    let ended = host::watch(|w| {
        w.until(JOB_WITHIN, &mut || match said.try_recv() {
            Ok(given) => {
                answer = Some(given);
                Seen::Yes
            }
            // The wait's thread ended without an answer (it panicked): nothing more will come.
            Err(mpsc::TryRecvError::Disconnected) => Seen::Yes,
            Err(mpsc::TryRecvError::Empty) => Seen::No("the job has not ended".to_owned()),
        })
    })
    .within("the page's job wait", JOB_WITHIN);
    match (ended, answer) {
        (Ok(_), Some(given)) => given,
        (outcome, _) => {
            let get: Vec<String> = wait
                .iter()
                .map(|w| {
                    if w == "wait" {
                        "get".to_owned()
                    } else {
                        w.clone()
                    }
                })
                .collect();
            let job = js(&get);
            panic!(
                "{outcome:?}: {wait:?}\nthe job: exit {}\n{}{}\n{}",
                job.status,
                job.stdout,
                job.stderr,
                agent.log()
            );
        }
    }
}

/// The agent this checkout built: `js-agent` in the directory above this test's binary's.
fn built_agent() -> PathBuf {
    let exe = std::env::current_exe().expect("the test's own path");
    let agent = exe
        .parent()
        .and_then(Path::parent)
        .map(|dir| dir.join("js-agent"))
        .expect("the build's directory");
    assert!(
        agent.is_file(),
        "no agent at {}: build it first (cargo build -p js-agent --bin js-agent)",
        agent.display()
    );
    agent
}

#[test]
#[ignore = "root, OpenSSL, a rootful Podman and a static busybox: run by the agent-privilege job"]
fn the_install_page_runs_a_job_from_its_certificates_to_its_result() {
    let page = std::fs::read_to_string(
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../../docs/install.md"),
    )
    .expect("read docs/install.md");
    let subuid_user = need("JS_INSTALL_SUBUID_USER");
    let busybox = std::fs::read(need("JS_B_BUSYBOX")).expect("read the runner's busybox");
    let program = built_agent();

    // The page's image, served on the loopback: the same repository, this image's digest.
    let runtime = tokio::runtime::Runtime::new().expect("the registry's runtime");
    let registry = runtime.block_on(Fixture::start_plain());
    let served = image_of(busybox_layer(&busybox));
    registry.publish(&served);
    let [page_pull]: [Vec<String>; 1] = page_commands(&page, INSTALL_PULL, &[])
        .try_into()
        .expect("one pull");
    let page_image = page_pull.last().expect("the pull's image").clone();
    let repository = page_image
        .split_once('/')
        .and_then(|(_, rest)| rest.split_once('@'))
        .map(|(repository, _)| repository)
        .unwrap_or_else(|| panic!("the page's image {page_image} is no host/repository@digest"));
    let registry_at = registry.at("127.0.0.1");
    let image = format!("{registry_at}/{repository}@{}", served.digest);

    let scratch = js_testkit::dir::TestDir::under(std::env::temp_dir(), "js-install-page");
    let etc = scratch.join("etc");
    host::directory(&etc, 0o700);
    let text = |p: &Path| format!("{}/", p.display());
    let (etc_dir, server_dir, agent_dir) = (
        text(&etc),
        text(&scratch.join("server")),
        text(&scratch.join("agent")),
    );
    // The page's paths, user and image moved; its ports are moved apart, the server's to port 0
    // and the others' to the relays in front of the server once it runs.
    let paths = [
        ("/etc/jobscheduler/", etc_dir.as_str()),
        ("/etc/js-agent/", etc_dir.as_str()),
        ("/var/lib/jobscheduler/", server_dir.as_str()),
        ("/var/lib/js-agent/", agent_dir.as_str()),
        (PAGE_SUBUID_USER, subuid_user.as_str()),
        (page_image.as_str(), image.as_str()),
    ];
    let with_ports = |agent_port: &str, job_port: &str| -> Vec<(String, String)> {
        paths
            .iter()
            .map(|(from, to)| ((*from).to_owned(), (*to).to_owned()))
            .chain([
                (":7300".to_owned(), agent_port.to_owned()),
                (":7301".to_owned(), job_port.to_owned()),
            ])
            .collect()
    };

    // 1. The certificates, and the client token.
    at_step("1. the certificates' recipe");
    let recipe = page_block(&page, INSTALL_CERTIFICATES).join("\n") + "\n";
    let mut sh = Command::new("sh")
        .arg("-eu")
        .current_dir(&etc)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("start sh");
    sh.stdin
        .take()
        .expect("sh's stdin")
        .write_all(recipe.as_bytes())
        .expect("give sh the recipe");
    let made = sh.wait_with_output().expect("the recipe's end");
    assert!(
        made.status.success(),
        "the certificates' recipe: {}\n{}{}",
        made.status,
        String::from_utf8_lossy(&made.stdout),
        String::from_utf8_lossy(&made.stderr)
    );

    // 2. The server, with the page's pool file where its command line names it.
    at_step("2. the server");
    let pool = page_block(&page, INSTALL_POOL_BLOCK).join("\n") + "\n";
    host::put(&etc.join("agent-pool.toml"), pool, 0o600);
    host::directory(&scratch.join("server"), 0o700);
    let server_moves = with_ports(":0", ":0");
    let [server]: [Vec<String>; 1] = page_commands(&page, INSTALL_SERVER, &as_pairs(&server_moves))
        .try_into()
        .expect("one server command line");
    let files = server::Files::new(server, etc.join("client-token"), etc.join("ca.pem"));
    let _server = server::Server::start(&files);
    let owned_moves = with_ports(
        &format!(":{}", files.agent_port),
        &format!(":{}", files.job_port),
    );
    let moves = as_pairs(&owned_moves);

    // 3. The agent, on a scratch root of its own file system.
    at_step("3. the agent");
    let [mut agent]: [Vec<String>; 1] = page_commands(&page, INSTALL_AGENT, &moves)
        .try_into()
        .expect("one agent command line");
    host::directory(&scratch.join("agent/state"), 0o700);
    let _scratch_root = Tmpfs::mount(&scratch.join("agent/scratch"));
    agent[0] = program.display().to_string();
    let log = scratch.join("js-agent.log");
    let stderr = std::fs::File::create(&log).expect("the agent's log");
    let mut agent = Agent {
        child: Command::new(&agent[0])
            .args(&agent[1..])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(stderr)
            .spawn()
            .expect("start the agent"),
        log,
    };

    // 4. The image, pulled by the page's command from the registry, which a file of the test's
    // own lets Podman reach over plain http.
    let [pull]: [Vec<String>; 1] = page_commands(&page, INSTALL_PULL, &moves)
        .try_into()
        .expect("one pull");
    let registries = scratch.join("registries.conf");
    host::put(
        &registries,
        format!("[[registry]]\nlocation = \"{registry_at}\"\ninsecure = true\n"),
        0o600,
    );
    at_step("4. the page's pull");
    let pull_log = scratch.join("pull.log");
    let mut pulling = Command::new(&pull[0])
        .args(&pull[1..])
        .env("CONTAINERS_REGISTRIES_CONF", &registries)
        .stdin(Stdio::null())
        .stdout(std::fs::File::create(&pull_log).expect("the pull's log"))
        .stderr(std::fs::File::create(scratch.join("pull.err")).expect("the pull's errors"))
        .spawn()
        .expect("start the page's pull");
    let said_pull = || {
        format!(
            "{}{}\nthe registry was asked: {:?}",
            std::fs::read_to_string(&pull_log).unwrap_or_default(),
            std::fs::read_to_string(scratch.join("pull.err")).unwrap_or_default(),
            registry.requests()
        )
    };
    let mut status = None;
    let pulled = host::watch(|w| {
        w.until(PULL_WITHIN, &mut || match pulling.try_wait() {
            Ok(Some(ended)) => {
                status = Some(ended);
                Seen::Yes
            }
            Ok(None) => Seen::No("still pulling".to_owned()),
            Err(e) => Seen::No(format!("the pull's state: {e}")),
        })
    })
    .within("the page's pull", PULL_WITHIN);
    if let Err(why) = pulled {
        let _ = pulling.kill();
        let _ = pulling.wait();
        panic!("{why}: {pull:?}\n{}", said_pull());
    }
    assert!(
        status.is_some_and(|s| s.success()),
        "the page's pull {pull:?}: {status:?}\n{}",
        said_pull()
    );

    let client = page_commands(&page, INSTALL_CLIENT, &moves);
    let [list, submit, wait, result] = client.as_slice() else {
        panic!("the host list, the submit, the wait and the result: {client:?}")
    };
    let host_id = {
        let page_agent = page_commands(&page, INSTALL_AGENT, &[]);
        let words = &page_agent[0];
        let at = words
            .iter()
            .position(|w| w == "--host-id")
            .expect("--host-id");
        words[at + 1].clone()
    };
    let listed = (
        format!("hosts[0].id: {host_id}"),
        "hosts[0].state: live".to_owned(),
    );
    host::watch(|w| {
        w.until(SESSION_WITHIN, &mut || {
            let said = js(list);
            let lines: Vec<&str> = said.stdout.lines().collect();
            if said.status == 0
                && lines.contains(&listed.0.as_str())
                && lines.contains(&listed.1.as_str())
            {
                Seen::Yes
            } else {
                Seen::No(format!(
                    "exit {}: {}{}",
                    said.status, said.stdout, said.stderr
                ))
            }
        })
    })
    .within(&format!("{host_id} listed live"), SESSION_WITHIN)
    .unwrap_or_else(|why| panic!("{why}\n{}", agent.log()));

    // 5. The job. The wait runs on a thread of its own, so a job that never ends fails the test
    // at JOB_WITHIN with the job's state, rather than holding it until the workflow's limit.
    for (step, command) in [("submit", submit), ("wait", wait), ("result", result)] {
        at_step(&format!("5. the job's {step}"));
        let said = if step == "wait" {
            wait_bounded(command, &mut agent)
        } else {
            js(command)
        };
        assert_eq!(
            said.status,
            0,
            "{step}: {command:?}\nstdout: {}\nstderr: {}\n{}",
            said.stdout,
            said.stderr,
            agent.log()
        );
        match step {
            "wait" => {
                let id = command.last().expect("the job's id");
                assert_eq!(said.stdout, format!("job {id} succeeded\n"));
            }
            "result" => {
                let echoed = submit
                    .windows(2)
                    .rev()
                    .find(|w| w[0] == "--spec.args")
                    .map(|w| w[1].as_str())
                    .expect("the job's arguments");
                assert!(
                    said.stdout.lines().any(|l| l == echoed),
                    "the result prints {echoed:?}: {}",
                    said.stdout
                );
            }
            _ => {}
        }
    }
}
