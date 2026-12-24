//! The server under test: the released js-lease-server (`usr/bin/js-lease-server` under the
//! root), started as a process of its own with the farm's command line (js-blackbox's
//! `farm/js-server.args`), its secrets, configuration and state in a scratch directory of the
//! scenario's, its store a database of the run's Postgres server; and the driver's two ways of
//! talking to it besides the stand-in hosts: the job service's HTTP gateway and `/metrics`.
//!
//! Every listener of the server binds port 0, so the kernel picks its port as it binds and no
//! other program can take it first; the driver reads where each is from what the server writes
//! once it listens (`js_blackbox::server_listens`).

use std::collections::BTreeMap;
use std::fs;
use std::io::{BufRead, BufReader};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::Arc;
use std::time::Duration;

use js_blackbox::{FARM_POOL, MAC_POOL, SERVER_ARGS, arguments, render, server_listens};
use js_queue_blackbox::config::{ClassedClient, config_file};
use js_queue_blackbox::metrics::Scrape;
use rustls::crypto::ring::default_provider;
use serde_json::{Value, json};
use ureq::Agent;
use ureq::tls::{Certificate, ClientCert, PrivateKey, RootCerts, TlsConfig, TlsProvider};

use crate::Ctx;
use crate::pki::Identity;

/// Where the server's package puts it, under the root.
pub const SERVER: &str = "usr/bin/js-lease-server";

/// The name of the pool the stand-in hosts join.
pub const STANDIN_POOL: &str = "blackbox-standin";

/// The line of the farm's Linux pool file that bounds its hosts.
const FARM_MACHINES: &str = "max_machines = 6\n";

/// The bound of the stand-ins' pool: as many hosts as the scenario with the most has, and more.
const STANDIN_MACHINES: &str = "max_machines = 20\n";

/// The image every job names: the job service checks its form, and no job runs it.
const IMAGE: &str = "registry.example/blackbox@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";

/// How long one request to the server may take before it fails: a guard for a server that
/// stops answering, never a pass condition.
const REQUEST_LIMIT: Duration = Duration::from_secs(120);

/// The longest the driver waits for the server to say it listens before it ends it: a guard for
/// a server that hangs at start, never a pass condition.
const START_LIMIT: Duration = Duration::from_secs(120);

/// One GiB.
pub const GIB: u64 = 1 << 30;

/// `server.listen` of a configuration file: port 0 of a loopback address of its own.
const OTHER_LISTEN: &str = "127.0.0.2:0";

/// The pool file of the stand-in hosts, which the command line's own test pool
/// (`pool-no-jobs.toml`) names: the farm's Linux pool (its heartbeat, its execution mode and the
/// capabilities its hosts report), under its own name and with room for more hosts.
pub fn standin_pool() -> Result<String, String> {
    let farm = render(
        FARM_POOL,
        &BTreeMap::from([("pool", STANDIN_POOL.to_owned())]),
    )?;
    if !farm.contains(FARM_MACHINES) {
        return Err(format!(
            "the farm's pool file no longer holds `{}`",
            FARM_MACHINES.trim()
        ));
    }
    Ok(farm.replace(FARM_MACHINES, STANDIN_MACHINES))
}

/// Writes `contents` to `path` with the permissions `mode`.
fn put(path: &Path, contents: &str, mode: u32) -> Result<(), String> {
    fs::write(path, contents).map_err(|e| format!("{}: {e}", path.display()))?;
    fs::set_permissions(path, fs::Permissions::from_mode(mode))
        .map_err(|e| format!("{}: {e}", path.display()))
}

/// Makes the directory `path` with the permissions `mode`.
fn directory(path: &Path, mode: u32) -> Result<(), String> {
    fs::create_dir_all(path).map_err(|e| format!("{}: {e}", path.display()))?;
    fs::set_permissions(path, fs::Permissions::from_mode(mode))
        .map_err(|e| format!("{}: {e}", path.display()))
}

/// A token of 64 hex digits, from the system's random source.
fn token() -> Result<String, String> {
    let mut bytes = [0u8; 32];
    let mut random = fs::File::open("/dev/urandom").map_err(|e| e.to_string())?;
    std::io::Read::read_exact(&mut random, &mut bytes).map_err(|e| e.to_string())?;
    Ok(bytes.iter().map(|b| format!("{b:02x}")).collect())
}

