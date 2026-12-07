//! `js`: the command-line client of `js-lease-server`. It makes the calls
//! of the job service (`jobscheduler.v1.JobService`), one command per call, with three
//! commands written by hand that loop over several calls: `job wait`, `job follow` and
//! `job run` (see "Job commands" below); and `js call`, which makes any call of the service
//! with its whole request in proto3 JSON and prints the answer in proto3 JSON.
//!
//! The library is the program: [`run_with`] takes the arguments, the streams to print
//! to and the [`Services`] (the signal source, and the job commands' waiter and dialer),
//! and `main` calls [`main`], which supplies the program's own.
//!
//! # Flags
//!
//! Configuration is flags only: `js` reads no environment variable. The four global
//! flags may stand before or after the subcommand.
//!
//! | flag | meaning |
//! |---|---|
//! | `--server <url>` | required: `https://host:port`; `http://` only for `localhost`, `127.0.0.0/8` and `::1` (a bearer token never crosses a network in clear); no user, path or query |
//! | `--token-file <path>` | required: a regular file owned by you, mode 0600 or 0400, holding one token of printable ASCII (the server checks its own token file the same way). On the job service it is the token of one of the server's clients (its `--token-file`, the client `default`, or one of its `--client-token` entries), and the jobs it submits carry that client's name |
//! | `--ca-cert <path>` | optional for `https://`: a PEM file with the certificate to trust (the server's, or the authority that issued it; a system bundle such as `/etc/ssl/certs/ca-certificates.crt` works), and then only those are trusted. Without it the public roots bundled in the program (`webpki-roots`) are trusted, never the platform's store. Ignored for `http://` |
//! | `--json` | machine output: one JSON object per line, errors on stderr as `{"error": kind, "message": text}` |
//!
//! No proxy setting is read, no redirect is followed and the token is sent to the one
//! host named, over TLS unless that host is the machine itself.
//!
//! Durations are whole seconds: `90`, `90s`, `15m`, `2h`.
//!
//! # Job commands
//!
//! ```text
//! js job submit [--id ID] --spec.image REF [--spec.args A ...] [--spec.env K=V ...]
//!               [--spec.needs.cpu-millis N ...] [--spec.wall-limit-seconds <dur>] ...
//! js job get --job-id ID          js job cancel --job-id ID
//! js job list [--states S ...] [--labels K=V ...] [--page-size N] [--page-token T]
//! js job result --job-id ID       js job logs --job-id ID
//! js host list                    js host cordon --host-id ID [--cordon-secs <dur>]
//! js host uncordon --host-id ID   js host host-taint --host-id ID
//! js host retire --host-id ID
//! js pool list                    js provider list
//! js usage [--from-ms N] [--to-ms N] [--host-id ID] [--job-id ID] ...
//! js job wait --job-id ID         js job follow --job-id ID [--stream stdout|stderr]
//! js job run <the flags of job submit>
//! js call PACKAGE.SERVICE/METHOD --request PATH|-
//! ```
//!
//! These commands are not written here: the build generates their table (crate
//! js-job-surface, into `OUT_DIR`) from the service definition in `js-proto` ([`jobs::surface`]), and [`jobs`] builds the
//! command line from it, so a call added to the definition is a command with no hand-written
//! code. `js <command> --help` shows each flag with the comment of its field. The global
//! flags mean the same for every command: the `--server` rule, the token file and
//! the roots, over gRPC (HTTP/2) to the one origin.
//!
//! How a call is named: a call is a verb and a noun. When its request has exactly one
//! singular, non-`optional` scalar field (its subject, whose flag is required) named
//! `<owner>_id`, the command is `<owner> <verb>` when the noun is the owner (`GetJob` is
//! `job get`) and `<owner> <noun>` otherwise (`GetResult` is `job result`). Otherwise it is
//! `<noun> <verb>` with the noun's trailing `s` dropped (`ListHosts` is `host list`), and a
//! `Get` is the noun alone (`GetUsage` is `usage`).
//!
//! How a field is a flag: the field names in kebab case, joined by dots through nested
//! messages, so there is one flag per leaf (`--spec.needs.cpu-millis 1500`). A scalar takes
//! one value (`true`/`false` for a bool); a repeated field repeats the flag; a map is
//! `--labels KEY=VALUE`, repeated; an integer field named `*_seconds` or `*_secs` takes a
//! duration (`90`, `90s`, `15m`, `2h`); an enum takes its value's short name, its name
//! without the enum's shared prefix in lower case with dashes (`--states failed-to-start`).
//! A field the flags cannot spell (`bytes`, a repeated message such as `spec.ports`, a map
//! of messages, a `oneof` member) is `--<name>-file PATH`, a file holding the field's value
//! in proto3 JSON (`--spec.ports-file ports.json` holding
//! `[{"hostPort": 8080, "containerPort": 80}]`).
//!
//! Output: one `path: value` line per field of the answer that is set (`job.state:
//! queued`, `jobs[0].id: ...`), or with `--json` the answer in proto3 JSON on one line. A
//! log tail (`job logs`, `job result`) prints its label on a line and then its text: the
//! standard output tail, then the standard error tail, and `truncated: true` when a stream
//! was cut.
//!
//! `job submit` is idempotent on the job's id (design section 5.3): the same id with the
//! same job answers from the job the first submit made. Without `--id`, `js` draws 128
//! random bits and uses them in hexadecimal, and prints `js: job id <id>` on stderr before
//! it sends. When the request was sent and no answer was read (the connection broke, the
//! call timed out, the server answered `UNAVAILABLE`, `UNKNOWN` or `INTERNAL`), the job may
//! exist: `js` says `js: the job may exist; run the same command again with --id <id>` and
//! exits 9 (JSON kind `unconfirmed`). A request that was never sent (the connection or TLS
//! failed first, or the token was refused) is exit 1 (`not-sent`) and changed nothing. A
//! definite refusal is exit 4 for `INVALID_ARGUMENT` (the request itself, such as a wall
//! limit of 0) and exit 3 for any other code (`no-capable-host`, an unknown job).
//!
//! ## The hand-written job commands
//!
//! Three commands of the `job` group are written by hand, not generated (`src/jobs/wait.rs`,
//! `follow.rs`, `run.rs`), each over a loop of `js_client::jobs` that pauses only through the
//! injected job waiter ([`Services::with_job_waiter`]; tokio's timer in the program):
//!
//! - `job wait --job-id ID` reads the job (`GetJob`) every two seconds until it has ended,
//!   and a failed job's result (`GetResult`) to tell a wall limit from another failure;
//!   prints `job <id> <end>` (JSON `{"id", "outcome"}`) and exits with the status of that end
//!   (the table below: 0, or 10 to 14). A call that fails is not retried, and is exit 15
//!   (`undetermined`), as is a state this `js` does not know.
//! - `job follow --job-id ID [--stream stdout|stderr]` writes the stream (stdout unless
//!   named) to stdout from its first byte to its end, exactly as the job wrote it: each
//!   `GetLogs` asks the server to wait for new bytes and starts at the offset the last one
//!   answered, until the server says the job has ended and every byte was read (`eof`).
//!   Bytes the log store does not hold are said on stderr (`js: stdout bytes 0 to 4 are not
//!   in the log store`). A pause of one second follows an answer with no data; a follow the
//!   server refuses as busy is tried again after five seconds, and one whose answer is lost
//!   (or whose connection failed) after two, three times in a row at most; any other failure
//!   exits as a job command's does. `job logs --follow true` is one call, one page.
//! - `job run` takes the flags of `job submit`, and its id as `submit` draws or takes it. The
//!   submit is sent again with that id, up to three times in all with two seconds between,
//!   when its answer is lost or its connection failed, so it makes one job at most; a submit
//!   that fails still exits as `job submit` does (1, 3, 4 or 9). The job's stdout and stderr
//!   are then written to `js`'s own as `follow` writes them while the job is read as `wait`
//!   reads it, each on a connection of its own; once both streams are at their end, the end
//!   is printed on stderr and `js` exits with `wait`'s status for it. A stream that cannot be
//!   followed is said on stderr and does not change the status. `run` installs its SIGINT,
//!   SIGTERM and SIGHUP handlers before it submits: the first signal before the job has
//!   ended is said on stderr and cancels the job (`CancelJob`, once, at the wait's next
//!   pause), and `js` goes on waiting for the end the job reaches; a second ends `js` at once with 128 plus its number,
//!   saying the job may still be running.
//!
//! ## `js call` and `--request`
//!
//! `js call jobscheduler.v1.JobService/GetJob --request PATH` makes the call named in full
//! (`PACKAGE.SERVICE/METHOD`, as the definition names it) with its whole request: one JSON
//! object in proto3 JSON (a field by its JSON name, `jobId`, or its proto name, `job_id`; an
//! enum value by its full name; a 64-bit integer as a string or a number), read from the file
//! `PATH`, or from standard input when `PATH` is `-`. It connects as every job command does
//! (`--server`, `--token-file`, `--ca-cert`) and prints each answer on stdout in proto3 JSON,
//! one object on one line, with or without `--json`, and nothing else there; `--json` makes
//! a failure a JSON object on stderr as for every command. The request is sent as read: no id
//! is drawn for it, so a `SubmitJob` without `spec.jobId` lets the service mint one.
//!
//! ```text
//! $ echo '{"jobId": "j-1"}' | js call jobscheduler.v1.JobService/GetJob --request - --json ...
//! {"job":{"id":"j-1","state":"JOB_STATE_RUNNING", ...}}
//! ```
//!
//! A name that is not a call of the job service (`GetJob` alone, `/jobscheduler.v1...`, a
//! call another service of the descriptor set has), a request that cannot be read, is not one
//! JSON value, or is not the call's request message (a field it does not have, a value of the
//! wrong type) is exit 2 and nothing is sent. Any other failure exits as a job command's: 1
//! (not sent, or the server failed), 3 (refused), 4 (`INVALID_ARGUMENT`), and 9 when the
//! request was sent and no answer was read (`unconfirmed`: the call may have taken effect).
//!
//! Every generated command, and `job run`, takes `--request PATH` too, in place of its own
//! flags: the same JSON, read the same way, is the request (`js job get --request -` reads a
//! `GetJobRequest`), and a required flag is not required with it. No other flag of the
//! command may be given with it, but for `--id` of `job submit` and `job run`, whose value
//! replaces the request's `spec.jobId`; when neither gives an id (or the request's is empty)
//! `js` draws one and prints it first, as without `--request`, so the command a lost answer
//! names (`... --id <id>`) can be run with the same file (with `--request -`, with the same
//! request on standard input again). The answer prints as the command's
//! does (text, or JSON with `--json`).
//!
//! Text the server sends in an error or a reason is printed without its control
//! characters.
//!
//! # Exit status
//!
//! | status | meaning |
//! |---|---|
//! | 0 | the command succeeded; for `job wait` and `job run`, the job succeeded |
//! | 1 | the server or the network failed, or the token was refused (401); a job command whose request was not sent (`not-sent`) |
//! | 2 | a flag or a file it names is wrong, including what clap refuses; for `js call`, a name that is not a call of the job service, or a request that is not the call's request in JSON |
//! | 3 | refused: a job command's (or `js call`'s) definite refusal other than `INVALID_ARGUMENT` (`no-capable-host`, an unknown job) |
//! | 4 | the request itself was refused: a job command answered `INVALID_ARGUMENT` |
//! //! //! | 9 | a job command sent its request and read no answer, so the call may have taken effect (`unconfirmed`); for `job submit` and `job run` the job may exist and the same command with the same `--id` is safe to run again |
//! | 10 | `job wait`, `job run`: the job failed (a nonzero exit code, or stopped for its memory) |
//! | 11 | `job wait`, `job run`: the job was cancelled |
//! | 12 | `job wait`, `job run`: the job timed out (stopped at its wall limit) |
//! | 13 | `job wait`, `job run`: the job was lost |
//! | 14 | `job wait`, `job run`: the job failed to start |
//! | 15 | `job wait`, `job run`: how the job ended could not be told: a call failed, or the job is in a state this `js` does not know (`undetermined`) |
//! | 129, 130, 143 | `job run`: a second SIGHUP, SIGINT or SIGTERM ended `js` before the job ended (`interrupted`) |

