//! The driver of the black-box tests of the released js-lease-server: the program the Buck2
//! target `//crates/js-server-queue-blackbox:released_blackbox` (a buildrules `blackbox_test`, BUCK
//! beside Cargo.toml) runs once the blackbox runner has unpacked the test's two packages onto
//! the build farm's base image: the released server (`usr/bin/js-lease-server`) and the
//! Postgres the test runs, with buildrules' `pg_run` (under `usr/lib/js-server-queue-blackbox`). The
//! runner calls it with one argument, the root the packages were put onto (`/` on the farm);
//! the test is its exit status.
//!
//! It runs itself again under `pg_run`, which starts a private Postgres server, names it in
//! [`POSTGRES_URL`], runs the program it is given and stops the server after it. Under it, each
//! scenario (q1.rs, q2.rs, q3.rs; the pass conditions are the library's, `js_server_queue_blackbox`)
//! gets a database of its own and a server process of its own, started with the farm's command
//! line, and drives it from outside: stand-in hosts (standin.rs), the job service's gateway and
//! `/metrics` (server.rs). Every scenario runs, and the test fails when any one does.
//!
//! It is a `[[bin]]` (Cargo.toml) and not a test target because buildrules compiles every test
//! target with libtest's harness, whose `main` would take the root for a test name filter. It is
//! not shipped, and nothing but the runner (and itself, under `pg_run`) calls it: any other
//! command line is refused.

use std::process::ExitCode;

#[cfg(target_os = "linux")]
#[path = "driver/pg.rs"]
mod pg;
#[cfg(target_os = "linux")]
#[path = "driver/pki.rs"]
mod pki;
#[cfg(target_os = "linux")]
#[path = "driver/q1.rs"]
mod q1;
#[cfg(target_os = "linux")]
#[path = "driver/q2.rs"]
mod q2;
#[cfg(target_os = "linux")]
#[path = "driver/q3.rs"]
mod q3;
#[cfg(target_os = "linux")]
#[path = "driver/server.rs"]
mod server;
#[cfg(target_os = "linux")]
#[path = "driver/standin.rs"]
mod standin;

/// The variable `pg_run` names its Postgres server in (a URL of the server's Unix socket):
/// the one the repository's Postgres tests read their test server from (js-testkit's
/// `database::URL_VAR`), set by the test's fixture and never by an operator. `pg_run` hands its
/// server over in a variable alone (`--url-env`).
#[cfg(target_os = "linux")]
const POSTGRES_URL: &str = "KBF_TEST_POSTGRES_URL";

/// The flag of the driver's run under `pg_run`.
const UNDER_POSTGRES: &str = "--under-postgres";

/// What a run that is not the blackbox runner's says.
const NOT_THE_RUNNER: &str = "js-server-queue-blackbox-driver: usage: js-server-queue-blackbox-driver ROOT (an absolute path); the black-box test is the Buck2 target //crates/js-server-queue-blackbox:released_blackbox, run with `buck2 test` on the build farm";

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match args.as_slice() {
        [root] if root.starts_with('/') => outer(std::path::Path::new(root)),
        [flag, root] if flag == UNDER_POSTGRES && root.starts_with('/') => {
            inner(std::path::Path::new(root))
        }
        _ => {
            eprintln!("{NOT_THE_RUNNER}");
            ExitCode::from(2)
        }
    }
}

#[cfg(not(target_os = "linux"))]
fn outer(_root: &std::path::Path) -> ExitCode {
    eprintln!("js-server-queue-blackbox-driver: the black-box test runs on Linux only");
    ExitCode::FAILURE
}

#[cfg(not(target_os = "linux"))]
fn inner(_root: &std::path::Path) -> ExitCode {
    outer(_root)
}