/// An HTTP agent that trusts `server` alone and presents `client`, if given.
pub fn agent(server: &Identity, client: Option<&Identity>) -> Result<Agent, String> {
    let pem = |what: &str, e: ureq::Error| format!("{what}: {e}");
    let root = Certificate::from_pem(server.cert.as_bytes())
        .map_err(|e| pem("the server's certificate", e))?;
    let cert = match client {
        Some(id) => Some(ClientCert::new_with_certs(
            &[Certificate::from_pem(id.cert.as_bytes())
                .map_err(|e| pem("a host certificate", e))?],
            PrivateKey::from_pem(id.key.as_bytes()).map_err(|e| pem("a host key", e))?,
        )),
        None => None,
    };
    let tls = TlsConfig::builder()
        .provider(TlsProvider::Rustls)
        .root_certs(RootCerts::new_with_certs(&[root]))
        .client_cert(cert)
        .unversioned_rustls_crypto_provider(Arc::new(default_provider()))
        .build();
    let config = Agent::config_builder()
        .http_status_as_error(false)
        .timeout_global(Some(REQUEST_LIMIT))
        .tls_config(tls)
        .build();
    Ok(Agent::new_with_config(config))
}

/// The answer to one request: its status and its body as JSON (`null` when it has none).
pub struct Reply {
    /// The status.
    pub status: u16,
    /// The body.
    pub body: Value,
}

/// Sends `body` (or nothing) by `method` to `url`, with the bearer `token` if given.
pub fn call(
    agent: &Agent,
    method: &str,
    url: &str,
    token: Option<&str>,
    body: Option<&Value>,
) -> Result<Reply, String> {
    let bearer = token.map(|t| format!("Bearer {t}"));
    let sent = match (method, body) {
        ("GET", _) => {
            let mut request = agent.get(url);
            if let Some(b) = &bearer {
                request = request.header("authorization", b);
            }
            request.call()
        }
        (_, body) => {
            let mut request = agent.post(url).content_type("application/json");
            if let Some(b) = &bearer {
                request = request.header("authorization", b);
            }
            request.send(body.map_or_else(|| "{}".to_owned(), Value::to_string))
        }
    };
    let mut response = sent.map_err(|e| format!("{method} {url}: {e}"))?;
    let status = response.status().as_u16();
    let text = response
        .body_mut()
        .with_config()
        .limit(64 << 20)
        .read_to_string()
        .map_err(|e| format!("{method} {url}: the answer: {e}"))?;
    let body = match text.trim() {
        "" => Value::Null,
        text => serde_json::from_str(text).map_err(|e| format!("{method} {url}: {e}: {text}"))?,
    };
    Ok(Reply { status, body })
}

/// A number of the gateway's JSON, which writes a 64-bit one as a string.
pub fn number(value: &Value) -> Option<u64> {
    value
        .as_u64()
        .or_else(|| value.as_str().and_then(|s| s.parse().ok()))
}

/// The server's files and command line, written once for a scenario.
pub struct Files {
    argv: Vec<String>,
    /// The operator's token (`--token-file`), which the driver reads every job with.
    pub operator: String,
    /// The token of the farm's client (`--client-token kbf=...`).
    pub farm_client: String,
    /// The tokens of the classed clients, by name.
    pub classed: BTreeMap<String, String>,
    /// The directory the server's output goes to.
    dir: PathBuf,
}

