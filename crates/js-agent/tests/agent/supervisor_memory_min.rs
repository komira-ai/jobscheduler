//! `--supervisor-memory-min`: the bytes the kernel keeps for the agent's own leaf cgroup. It
//! takes a number of bytes, is checked against the host's memory before the agent registers,
//! and is refused by name on an agent that runs no job and on one that runs the container
//! engine. Where it is written is `jobs::crun_supervisor_memory`'s. (Linux only: only the crun
//! runtime sets the agent's cgroups up.)

use clap::Parser;
use js_agent::Cli;

use crate::support::{CountingSleeper, Lowest, Script, ScriptConnector, code, flags, linux_host};
use crate::support::{run_defaulted, welcome};

/// The bytes of memory of [`linux_host`] (`MemTotal` of its `/proc/meminfo`).
const HOST: u64 = 33_554_432 * 1024;

/// The agent's flags with `extra` after the required ones, parsed.
fn parse(extra: &[&str]) -> Result<Cli, clap::Error> {
    let mut args = vec!["js-agent", "--server", "http://127.0.0.1:1", "--pool", "p"];
    args.extend(extra);
    Cli::try_parse_from(args)
}

/// Runs the agent on the fake Linux host with `extra`; returns its standard error, after
/// asserting that it exited 2 and sent nothing.
fn refused(extra: &[&str]) -> String {
    let (script, sent) = Script::new(vec![welcome(1)]);
    let mut sleeper = CountingSleeper::stopping_at(1);
    let ran = run_defaulted(
        &flags(extra),
        &linux_host(),
        &ScriptConnector::of(script),
        &mut sleeper,
        &mut Lowest,
    );
    assert_eq!(ran.status(), code(2), "{}", ran.err);
    assert!(sent.borrow().is_empty(), "{extra:?}: something was sent");
    ran.err
}

/// Proves the flag is absent by default and takes a whole number of bytes, from 0 up, and
/// nothing else. Catches a reserve that is on by default and one parsed from a unit or a sign.
#[test]
fn the_flag_takes_a_number_of_bytes_and_is_absent_by_default() {
    let of = |extra: &[&str]| parse(extra).map(|cli| cli.os.supervisor_memory_min);
    assert_eq!(of(&[]).expect("parses"), None);
    assert_eq!(
        of(&["--supervisor-memory-min", "0"]).expect("parses"),
        Some(0)
    );
    assert_eq!(
        of(&["--supervisor-memory-min=1073741824"]).expect("parses"),
        Some(1 << 30)
    );
    for wrong in ["-1", "1g", "1.5", ""] {
        assert!(
            of(&["--supervisor-memory-min", wrong]).is_err(),
            "{wrong:?}"
        );
    }
    assert!(of(&["--supervisor-memory-min"]).is_err());
}

/// Proves a value above the host's memory, by one byte, ends the agent with status 2 before
/// it sends anything, naming the flag, the value and the host's memory; and that the host's
/// whole memory is not refused by this flag (the start then goes on to the crun check, which
/// the fake host fails). Catches a reserve the kernel could never give that reaches the
/// cgroup, and an off-by-one that refuses the whole memory.
#[test]
fn a_value_above_the_hosts_memory_is_refused_before_the_agent_registers() {
    let above = (HOST + 1).to_string();
    let err = refused(&["--job-user", "jsjob", "--supervisor-memory-min", &above]);
    let why = format!(
        "js-agent: --supervisor-memory-min: {above} is above the host's {HOST} bytes of memory \
         (MemTotal of /proc/meminfo)"
    );
    assert!(err.lines().any(|line| line == why), "{err}");
    let whole = HOST.to_string();
    let err = refused(&["--job-user", "jsjob", "--supervisor-memory-min", &whole]);
    assert!(!err.contains("--supervisor-memory-min"), "{err}");
}

/// Proves an agent that runs no job, and one that runs the container engine, refuse the flag
/// by name before they send anything: neither sets up the crun runtime's cgroups. Catches a
/// flag accepted and ignored.
#[test]
fn an_agent_without_the_crun_runtime_refuses_the_flag() {
    let err = refused(&["--no-jobs", "--supervisor-memory-min", "1"]);
    let why = "js-agent: --supervisor-memory-min: not with --no-jobs (an agent that runs no job)";
    assert!(err.lines().any(|line| line == why), "{err}");
    let engine = [
        "--allow-container-engine",
        "--container-bin",
        "/usr/bin/docker",
        "--supervisor-memory-min",
        "1",
    ];
    let err = refused(&engine);
    let why = "js-agent: --supervisor-memory-min: not with --allow-container-engine (a flag of \
               the crun runtime)";
    assert!(err.lines().any(|line| line == why), "{err}");
}