/// Runs this program again under `pg_run`, with [`UNDER_POSTGRES`], and exits as it did.
#[cfg(target_os = "linux")]
fn outer(root: &std::path::Path) -> ExitCode {
    let me = match std::env::current_exe() {
        Ok(me) => me,
        Err(e) => {
            eprintln!("js-server-queue-blackbox-driver: cannot name its own program: {e}");
            return ExitCode::FAILURE;
        }
    };
    let status = std::process::Command::new(root.join(pg::PG_RUN))
        .arg("--prefix")
        .arg(root.join(pg::PREFIX))
        .args(["--url-env", POSTGRES_URL, "--"])
        .arg(me)
        .arg(UNDER_POSTGRES)
        .arg(root)
        .status();
    match status {
        Ok(status) if status.success() => ExitCode::SUCCESS,
        Ok(status) => {
            eprintln!("js-server-queue-blackbox-driver: the run under pg_run ended {status}");
            ExitCode::FAILURE
        }
        Err(e) => {
            eprintln!("js-server-queue-blackbox-driver: pg_run cannot be run: {e}");
            ExitCode::FAILURE
        }
    }
}

/// What a scenario came to: the breaks of its contract (none when it passed), or why it could
/// not be run to the end.
#[cfg(target_os = "linux")]
pub type Outcome = Result<Vec<String>, String>;

/// Everything a scenario is given: where the packages are, the Postgres server, the test's
/// certificates and a scratch directory of its own.
#[cfg(target_os = "linux")]
pub struct Ctx {
    /// The root the packages were put onto.
    pub root: std::path::PathBuf,
    /// The Postgres server `pg_run` started.
    pub pg: pg::Pg,
    /// The test CA and the server's certificate.
    pub pki: pki::Pki,
    /// The run's scratch directory.
    pub scratch: std::path::PathBuf,
}

/// A scenario: run against the context, it gives what broke (empty when it passed).
#[cfg(target_os = "linux")]
type Scenario = fn(&Ctx) -> Outcome;

/// Runs every scenario against the server under `root`, with the Postgres server `pg_run`
/// named, and fails when any one failed.
#[cfg(target_os = "linux")]
fn inner(root: &std::path::Path) -> ExitCode {
    let ctx = match context(root) {
        Ok(ctx) => ctx,
        Err(e) => {
            eprintln!("js-server-queue-blackbox-driver: {e}");
            return ExitCode::FAILURE;
        }
    };
    let scenarios: [(&str, Scenario); 3] = [
        ("Q1 queue order by class", q1::run),
        ("Q2 backfill under load", q2::run),
        ("Q3 the store's cost", q3::run),
    ];
    let mut failed = Vec::new();
    for (name, run) in scenarios {
        println!("== {name}");
        match run(&ctx) {
            Ok(breaks) if breaks.is_empty() => println!("{name}: passed"),
            Ok(breaks) => {
                for line in &breaks {
                    println!("{name}: FAILED: {line}");
                }
                failed.push(name);
            }
            Err(why) => {
                println!("{name}: could not be run: {why}");
                failed.push(name);
            }
        }
    }
    if failed.is_empty() {
        println!("every scenario passed");
        ExitCode::SUCCESS
    } else {
        println!("failed: {}", failed.join(", "));
        ExitCode::FAILURE
    }
}

/// The scenarios' context: the Postgres server's URL from [`POSTGRES_URL`], fresh
/// certificates and a scratch directory.
#[cfg(target_os = "linux")]
fn context(root: &std::path::Path) -> Result<Ctx, String> {
    // The test fixture's hand-over, set by pg_run, not a setting of the server or the driver:
    // the URL of the private Postgres server it started for this run.
    let url = std::env::var(POSTGRES_URL)
        .map_err(|_| format!("{POSTGRES_URL} is not set: the driver runs under pg_run"))?;
    let pg = pg::Pg::from_url(&url)?;
    let scratch =
        std::env::temp_dir().join(format!("js-server-queue-blackbox.{}", std::process::id()));
    std::fs::create_dir_all(&scratch)
        .map_err(|e| format!("the scratch directory {}: {e}", scratch.display()))?;
    // Which process namespace the run is in: the thread ids Q3 counts are this namespace's.
    if let Ok(status) = std::fs::read_to_string("/proc/self/status") {
        for line in status.lines().filter(|l| l.starts_with("NSpid:")) {
            println!("the driver's process ids by namespace, outermost first: {line}");
        }
    }
    Ok(Ctx {
        root: root.to_owned(),
        pg,
        pki: pki::Pki::new()?,
        scratch,
    })
}
