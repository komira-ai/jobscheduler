//! The client cases: the commands one `js` runs against the server, in order, each with the exit
//! status the Rust `js` gives it and, for some, the fields its output must hold. The cases follow
//! the job service's own suite (`js-conformance`), so the later ones depend on the earlier: the
//! job `client-case-1` is made by `submit`, cancelled by `cancel`, and read in between.

use std::path::Path;
use std::process::{Command, Stdio};

pub use js_mojo_release::compare::Outcome;

use crate::rig::{HOST_ID, Rig};

/// The image the cases' jobs name: pinned by digest, as the service requires, and never pulled
/// because no job runs.
fn image() -> String {
    format!("registry.example/client-cases@sha256:{}", "a".repeat(64))
}

/// Which token file a case calls with.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Token {
    /// The token the server knows.
    Known,
    /// A valid token the server does not know.
    Unknown,
}

/// One command of `js`.
pub struct Case {
    /// The case's name in the report.
    pub id: &'static str,
    /// The arguments after the flags that name the server.
    pub argv: Vec<String>,
    /// The exit status the Rust `js` gives it.
    pub expect: i32,
    /// Fields of the first line of the Rust `js`'s output, as a JSON pointer and the string the
    /// field holds.
    pub fields: &'static [(&'static str, &'static str)],
    /// Whether the command is given no flag but its own: `--version` needs no server.
    bare: bool,
    token: Token,
    /// Whether the server writes more of the job after this case answered (the placement poller
    /// records that no host can take it), so the run waits for that before the next case.
    pub settles: bool,
}

fn words(list: &[&str]) -> Vec<String> {
    list.iter().map(|w| (*w).to_owned()).collect()
}

fn case(id: &'static str, argv: Vec<String>, expect: i32) -> Case {
    Case {
        id,
        argv,
        expect,
        fields: &[],
        bare: false,
        token: Token::Known,
        settles: false,
    }
}

/// The submit command of the case jobs, with `more` after the image and command.
fn submit_args(id: &str, more: &[&str]) -> Vec<String> {
    let mut argv = words(&[
        "job",
        "submit",
        "--id",
        id,
        "--spec.image",
        &image(),
        "--spec.command",
        "true",
    ]);
    argv.extend(words(more));
    argv
}

/// The cases, in the order they run.
pub fn all() -> Vec<Case> {
    let wall = ["--spec.wall-limit-seconds", "600"];
    let submit = || {
        let mut argv = submit_args("client-case-1", &wall);
        argv.push("--json".to_owned());
        argv
    };
    let get = |json: bool| {
        let mut argv = words(&["job", "get", "--job-id", "client-case-1"]);
        if json {
            argv.push("--json".to_owned());
        }
        argv
    };
    let mut submit_case = case("submit", submit(), 0);
    submit_case.settles = true;
    let mut version = case("version", words(&["--version"]), 0);
    version.bare = true;
    let mut get_json = case("get", get(true), 0);
    get_json.fields = &[
        ("/job/client", "default"),
        ("/job/state", "JOB_STATE_QUEUED"),
    ];
    let mut get_cancelled = case("get-cancelled", get(true), 0);
    get_cancelled.fields = &[("/job/state", "JOB_STATE_CANCELLED")];
    let mut token_refused = case("token-refused", words(&["job", "list"]), 1);
    token_refused.token = Token::Unknown;
    let mut other_spec = submit_args("client-case-1", &["--spec.args", "other"]);
    other_spec.extend(words(&wall));
    vec![
        version,
        case(
            "cordon",
            words(&[
                "host",
                "cordon",
                "--host-id",
                HOST_ID,
                "--cordon-secs",
                "3600",
                "--json",
            ]),
            0,
        ),
        case("list-empty", words(&["job", "list", "--json"]), 0),
        submit_case,
        case("submit-again", submit(), 0),
        case("submit-other-spec", other_spec, 3),
        case("get-text", get(false), 0),
        get_json,
        case("list-one", words(&["job", "list", "--json"]), 0),
        case(
            "result-before-end",
            words(&["job", "result", "--job-id", "client-case-1"]),
            3,
        ),
        case(
            "cancel",
            words(&["job", "cancel", "--job-id", "client-case-1", "--json"]),
            0,
        ),
        get_cancelled,
        case(
            "result-after-end",
            words(&["job", "result", "--job-id", "client-case-1", "--json"]),
            0,
        ),
        case(
            "get-unknown",
            words(&["job", "get", "--job-id", "no-such-job"]),
            3,
        ),
        case(
            "get-malformed",
            words(&["job", "get", "--job-id", "bad id"]),
            4,
        ),
        case("submit-no-wall", submit_args("client-case-2", &[]), 4),
        case("pool-list", words(&["pool", "list", "--json"]), 0),
        token_refused,
    ]
}

