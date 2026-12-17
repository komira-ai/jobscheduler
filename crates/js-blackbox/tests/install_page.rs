//! The install page (`docs/install.md`) followed to its end, as a newcomer follows it on one
//! machine: the certificates' recipe, the server, an agent that takes jobs, and a job submitted
//! with `js`, waited for and its result read. Every step is the page's own block, read from the
//! page when the test runs (`js_blackbox::block`); a page whose step no longer works fails here.
//!
//! The farm's install smoke (tests/bin/install_smoke.rs) cannot do this: its job is an ordinary
//! user, and every runtime of the agent needs root. This test is `#[ignore]`d, and needs what the
//! page's reader has: root, OpenSSL, a rootful Podman with the page's image already pulled (the
//! agent pulls none), a user with a subordinate id range, and the agent this checkout built
//! (`cargo build -p js-agent --bin js-agent`, which puts it beside the directory of this test's
//! binary). The `live-podman` job of `.github/workflows/ci.yml` makes them and runs it under
//! `sudo`, with two variables: `JS_LIVE_IMAGE`, the image it pulled, which must be the page's,
//! and `JS_LIVE_SUBUID_USER`, the user whose range the agent maps the jobs onto, in the place of
//! the page's `jsjob`, which only the package makes. A missing piece is a failure, never a skip.
//!
//! Each step, and what passes it:
//!
//! 1. the certificates: the page's recipe, run whole by `sh -eu` in a directory of the test's,
//!    exits 0;
//! 2. the server: the page's pool file and command line, run in this process (as the install
//!    smoke runs it), start;
//! 3. the agent: the page's command line, with the program this checkout built, starts, and the
//!    page's `js ... host list` lists it live within [`js_blackbox::SESSION_WITHIN`];
//! 4. the job: the page's `submit`, `wait` and `result` each exit 0; `wait` prints
//!    `job <id> succeeded`, and `result` prints a line that is the job's last argument (the
//!    page's `echo` prints it).
//!
//! What the page writes as a path under `/etc/jobscheduler`, `/etc/js-agent`,
//! `/var/lib/jobscheduler` or `/var/lib/js-agent`, and its ports 7300 and 7301, are moved to the
//! test's own ([`js_blackbox::relocate`]): the recipe's directory, a scratch directory, and ports
//! the kernel picks. The scratch root is a tmpfs mounted for the run, so it is on a file system
//! of its own, as the page's step 2 has it.
#![cfg(target_os = "linux")]

use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};

use js_blackbox::{
    INSTALL_AGENT, INSTALL_CERTIFICATES, INSTALL_CLIENT, INSTALL_POOL_BLOCK, INSTALL_PULL,
    INSTALL_SERVER, SESSION_WITHIN, Seen, block, commands, relocate,
};
use nix::mount::{MntFlags, MsFlags, mount, umount2};

#[allow(
    dead_code,
    reason = "the black-box driver's module; this test uses its files, ports and watch alone"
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

fn need(name: &str) -> String {
    std::env::var(name).unwrap_or_else(|_| panic!("{name} must be set: see the module docs"))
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
#[ignore = "root, OpenSSL, a rootful Podman and the page's image: run by the live-podman job"]
fn the_install_page_runs_a_job_from_its_certificates_to_its_result() {
    let page = std::fs::read_to_string(
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../../docs/install.md"),
    )
    .expect("read docs/install.md");
    let image = need("JS_LIVE_IMAGE");
    let subuid_user = need("JS_LIVE_SUBUID_USER");
    let program = built_agent();

    let scratch = js_testkit::dir::TestDir::under(std::env::temp_dir(), "js-install-page");
    let certs = scratch.join("certs");
    host::directory(&certs, 0o700);
    let (agent_port, job_port) = (host::free_port(), host::free_port());
    let text = |p: &Path| format!("{}/", p.display());
    let (certs_dir, server_dir, agent_dir) = (
        text(&certs),
        text(&scratch.join("server")),
        text(&scratch.join("agent")),
    );
    let (agent_port, job_port) = (format!(":{agent_port}"), format!(":{job_port}"));
    let moves = [
        ("/etc/jobscheduler/", certs_dir.as_str()),
        ("/etc/js-agent/", certs_dir.as_str()),
        ("/var/lib/jobscheduler/", server_dir.as_str()),
        ("/var/lib/js-agent/", agent_dir.as_str()),
        (":7300", agent_port.as_str()),
        (":7301", job_port.as_str()),
        (PAGE_SUBUID_USER, subuid_user.as_str()),
    ];

    // 1. The certificates, and the client token.
    let recipe = page_block(&page, INSTALL_CERTIFICATES).join("\n") + "\n";
    let mut sh = Command::new("sh")
        .arg("-eu")
        .current_dir(&certs)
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
    let pool = page_block(&page, INSTALL_POOL_BLOCK).join("\n") + "\n";
    host::put(&certs.join("agent-pool.toml"), pool, 0o600);
    host::directory(&scratch.join("server"), 0o700);
    let [server]: [Vec<String>; 1] = page_commands(&page, INSTALL_SERVER, &moves)
        .try_into()
        .expect("one server command line");
    let files = server::Files::new(
        server,
        (0, 0),
        certs.join("client-token"),
        certs.join("ca.pem"),
    );
    let _server = server::Server::start(&files);

    // 3. The agent, on a scratch root of its own file system.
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

    let [pull]: [Vec<String>; 1] = page_commands(&page, INSTALL_PULL, &moves)
        .try_into()
        .expect("one pull");
    assert_eq!(
        pull.last(),
        Some(&image),
        "the page's image is the one the workflow pulled"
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

    // 4. The job.
    for (step, command) in [("submit", submit), ("wait", wait), ("result", result)] {
        let said = js(command);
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
