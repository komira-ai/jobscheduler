//! The running program's version and start: the start time the hello carries, and the one line
//! a start prints.

use std::sync::Arc;

use js_agent::Machine;
use serde_json::Value;

use crate::jobs::fake::FakeMachine;
use crate::support::{
    CountingSleeper, Lowest, Script, ScriptConnector, code, flags, linux_host, run_on, welcome,
};

/// The line a start of this program prints in this process when no handover led to it.
pub fn fresh_start_line() -> String {
    format!(
        "js-agent: starting {} pid {} (fresh)",
        env!("CARGO_PKG_VERSION"),
        std::process::id()
    )
}

/// Runs an agent whose machine clock gives the Unix time `unix_ms` (none for a clock with
/// none), until its first wait, and returns the hello it sent and what it printed.
fn first_hello(unix_ms: Option<u64>) -> (Value, String) {
    let machine = FakeMachine::new();
    machine.clock.set_unix_ms(unix_ms);
    let machine: Arc<dyn Machine> = Arc::new(machine);
    let (script, sent) = Script::new(vec![welcome(1)]);
    let mut sleeper = CountingSleeper::stopping_at(1);
    let ran = run_on(
        &flags(&[]),
        &linux_host(),
        &ScriptConnector::of(script),
        &mut sleeper,
        &mut Lowest,
        (machine, None),
    );
    assert_eq!(ran.status(), code(0), "{}", ran.err);
    let hello = sent.borrow()[0].1.clone();
    (hello, ran.err)
}

/// Asserts that the hello the agent sends carries `agent_start_secs`: the Unix time of its
/// machine's clock at the start in whole seconds (milliseconds cut, not rounded), and no key
/// when the clock has no Unix time. Catches a start sent in milliseconds, a start that is lost
/// between the clock and the hello, and a missing time sent as 0.
#[test]
fn the_hello_carries_the_start_time_the_machine_clock_gave() {
    let (hello, _) = first_hello(Some(1_800_000_123_999));
    assert_eq!(
        hello["agent_start_secs"],
        serde_json::json!(1_800_000_123_u64)
    );
    let (hello, _) = first_hello(None);
    assert!(hello.get("agent_start_secs").is_none(), "{hello}");
}

/// Asserts that a start prints exactly one line that names the program's version and process id,
/// `(fresh)` for an agent that no handover led to. Catches a start that says nothing, one that
/// prints the line twice, and a line that does not follow the form operators read it by.
#[test]
fn a_start_prints_one_line_with_its_version_and_process_id() {
    let (_, err) = first_hello(None);
    let lines: Vec<&str> = err
        .lines()
        .filter(|line| line.starts_with("js-agent: starting "))
        .collect();
    let expected = fresh_start_line();
    assert_eq!(lines, [expected.as_str()]);
}
