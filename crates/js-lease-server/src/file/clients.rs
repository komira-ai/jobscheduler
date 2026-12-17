//! The `[[client]]` tables of the configuration file: the named clients of the job service,
//! each a name and the file of its own bearer token.
//!
//! ```toml
//! [[client]]
//! name = "ci"                                   # 1 to 40 letters, digits, '.', '_', '-'
//! token_file = "/run/credentials/js/ci-token"   # owner-only, one token as --token-file's
//! role = "operator"                             # optional: "client" (the default), "operator" or "reader"
//! class = "release"                             # optional: "default" (the default), "pr-check", "target", "release" or "merge-queue"
//! trusted = true                                # optional: true or false (the default)
//! ```
//!
//! They are `--client-token NAME[:ROLE]=PATH` and `--client-class NAME=CLASS` in the file, and
//! the client of `server.client_token_file` is the one named `default`, an operator. A refusal
//! names the table by its name when the name is valid, else by its number, and never repeats
//! the token, a name that is not valid, or a role or class that is not one.
//!
//! The `class` is the priority class the server records on every job the client submits
//! ([`js_jobs::JobClass`], `docs/design/queue-place.md`): a submit cannot name a class, so a
//! client gets a higher place only from the configuration's operator, as Slurm gives a user a QOS
//! only by its association. The class `target` is the work of one build target: it orders the
//! queue as `pr-check` does, and a start of it in a container at the network level `allow-list`
//! names the egress class `target` to the agent. The class `merge-queue` is the work of a merge
//! queue's runs: it ranks over every other class.
//!
//! The `trusted` key says whether the client's jobs are trusted: the server reads it from the
//! configuration in force at each start, not from the job's row, and sends it with the start as
//! the principal class, which the agent hands to the node-local mount providers. A client with
//! no `trusted` key, a job with no client, and a client the configuration no longer names are
//! untrusted. A reload of the tokens keeps every client's `trusted`.

use js_jobs::{ClientName, JobClass};

use super::{Load, Section, Server};
use crate::config::{CLASS_MUST, Clients, Entry, Role, Taken, Token, token_at};
use crate::error::StartupError;

/// The fields of a `[[client]]` table.
pub(super) const CLIENT_KEYS: &[&str] = &["name", "token_file", "role", "class", "trusted"];

/// What the `name` of a `[[client]]` table must be.
const NAME_MUST: &str = "must be 1 to 40 bytes of letters, digits, '.', '_' and '-'";

/// The clients of the file: the client named `default`, whose token is `default` (the token
/// of `server.client_token_file`), and one per `[[client]]` table of `root`, in order, each
/// with its role (`client` when the table gives none) and its token read through the load's
/// secret files. The tables need the job service, which alone
/// takes them: without `server.job_listen` they are refused.
pub(super) fn read(
    root: &mut Section,
    default: &Token,
    server: &Server,
    ld: &Load<'_>,
) -> Result<Clients, StartupError> {
    let mut clients = Clients::only(default, "the client of server.client_token_file");
    let tables = root.tables("client")?;
    if !tables.is_empty() && server.agents.job_listen().is_none() {
        return Err(root.fail(
            "client",
            "needs server.job_listen, the job service it serves",
        ));
    }
    for (index, table) in tables.into_iter().enumerate() {
        let named = table
            .get("name")
            .and_then(toml::Value::as_str)
            .and_then(|name| ClientName::parse(name).ok());
        let head = match &named {
            Some(name) => format!("client {:?}: ", name.as_str()),
            None => format!("client #{}: ", index + 1),
        };
        let mut s = Section::open(table, head);
        s.only(CLIENT_KEYS)?;
        s.required_string("name")?;
        let Some(name) = named else {
            return Err(s.fail("name", NAME_MUST));
        };
        let path = s.required_path("token_file")?;
        let role = match s.string("role")? {
            None => Role::Client,
            Some(text) => Role::parse(&text).ok_or_else(|| s.fail("role", Role::MUST))?,
        };
        let class = match s.string("class")? {
            None => JobClass::Default,
            Some(text) => JobClass::parse(&text).ok_or_else(|| s.fail("class", CLASS_MUST))?,
        };
        let trusted = s.boolean("trusted")?.unwrap_or(false);
        let token = token_at(&path, |path| ld.files.read(path))
            .map_err(|reason| s.fail("token_file", &reason))?;
        let entry = Entry {
            place: format!("[[client]] {:?}", name.as_str()),
            name: name.clone(),
            role,
            file: path,
        };
        let refused = |taken: Taken| s.fail(taken.key(), &taken.to_string());
        clients.add(entry, &token).map_err(refused)?;
        clients.classify(name.clone(), class);
        clients.trust(name, trusted);
    }
    Ok(clients)
}