impl Files {
    /// Writes the server's files for the scenario `name` under the run's scratch directory:
    /// its private files, its configuration (the farm's pool files, the stand-ins' pool, the
    /// hosts' CA), its state directory, and its command line, the farm's, with the store the
    /// database `store_url`. With `classed` clients, the command line is written as a
    /// configuration file that adds them (js_queue_blackbox::config).
    pub fn write(
        ctx: &Ctx,
        name: &str,
        store_url: &str,
        classed: &[(&str, js_queue_blackbox::order::Class)],
    ) -> Result<Files, String> {
        let dir = ctx.scratch.join(name);
        let private_files = dir.join("server-private");
        let etc = dir.join("server-etc");
        let state = dir.join("server-state");
        directory(&private_files, 0o700)?;
        directory(&etc, 0o755)?;
        directory(&state, 0o700)?;
        let operator = token()?;
        let farm_client = token()?;
        for (file, contents) in [
            ("tls.key", ctx.pki.server.key.clone()),
            ("token", operator.clone()),
            ("join-tokens", format!("{}\n", token()?)),
            ("store.url", format!("{store_url}\n")),
            ("kbf-client-token", farm_client.clone()),
        ] {
            put(&private_files.join(file), &contents, 0o400)?;
        }
        let farm_pool =
            |shape: &str, pool: &str| render(shape, &BTreeMap::from([("pool", pool.to_owned())]));
        let mut pools = BTreeMap::new();
        for (file, contents) in [
            ("pool.toml", farm_pool(FARM_POOL, "blackbox")?),
            ("pool-mac-build.toml", farm_pool(MAC_POOL, "blackbox-mac")?),
            ("pool-no-jobs.toml", standin_pool()?),
        ] {
            let path = etc.join(file);
            put(&path, &contents, 0o444)?;
            pools.insert(path.display().to_string(), contents);
        }
        put(&etc.join("tls.pem"), &ctx.pki.server.cert, 0o444)?;
        put(&etc.join("agent-client-ca.pem"), &ctx.pki.ca_pem(), 0o444)?;
        // Every listener on port 0: the server binds each, and says where (`Server::start`).
        let text = |p: &Path| p.display().to_string();
        let args = render(
            SERVER_ARGS,
            &BTreeMap::from([
                ("agent_port", "0".to_owned()),
                ("job_port", "0".to_owned()),
                ("ready_port", "0".to_owned()),
                ("metrics_port", "0".to_owned()),
                ("secrets", text(&private_files)),
                ("etc", text(&etc)),
                ("state", text(&state)),
            ]),
        )?;
        // The store is Postgres here, as on the control host: the flag that lets the in-process
        // test of the agent keep a SQLite file is the one line of the farm's command line left out.
        let mut argv: Vec<String> = arguments(&args)
            .into_iter()
            .filter(|a| a != "--allow-sqlite-store")
            .collect();
        let mut tokens = BTreeMap::new();
        if !classed.is_empty() {
            let mut clients = Vec::new();
            for (client, class) in classed {
                let path = private_files.join(format!("{client}-token"));
                let secret = token()?;
                put(&path, &secret, 0o400)?;
                tokens.insert((*client).to_owned(), secret);
                clients.push(ClassedClient {
                    name: (*client).to_owned(),
                    token_file: text(&path),
                    class: *class,
                });
            }
            // `server.listen` on another loopback address than `server.agent_listen` (the
            // command line's `--listen`, port 0 too): the server refuses the two the same.
            let file =
                config_file(&argv, &pools, OTHER_LISTEN, &clients).map_err(|e| e.to_string())?;
            let path = etc.join("js-server.toml");
            put(&path, &file, 0o444)?;
            argv = vec!["--config".to_owned(), text(&path)];
        }
        Ok(Files {
            argv,
            operator,
            farm_client,
            classed: tokens,
            dir,
        })
    }
}

/// The server, running until it is dropped.
pub struct Server {
    child: Child,
    /// Its process id.
    pub pid: u32,
    /// The agents' port.
    pub agent_port: u16,
    job_port: u16,
    metrics_port: u16,
    /// The operator's token.
    pub operator: String,
    /// The farm's client's token.
    pub farm_client: String,
    /// The classed clients' tokens, by name.
    pub classed: BTreeMap<String, String>,
    /// The driver's HTTPS agent for the job service.
    jobs: Agent,
    /// The driver's plain HTTP agent for /metrics.
    plain: Agent,
}

