//! The scenarios of the VM suite, in order, each a line `PASS <name>` or `FAIL <name>: <why>`;
//! the run fails when one does. The pass conditions are the header of `js_blackbox::vm`; each
//! wait is measured on the system's monotonic clock with a probe every second.
//!
//! Before them the driver prints how long the guest had been up when it started (the guest's
//! `/proc/uptime`: the boot, and the runner's unpack of the packages), and after each wait how
//! long it took, for the reader of a run: none of it is a pass condition but the limits.

use std::fs;
use std::path::Path;
use std::process::ExitCode;
use std::time::Duration;

use js_blackbox::vm::{
    CANCEL_WITHIN, Expected, JOB_WITHIN, LIVE_WITHIN, ProviderMount, VM_POOL, ended, job_body,
    judge, state,
};
use js_blackbox::{LIVE, Seen, host as host_of};
use js_client::Client;
use js_testkit::mount_provider::{Kind, Seen as Asked, mount_path};
use serde_json::{Value, json};

use crate::agent::HOST_ID;
use crate::guest::{self, Places};
use crate::host::watch;
use crate::pki::{ca, host_identity, server_identity};
use crate::server::{Files, Server};
use crate::stand_ins::{Provider, Registry};

/// The provider's name, as the farm's flags name tierstore's.
const PROVIDER: &str = "tierstore";

/// The line the stand-in provider's tree holds, in its file `ready`.
const TREE_LINE: &str = "a tree of the stand-in provider";

/// A scenario: what it saw when it passes, why it failed when not.
type Scenario = fn(&Rig) -> Result<String, String>;

/// The suite's fixed parts, running until the end of the run.
struct Rig {
    client: Client,
    registry: Registry,
    provider: Provider,
    root: std::path::PathBuf,
    // Dropped last: the agent's server.
    _server: Server,
}

