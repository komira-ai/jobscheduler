use serde_json::{Value, json};

use super::*;
use crate::predicted::parse;

/// The header of the table of runs not learned, with the counts line before it.
fn head(runs: usize, records: usize, repeats: usize) -> String {
    format!(
        "# Memory spans\n\n{runs} runs from {records} records ({repeats} repeats left out).\n\n\
         ## Runs not learned\n\n| class | runs | learnable | ended by host memory | end not \
         recorded | not a success | partial series | no series |\n|---|--:|--:|--:|--:|--:|--:|\
         --:|\n"
    )
}

/// The header of the table of slots.
const SLOTS_HEAD: &str = "\n## Span maximum less span mean (MiB)\n\n| class | slot | from s | to \
    s | runs | mean | largest |\n|---|--:|--:|--:|--:|--:|--:|\n";

/// A memory series of `points` at `granularity` seconds a point over `seconds` seconds.
fn memory(granularity: u64, points: &[u64], seconds: u64) -> Value {
    json!({
        "granularitySecs": granularity,
        "points": points,
        "runUsec": (seconds * 1_000_000).to_string(),
    })
}

/// The record of a job of class `class` that succeeded, with the memory series `series`.
fn run(job: &str, class: &str, series: &Value) -> Value {
    json!({
        "jobId": job,
        "hostId": "h",
        "className": class,
        "endState": "JOB_STATE_SUCCEEDED",
        "memorySeries": series,
    })
}

/// `record` with `key` set to `value`.
fn with(mut record: Value, key: &str, value: Value) -> Value {
    record[key] = value;
    record
}

/// The report of `records`, one per line.
fn said(records: &[Value], hide_classes: bool) -> String {
    let text: String = records.iter().map(|record| format!("{record}\n")).collect();
    report(&parse(&text).unwrap(), hide_classes)
}

/// The row of a slot of `class` the runs of which are `runs`.
fn row(class: &str, slot: usize, (from, to): (u64, &str), cells: (u64, u64, u64)) -> String {
    let (runs, mean, largest) = cells;
    format!("| {class} | {slot} | {from} | {to} | {runs} | {mean} | {largest} |\n")
}

/// A run of 3 s and a run of 200 s of one class give, per 2 s slot and per 32 s span the runs
/// reached, the runs, the mean over them of the largest second less the mean of the slot's
/// seconds, and the largest: whole MiB rounded down, 0 where the largest equals the mean, and a
/// slot a run reached only in part counts the seconds it had.
///
/// Asserts the whole report by equality. Catches a slot judged over seconds it does not hold,
/// a difference rounded up, a slot listed that no run reached, or a mean over the wrong runs.
#[test]
fn a_short_and_a_long_run_give_the_span_maximum_less_the_mean_per_slot_and_span() {
    // 3 s: seconds 0 and 1 (10, 30) are slot 0, second 2 (20) is slot 1.
    let short = run("short", "build", &memory(1, &[10, 30, 20], 3));
    // 200 s at 2 s a point: 5 MiB all through but at point 80 (seconds 160 and 161), which is
    // 21 and in the span from 160 s, and the last point (seconds 198 and 199), which is 12 and
    // in the span from 192 s, which holds the 8 seconds the run had.
    let mut points = vec![5; 100];
    points[80] = 21;
    points[99] = 12;
    let long = run("long", "build", &memory(2, &points, 200));
    let mut expected = head(2, 2, 0);
    expected.push_str("| build | 2 | 2 | 0 | 0 | 0 | 0 | 0 |\n");
    expected.push_str(SLOTS_HEAD);
    // Slot 0: the short run 30 - 20 = 10, the long run 0.
    expected.push_str(&row("build", 0, (0, "2"), (2, 5, 10)));
    // Slot 1: the short run's one second, 20, and the long run's two of 5: both 0.
    expected.push_str(&row("build", 1, (2, "4"), (2, 0, 0)));
    for slot in 2..64 {
        let from = 2 * slot as u64;
        let to = (from + 2).to_string();
        expected.push_str(&row("build", slot, (from, &to), (1, 0, 0)));
    }
    // The span from 128 s: all 5, so the largest is the mean.
    expected.push_str(&row("build", 64, (128, "160"), (1, 0, 0)));
    // The span from 160 s: 2 s of 21 and 30 s of 5 have the mean 192 / 32 = 6, so 15.
    expected.push_str(&row("build", 65, (160, "192"), (1, 15, 15)));
    // The span from 192 s: 6 s of 5 and 2 s of 12 are 54 over 8 s, 6.75, so 12 - 6.75 = 5.25
    // is 5.
    expected.push_str(&row("build", 66, (192, "224"), (1, 5, 5)));
    assert_eq!(said(&[short, long], false), expected);
}

