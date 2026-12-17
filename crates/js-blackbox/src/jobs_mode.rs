//! What the agent's jobs-mode suite judges by: the Buck2 target
//! `//crates/js-blackbox:agent_jobs_mode` (driver tests/bin/agent_jobs_mode.rs), which runs the
//! released js-agent in jobs mode, with crun, as the root of a VM's guest of its own, and in the
//! place of every other program it talks to a stand-in of the driver's: one in the job service's
//! place that places the jobs over the agent's wire, a mount provider on the agent's socket
//! (js-testkit's `FakeProvider`, scripted), and a FUSE root in tierstore's place at `/trees`
//! ([`crate::fuse`]) that refuses to be listed. Nothing else of this repository runs beside the
//! agent. The guest's harness (tests/bin/guest/) is the driver's own, apart from these cases.
//!
//! A job of the suite names two trees of the provider: its input at [`TREE_TARGET`] (read-only,
//! beneath the FUSE root) and its put directory at [`PUT_TARGET`] (read-write, beneath a root the
//! agent may write), both presented as tierstore presents them: owned by the job's own id (the
//! subordinate id the container's uid 1000 maps to, never a slot's), mode 0700. Its program is the
//! driver itself ([`job_start`]): it opens the put directory's FIFO `go`, writes `started`, waits
//! on the FIFO, then reads the input's file and prints it. Each job's end is read from the
//! result the agent lists on the wire ([`end`]) and held to what it must be ([`judge_end`]).
//!
//! The jobs mode's own cases come first, then the mount-provider contract's (A1 to A6):
//!
//! | case | passes when |
//! |---|---|
//! | J1, a job's exit and output | a job let go reads its tree and ends `succeeded`, exit 0, its tree's line its standard output and written into its put directory |
//! | J2, a job's failure | a job whose program exits 1 (the file it reads is not in its tree) ends `failed`, exit 1, with no input failure: the root served, so the job's failure is its own |
//! | J3, a job's stop | a running job the stand-in stops ends `killed`, with no exit status of its own |
//! | A1, one job a slot | [`JOBS`] jobs started together are all running at once (each wrote `started` before any was let go), and each then ends exit 0, printing its tree's line and writing it into its put directory |
//! | A2, the provider restarts | the provider's socket goes away while a job runs and another's `Mount` is out; the agent backs off, counted in its own findings ([`backoff_problems`]: at least [`GAP_FAILURES`] in a row, no wait above its ceiling), asks the provider that comes back, which answers a `Mount` of what it does not hold `UNAVAILABLE`, to `Prepare` again, and both jobs end exit 0 |
//! | A3, the answer classes | `INVALID_ARGUMENT` ends the start `provider-refused` (the one job fault, [`job_fault`]); `FAILED_PRECONDITION` to `Prepare` ends it `provider-failed` (the host's) and the job placed again runs; a first `FAILED_PRECONDITION` and transient `UNAVAILABLE`s to `Mount` are asked again and the job runs; a `NOT_FOUND` that lasts ends it `input-unavailable: provider-wait` (the host's) at the agent's wait |
//! | A4, the shapes of a tree's path | a tree at `<root>/<agent>/<run>/<index>` and one at `<root>/<agent>/<run>/a<attempt>/<index>` are given to their jobs; a path beneath no root and one that is not in normal form end the start `input-not-allowed`, the agent naming why ([`start_failures`]) |
//! | A5, the root dies | while the FUSE root answers `EIO`, a running job whose read fails ends `input-unreadable`, a new start ends `input-unavailable` (the host's) and the heartbeats list the provider down; once the root serves, they stop listing it and a new job ends exit 0 |
//! | A6, refused, then placed again | a start refused `input-unavailable: provider-wait`, acknowledged, then stopped `replaced` in a reply of its own once the agent has taken the acknowledgement (the server's answer to the stale heartbeat), runs when the same job is placed again on the host under a new allocation |
//!
//! Every wait is bounded and ends on what the stand-ins heard (a result, a heartbeat, a call, a
//! file the job wrote, a finding in the agent's journal), never on time alone.