impl Server {
    /// Starts the released server under the root with the command line of `files`, and waits
    /// until it says it is listening (or ends, which is the failure, with the end of its
    /// output); where its listeners are is what it wrote by then.
    pub fn start(ctx: &Ctx, files: Files) -> Result<Server, String> {
        let jobs = agent(&ctx.pki.server, None)?;
        let plain = Agent::config_builder()
            .http_status_as_error(false)
            .timeout_global(Some(REQUEST_LIMIT))
            .build()
            .into();
        let log_path = files.dir.join("server.log");
        let log =
            fs::File::create(&log_path).map_err(|e| format!("{}: {e}", log_path.display()))?;
        let mut child = Command::new(ctx.root.join(SERVER))
            .args(&files.argv)
            .stdout(Stdio::piped())
            .stderr(log)
            .spawn()
            .map_err(|e| format!("the server cannot be started: {e}"))?;
        let Some(stdout) = child.stdout.take() else {
            let _ = child.kill();
            return Err("the server's output cannot be read".to_owned());
        };
        // Its output, line by line, for as long as it runs, so that the pipe never fills.
        let (said, heard) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            for line in BufReader::new(stdout).lines().map_while(Result::ok) {
                println!("server: {line}");
                let _ = said.send(line);
            }
        });
        // A guard against a server that neither listens nor exits, never a pass condition.
        let mut printed = Vec::new();
        let listening = loop {
            match heard.recv_timeout(START_LIMIT) {
                Ok(line) => {
                    let listens = line.starts_with("listening on");
                    printed.push(line);
                    if listens {
                        break true;
                    }
                }
                Err(_) => break false,
            }
        };
        if !listening {
            let _ = child.kill();
            let status = child.wait().map_err(|e| e.to_string())?;
            let said = fs::read_to_string(&log_path).unwrap_or_default();
            let tail: Vec<&str> = said.lines().rev().take(20).collect();
            let tail: Vec<&str> = tail.into_iter().rev().collect();
            return Err(format!(
                "the server did not start listening ({status}); it said:\n{}",
                tail.join("\n")
            ));
        }
        // Its log's lines for each listener came before `listening on`: the log is written as
        // each listener is bound, and the line only once the start is done.
        let said = format!(
            "{}\n{}",
            printed.join("\n"),
            fs::read_to_string(&log_path).unwrap_or_default()
        );
        let listens = server_listens(&said);
        let (Some(agents), Some(job), Some(metrics)) = (
            listens.agents.or(listens.listen),
            listens.job,
            listens.metrics,
        ) else {
            let _ = child.kill();
            let _ = child.wait();
            return Err(format!(
                "the server did not say where each of its listeners is: {listens:?}"
            ));
        };
        Ok(Server {
            pid: child.id(),
            child,
            agent_port: agents.port(),
            job_port: job.port(),
            metrics_port: metrics.port(),
            operator: files.operator,
            farm_client: files.farm_client,
            classed: files.classed,
            jobs,
            plain,
        })
    }

    /// One scrape of `/metrics`.
    pub fn scrape(&self) -> Result<Scrape, String> {
        let url = format!("http://127.0.0.1:{}/metrics", self.metrics_port);
        let mut response = self
            .plain
            .get(&url)
            .call()
            .map_err(|e| format!("GET {url}: {e}"))?;
        let text = response
            .body_mut()
            .with_config()
            .limit(64 << 20)
            .read_to_string()
            .map_err(|e| format!("GET {url}: {e}"))?;
        Scrape::parse(&text).map_err(|e| e.to_string())
    }

    /// The server's count of the placement passes it ran on its tick (and on submits), or 0
    /// before its first.
    pub fn passes(&self) -> Result<u64, String> {
        Ok(self.scrape()?.count(PASSES).unwrap_or(0))
    }

    /// Submits the job `id`, which needs `cpu_millis` and `memory_bytes`, as the client of
    /// `token`.
    pub fn submit(
        &self,
        token: &str,
        id: &str,
        cpu_millis: u64,
        memory_bytes: u64,
    ) -> Result<(), String> {
        let body = json!({ "spec": {
            "jobId": id,
            "image": IMAGE,
            "command": "true",
            "needs": { "cpuMillis": cpu_millis.to_string(), "memoryBytes": memory_bytes.to_string() },
            "wallLimitSeconds": "3600",
        }});
        let reply = call(
            &self.jobs,
            "POST",
            &self.job_url("/v1/jobs"),
            Some(token),
            Some(&body),
        )?;
        match reply.status {
            200 | 201 => Ok(()),
            status => Err(format!(
                "SubmitJob of {id} answered {status}: {}",
                reply.body
            )),
        }
    }

    /// The job `id`, as the operator reads it.
    pub fn job(&self, id: &str) -> Result<Value, String> {
        let reply = call(
            &self.jobs,
            "GET",
            &self.job_url(&format!("/v1/jobs/{id}")),
            Some(&self.operator),
            None,
        )?;
        match reply.status {
            200 => Ok(reply.body["job"].clone()),
            status => Err(format!("GetJob of {id} answered {status}: {}", reply.body)),
        }
    }

    /// Every job placed, starting or running, as the operator lists them, page by page.
    pub fn live_jobs(&self) -> Result<Vec<Value>, String> {
        let mut jobs = Vec::new();
        let mut page = String::new();
        loop {
            let mut path = "/v1/jobs?states=JOB_STATE_PLACED&states=JOB_STATE_STARTING&states=JOB_STATE_RUNNING&pageSize=500".to_owned();
            if !page.is_empty() {
                path.push_str(&format!("&pageToken={page}"));
            }
            let reply = call(
                &self.jobs,
                "GET",
                &self.job_url(&path),
                Some(&self.operator),
                None,
            )?;
            if reply.status != 200 {
                return Err(format!(
                    "ListJobs answered {}: {}",
                    reply.status, reply.body
                ));
            }
            jobs.extend(reply.body["jobs"].as_array().cloned().unwrap_or_default());
            page = reply.body["nextPageToken"]
                .as_str()
                .unwrap_or_default()
                .to_owned();
            if page.is_empty() {
                return Ok(jobs);
            }
        }
    }

    fn job_url(&self, path: &str) -> String {
        format!("https://127.0.0.1:{}{path}", self.job_port)
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

/// The server's count of the placement passes that ran on its tick or a submit.
pub const PASSES: &str = "js_placement_pass_duration_seconds_count{pass=\"always\"}";
