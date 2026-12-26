//! `js-mojo-release-client-cases`: the client cases of the job service, run against the Mojo `js`
//! of the release and checked against the Rust `js`. The release's Buck rule
//! (`//src/js_cli:client_cases`) runs it on the build farm, where a real js-lease-server can
//! listen on the loopback; it is a `[[bin]]` of the tests and not a test function because the
//! rule hands it the three programs by path, as the other drivers of the repository are handed
//! theirs.
//!
//! ```text
//! js-mojo-release-client-cases --server-program PATH --reference PATH --js PATH \
//!     --scratch DIR --report FILE
//! ```
//!
//! For each program, the Rust `js` (`--reference`) first and then the one under test (`--js`),
//! the driver starts the server (`--server-program`) with the install page's command line over
//! files minted in a directory of its own under `--scratch`, makes a stand-in host say hello so
//! the pool admits jobs, and runs the cases of `cases.rs` one after another as child processes
//! with an empty environment. Then it holds:
//!
//! - the reference to what each case expects (its exit status and, for some, fields of its
//!   output), so a server or setup that is not what the cases assume is told apart from a
//!   program that differs;
//! - the program under test to the reference, case by case: the same exit status, standard
//!   output and standard error, as `js_mojo_release::compare` (src/compare.rs) defines "the same".
//!
//! The report (`--report`) holds every case with both programs' exit status and output as they
//! were, and the verdict; it is written whether the run passes or fails. The exit status is 0
//! when it passes, 1 when it fails (every difference is on standard error), and 2 for a command
//! line the driver does not take.

use std::process::ExitCode;

#[cfg(target_os = "linux")]
#[path = "client_cases/cases.rs"]
mod cases;
#[cfg(target_os = "linux")]
#[path = "client_cases/pki.rs"]
mod pki;
#[cfg(target_os = "linux")]
#[path = "client_cases/report.rs"]
mod report;
#[cfg(target_os = "linux")]
#[path = "client_cases/rig.rs"]
mod rig;

/// The command line, after the program's name.
#[cfg(target_os = "linux")]
const USAGE: &str = "usage: js-mojo-release-client-cases --server-program PATH --reference PATH --js PATH --scratch DIR --report FILE";

/// The server and the two programs, and where the run keeps its files and its report.
#[cfg(target_os = "linux")]
struct Args {
    server_program: std::path::PathBuf,
    reference: std::path::PathBuf,
    js: std::path::PathBuf,
    scratch: std::path::PathBuf,
    report: std::path::PathBuf,
}

/// Reads the command line: each of the five flags once, with a value, and nothing else.
#[cfg(target_os = "linux")]
fn parse(mut args: impl Iterator<Item = std::ffi::OsString>) -> Result<Args, String> {
    use std::path::PathBuf;

    const FLAGS: [&str; 5] = [
        "--server-program",
        "--reference",
        "--js",
        "--scratch",
        "--report",
    ];
    let mut values: [Option<PathBuf>; 5] = Default::default();
    while let Some(flag) = args.next() {
        let name = flag.to_str().unwrap_or_default();
        let Some(slot) = FLAGS.iter().position(|f| *f == name) else {
            return Err(format!("unknown argument {flag:?}"));
        };
        let value = args.next().ok_or(format!("{name} has no value"))?;
        if values[slot]
            .replace(std::path::absolute(&value).map_err(|e| format!("{name}: {e}"))?)
            .is_some()
        {
            return Err(format!("{name} is given twice"));
        }
    }
    let [server_program, reference, js, scratch, report] = values;
    let need =
        |value: Option<PathBuf>, slot: usize| value.ok_or(format!("{} is missing", FLAGS[slot]));
    Ok(Args {
        server_program: need(server_program, 0)?,
        reference: need(reference, 1)?,
        js: need(js, 2)?,
        scratch: need(scratch, 3)?,
        report: need(report, 4)?,
    })
}

/// Runs every case with the program at `program` against a server of its own started in `dir`.
#[cfg(target_os = "linux")]
fn run_program(
    args: &Args,
    program: &std::path::Path,
    dir: &std::path::Path,
    cases: &[cases::Case],
) -> Result<Vec<cases::Outcome>, String> {
    if dir.exists() {
        std::fs::remove_dir_all(dir).map_err(|e| format!("cannot clear {}: {e}", dir.display()))?;
    }
    std::fs::create_dir_all(dir).map_err(|e| format!("cannot make {}: {e}", dir.display()))?;
    let rig = rig::start(&args.server_program, dir)?;
    let mut outcomes = Vec::new();
    for case in cases {
        outcomes.push(cases::run(program, case, &rig)?);
        if case.settles {
            cases::settle(&args.reference, &rig)?;
        }
    }
    Ok(outcomes)
}

/// Runs the cases with both programs and judges them; the report is written either way.
#[cfg(target_os = "linux")]
fn execute(args: &Args) -> Result<(), String> {
    let cases = cases::all();
    let reference_dir = args.scratch.join("reference");
    let tested_dir = args.scratch.join("under-test");
    let ran = std::fs::create_dir_all(&args.scratch)
        .map_err(|e| format!("cannot make {}: {e}", args.scratch.display()))
        .and_then(|()| run_program(args, &args.reference, &reference_dir, &cases))
        .and_then(|reference| {
            run_program(args, &args.js, &tested_dir, &cases).map(|tested| (reference, tested))
        });
    let result = match ran {
        Ok((reference, tested)) => {
            let (text, problems) = report::judge(&cases, &reference, &tested);
            report::write(&args.report, &text).and_then(|()| match problems.is_empty() {
                true => Ok(()),
                false => Err(problems.join("\n")),
            })
        }
        Err(why) => {
            // The run stopped before the cases could be compared: the report says why.
            let text = format!("the run failed before the comparison:\n{why}\n");
            report::write(&args.report, &text).and(Err(why))
        }
    };
    // The run directories hold keys and the server's state, of no use once the report is
    // written; a failure to remove them is no verdict on the programs, so it is not reported.
    let _ = std::fs::remove_dir_all(&reference_dir);
    let _ = std::fs::remove_dir_all(&tested_dir);
    result
}

#[cfg(target_os = "linux")]
fn main() -> ExitCode {
    let args = match parse(std::env::args_os().skip(1)) {
        Ok(args) => args,
        Err(why) => {
            eprintln!("js-mojo-release-client-cases: {why}\n{USAGE}");
            return ExitCode::from(2);
        }
    };
    match execute(&args) {
        Ok(()) => ExitCode::SUCCESS,
        Err(why) => {
            eprintln!("js-mojo-release-client-cases: FAIL\n{why}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(not(target_os = "linux"))]
fn main() -> ExitCode {
    eprintln!("js-mojo-release-client-cases: runs on Linux only");
    ExitCode::FAILURE
}