use js_types::{AttemptEnd, Decision, JobId, RetryPolicy, decide};
use serde_json::{Value, json};

/// A1: the jobs started together, each in a slot of its own.
pub const JOBS: usize = 4;

/// The agent's `--mount-provider-wait`, in seconds: how long a start waits for its provider's
/// directory before it ends `input-unavailable: provider-wait`. Twice A2's longest gap (the held
/// `Mount`, [`GAP_FAILURES`] failures waited out at their ceilings, the restart and the wait
/// after it), so a right agent's waiting start never meets it; short enough that A3 and A6 reach
/// it.
pub const PROVIDER_WAIT_SECS: u32 = 60;

/// A2: the failures in a row of the waiting start's source the agent must have counted (in its
/// `provider-backoff` findings) before the provider comes back.
pub const GAP_FAILURES: u32 = 3;

/// The ceiling of the agent's first wait after a failed provider call, in milliseconds; each
/// failure in a row doubles it, up to [`CEILING_MS`] (the agent's pacing of a provider's
/// failures, `crates/js-agent/src/lifecycle/machine/pace.rs`).
pub const FIRST_WAIT_MS: u64 = 1_000;

/// The highest ceiling of a wait after a failed provider call, in milliseconds.
pub const CEILING_MS: u64 = 16_000;

/// The provider's name, as the agent's `--mount-provider` names it.
pub const PROVIDER: &str = "tierstore";

/// Where a job sees its input tree.
pub const TREE_TARGET: &str = "/tree";

/// The file of the input tree a job reads.
pub const TREE_FILE: &str = "data";

/// Where a job sees its put directory.
pub const PUT_TARGET: &str = "/out";

/// What a job is booked: a quarter CPU and 256 MiB, so [`JOBS`] fit the guest.
const BOOKED_CPU_MILLIS: u64 = 250;

/// The memory a job is booked, in bytes.
const BOOKED_MEMORY_BYTES: u64 = 256 << 20;

/// A job's wall limit, in milliseconds: longer than every wait of the test.
const WALL_MS: u64 = 1_800_000;

/// The ceiling of the wait after a failed call that follows `before` failures in a row:
/// [`FIRST_WAIT_MS`] doubled once for each, at most [`CEILING_MS`].
#[must_use]
pub fn ceiling_ms(before: u32) -> u64 {
    (FIRST_WAIT_MS << before.min(4)).min(CEILING_MS)
}

/// The line a job's tree holds in [`TREE_FILE`], and the job prints: unique to the job.
#[must_use]
pub fn tree_line(job_id: &str) -> String {
    format!("the tree of {job_id}\n")
}

/// The wire's `job_start` of the job `job_id` under `allocation_id`: the image `image` (by
/// digest), the program and arguments `command`, booked as every job of the test, its input the
/// provider's tree `tree_ref` at [`TREE_TARGET`] (read-only) and its put directory the
/// provider's `put_ref` at [`PUT_TARGET`] (read-write).
#[must_use]
pub fn job_start(
    (job_id, allocation_id): (&str, &str),
    image: &str,
    command: &[String],
    (tree_ref, put_ref): (&str, &str),
) -> Value {
    json!({
        "type": "job_start",
        "job_id": job_id,
        "allocation_id": allocation_id,
        "image": image,
        "command": command,
        "booked": {"cpu_millis": BOOKED_CPU_MILLIS, "memory_bytes": BOOKED_MEMORY_BYTES},
        "wall_ms": WALL_MS,
        "mounts": [
            {
                "source": {"type": "provider", "provider": PROVIDER, "ref": tree_ref},
                "target": TREE_TARGET,
            },
            {
                "source": {"type": "provider", "provider": PROVIDER, "ref": put_ref},
                "target": PUT_TARGET,
                "mode": "read_write",
            },
        ],
    })
}