/// The whole command line of `case` after the program's name.
pub fn command_line(case: &Case, rig: &Rig) -> Vec<String> {
    if case.bare {
        return case.argv.clone();
    }
    let token = match case.token {
        Token::Known => &rig.token,
        Token::Unknown => &rig.other_token,
    };
    let mut line = words(&["--server", &format!("https://127.0.0.1:{}", rig.job_port)]);
    line.push("--ca-cert".to_owned());
    line.push(rig.server_pem.display().to_string());
    line.push("--token-file".to_owned());
    line.push(token.display().to_string());
    line.extend(case.argv.iter().cloned());
    line
}

/// How many times [`settle`] reads the job, 100 ms apart.
const SETTLE_READS: u32 = 300;

/// Waits until the server has written what it writes of the case job after its submit answered:
/// the placement poller's queue status, which says no host can take it (the host is cordoned).
/// Each run waits for it before the cases that read the job, so both programs read the job in
/// the same state. The reads are the Rust `js`'s, `reference`.
pub fn settle(reference: &Path, rig: &Rig) -> Result<(), String> {
    let read = case(
        "settle",
        words(&["job", "get", "--job-id", "client-case-1", "--json"]),
        0,
    );
    let mut last = String::new();
    for _ in 0..SETTLE_READS {
        let outcome = run(reference, &read, rig)?;
        if outcome.code == 0 && outcome.stdout.contains("\"queueStatus\"") {
            return Ok(());
        }
        last = format!(
            "exit {}: {}{}",
            outcome.code, outcome.stdout, outcome.stderr
        );
        std::thread::sleep(std::time::Duration::from_millis(100));
    }
    Err(format!(
        "the server wrote no queue status of client-case-1 after {SETTLE_READS} reads, the last: {last}"
    ))
}

/// Runs `case` with `program`, whose environment is empty so nothing of this host's reaches it.
pub fn run(program: &Path, case: &Case, rig: &Rig) -> Result<Outcome, String> {
    let output = Command::new(program)
        .args(command_line(case, rig))
        .env_clear()
        .stdin(Stdio::null())
        .output()
        .map_err(|e| format!("case {}: cannot run {}: {e}", case.id, program.display()))?;
    Ok(Outcome {
        code: output.status.code().unwrap_or(-1),
        stdout: String::from_utf8_lossy(&output.stdout).into_owned(),
        stderr: String::from_utf8_lossy(&output.stderr).into_owned(),
    })
}

/// What is wrong with the Rust `js`'s outcome of `case`: its exit status and the fields of its
/// output the case names. Empty when it is as the case expects.
pub fn expectation_problems(case: &Case, outcome: &Outcome) -> Vec<String> {
    let mut problems = Vec::new();
    if outcome.code != case.expect {
        problems.push(format!(
            "{}: the reference exits {}, the case expects {}\nstdout: {}\nstderr: {}",
            case.id, outcome.code, case.expect, outcome.stdout, outcome.stderr
        ));
    }
    if case.fields.is_empty() {
        return problems;
    }
    let first = outcome.stdout.lines().next().unwrap_or_default();
    let parsed = serde_json::from_str::<serde_json::Value>(first);
    for (pointer, want) in case.fields {
        let got = parsed
            .as_ref()
            .ok()
            .and_then(|value| value.pointer(pointer))
            .and_then(serde_json::Value::as_str);
        if got != Some(*want) {
            problems.push(format!(
                "{}: the reference's field {pointer} is {got:?}, the case expects {want:?}\nstdout: {}",
                case.id, outcome.stdout
            ));
        }
    }
    problems
}