mod cli;
mod events;
mod failure;
pub mod jobs;
mod render;
mod signals;

use std::ffi::OsString;
use std::io::Write;
use std::process::ExitCode;

use clap::ArgMatches;

use failure::Failure;
use render::Render;

pub use events::{ForwardedSignal, Services, SignalSource, Signaller};
pub use failure::exit;

/// The whole command line of `js`, as it parses: the job commands generated from the job
/// service, and the global flags. Read-only: a caller that walks
/// its subcommands and flags (a check that the documentation names only commands that
/// exist) sees the tree [`run_with`] parses with.
#[must_use]
pub fn command() -> clap::Command {
    cli::command()
}

/// The program: runs with the process's arguments and standard streams, and the
/// program's own [`Services`].
pub fn main() -> ExitCode {
    let status = run_with(
        std::env::args_os().collect(),
        &mut std::io::stdout(),
        &mut std::io::stderr(),
        Services::system(),
    );
    ExitCode::from(status)
}

/// Runs the command line `args` (the program name first). Results go to `out`, usage
/// text for `--help` and `--version` too; failures go to `err`. Returns the exit status documented in the crate docs.
pub fn run_with(
    args: Vec<OsString>,
    out: &mut dyn Write,
    err: &mut dyn Write,
    services: Services,
) -> u8 {
    match cli::command().try_get_matches_from(args) {
        Ok(matches) => execute(&matches, out, err, services),
        Err(usage) => usage_exit(&usage, out, err),
    }
}

/// Prints a usage error where clap would and picks the exit status clap picks.
fn usage_exit(usage: &clap::Error, out: &mut dyn Write, err: &mut dyn Write) -> u8 {
    let _ = match usage.use_stderr() {
        true => write!(err, "{usage}"),
        false => write!(out, "{usage}"),
    };
    u8::try_from(usage.exit_code()).unwrap_or(exit::USAGE)
}

/// Runs a parsed command line, a job command, and prints its failure, if any.
fn execute(
    matches: &ArgMatches,
    out: &mut dyn Write,
    err: &mut dyn Write,
    services: Services,
) -> u8 {
    let render = Render::new(matches.get_flag("json"));
    // clap already checked `matches` against the commands, so a command is always chosen; the
    // failure is made up front.
    let done = jobs::chosen(matches)
        .ok_or(Failure::Usage("not a command".to_owned()))
        .and_then(|chosen| jobs::execute(chosen, matches, render, out, err, services));
    match done {
        Ok(code) => code,
        Err(failure) => {
            let _ = err.write_all(render.failure(&failure).as_bytes());
            failure.parts().0
        }
    }
}