/// A job's end, as the agent lists it on the wire (`JobResult`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct End {
    /// The allocation the result is for.
    pub allocation_id: String,
    /// How it ended: `succeeded`, `failed`, `failed_to_start`, ...
    pub outcome: String,
    /// Its exit status, when it exited by itself.
    pub exit_code: Option<i64>,
    /// The refusal code and reason, when it did not start or did not exit cleanly.
    pub detail: Option<String>,
    /// The code of an input that failed while it ran.
    pub input_failure: Option<String>,
    /// The end of its standard output.
    pub stdout: String,
    /// The end of its standard error.
    pub stderr: String,
}

/// The [`End`] of the wire's result `result`.
///
/// # Errors
///
/// A line when `result` has no `allocation_id` or `outcome`.
pub fn end(result: &Value) -> Result<End, String> {
    let text = |key: &str| result.get(key).and_then(Value::as_str).map(str::to_owned);
    let tail = |key: &str| {
        result
            .get("log_tail")
            .and_then(|tail| tail.get(key))
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_owned()
    };
    let (Some(allocation_id), Some(outcome)) = (text("allocation_id"), text("outcome")) else {
        return Err(format!("not a job's result: {result}"));
    };
    Ok(End {
        allocation_id,
        outcome,
        exit_code: result.get("exit_code").and_then(Value::as_i64),
        detail: text("detail"),
        input_failure: text("input_failure"),
        stdout: tail("stdout"),
        stderr: tail("stderr"),
    })
}

/// How a job of the test must end.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Want {
    /// It ran and exited 0, its whole standard output `stdout`.
    Exit {
        /// The whole standard output.
        stdout: String,
    },
    /// It did not start: `failed_to_start` with the refusal code `code`, and with the reason
    /// `reason` after it when one is given (`<code>: <reason>`), any reason or none otherwise.
    Refused {
        /// The refusal code.
        code: String,
        /// The reason that must follow the code, when it is not any.
        reason: Option<String>,
    },
    /// It ran and exited by itself with the status `exit_code`, not 0: `failed`, with no input
    /// failure.
    Failed {
        /// The exit status.
        exit_code: i64,
    },
    /// It ran until it was stopped: `killed`, with no exit status of its own.
    Killed,
    /// It ran and failed because its input stopped answering: `failed` with an exit status
    /// other than 0 and the input failure `input-unreadable`.
    InputUnreadable,
}

/// Whether `result` (the wire's `JobResult`) is the end `want`.
///
/// # Errors
///
/// One line naming each field that differs, with the job's standard error for the reader of a
/// failure.
pub fn judge_end(result: &Value, want: &Want) -> Result<(), String> {
    let end = end(result)?;
    let mut wrong = Vec::new();
    let outcome = match want {
        Want::Exit { .. } => "succeeded",
        Want::Refused { .. } => "failed_to_start",
        Want::Failed { .. } | Want::InputUnreadable => "failed",
        Want::Killed => "killed",
    };
    if end.outcome != outcome {
        wrong.push(format!("outcome {}, not {outcome}", end.outcome));
    }
    match want {
        Want::Exit { stdout } => {
            if end.exit_code != Some(0) {
                wrong.push(format!("exit code {:?}, not 0", end.exit_code));
            }
            if end.stdout != *stdout {
                wrong.push(format!("standard output {:?}, not {stdout:?}", end.stdout));
            }
        }
        Want::Refused { code, reason } => {
            let detail = end.detail.as_deref().unwrap_or_default();
            let (got_code, got_reason) = match detail.split_once(": ") {
                Some((code, reason)) => (code, Some(reason)),
                None => (detail, None),
            };
            if got_code != code {
                wrong.push(format!("detail {detail:?}, not of the code {code}"));
            } else if let Some(reason) = reason
                && got_reason != Some(reason.as_str())
            {
                wrong.push(format!("detail {detail:?}, not \"{code}: {reason}\""));
            }
        }
        Want::Failed { exit_code } => {
            if end.exit_code != Some(*exit_code) {
                wrong.push(format!("exit code {:?}, not {exit_code}", end.exit_code));
            }
            if let Some(failure) = &end.input_failure {
                wrong.push(format!("input failure {failure}, not none"));
            }
        }
        Want::Killed => {
            if let Some(code) = end.exit_code {
                wrong.push(format!("exit code {code}, not none"));
            }
        }
        Want::InputUnreadable => {
            if matches!(end.exit_code, None | Some(0)) {
                wrong.push(format!("exit code {:?}, not a failure", end.exit_code));
            }
            if end.input_failure.as_deref() != Some("input-unreadable") {
                wrong.push(format!(
                    "input failure {:?}, not input-unreadable",
                    end.input_failure
                ));
            }
        }
    }
    if wrong.is_empty() {
        return Ok(());
    }
    Err(format!(
        "{}; standard error {:?}",
        wrong.join("; "),
        end.stderr
    ))
}

