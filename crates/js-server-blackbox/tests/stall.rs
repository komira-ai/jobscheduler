//! What a failed run says of the host's memory under it, on cgroup files written out here, and
//! the tail of a log. Nothing here reads a real cgroup.

use js_server_blackbox::stall::{Memory, tail};

const PRESSURE: &str = "some avg10=0.00 avg60=0.00 avg300=0.00 total=18328374107
full avg10=0.00 avg60=0.00 avg300=0.00 total=18221170378
";

const EVENTS: &str = "low 0
high 0
max 62367291
oom 19230
oom_kill 46
oom_group_kill 9
sock_throttled 1753
";

fn memory(some_micros: u64, full_micros: u64, max_events: u64, oom_kills: u64) -> Memory {
    Memory {
        some_micros,
        full_micros,
        max_events,
        oom_kills,
    }
}

/// A host's `memory.pressure` and `memory.events`, as the kernel writes them, read as the
/// stalled times and the limit's events, each by its own line.
#[test]
fn a_cgroups_pressure_and_events_are_read_by_their_lines() {
    assert_eq!(
        Memory::parse(PRESSURE, EVENTS),
        Some(memory(18_328_374_107, 18_221_170_378, 62_367_291, 46))
    );
}

/// A file that lacks a line the reading needs, or has a count that is not a number, gives no
/// reading, and a near-name (`oom_group_kill`, `oom`) is not taken for the one asked.
#[test]
fn a_file_missing_a_line_or_a_number_gives_no_reading() {
    let only_some = "some avg10=0.00 avg60=0.00 avg300=0.00 total=5\n";
    let no_total = "some avg10=0.00 total=5\nfull avg10=0.00\n";
    let not_a_number = "some total=5\nfull total=five\n";
    let full = "some total=5\nfull total=7\n";
    for pressure in ["", only_some, no_total, not_a_number] {
        assert_eq!(Memory::parse(pressure, EVENTS), None, "{pressure:?}");
    }
    let no_kill = "max 3\noom 2\noom_group_kill 1\n";
    let no_count = "max\noom_kill 1\n";
    let bad_count = "max -1\noom_kill 1\n";
    for events in ["", no_kill, no_count, bad_count] {
        assert_eq!(Memory::parse(full, events), None, "{events:?}");
    }
    assert_eq!(
        Memory::parse(full, "oom_kill 1\nmax 3\n"),
        Some(memory(5, 7, 3, 1))
    );
}

/// What changed during a run is said in whole milliseconds and counts, in one line.
#[test]
fn a_run_is_described_by_what_changed_since_its_start() {
    let start = memory(1_000_000, 500_000, 10, 0);
    let now = memory(12_500_999, 10_900_000, 4_010, 2);
    assert_eq!(
        now.since(&start),
        "while the scenario ran, the driver's cgroup (the server and its Postgres) waited for memory for 11500 ms, all of it at once for 10400 ms; it met its memory.max 4000 times and had 2 processes killed out of memory"
    );
}

/// A count lower than at the start (a reading of another cgroup) is no change, never a wrap.
#[test]
fn a_count_that_went_down_is_no_change() {
    let start = memory(9, 9, 9, 9);
    assert_eq!(
        memory(0, 0, 0, 0).since(&start),
        "while the scenario ran, the driver's cgroup (the server and its Postgres) waited for memory for 0 ms, all of it at once for 0 ms; it met its memory.max 0 times and had 0 processes killed out of memory"
    );
}

/// The tail is the last lines in their order: all of a shorter text, none of an empty one.
#[test]
fn a_tail_is_the_last_lines_in_order() {
    assert_eq!(tail("a\nb\nc\n", 2), "b\nc");
    assert_eq!(tail("a\nb", 5), "a\nb");
    assert_eq!(tail("", 3), "");
    assert_eq!(tail("a\nb", 0), "");
}
