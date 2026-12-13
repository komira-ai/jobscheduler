//! `--log-level` on the program itself, run as a child process: what it writes to standard
//! error at `debug`, at the default level and at `warn`, from its start to its stop on SIGTERM.

use std::ffi::OsString;
use std::net::SocketAddr;
use std::process::Stdio;

use rustix::process::{Pid, Signal, kill_process};

use crate::binary::{Guard, Lines, spawn};
use crate::support::{Scratch, TOKEN, base_args, request};

/// What the line of a `GetJob` call begins with.
const GET_JOB_CALL: &str = "job service call call=\"GetJob\"";

/// The program started in the scratch directory `name` with the job service on a loopback port
/// and `--log-level level` when given, once it printed its address: the directory, the program
/// and what it writes to standard error.
fn started(name: &str, level: Option<&str>) -> (Scratch, Guard, Lines) {
    let scratch = Scratch::new(name);
    let mut args = base_args(&scratch);
    args.extend(["--job-listen", "127.0.0.1:0"].map(OsString::from));
    let given = level.into_iter().flat_map(|level| ["--log-level", level]);
    args.extend(given.map(OsString::from));
    let (mut child, stdout) = spawn(&args, Stdio::piped());
    let stderr = Lines::of(child.0.stderr.take().unwrap());
    stdout.until("listening on ");
    (scratch, child, stderr)
}

/// Asks the job service, whose info line `listening` is, for a job it does not hold: 404.
async fn get_missing_job(listening: &str) {
    let addr = listening.split("addr=").nth(1).unwrap();
    let addr: SocketAddr = addr.split(' ').next().unwrap().parse().unwrap();
    let missing = request(addr, "GET", "/v1/jobs/missing-job", Some(TOKEN), None).await;
    assert_eq!(missing.status, 404, "{}", missing.body);
}

/// Stops `child` with SIGTERM, asserts it exited 0, and returns every line it wrote to standard
/// error that `stderr` had not yet read.
fn stopped(mut child: Guard, stderr: &Lines) -> Vec<String> {
    kill_process(Pid::from_child(&child.0), Signal::TERM).unwrap();
    let status = child.0.wait().unwrap();
    assert!(status.success(), "{status:?}");
    stderr.rest()
}

/// The lines of `lines` at `level`, as the subscriber writes it (padded to five letters).
fn at<'a>(lines: &'a [String], level: &str) -> Vec<&'a String> {
    let field = format!(" {level:>5} ");
    lines.iter().filter(|line| line.contains(&field)).collect()
}

/// Asserts what the program writes to standard error at each level it is given: with
/// `--log-level debug`, a `GetJob` of a missing job writes its line at debug with the outcome
/// `not-found`; at the default level the job service's info line is written, the same call
/// writes no line, and nothing at debug is written; with `--log-level warn`, neither an info
/// nor a debug line is written. Each run stops on SIGTERM with status 0. Catches a level that is
/// parsed and never reaches the subscriber the program installs, so every level would write the
/// same lines.
#[tokio::test]
async fn the_program_writes_the_lines_of_the_level_it_was_given() {
    let (_scratch, child, stderr) = started("binary_log_level_debug", Some("debug"));
    get_missing_job(&stderr.until("listening for the job service")).await;
    let call = stderr.until(GET_JOB_CALL);
    assert!(call.contains(" DEBUG "), "{call}");
    assert!(call.contains("outcome=\"not-found\""), "{call}");
    stopped(child, &stderr);

    let (_scratch, child, stderr) = started("binary_log_level_info", None);
    let listening = stderr.until("listening for the job service");
    assert!(listening.contains("  INFO "), "{listening}");
    get_missing_job(&listening).await;
    let written = stopped(child, &stderr);
    let calls: Vec<&String> = written
        .iter()
        .filter(|l| l.contains(GET_JOB_CALL))
        .collect();
    assert_eq!(calls, Vec::<&String>::new());
    assert_eq!(at(&written, "DEBUG"), Vec::<&String>::new());

    let (_scratch, child, stderr) = started("binary_log_level_warn", Some("warn"));
    let written = stopped(child, &stderr);
    assert_eq!(at(&written, "INFO"), Vec::<&String>::new());
    assert_eq!(at(&written, "DEBUG"), Vec::<&String>::new());
}