/// A run that reaches the last span, which has no end, is listed with `-` for where it ends,
/// and the span's seconds are all those from its start.
///
/// Asserts the last line of the report. Catches an open-ended span cut at the 32 s of the
/// others or given an end it does not have.
#[test]
fn the_last_span_has_no_end_and_holds_every_second_from_its_start() {
    // 2000 s at 16 s a point: 10 MiB but for the point from 1888 s, which is 60.
    let mut points = vec![10; 125];
    points[118] = 60;
    let big = run("big", "big", &memory(16, &points, 2000));
    let output = said(&[big], false);
    // 112 seconds from 1888 s: 16 of 60 and 96 of 10 are 1920 over 112, and 60 less that, exactly
    // 60 - 17.14 = 42.86, is 42.
    assert_eq!(
        output.lines().last(),
        Some("| big | 119 | 1888 | - | 1 | 42 | 42 |")
    );
}

/// The classes are in name order and `--hide-classes` calls them `class 1`, `class 2` in that
/// order, in both tables.
///
/// Asserts both reports by equality. Catches classes in record order, hidden names that leak, or
/// a hidden number that does not follow the name order.
#[test]
fn classes_are_ordered_by_name_and_hidden_ones_are_numbered_in_that_order() {
    let zeta = run("z", "zeta", &memory(1, &[4, 8], 2));
    let alpha = run("a", "al|pha", &memory(1, &[1, 1], 2));
    let records = [zeta, alpha];
    let table = |first: &str, second: &str| {
        format!(
            "{}| {first} | 1 | 1 | 0 | 0 | 0 | 0 | 0 |\n| {second} | 1 | 1 | 0 | 0 | 0 | 0 | 0 \
             |\n{SLOTS_HEAD}{}{}",
            head(2, 2, 0),
            row(first, 0, (0, "2"), (1, 0, 0)),
            row(second, 0, (0, "2"), (1, 2, 2)),
        )
    };
    assert_eq!(said(&records, false), table("al\\|pha", "zeta"));
    assert_eq!(said(&records, true), table("class 1", "class 2"));
}

/// Each run is counted under the first reason its record shows against learning its memory, and
/// a run with no usable series gives no slot row; a record repeated counts once.
///
/// Asserts the whole report by equality. Catches a reason missing, counted twice or counted
/// under a later one, a run with no series in the slot rows, or a repeat counted as a run.
#[test]
fn runs_not_learned_are_counted_under_the_first_reason_the_records_show() {
    let series = memory(1, &[1, 1], 2);
    let learnable = run("ok", "c", &series);
    let by_host = with(
        with(
            run("host", "c", &series),
            "endState",
            json!("JOB_STATE_FAILED"),
        ),
        "endedReason",
        json!("RESULT_REASON_HOST_MEMORY"),
    );
    let unrecorded = with(run("none", "c", &series), "endState", json!(""));
    let unspecified = with(
        run("unspecified", "c", &series),
        "endState",
        json!("JOB_STATE_UNSPECIFIED"),
    );
    let failed = with(
        run("failed", "c", &series),
        "endState",
        json!("JOB_STATE_FAILED"),
    );
    // A partial series is a reason of its own, and gives no row.
    let partial = run(
        "partial",
        "c",
        &with(memory(1, &[1, 1], 2), "partial", json!(true)),
    );
    let missing = with(run("missing", "c", &series), "memorySeries", Value::Null);
    let malformed = run("malformed", "c", &memory(3, &[1, 1], 6));
    let records = [
        learnable.clone(),
        by_host,
        unrecorded,
        unspecified,
        failed,
        partial,
        missing,
        malformed,
        learnable,
    ];
    let expected = format!(
        "{}| c | 8 | 1 | 1 | 2 | 1 | 1 | 2 |\n{SLOTS_HEAD}{}",
        head(8, 9, 1),
        row("c", 0, (0, "2"), (5, 0, 0)),
    );
    assert_eq!(said(&records, false), expected);
}

/// Records of no run give both tables with no row.
///
/// Asserts the whole report by equality. Catches a report that fails or prints a row for
/// nothing.
#[test]
fn no_records_give_two_empty_tables() {
    let expected = format!("{}{SLOTS_HEAD}", head(0, 0, 0));
    assert_eq!(said(&[], false), expected);
}
