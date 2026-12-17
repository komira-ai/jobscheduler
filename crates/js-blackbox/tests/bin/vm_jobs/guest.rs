//! The guest made a farm host, as root: the package installed as a host has it (guest/system.rs,
//! shared with the host's contract tests: the id tools' set-uid bit, the job user and its
//! subordinate ids, the package's directories and the scratch mount point), then what the farm's
//! config package and hostkeeper give a host, and the agent's start by the package's own unit:
//!
//! - the server's name in /etc/hosts, hostkeeper's facts and identity files and the config
//!   package's CA file;
//! - the flags file (`/etc/js-agent/flags`): the farm's connection part
//!   ([`js_blackbox::AGENT_FLAGS`]) and the suite's job part
//!   ([`js_blackbox::vm::VM_AGENT_JOB_FLAGS`]);
//! - `systemctl daemon-reload` and `systemctl start js-agent-crun.service`.
//!
//! Each step names what it did when it fails.

use std::collections::BTreeMap;
use std::fs;
use std::path::Path;

use js_blackbox::vm::VM_AGENT_JOB_FLAGS;
use js_blackbox::{AGENT_FLAGS, render};

use crate::agent::{HOST_ID, NAMED_SERVER};
use crate::host::put;
use crate::system::{UNIT, install, journal, run, start_agent};

/// What the agent's flags name besides the server: the stand-ins' places in the guest.
pub struct Places<'a> {
    /// The agents' port of the server, on the loopback.
    pub agent_port: u16,
    /// The registry entry the agent pulls from, `127.0.0.1:<port>/<prefix>/`.
    pub registry: &'a str,
    /// The stand-in provider's root, which the agent's `--mount-root-ro` names.
    pub trees: &'a Path,
    /// The stand-in provider's socket.
    pub provider_socket: &'a Path,
}

/// Makes the guest at `root` a farm host for an agent of the package, with the CA file `ca_pem`
/// (the server's certificate), the host's certificate and key `identity`, and the stand-ins at
/// `places`, and starts the agent with the package's unit.
///
/// # Errors
///
/// A line naming the step that failed and why.
pub fn prepare(
    root: &Path,
    ca_pem: &str,
    (host_cert, host_key): (&str, &str),
    places: &Places<'_>,
) -> Result<(), String> {
    install(root)?;
    let hosts = root.join("etc/hosts");
    let mut text = fs::read_to_string(&hosts).unwrap_or_default();
    text.push_str(&format!("127.0.0.1 {NAMED_SERVER}\n"));
    fs::write(&hosts, text).map_err(|e| format!("write {}: {e}", hosts.display()))?;
    let facts = root.join("var/lib/hostkeeper/facts.json");
    let crt = root.join("var/lib/hostkeeper/identity/host.crt");
    let key = root.join("var/lib/hostkeeper/identity/host.key");
    let ca = root.join("etc/js-agent/ca.pem");
    put(
        &facts,
        format!("{{\"schema\":1,\"host_id\":\"{HOST_ID}\"}}\n"),
        0o644,
    );
    put(&crt, host_cert, 0o644);
    put(&key, host_key, 0o600);
    put(&ca, ca_pem, 0o644);
    let text = |p: &Path| p.display().to_string();
    let connection = render(
        AGENT_FLAGS,
        &BTreeMap::from([
            ("server_name", NAMED_SERVER.to_owned()),
            ("agent_port", places.agent_port.to_string()),
            ("pool", crate::server::FARM_POOL_NAME.to_owned()),
            ("facts", text(&facts)),
            ("ca_cert", text(&ca)),
            ("host_cert", text(&crt)),
            ("host_key", text(&key)),
        ]),
    )?;
    let jobs = render(
        VM_AGENT_JOB_FLAGS,
        &BTreeMap::from([
            ("registry", places.registry.to_owned()),
            ("trees", text(places.trees)),
            ("provider_socket", text(places.provider_socket)),
        ]),
    )?;
    let flags: Vec<String> = format!("{connection}{jobs}")
        .lines()
        .map(str::to_owned)
        .collect();
    start_agent(&flags)
}

/// The unit's state and its last lines in the journal, for a failure message.
pub fn unit_log() -> String {
    let status =
        run("systemctl", &["status", "--no-pager", "--lines=0", UNIT]).unwrap_or_else(|why| why);
    format!("{status}\n{}", journal(UNIT))
}
