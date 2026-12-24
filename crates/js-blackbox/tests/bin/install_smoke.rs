//! The driver of the install smoke: a clean install of the released js-agent as the install page
//! (`docs/install.md`) has a user make one. The Buck2 target
//! `//crates/js-blackbox:install_smoke` (a buildrules `blackbox_test`, BUCK beside Cargo.toml) runs
//! it once the blackbox runner has unpacked the released js-agent `.deb` onto the bare Ubuntu image
//! of the build farm, with one argument, the root the package was put onto (`/` on the farm); the
//! test is its exit status.
//!
//! It holds the installed package to two things, and says `PASS` or `FAIL` for each:
//!
//! - `package-walk`: the package's tmpfiles.d file (`usr/lib/tmpfiles.d/js-agent-crun.conf` under
//!   the root) lets a job's ids walk down to the run directory below the scratch root
//!   (`js_blackbox::walk_problems`). komira-ai/jobscheduler#1013's package failed it.
//! - `install-page`: the install page's "Start the server", with the page's command line and pool
//!   file (`install/`, held to the page by tests/judge.rs), run as this repository's
//!   js-lease-server in the driver's process, its certificate and key and the hosts' CA
//!   (`--tls-cert`, `--tls-key` and `--agent-client-ca`) minted for the run; the released agent,
//!   given the page's `--pool` and the host's certificate and key (`--host-cert`, `--host-key`)
//!   and reaching the server over TLS on the loopback, is in a session with it (listed live by
//!   the job service with the package's version, its health route 200) within
//!   `js_blackbox::SESSION_WITHIN` of its start. The test certificates are minted for the run.
//!
//! What the farm's job cannot do, which the page's steps do: install with dpkg and its maintainer
//! script, apply the tmpfiles file, run systemd, mount the scratch disk, make the certificates
//! with OpenSSL (the image has no `openssl`), or run a job (the job is an ordinary user, and the
//! agent's job runtime needs root): the agent runs with `--no-jobs`. The page's certificates and
//! "Submit a job" are run by tests/install_page.rs, as root on a hosted runner.
//!
//! It is a `[[bin]]` (Cargo.toml) and not a test target for the reason the black-box driver is
//! (tests/bin/driver.rs): libtest's `main` would take the root for a test name filter.

use std::process::ExitCode;

#[cfg(target_os = "linux")]
#[allow(
    dead_code,
    reason = "the black-box driver's module; the install smoke uses its program, spawn, Agent and names alone"
)]
#[path = "driver/agent.rs"]
mod agent;
#[cfg(target_os = "linux")]
#[path = "driver/host.rs"]
mod host;
#[cfg(target_os = "linux")]
#[allow(
    dead_code,
    reason = "the black-box driver's module; the install smoke takes the server's identity as PEM alone"
)]
#[path = "driver/pki.rs"]
mod pki;
#[cfg(target_os = "linux")]
#[allow(
    dead_code,
    reason = "the black-box driver's module; the install smoke starts a server of Files::new alone"
)]
#[path = "driver/server.rs"]
mod server;

/// What a run that is not the blackbox runner's says.
const NOT_THE_RUNNER: &str = "js-blackbox-install-smoke: usage: js-blackbox-install-smoke ROOT (an absolute path); the install smoke is the Buck2 target //crates/js-blackbox:install_smoke, run with `buck2 test` on the build farm";

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match args.as_slice() {
        [root] if root.starts_with('/') => drive(std::path::Path::new(root)),
        _ => {
            eprintln!("{NOT_THE_RUNNER}");
            ExitCode::from(2)
        }
    }
}

#[cfg(not(target_os = "linux"))]
fn drive(_root: &std::path::Path) -> ExitCode {
    eprintln!("js-blackbox-install-smoke: the install smoke runs on Linux only");
    ExitCode::FAILURE
}

#[cfg(target_os = "linux")]
fn drive(root: &std::path::Path) -> ExitCode {
    let mut failed = 0u32;
    for (name, step) in [
        (
            "package-walk",
            package_walk as fn(&std::path::Path) -> Result<(), String>,
        ),
        ("install-page", install_page),
    ] {
        match step(root) {
            Ok(()) => println!("PASS {name}"),
            Err(why) => {
                println!("FAIL {name}: {why}");
                failed += 1;
            }
        }
    }
    if failed == 0 {
        ExitCode::SUCCESS
    } else {
        println!("{failed} step(s) failed");
        ExitCode::FAILURE
    }
}

/// The package's tmpfiles.d file, as the package put it under `root`, lets a job's ids walk down
/// to the run directory.
#[cfg(target_os = "linux")]
fn package_walk(root: &std::path::Path) -> Result<(), String> {
    let path = root.join(js_blackbox::TMPFILES);
    let text =
        std::fs::read_to_string(&path).map_err(|e| format!("read {}: {e}", path.display()))?;
    let problems = js_blackbox::walk_problems(&text);
    if problems.is_empty() {
        Ok(())
    } else {
        Err(problems.join("; "))
    }
}