/// Whether the job service takes a start the agent refused with `detail` (`<code>[: reason]`)
/// for the job's own fault, one no host can run, so it never places the job again: the
/// retry decision of `js_types` for a refusal with that code (`input-unavailable` is the host
/// input's end, every other code the agent's refusal), under a policy that allows a second
/// attempt.
#[must_use]
pub fn job_fault(detail: &str) -> bool {
    let code = detail.split_once(": ").map_or(detail, |(code, _)| code);
    let end = match code {
        "input-unavailable" => AttemptEnd::InputUnavailable,
        _ => AttemptEnd::AgentRefused {
            code: code.to_owned(),
        },
    };
    let policy = RetryPolicy {
        max_attempts: 2,
        initial_backoff: None,
        max_backoff: None,
    };
    JobId::parse("contract").is_ok_and(|job| decide(&policy, &end, 1, &job) == Decision::End)
}

/// One `provider-backoff` finding of the agent: a source's call failed, and the agent waits
/// before it asks again.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Backoff {
    /// The run (the job's id) whose source it is.
    pub run: String,
    /// The call that failed: `Prepare` or `Mount`.
    pub call: String,
    /// The source's index.
    pub source: u32,
    /// The source's failures in a row, this one included.
    pub in_a_row: u32,
    /// How long the agent waits before it asks again, in milliseconds.
    pub wait_ms: u64,
}

/// The quoted text that follows `prefix` on a Debug-printed finding (`prefix"..."`),
/// unescaped; `None` when the line has none. The first `prefix` on the line is taken: a finding
/// prints its run and its code before its message.
fn quoted(line: &str, prefix: &str) -> Option<String> {
    let (_, rest) = line.split_once(prefix)?;
    let mut chars = rest.strip_prefix('"')?.chars();
    let mut text = String::new();
    while let Some(c) = chars.next() {
        match c {
            '"' => return Some(text),
            '\\' => text.push(chars.next()?),
            c => text.push(c),
        }
    }
    None
}

/// The finding of the code `code` on `line` (the journal's text of the agent's `job:
/// Finding(Finding { run_id: Some("<run>"), code: "<code>", message: "<message>" })` event):
/// its run and its message.
fn finding(line: &str, code: &str) -> Option<(String, String)> {
    if quoted(line, "code: ")? != code {
        return None;
    }
    Some((quoted(line, "run_id: Some(")?, quoted(line, "message: ")?))
}

/// The [`Backoff`] of a finding's message: `the provider <p> did not serve the <call> of source
/// <i> (<n> in a row): <why>; asked again in <ms> ms...`.
fn backoff(run: String, message: &str) -> Option<Backoff> {
    let (_, rest) = message.split_once(" did not serve the ")?;
    let (call, rest) = rest.split_once(" of source ")?;
    let (source, rest) = rest.split_once(" (")?;
    let (in_a_row, _) = rest.split_once(" in a row)")?;
    let (_, wait) = message.rsplit_once("; asked again in ")?;
    let (wait_ms, _) = wait.split_once(" ms")?;
    Some(Backoff {
        run,
        call: call.to_owned(),
        source: source.parse().ok()?,
        in_a_row: in_a_row.parse().ok()?,
        wait_ms: wait_ms.parse().ok()?,
    })
}

