//! The scenarios of the VM suite, in order, each a line `PASS <name>` or `FAIL <name>: <why>`;
//! the run fails when one does. The pass conditions are the header of `js_blackbox::vm`; each
//! wait is measured on the system's monotonic clock with a probe every second.
//!
//! Before them the driver prints how long the guest had been up when it started (the guest's
//! `/proc/uptime`: the boot, and the runner's unpack of the packages), and after each wait how
//! long it took, for the reader of a run: none of it is a pass condition but the limits.

use std::collections::BTreeMap;
use std::fs;
use std::path::Path;
use std::process::ExitCode;
use std::time::Duration;

use js_blackbox::render;
use js_blackbox::vm::{
    CANCEL_WITHIN, Expected, JOB_WITHIN, ProviderMount, VM_AGENT_JOB_FLAGS, VM_POOL, ended,
    job_body, judge,
};
use js_testkit::mount_provider::{Kind, Seen as Asked, mount_path};
use serde_json::json;

use crate::jobs::Jobs;
use crate::pki::{ca, host_identity, server_identity};
use crate::registry::Registry;
use crate::server::{Files, Server};
use crate::stand_ins::Provider;
use crate::system::start_agent;
use crate::{disk, farm_host, swap};

/// The provider's name, as the farm's flags name tierstore's.
const PROVIDER: &str = "tierstore";

/// The line the stand-in provider's tree holds, in its file `ready`.
const TREE_LINE: &str = "a tree of the stand-in provider";

/// A scenario: what it saw when it passes, why it failed when not.
type Scenario = fn(&Rig) -> Result<String, String>;

/// The suite's fixed parts, running until the end of the run.
struct Rig {
    jobs: Jobs,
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
    let started = rig.jobs.live(&version);
    let mut failed = report("the agent's start by its unit", started.clone());
    if started.is_err() {
        println!("{}", farm_host::unit_log());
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
        println!("{}", farm_host::unit_log());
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
        let registry = Registry::start(root, &[])?;
        // The fake answers each tree as `/trees/...`: its root is the guest's `/trees`.
        let provider =
            Provider::start(&root.join("run/js-blackbox-provider"), &root.join("trees"))?;
        let jobs = Jobs::connect(files.job_port, &files.client_token, &files.pem)?;
        let connection = farm_host::prepare(
            root,
            &server_id.pem,
            (&identity.0, &identity.1),
            files.agent_port,
        )?;
        disk::scratch_disk()?;
        swap::swap(swap::SWAP_BYTES)?;
        let job_part = render(
            VM_AGENT_JOB_FLAGS,
            &BTreeMap::from([
                ("registry", registry.allow.clone()),
                ("trees", provider.trees.display().to_string()),
                (
                    "provider_socket",
                    provider.fake.socket().display().to_string(),
                ),
            ]),
        )?;
        let flags: Vec<String> = format!("{connection}{job_part}")
            .lines()
            .map(str::to_owned)
            .collect();
        start_agent(&flags)?;
        Ok(Rig {
            jobs,
            registry,
            provider,
            root: root.to_owned(),
            _server: server,
        })
    }

    /// Submits the job `id` that runs `script` in the suite's image, with `mount`.
    fn submit(&self, id: &str, script: &str, mount: Option<&ProviderMount>) -> Result<(), String> {
        self.jobs.post(
            "/v1/jobs",
            &job_body(id, &self.registry.image, script, mount),
        )
    }

    /// Waits for the job `id` to end within `limit`, and judges its result by `expected`.
    fn ends_as(&self, id: &str, limit: Duration, expected: &Expected) -> Result<String, String> {
        let (result, after) = self.jobs.result(id, limit)?;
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
    let running = rig.jobs.until_state(id, JOB_WITHIN, &|s: &str| {
        s == "JOB_STATE_RUNNING" || ended(s)
    })?;
    rig.jobs
        .post(&format!("/v1/jobs/{id}:cancel"), &json!({}))?;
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