/// The install page's server and the released agent with the page's flags are in a session.
#[cfg(target_os = "linux")]
fn install_page(root: &std::path::Path) -> Result<(), String> {
    use std::collections::BTreeMap;
    use std::time::Duration;

    use js_blackbox::{
        INSTALL_POOL, INSTALL_POOL_NAME, INSTALL_SERVER_ARGS, LIVE, SESSION_WITHIN, Seen,
        arguments, host as host_of, render,
    };

    let scratch = js_testkit::dir::TestDir::under(std::env::temp_dir(), "js-install-smoke");
    let (program, version) = agent::program(root);
    let etc = scratch.join("etc");
    host::directory(&etc, 0o700);
    let client_token = etc.join("client-token");
    let pool = etc.join("agent-pool.toml");
    host::put(&client_token, host::random_hex(), 0o600);
    host::put(&pool, INSTALL_POOL, 0o644);
    // The server's certificate and key, and the CA the hosts' certificates chain to, which the
    // page's command line names for an agent to be admitted. The server's certificate is also
    // the file the agent and the job service's client trust it by.
    let ca = pki::ca();
    let pki::ServerIdentity { pem, key_pem, .. } = pki::server_identity();
    let server_pem = etc.join("server.pem");
    put_public(&server_pem, &pem, "the server's certificate");
    let tls_key = etc.join("tls.key");
    host::put(&tls_key, key_pem, 0o600);
    let agent_ca = etc.join("agent-client-ca.pem");
    put_public(&agent_ca, &ca.pem(), "the hosts' CA");
    let text = |p: &std::path::Path| p.display().to_string();
    // Each listener on port 0: the server binds it, and its clients dial the relays of `files`.
    let args = render(
        INSTALL_SERVER_ARGS,
        &BTreeMap::from([
            ("agent_port", "0".to_owned()),
            ("job_port", "0".to_owned()),
            ("state", text(&scratch.join("state"))),
            ("client_token", text(&client_token)),
            ("pool", text(&pool)),
            ("tls_cert", text(&server_pem)),
            ("tls_key", text(&tls_key)),
            ("agent_client_ca", text(&agent_ca)),
        ]),
    )?;
    let mut argv = vec!["js-lease-server".to_owned()];
    argv.extend(arguments(&args));
    let files = server::Files::new(argv, client_token.clone(), server_pem.clone());
    let _server = server::Server::start(&files);
    let client = js_client::Client::connect(
        &format!("https://127.0.0.1:{}", files.job_port),
        &client_token,
        Some(server_pem.as_path()),
        Duration::from_secs(10),
    )
    .map_err(|e| format!("the job service's client: {e}"))?;

    // The host's certificate and key, owner-only key, as hostkeeper keeps them.
    let (host_cert, host_key) = pki::host_identity(&ca);
    let crt = scratch.join("js-agent/host.crt");
    let key = scratch.join("js-agent/host.key");
    host::put(&crt, host_cert, 0o644);
    host::put(&key, host_key, 0o600);
    let mut agent = agent::spawn(
        &program,
        version.clone(),
        &scratch,
        &[
            format!(
                "--server=https://{}:{}",
                agent::SERVER_NAME,
                files.agent_port
            ),
            format!("--pool={INSTALL_POOL_NAME}"),
            format!("--ca-cert={}", server_pem.display()),
            format!("--host-cert={}", crt.display()),
            format!("--host-key={}", key.display()),
            format!("--host-id={}", agent::HOST_ID),
        ],
    );
    let session = || {
        let listed = client
            .get("/v1/hosts")
            .map_err(|e| format!("GET /v1/hosts: {e}"))
            .and_then(|reply| match reply.status {
                200 => host_of(&reply.body, agent::HOST_ID)
                    .ok_or_else(|| format!("{} is not listed", agent::HOST_ID)),
                status => Err(format!("GET /v1/hosts: {status} {}", reply.body)),
            });
        match (listed, agent.healthy()) {
            (Ok(h), Ok(())) if h.state == LIVE && h.agent_version == version => Seen::Yes,
            (h, health) => Seen::No(format!("host {h:?}, health {health:?}")),
        }
    };
    let after = host::watch(|w| w.until(SESSION_WITHIN, &mut || session()))
        .within(
            &format!("in a session with js-agent {version}"),
            SESSION_WITHIN,
        )
        .map_err(|why| format!("{why}\n{}", agent.log()))?;
    println!(
        "install-page: in a session {} ms after the agent started",
        after.as_millis()
    );
    Ok(())
}

/// Writes the public PEM `pem` to `path`, readable by all, in a directory that is there. A
/// failure names the file by `what` alone.
#[cfg(target_os = "linux")]
fn put_public(path: &std::path::Path, pem: &str, what: &str) {
    use std::os::unix::fs::PermissionsExt as _;
    std::fs::write(path, pem).unwrap_or_else(|e| panic!("write {what}: {e}"));
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o644))
        .unwrap_or_else(|e| panic!("chmod {what}: {e}"));
}