/// Every `provider-backoff` finding in the agent's journal `journal`, in order.
#[must_use]
pub fn backoffs(journal: &str) -> Vec<Backoff> {
    journal
        .lines()
        .filter_map(|line| finding(line, "provider-backoff"))
        .filter_map(|(run, message)| backoff(run, &message))
        .collect()
}

/// Why the findings `found` do not show the agent backing off the source `source` of the run
/// `run` as the contract has it: at least `least` failures in a row counted, the count never
/// going down, and no wait above the ceiling of its count ([`ceiling_ms`]). Empty when they do.
#[must_use]
pub fn backoff_problems(found: &[Backoff], (run, source): (&str, u32), least: u32) -> Vec<String> {
    let mine: Vec<&Backoff> = found
        .iter()
        .filter(|b| b.run == run && b.source == source)
        .collect();
    let mut problems = Vec::new();
    let most = mine.iter().map(|b| b.in_a_row).max().unwrap_or(0);
    if most < least {
        problems.push(format!(
            "the agent counted {most} failures in a row of source {source} of {run}, not at least \
             {least}"
        ));
    }
    for pair in mine.windows(2) {
        if pair[1].in_a_row < pair[0].in_a_row {
            problems.push(format!(
                "the failures in a row of source {source} of {run} went from {} to {}",
                pair[0].in_a_row, pair[1].in_a_row
            ));
        }
    }
    for b in &mine {
        let ceiling = ceiling_ms(b.in_a_row.saturating_sub(1));
        if b.wait_ms > ceiling {
            problems.push(format!(
                "after {} failures in a row of source {source} of {run} the agent waits {} ms, \
                 above the ceiling {ceiling} ms",
                b.in_a_row, b.wait_ms
            ));
        }
    }
    problems
}

/// The message of every `start-failed` finding of the run `run` in the agent's journal
/// `journal`, in order: why the agent did not start it, in its own words.
#[must_use]
pub fn start_failures(journal: &str, run: &str) -> Vec<String> {
    journal
        .lines()
        .filter_map(|line| finding(line, "start-failed"))
        .filter(|(of, _)| of == run)
        .map(|(_, message)| message)
        .collect()
}

/// What is wrong with the provider's `Prepare`s and `Mount`s of a job's tree, `asked`, when
/// `wanted` were due: a line naming both, or `None` when they are the same.
#[must_use]
pub fn call_problem(asked: (usize, usize), wanted: (usize, usize)) -> Option<String> {
    (asked != wanted).then(|| {
        format!(
            "the agent asked {} Prepares and {} Mounts of the tree, not {} and {}",
            asked.0, asked.1, wanted.0, wanted.1
        )
    })
}

/// What a job that ended before it started (`result`, the wire's `JobResult`) says of why: its
/// outcome and detail, read by [`end`], for the line of a wait for its start.
#[must_use]
pub fn unstarted(job: &str, result: &Value) -> String {
    match end(result) {
        Ok(end) => format!(
            "{job} ended {} before it started: {}",
            end.outcome,
            end.detail.as_deref().unwrap_or("no detail")
        ),
        Err(why) => format!("{job} ended before it started: {why}"),
    }
}

/// Whether the heartbeats' `providers_down` lists `seen`, in order, show the provider
/// [`PROVIDER`] listed down and, after that, a heartbeat that no longer lists it.
#[must_use]
pub fn down_then_up(seen: &[Vec<String>]) -> (bool, bool) {
    let listed = |beat: &Vec<String>| beat.iter().any(|name| name == PROVIDER);
    match seen.iter().position(listed) {
        Some(at) => (true, seen[at..].iter().any(|beat| !listed(beat))),
        None => (false, false),
    }
}
