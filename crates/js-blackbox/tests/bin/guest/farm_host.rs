//! The guest made a farm host whose agent joins this repository's job service, as root: the
//! package installed as a host has it (guest/system.rs, shared with the host's contract tests: the
//! id tools' set-uid bit, the job user and its subordinate ids, the package's directories and the
//! scratch mount point), then what the farm's config package and hostkeeper give a host:
//!
//! - the server's name in /etc/hosts, hostkeeper's facts and identity files and the config
//!   package's CA file;
//! - the connection part of the flags file ([`js_blackbox::AGENT_FLAGS`]), which a suite writes
//!   before its own job part as it starts the agent with the package's unit
//!   (`system::start_agent`).
//!
//! Each step names what it did when it fails.

use std::collections::BTreeMap;
use std::fs;
use std::path::Path;

use js_blackbox::{AGENT_FLAGS, render};

use crate::agent::{HOST_ID, NAMED_SERVER};
use crate::host::put;
use crate::system::{UNIT, install, journal, run};

/// Makes the guest at `root` a farm host for an agent of the package, with the CA file `ca_pem`
/// (the server's certificate) and the host's certificate and key `identity`, and gives the
/// connection part of its agent's flags file, for the server's agents' port `agent_port` on the
/// loopback.
///
/// # Errors
///
/// A line naming the step that failed and why.
pub fn prepare(
    root: &Path,
    ca_pem: &str,
    (host_cert, host_key): (&str, &str),
    agent_port: u16,
) -> Result<String, String> {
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
    render(
        AGENT_FLAGS,
        &BTreeMap::from([
            ("server_name", NAMED_SERVER.to_owned()),
            ("agent_port", agent_port.to_string()),
            ("pool", crate::server::FARM_POOL_NAME.to_owned()),
            ("facts", text(&facts)),
            ("ca_cert", text(&ca)),
            ("host_cert", text(&crt)),
            ("host_key", text(&key)),
        ]),
    )
}

/// The unit's state and its last lines in the journal, for a failure message.
pub fn unit_log() -> String {
    let status =
        run("systemctl", &["status", "--no-pager", "--lines=0", UNIT]).unwrap_or_else(|why| why);
    format!("{status}\n{}", journal(UNIT))
}
