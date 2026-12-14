//! The protocol sessions: the client lines of protomcp's own three session files (buildrules'
//! `tools/docs/protomcp/src/testdata/sessions`, one for each MCP revision protomcp serves), with
//! the job service's read tool `job_service_get_job` in place of their example's, run against
//! js-mcp, and each reply held to the one written by hand after it. `sessions/legacy_june.session`
//! says the format.

use std::cell::RefCell;

use serde_json::{Map, Value};

use crate::cases::{Case, ended_cleanly, expect_seen, get_job_seen};
use crate::fake::JOB_ID;
use crate::server::{Server, revisions};
use crate::setup::Setup;

/// The sessions, in the order `check` runs them, after the cases.
pub const SESSIONS: &[(&str, Case)] = &[
    ("session_legacy_june", legacy_june),
    ("session_legacy_november", legacy_november),
    ("session_modern", modern),
];

fn legacy_june(setup: &Setup) -> Result<(), String> {
    run(setup, include_str!("sessions/legacy_june.session"))
}

fn legacy_november(setup: &Setup) -> Result<(), String> {
    run(setup, include_str!("sessions/legacy_november.session"))
}

fn modern(setup: &Setup) -> Result<(), String> {
    run(setup, include_str!("sessions/modern.session"))
}

/// One step of a session: a line the client writes, and the replies that must follow it.
struct Step {
    line: usize,
    client: String,
    replies: Vec<(usize, String)>,
}

/// Runs the session `text` against a server of its own: each client line written, each reply
/// read and compared, the server ended cleanly, and the job service asked exactly the one call the
/// session makes.
fn run(setup: &Setup, text: &str) -> Result<(), String> {
    let [modern, november, june] = revisions();
    let text = text
        .replace("{modern}", &modern)
        .replace("{november}", &november)
        .replace("{june}", &june);
    let steps = steps(&text)?;
    let fill = Fill {
        instructions: Value::String(setup.instructions.clone()),
        read_tools: read_tools(setup),
        version: RefCell::new(None),
    };
    let mut server = Server::start(setup, &[], &[])?;
    for step in &steps {
        server
            .send(&step.client)
            .map_err(|e| format!("line {}: {e}", step.line))?;
        for (line, want) in &step.replies {
            let want: Value =
                serde_json::from_str(want).map_err(|e| format!("line {line}: not JSON: {e}"))?;
            let got = server.read().map_err(|e| format!("line {line}: {e}"))?;
            if !fill.matches(&want, &got) {
                return Err(format!("line {line}: got {got}, want {want}"));
            }
        }
    }
    ended_cleanly(server)?;
    expect_seen(setup, &[get_job_seen(JOB_ID)])
}

/// The steps of a session's text: `#` lines are comments, `> ` lines the client's and `< ` lines
/// the replies to the client line before them.
fn steps(text: &str) -> Result<Vec<Step>, String> {
    let mut steps: Vec<Step> = Vec::new();
    for (at, line) in text.lines().enumerate() {
        let number = at + 1;
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        if let Some(client) = line.strip_prefix("> ") {
            steps.push(Step {
                line: number,
                client: client.to_owned(),
                replies: Vec::new(),
            });
        } else if let Some(reply) = line.strip_prefix("< ") {
            steps
                .last_mut()
                .ok_or_else(|| format!("line {number}: a reply before any client line"))?
                .replies
                .push((number, reply.to_owned()));
        } else {
            return Err(format!(
                "line {number}: neither a comment, a client line nor a reply"
            ));
        }
    }
    if steps.is_empty() {
        return Err("a session with no client line".to_owned());
    }
    Ok(steps)
}

/// The catalog's read tools as `tools/list` serves them: the keys of each a client is given, in
/// the catalog's order.
fn read_tools(setup: &Setup) -> Value {
    let served = [
        "name",
        "description",
        "inputSchema",
        "outputSchema",
        "annotations",
    ];
    Value::Array(
        setup
            .tools()
            .into_iter()
            .filter(|tool| tool["access"] == "read")
            .map(|tool| {
                let mut kept = Map::new();
                for key in served {
                    if let Some(value) = tool.get(key) {
                        kept.insert(key.to_owned(), value.clone());
                    }
                }
                Value::Object(kept)
            })
            .collect(),
    )
}

/// What the placeholders of a reply stand for.
struct Fill {
    instructions: Value,
    read_tools: Value,
    /// The first version a reply gave, which every later one must give too.
    version: RefCell<Option<String>>,
}

impl Fill {
    /// Whether `got` is `want` with its placeholders filled in.
    fn matches(&self, want: &Value, got: &Value) -> bool {
        match want {
            Value::String(text) if text == "{instructions}" => got == &self.instructions,
            Value::String(text) if text == "{read_tools}" => got == &self.read_tools,
            Value::String(text) if text == "{version}" => {
                let Some(got) = got.as_str().filter(|version| !version.is_empty()) else {
                    return false;
                };
                let mut version = self.version.borrow_mut();
                version.get_or_insert_with(|| got.to_owned()) == got
            }
            Value::Object(want) => got.as_object().is_some_and(|got| {
                want.len() == got.len()
                    && want
                        .iter()
                        .all(|(key, want)| got.get(key).is_some_and(|got| self.matches(want, got)))
            }),
            Value::Array(want) => got.as_array().is_some_and(|got| {
                want.len() == got.len()
                    && want
                        .iter()
                        .zip(got)
                        .all(|(want, got)| self.matches(want, got))
            }),
            _ => want == got,
        }
    }
}