/// Runs the scenarios against the package under `root`.
pub fn run(root: &Path) -> ExitCode {
    println!("the guest had been up {} when the driver started", uptime());
    let (program, version) = crate::agent::program(root);
    println!("the package's agent: {} {version}", program.display());
    let rig = match Rig::start(root) {
        Ok(rig) => rig,
        Err(why) => {
            println!("FAIL the suite's start: {why}");
            return ExitCode::FAILURE;
        }
    };
    let started = rig.live(&version);
    let mut failed = report("the agent's start by its unit", started.clone());
    if started.is_err() {
        println!("{}", guest::unit_log());
        return ExitCode::FAILURE;
    }
    let scenarios: [(&str, Scenario); 4] = [
        ("a job's exit and output", exit_and_output),
        ("a job's failure", failure),
        ("a job's cancel", cancel),
        ("a provider's tree", provider_tree),
    ];
    for (name, scenario) in scenarios {
        failed |= report(name, scenario(&rig));
    }
    if failed {
        println!("{}", guest::unit_log());
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}

/// Prints the scenario's line; whether it failed.
fn report(name: &str, outcome: Result<String, String>) -> bool {
    match outcome {
        Ok(said) => {
            println!("PASS {name} ({said})");
            false
        }
        Err(why) => {
            println!("FAIL {name}: {why}");
            true
        }
    }
}

/// The guest's uptime, as `/proc/uptime` says it.
fn uptime() -> String {
    fs::read_to_string("/proc/uptime")
        .ok()
        .and_then(|t| t.split_whitespace().next().map(|s| format!("{s} s")))
        .unwrap_or_else(|| "for a time /proc/uptime does not say".to_owned())
}

impl Rig {
    /// Mints the certificates, starts the server, the registry and the provider, and makes the
    /// guest a farm host whose agent the package's unit starts.
    fn start(root: &Path) -> Result<Rig, String> {
        let scratch = root.join("var/lib/js-blackbox-vm");
        fs::create_dir_all(&scratch).map_err(|e| format!("make {}: {e}", scratch.display()))?;
        let ca = ca();
        let identity = host_identity(&ca);
        let server_id = server_identity();
        let files = Files::write_with_pool(
            &scratch,
            &ca.pem(),
            (&server_id.pem, &server_id.key_pem),
            VM_POOL,
        );
        let server = Server::start(&files);
        let registry = Registry::start(root)?;
        // The fake answers each tree as `/trees/...`: its root is the guest's `/trees`.
        let provider =
            Provider::start(&root.join("run/js-blackbox-provider"), &root.join("trees"))?;
        let client = Client::connect(
            &format!("https://127.0.0.1:{}", files.job_port),
            &files.client_token,
            Some(files.pem.as_path()),
            Duration::from_secs(10),
        )
        .map_err(|e| format!("the job service's client: {e}"))?;
        guest::prepare(
            root,
            &server_id.pem,
            (&identity.0, &identity.1),
            &Places {
                agent_port: files.agent_port,
                registry: &registry.allow,
                trees: &provider.trees,
                provider_socket: provider.fake.socket(),
            },
        )?;
        Ok(Rig {
            client,
            registry,
            provider,
            root: root.to_owned(),
            _server: server,
        })
    }

    /// The agent is listed live with the package's version within [`LIVE_WITHIN`].
    fn live(&self, version: &str) -> Result<String, String> {
        let waited = watch(|w| {
            w.until(LIVE_WITHIN, &mut || match self.host() {
                Ok((state, seen)) if state == LIVE && seen == version => Seen::Yes,
                Ok((state, seen)) => Seen::No(format!("listed {state}, version {seen:?}")),
                Err(why) => Seen::No(why),
            })
        });
        let after = waited.within(&format!("{HOST_ID} listed live as {version}"), LIVE_WITHIN)?;
        Ok(format!(
            "live {} ms after its unit's start",
            after.as_millis()
        ))
    }

    /// The host's state and agent version as the job service lists them.
    fn host(&self) -> Result<(String, String), String> {
        let list = self.get("/v1/hosts")?;
        let host = host_of(&list, HOST_ID).ok_or_else(|| format!("{HOST_ID} is not listed"))?;
        Ok((host.state, host.agent_version))
    }

    /// `GET path` of the job service: the answer, or why there is none.
    fn get(&self, path: &str) -> Result<Value, String> {
        let reply = self
            .client
            .get(path)
            .map_err(|e| format!("GET {path}: {e}"))?;
        if reply.status != 200 {
            return Err(format!("GET {path}: {} {}", reply.status, reply.body));
        }
        Ok(reply.body)
    }

    /// `POST path` of the job service with `body`.
    fn post(&self, path: &str, body: &Value) -> Result<(), String> {
        let reply = self
            .client
            .post(path, body)
            .map_err(|e| format!("POST {path}: {e}"))?;
        if reply.status != 200 {
            return Err(format!("POST {path}: {} {}", reply.status, reply.body));
        }
        Ok(())
    }

    /// Submits the job `id` that runs `script` in the suite's image, with `mount`.
    fn submit(&self, id: &str, script: &str, mount: Option<&ProviderMount>) -> Result<(), String> {
        self.post(
            "/v1/jobs",
            &job_body(id, &self.registry.image, script, mount),
        )
    }

    /// Waits within `limit` for the job `id` to be in a state `wanted` accepts, and says how long
    /// it took; the job as the service lists it when it is not.
    fn until_state(
        &self,
        id: &str,
        limit: Duration,
        wanted: &dyn Fn(&str) -> bool,
    ) -> Result<Duration, String> {
        let path = format!("/v1/jobs/{id}");
        let mut last = Value::Null;
        let waited = watch(|w| {
            w.until(limit, &mut || match self.get(&path) {
                Ok(job) => {
                    let seen = state(&job);
                    last = job;
                    match seen {
                        Ok(s) if wanted(&s) => Seen::Yes,
                        Ok(s) => Seen::No(s),
                        Err(why) => Seen::No(why),
                    }
                }
                Err(why) => Seen::No(why),
            })
        });
        waited
            .within(&format!("the job {id}"), limit)
            .map_err(|why| format!("{why}; the job: {last}"))
    }

    /// Waits for the job `id` to end within `limit`, and judges its result by `expected`.
    fn ends_as(&self, id: &str, limit: Duration, expected: &Expected) -> Result<String, String> {
        let after = self.until_state(id, limit, &ended)?;
        let result = self.get(&format!("/v1/jobs/{id}/result"))?;
        judge(&result, expected)?;
        Ok(format!("ended {} ms after its submit", after.as_millis()))
    }
}

/// A job that prints a line and exits 0.
fn exit_and_output(rig: &Rig) -> Result<String, String> {
    let id = "vm-exit-and-output";
    rig.submit(id, "echo hello from crun; exit 0", None)?;
    rig.ends_as(
        id,
        JOB_WITHIN,
        &Expected::Exit {
            code: 0,
            stdout: "hello from crun\n".to_owned(),
        },
    )
}

/// A job that exits 3.
fn failure(rig: &Rig) -> Result<String, String> {
    let id = "vm-failure";
    rig.submit(id, "exit 3", None)?;
    rig.ends_as(
        id,
        JOB_WITHIN,
        &Expected::Exit {
            code: 3,
            stdout: String::new(),
        },
    )
}

/// A job that runs until it is stopped, cancelled once it runs.
fn cancel(rig: &Rig) -> Result<String, String> {
    let id = "vm-cancel";
    rig.submit(id, "while :; do :; done", None)?;
    let running = rig.until_state(id, JOB_WITHIN, &|s: &str| {
        s == "JOB_STATE_RUNNING" || ended(s)
    })?;
    rig.post(&format!("/v1/jobs/{id}:cancel"), &json!({}))?;
    let ended_as = rig.ends_as(id, CANCEL_WITHIN, &Expected::Cancelled)?;
    Ok(format!(
        "running {} ms after its submit; {ended_as}",
        running.as_millis()
    ))
}

/// A job that reads a file of the stand-in provider's tree. The provider's `Mount` is held until
/// the driver has put the tree where the fake answers it is.
fn provider_tree(rig: &Rig) -> Result<String, String> {
    let id = "vm-provider-tree";
    let fake = &rig.provider.fake;
    fake.hold(Kind::Mount);
    let mount = ProviderMount {
        provider: PROVIDER.to_owned(),
        reference: "tree-1".to_owned(),
        target: "/tree".to_owned(),
    };
    rig.submit(
        id,
        "read line < /tree/ready && echo \"$line\"",
        Some(&mount),
    )?;
    if !fake.wait_parked(1, JOB_WITHIN) {
        fake.unhold(Kind::Mount);
        return Err(format!(
            "the agent asked the provider to mount nothing within {} s; asked: {:?}",
            JOB_WITHIN.as_secs(),
            fake.requests()
        ));
    }
    let source = fake
        .requests()
        .into_iter()
        .rev()
        .find_map(|asked| match asked {
            Asked::Mount(request) => request.source,
            _ => None,
        });
    let Some(source) = source else {
        fake.unhold(Kind::Mount);
        return Err("the held Mount names no source".to_owned());
    };
    let tree = rig
        .root
        .join(mount_path(&source.agent, &source.run, source.index).trim_start_matches('/'));
    let made = fs::create_dir_all(&tree)
        .and_then(|()| fs::write(tree.join("ready"), format!("{TREE_LINE}\n")))
        .map_err(|e| format!("put the tree at {}: {e}", tree.display()));
    fake.unhold(Kind::Mount);
    made?;
    rig.ends_as(
        id,
        JOB_WITHIN,
        &Expected::Exit {
            code: 0,
            stdout: format!("{TREE_LINE}\n"),
        },
    )
}
