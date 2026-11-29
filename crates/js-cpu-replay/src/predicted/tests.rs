use js_types::{CpuBasis, CurveChecks, CurveMode, MemoryBasis, Prediction};
use serde_json::{Value, json};

use super::judge::{job_cpu, job_memory};
use super::*;

/// The header of the table of hosts.
const HOSTS_HEAD: &str = "\n## Per host\n\n| host | placements | CPU slots judged | CPU slots short | \
    CPU short core-s | worst CPU short (cores) | memory slots judged | memory slots short | worst \
    memory short (MiB) |\n|---|--:|--:|--:|--:|--:|--:|--:|--:|\n";

/// The header of the table of classes.
const CLASSES_HEAD: &str = "\n## Per class\n\n| class | runs | by curve | curve | gated | no profile | \
    named | mean used (cores) | mean predicted (cores) | CPU short core-s | CPU spare core-s | peak \
    memory used (MiB) | predicted memory at the peak (MiB) | runs over memory |\n\
    |---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|\n";

/// The header of the table of jobs' CPU misses.
const JOB_CPU_HEAD: &str = "\n### Job CPU, by core-s used above the prediction\n\n| job | attempt | \
    class | host | short core-s | worst slot | used there (cores) | predicted there (cores) |\n\
    |---|--:|---|---|--:|--:|--:|--:|\n";

/// The header of the table of jobs' memory misses.
const JOB_MEMORY_HEAD: &str = "\n### Job memory, by MiB used above the prediction\n\n| job | \
    attempt | class | host | short (MiB) | peak used (MiB) | predicted at the peak (MiB) |\n\
    |---|--:|---|---|--:|--:|--:|\n";

/// The header of the table of hosts' CPU misses.
const HOST_CPU_HEAD: &str = "\n### Host CPU, by the worst slot's use above the projection\n\n| job \
    | attempt | host | at ms | slot | projected (cores) | used (cores) | short (cores) |\n\
    |---|--:|---|--:|--:|--:|--:|--:|\n";

/// The header of the table of hosts' memory misses.
const HOST_MEMORY_HEAD: &str = "\n### Host memory, by the worst slot's use above the \
    projection\n\n| job | attempt | host | at ms | slot | projected (MiB) | used (MiB) | short (MiB) \
    |\n|---|--:|---|--:|--:|--:|--:|--:|\n";

/// The text under the heading of the kind-curves section.
const KINDS_TEXT: &str = "A class-curve placement has the curve basis and no kind curve. A \
    kind-curve placement has a kind curve: the curve of the job's kind, present when its class \
    has no passing curve; it booked the job when its host booked it by curve (booked) and booked \
    nothing otherwise (shadow: it would have booked, or was only judged by). A run overran a curve when its peak CPU is \
    more than 25% above the curve's peak over the slots its seconds reach. Short core-s is the \
    CPU used above the curve, summed over the seconds of the runs with a CPU series.\n";

/// The header of the table of kind curves.
const KINDS_HEAD: &str = "\n| group | placements | share of placements | runs with usage | overran | \
    overran % | short core-s |\n|---|--:|--:|--:|--:|--:|--:|\n";

/// The header of the table of the classes with a kind curve.
const KINDS_CLASS_HEAD: &str = "\n### Per class with a kind curve\n\n| class | kind curve | \
    placements | share of placements | runs with usage | overran | overran % | short core-s |\n\
    |---|---|--:|--:|--:|--:|--:|--:|\n";

/// The row of a group of the kind-curves table with the cells `cells`.
fn group(name: &str, cells: &str) -> String {
    format!("| {name} | {cells} |\n")
}

/// The kind-curves section with the cells of its three groups and the rows of its classes.
fn kinds(class: &str, booked: &str, shadow: &str, per_class: &str) -> String {
    format!(
        "\n## Kind curves\n\n{KINDS_TEXT}{KINDS_HEAD}{}{}{}{KINDS_CLASS_HEAD}{per_class}",
        group("class curves", class),
        group("kind curves booked", booked),
        group("kind curves in shadow", shadow),
    )
}

/// The cells of a group with no placement, in a report of `total` placements.
fn no_kinds(total: u64) -> String {
    let share = if total == 0 { "-" } else { "0.0%" };
    format!("0 | {share} | 0 | 0 | - | 0.00")
}

/// The kind-curves section of `report`, from its heading to the next.
fn section(report: &str) -> &str {
    let from = report.find("\n## Kind curves").unwrap();
    let to = report.find("\n## Largest misses").unwrap();
    &report[from..to]
}

/// The note under the counts.
const NOTE: &str = "Used by jobs counts only the jobs in the input with a series, so it is a lower \
    bound of a host's use and leaves out what no job owns, which the projection's residual \
    includes.\n";

/// Everything the report prints after the counts, for a report with no rows at all.
fn bare() -> String {
    format!(
        "{NOTE}{HOSTS_HEAD}{CLASSES_HEAD}{}\n## Largest misses\n{JOB_CPU_HEAD}{JOB_MEMORY_HEAD}\
         {HOST_CPU_HEAD}{HOST_MEMORY_HEAD}",
        kinds(&no_kinds(0), &no_kinds(0), &no_kinds(0), "")
    )
}

/// The 65 values of a slot list: `base` everywhere but at the slots in `set`.
fn slot_values(base: u64, set: &[(usize, u64)]) -> Vec<u64> {
    let mut values = vec![base; 65];
    for (slot, value) in set {
        values[*slot] = *value;
    }
    values
}

/// A series of `points` at `granularity` seconds a point over `run_usec` microseconds.
fn series(granularity: u64, points: &[u64], run_usec: u64) -> Value {
    json!({
        "granularitySecs": granularity,
        "points": points,
        "runUsec": run_usec.to_string(),
    })
}

/// A CPU prediction booked by the curve `curve`, or by `flat` alone.
fn cpu_curve(flat: u64, curve: &[u64]) -> Value {
    json!({
        "flatMillis": flat.to_string(),
        "basis": "PREDICTION_BASIS_CURVE",
        "curveMillis": curve,
        "judgedByCurve": true,
    })
}

/// A CPU prediction of the flat number `flat`, from no profile.
fn cpu_flat(flat: u64) -> Value {
    json!({ "flatMillis": flat.to_string(), "basis": "PREDICTION_BASIS_NO_PROFILE" })
}

/// A memory prediction of the flat number `flat`, from no profile.
fn memory_flat(flat: u64) -> Value {
    json!({ "flatMib": flat.to_string(), "basis": "PREDICTION_BASIS_NO_PROFILE" })
}

/// A prediction made at 10 s.
fn prediction(cpu: Value, memory: Value) -> Value {
    json!({
        "atMs": "10000",
        "mode": "PREDICTION_MODE_ON",
        "cpu": cpu,
        "memory": memory,
    })
}

/// A host projection of `charged`, a residual and a limit.
fn projection(charged: Vec<u64>, residual: u64) -> Value {
    json!({ "charged": charged, "residual": residual.to_string(), "limit": "100000" })
}

/// A usage record of `job` on `host` with the fields of `extra`.
fn record(job: &str, host: &str, extra: &Value) -> Value {
    let mut record = json!({ "jobId": job, "hostId": host });
    if let (Some(into), Some(from)) = (record.as_object_mut(), extra.as_object()) {
        into.extend(from.clone());
    }
    record
}

/// A job of class `class` that used `points` sixteenths of a core each second against a flat
/// prediction of `flat` millicores.
fn flat_job(job: &str, class: &str, points: &[u64], flat: u64) -> Value {
    record(
        job,
        "h",
        &json!({
            "className": class,
            "cpuSeries": series(1, points, points.len() as u64 * 1_000_000),
            "prediction": prediction(cpu_flat(flat), memory_flat(0)),
        }),
    )
}

/// The lines of `records`, one record each.
fn lines(records: &[Value]) -> String {
    records.iter().map(|record| format!("{record}\n")).collect()
}

/// The report of `records` as `report` prints it with the default top and the classes named.
fn said(records: &[Value]) -> String {
    report(&parse(&lines(records)).unwrap(), 20, false)
}

/// The prediction of the one record `value`.
fn read_prediction(value: &Value) -> Prediction {
    let input = parse(&lines(&[record("p", "h", &json!({ "prediction": value }))])).unwrap();
    input.runs[0].prediction.clone().unwrap()
}

/// A prediction whose every part reads.
fn whole() -> Value {
    let mut whole = prediction(
        cpu_curve(1000, &slot_values(0, &[])),
        json!({
            "flatMib": "10",
            "basis": "PREDICTION_BASIS_CURVE",
            "curveMib": slot_values(0, &[]),
        }),
    );
    whole["hostCpu"] = projection(slot_values(0, &[]), 0);
    whole["hostMemory"] = projection(slot_values(0, &[]), 0);
    whole
}

/// A job whose CPU exceeds its curve in one slot has that slot as its worst and the exact
/// core-seconds above and below the curve, and its memory the MiB above its curve, in the
/// whole report.
#[test]
fn a_curve_job_over_its_curve_in_one_slot_names_that_slot_and_the_exact_misses() {
    let job = record(
        "j1",
        "h1",
        &json!({
            "className": "build",
            "startedAtMs": "5000",
            "cpuSeries": series(2, &[32, 32, 64], 6_000_000),
            "memorySeries": series(1, &[100, 300, 200], 3_000_000),
            "prediction": prediction(
                cpu_curve(2500, &slot_values(3000, &[])),
                json!({
                    "flatMib": "250",
                    "basis": "PREDICTION_BASIS_CURVE",
                    "curveMib": slot_values(250, &[]),
                }),
            ),
        }),
    );
    let expected = format!(
        "1 records (0 repeating a job's attempt, left out), 1 with a prediction (0 unreadable), \
         1 with a usable CPU series, 1 with a usable memory series\n\
         {NOTE}{HOSTS_HEAD}| h1 | 1 | 0 | 0 (-) | 0.00 | 0.00 | 0 | 0 (-) | 0 |\n\
         {CLASSES_HEAD}| build | 1 | 1 | 1 | 0 | 0 | 0 | 2.67 | 3.00 | 2.00 | 4.00 | 300 | 250 | 1 |\n\
         {}\n## Largest misses\n\
         {JOB_CPU_HEAD}| j1 | 1 | build | h1 | 2.00 | 2 | 4.00 | 3.00 |\n\
         {JOB_MEMORY_HEAD}| j1 | 1 | build | h1 | 50 | 300 | 250 |\n\
         {HOST_CPU_HEAD}{HOST_MEMORY_HEAD}",
        kinds(
            "1 | 100.0% | 1 | 1 | 100.0% | 2.00",
            &no_kinds(1),
            &no_kinds(1),
            ""
        )
    );
    assert_eq!(said(&[job]), expected);
}

/// An input with no lines prints the counts as zeros and every table without a row.
#[test]
fn an_empty_input_prints_zero_counts_and_empty_tables() {
    let expected = format!(
        "0 records (0 repeating a job's attempt, left out), 0 with a prediction (0 unreadable), \
         0 with a usable CPU series, 0 with a usable memory series\n{}",
        bare()
    );
    assert_eq!(report(&parse("").unwrap(), 20, false), expected);
    assert_eq!(report(&parse("\n  \n\n").unwrap(), 20, true), expected);
}

/// A record with no prediction and no series is counted in the records and nowhere else.
#[test]
fn a_record_without_a_prediction_is_counted_only_in_the_records() {
    let expected = format!(
        "1 records (0 repeating a job's attempt, left out), 0 with a prediction (0 unreadable), \
         0 with a usable CPU series, 0 with a usable memory series\n{}",
        bare()
    );
    assert_eq!(said(&[record("n", "h", &json!({}))]), expected);
}

/// A job placed by its flat number (its class failed a check) is judged against that number at
/// every slot, and a tie between slots names the first.
#[test]
fn a_flat_job_is_judged_against_its_flat_number() {
    let mut job = flat_job("g1", "c", &[24, 24, 24, 24], 1000);
    job["prediction"]["cpu"] = json!({
        "flatMillis": "1000",
        "basis": "PREDICTION_BASIS_GATED",
        "failedChecks": ["scored"],
    });
    let report = said(&[job]);
    assert!(
        report.contains("| g1 | 1 | c | h | 2.00 | 0 | 1.50 | 1.00 |\n"),
        "{report}"
    );
    assert!(
        report.contains("| c | 1 | 0 | 0 | 1 | 0 | 0 | 1.50 | 1.00 | 2.00 | 0.00 | - | - | 0 |\n"),
        "{report}"
    );
}

/// A job whose memory goes above its flat number is short by the most any second was above it,
/// with its peak and what was predicted at the peak.
#[test]
fn a_jobs_memory_above_its_prediction_is_short_by_the_most() {
    let job = record(
        "m1",
        "h",
        &json!({
            "className": "c",
            "memorySeries": series(1, &[10, 50, 20], 3_000_000),
            "prediction": prediction(cpu_flat(1000), memory_flat(30)),
        }),
    );
    let report = said(&[job]);
    assert!(report.contains(&format!(
        "{JOB_MEMORY_HEAD}| m1 | 1 | c | h | 20 | 50 | 30 |\n"
    )));
    assert!(report.contains("| c | 1 | 0 | 0 | 0 | 1 | 0 | - | - | 0.00 | 0.00 | 50 | 30 | 1 |\n"));
}

/// Two overlapping jobs on a host are summed against the placed job's projection: the slots
/// short are counted, the worst is the largest and the first of equals, and a job of another
/// host is not counted. CPU and memory are judged alike.
#[test]
fn a_hosts_jobs_are_summed_against_the_projection_of_a_placement() {
    let mut placed = record(
        "X",
        "h1",
        &json!({
            "startedAtMs": "10000",
            "cpuSeries": series(1, &[16; 8], 8_000_000),
            "memorySeries": series(1, &[100; 8], 8_000_000),
            "prediction": prediction(cpu_flat(1000), memory_flat(100)),
        }),
    );
    placed["prediction"]["hostCpu"] = projection(slot_values(0, &[(1, 1000)]), 500);
    placed["prediction"]["hostMemory"] = projection(slot_values(0, &[(1, 100)]), 50);
    let other = record(
        "Y",
        "h1",
        &json!({
            "startedAtMs": 12000,
            "cpuSeries": series(1, &[32; 6], 6_000_000),
            "memorySeries": series(1, &[200; 6], 6_000_000),
        }),
    );
    let elsewhere = record(
        "Z",
        "h2",
        &json!({
            "startedAtMs": "12000",
            "cpuSeries": series(1, &[1600; 6], 6_000_000),
            "memorySeries": series(1, &[9999; 6], 6_000_000),
        }),
    );
    let report = said(&[placed, other, elsewhere]);
    assert!(
        report.contains(&format!(
            "{HOSTS_HEAD}| h1 | 1 | 64 | 3 (4.6%) | 7.00 | 1.50 | 64 | 3 (4.6%) | 150 |\n"
        )),
        "{report}"
    );
    assert!(
        report.contains(&format!(
            "{HOST_CPU_HEAD}| X | 1 | h1 | 10000 | 2 | 1.50 | 3.00 | 1.50 |\n"
        )),
        "{report}"
    );
    assert!(
        report.contains(&format!(
            "{HOST_MEMORY_HEAD}| X | 1 | h1 | 10000 | 2 | 150 | 300 | 150 |\n"
        )),
        "{report}"
    );
}

/// A placement with no start time, or with no projection, is not judged; one whose host has
/// no job with a series is judged and short of nothing.
#[test]
fn placements_without_a_start_or_a_projection_are_not_judged() {
    let mut unstarted = flat_job("a", "c", &[16], 1000);
    unstarted["prediction"]["hostCpu"] = projection(slot_values(0, &[]), 0);
    unstarted["prediction"]["hostMemory"] = projection(slot_values(0, &[]), 0);
    let bare_job = record(
        "b",
        "h2",
        &json!({
            "prediction": prediction(
                json!({ "flatMillis": "1000", "basis": "PREDICTION_BASIS_NAMED" }),
                memory_flat(1),
            ),
        }),
    );
    let mut alone = record(
        "c",
        "h3",
        &json!({
            "startedAtMs": "1",
            "prediction": prediction(cpu_flat(1000), memory_flat(1)),
        }),
    );
    alone["prediction"]["hostCpu"] = projection(slot_values(0, &[]), 0);
    alone["prediction"]["hostMemory"] = projection(slot_values(0, &[]), 0);
    let report = said(&[unstarted, bare_job, alone]);
    assert!(
        report.contains("| h | 1 | 0 | 0 (-) | 0.00 | 0.00 | 0 | 0 (-) | 0 |\n"),
        "{report}"
    );
    assert!(
        report.contains("| h2 | 1 | 0 | 0 (-) | 0.00 | 0.00 | 0 | 0 (-) | 0 |\n"),
        "{report}"
    );
    assert!(
        report.contains("| h3 | 1 | 64 | 0 (0.0%) | 0.00 | 0.00 | 64 | 0 (0.0%) | 0 |\n"),
        "{report}"
    );
}

/// A line holding a page of records and a line holding one record are both read, in file
/// order.
#[test]
fn a_page_line_and_a_record_line_are_both_read() {
    let page = json!({
        "records": [record("a", "h", &json!({})), record("b", "h", &json!({}))],
        "nextPageToken": "t",
    });
    let text = format!("{page}\n\n{}\n", record("c", "h", &json!({})));
    let input = parse(&text).unwrap();
    let jobs: Vec<&str> = input.runs.iter().map(|run| run.job.as_str()).collect();
    assert_eq!(jobs, ["a", "b", "c"]);
    assert_eq!((input.records, input.duplicates), (3, 0));
}

/// A job and attempt seen twice counts once, the first kept, an absent attempt is the first, and
/// another attempt is another record; the repeats are counted.
#[test]
fn a_repeated_job_attempt_counts_once_and_the_repeats_are_counted() {
    let first = record("j", "h", &json!({ "className": "first" }));
    let again = record("j", "h", &json!({ "className": "again", "attempt": 1 }));
    let later = record("j", "h", &json!({ "attempt": "2" }));
    let input = parse(&lines(&[first, again, later])).unwrap();
    assert_eq!((input.records, input.duplicates), (3, 1));
    assert_eq!(input.runs.len(), 2);
    assert_eq!(input.runs[0].class, "first");
    assert_eq!(input.runs[1].attempt, 2);
    let report = report(&input, 20, false);
    assert!(report.starts_with("3 records (1 repeating a job's attempt, left out), 0 with"));
}

/// A series that is partial, whose granularity is not a power of two, that has more than 128
/// points, that covers no second or that is missing is not used, and one that is well formed
/// is cut at the run's seconds rounded up and at its points.
#[test]
fn only_a_whole_well_formed_series_is_used() {
    let cpu_of = |series: Value| {
        let input = parse(&lines(&[record("s", "h", &json!({ "cpuSeries": series }))])).unwrap();
        input.runs[0].cpu.clone()
    };
    let mut partial = series(1, &[16, 16], 2_000_000);
    partial["partial"] = json!(true);
    assert_eq!(cpu_of(partial), None);
    assert_eq!(cpu_of(series(3, &[16, 16], 2_000_000)), None);
    assert_eq!(cpu_of(series(0, &[16, 16], 2_000_000)), None);
    assert_eq!(cpu_of(series(1, &[16; 129], 2_000_000)), None);
    assert_eq!(cpu_of(series(1, &[16, 16], 0)), None);
    assert_eq!(
        cpu_of(json!({ "granularitySecs": 1, "runUsec": "1000000" })),
        None
    );
    assert_eq!(cpu_of(json!({ "runUsec": "1000000" })), None);
    assert_eq!(
        cpu_of(series(2, &[16, 32], 3_500_000)),
        Some(vec![1000, 1000, 2000, 2000])
    );
    assert_eq!(
        cpu_of(series(2, &[16, 32], 2_000_000)),
        Some(vec![1000, 1000])
    );
    assert_eq!(cpu_of(series(1, &[16], 3_000_000)), Some(vec![1000]));
    assert_eq!(cpu_of(series(128, &[16; 128], 1)), Some(vec![1000]));
    let memory = parse(&lines(&[record(
        "s",
        "h",
        &json!({ "memorySeries": series(1, &[7, 9], 2_000_000) }),
    )]))
    .unwrap();
    assert_eq!(memory.runs[0].memory, Some(vec![7, 9]));
    assert_eq!(memory.runs[0].cpu, None);
}

/// A prediction with a curve or charges of 64 slots, an unknown basis or a missing part is
/// counted as unreadable and the record is kept without it.
#[test]
fn an_unreadable_prediction_is_counted_and_left_off_its_record() {
    let mut cases = Vec::new();
    let mut short_cpu = whole();
    short_cpu["cpu"]["curveMillis"] = json!(vec![0; 64]);
    cases.push(short_cpu);
    let mut short_memory = whole();
    short_memory["memory"]["curveMib"] = json!(vec![0; 64]);
    cases.push(short_memory);
    let mut short_host_cpu = whole();
    short_host_cpu["hostCpu"]["charged"] = json!(vec![0; 64]);
    cases.push(short_host_cpu);
    let mut short_host_memory = whole();
    short_host_memory["hostMemory"]["charged"] = json!(vec![0; 64]);
    cases.push(short_host_memory);
    let mut unknown_cpu = whole();
    unknown_cpu["cpu"]["basis"] = json!("PREDICTION_BASIS_UNSPECIFIED");
    cases.push(unknown_cpu);
    let mut unknown_memory = whole();
    unknown_memory["memory"]["basis"] = json!("PREDICTION_BASIS_GATED");
    cases.push(unknown_memory);
    let mut no_cpu = whole();
    no_cpu.as_object_mut().unwrap().remove("cpu");
    cases.push(no_cpu);
    let mut no_memory = whole();
    no_memory.as_object_mut().unwrap().remove("memory");
    cases.push(no_memory);
    for case in cases {
        let input = parse(&lines(&[record("u", "h", &json!({ "prediction": case }))])).unwrap();
        assert_eq!(input.unreadable, 1, "{case}");
        assert_eq!(input.runs.len(), 1);
        assert!(input.runs[0].prediction.is_none());
    }
    let input = parse(&lines(&[record(
        "u",
        "h",
        &json!({ "prediction": whole() }),
    )]))
    .unwrap();
    assert_eq!(input.unreadable, 0);
    assert!(input.runs[0].prediction.is_some());
    let report = said(&[record(
        "u",
        "h",
        &json!({ "prediction": json!({ "atMs": 1 }) }),
    )]);
    assert!(report.starts_with(
        "1 records (0 repeating a job's attempt, left out), 0 with a prediction (1 unreadable)"
    ));
}

/// Each basis of a prediction reads as its own: curves, the named numbers, no profile, the gated
/// class's failed checks, an unscored memory profile, the mode and the flags.
#[test]
fn every_basis_of_a_prediction_reads_as_itself() {
    let curve = read_prediction(&whole());
    assert_eq!(curve.mode, CurveMode::On);
    assert!(matches!(curve.cpu.basis, CpuBasis::Curve(_)));
    assert!(matches!(curve.memory.basis, MemoryBasis::Curve(_)));
    assert!(curve.host_cpu.is_some() && curve.host_memory.is_some());
    assert_eq!(curve.at_ms, 10_000);

    let mut named = prediction(
        json!({
            "flatMillis": "700",
            "basis": "PREDICTION_BASIS_NAMED",
        }),
        json!({ "flatMib": 64, "basis": "PREDICTION_BASIS_UNSCORED" }),
    );
    named["mode"] = json!("PREDICTION_MODE_SHADOW");
    let named = read_prediction(&named);
    assert_eq!(named.mode, CurveMode::Shadow);
    assert_eq!(named.cpu.basis, CpuBasis::Named);
    assert!(!named.cpu.booked_by_curve);
    assert_eq!(named.memory.basis, MemoryBasis::Unscored);
    assert_eq!((named.cpu_at(9), named.memory_at(9)), (700, 64));
    assert!(named.host_cpu.is_none() && named.host_memory.is_none());

    let gated = read_prediction(&prediction(
        json!({
            "flatMillis": "1000",
            "basis": "PREDICTION_BASIS_GATED",
            "failedChecks": ["shaped", "usable"],
        }),
        json!({ "flatMib": "5", "basis": "PREDICTION_BASIS_NAMED" }),
    ));
    let checks = CurveChecks {
        scored: true,
        shaped: false,
        calibrated: true,
        usable: false,
    };
    assert_eq!(gated.cpu.basis, CpuBasis::Gated(checks));
    assert_eq!(gated.memory.basis, MemoryBasis::Named);

    let none = read_prediction(&prediction(
        json!({ "basis": "PREDICTION_BASIS_GATED" }),
        json!({ "basis": "PREDICTION_BASIS_NO_PROFILE" }),
    ));
    let all_held = CurveChecks {
        scored: true,
        shaped: true,
        calibrated: true,
        usable: true,
    };
    assert_eq!(none.cpu.basis, CpuBasis::Gated(all_held));
    assert_eq!(none.memory.basis, MemoryBasis::NoProfile);

    let held_out = read_prediction(&prediction(
        cpu_flat(1),
        json!({ "flatMib": "8", "basis": "PREDICTION_BASIS_HELD_OUT" }),
    ));
    assert_eq!(held_out.memory.basis, MemoryBasis::HeldOut);
}

/// A line that is not JSON, or not an object, is an error that names its line.
#[test]
fn a_line_that_is_not_a_json_object_is_an_error_naming_its_line() {
    let good = record("a", "h", &json!({}));
    let error = parse(&format!("{good}\n\nnot json\n")).unwrap_err();
    assert_eq!(error, PredictedError::Line { line: 3 });
    assert_eq!(error.to_string(), "line 3: not a JSON object");
    assert_eq!(parse("5\n").unwrap_err(), PredictedError::Line { line: 1 });
}

/// `--top` keeps that many rows of each largest-misses table, the most first and equal ones by
/// job id, whatever the order of the input.
#[test]
fn top_keeps_that_many_of_the_largest_and_breaks_ties_by_job() {
    let records = [
        flat_job("b", "k", &[32, 32], 1000),
        flat_job("c", "k", &[24, 24], 1000),
        flat_job("a", "k", &[32, 32], 1000),
    ];
    let input = parse(&lines(&records)).unwrap();
    let rows = |top: usize| {
        report(&input, top, false)
            .lines()
            .filter(|line| {
                line.starts_with("| a |") || line.starts_with("| b |") || line.starts_with("| c |")
            })
            .map(|line| line[..3].to_owned())
            .collect::<Vec<_>>()
    };
    assert_eq!(rows(20), ["| a", "| b", "| c"]);
    assert_eq!(rows(2), ["| a", "| b"]);
    assert_eq!(rows(1), ["| a"]);
}

/// `--hide-classes` names the classes by their order of name in every table, and a class's
/// name is otherwise printed with its bars escaped.
#[test]
fn hidden_classes_are_numbered_in_name_order_and_bars_are_escaped() {
    let records = [
        flat_job("j1", "zeta", &[32, 32], 1000),
        flat_job("j2", "alpha", &[32, 32], 1000),
    ];
    let input = parse(&lines(&records)).unwrap();
    let hidden = report(&input, 20, true);
    assert!(hidden.contains("| class 1 | 1 |"));
    assert!(hidden.contains("| class 2 | 1 |"));
    assert!(hidden.contains("| j2 | 1 | class 1 | h |"));
    assert!(hidden.contains("| j1 | 1 | class 2 | h |"));
    assert!(!hidden.contains("zeta") && !hidden.contains("alpha"));
    let shown = said(&[flat_job("j", "x|y", &[32], 1000)]);
    assert!(shown.contains("| x\\|y | 1 |"));
    assert!(shown.contains("| j | 1 | x\\|y | h |"));
}

/// A class's memory peak is the most a run used, with the prediction of that run, the first of
/// equal peaks; runs over memory are counted.
#[test]
fn a_classes_memory_peak_is_its_largest_runs_with_that_runs_prediction() {
    let run = |job: &str, peak: u64, flat: u64| {
        record(
            job,
            "h",
            &json!({
                "className": "c",
                "memorySeries": series(1, &[peak], 1_000_000),
                "prediction": prediction(cpu_flat(1), memory_flat(flat)),
            }),
        )
    };
    let report = said(&[
        run("a", 50, 30),
        run("b", 40, 31),
        run("c", 60, 32),
        run("d", 60, 33),
    ]);
    assert!(
        report.contains("| c | 4 | 0 | 0 | 0 | 4 | 0 | - | - | 0.00 | 0.00 | 60 | 32 | 4 |\n"),
        "{report}"
    );
}

/// From second 128 on a run is judged against the last slot, the tail, and the slots before it
/// against their own values.
#[test]
fn the_tail_slot_covers_every_second_from_128_on() {
    let prediction = read_prediction(&prediction(
        cpu_curve(0, &slot_values(5000, &[(64, 1000)])),
        memory_flat(0),
    ));
    let used: Vec<u64> = [vec![1000; 128], vec![2000; 72]].concat();
    let job = job_cpu(&prediction, &used);
    assert_eq!(
        (job.short, job.spare, job.used, job.predicted, job.seconds),
        (72_000, 512_000, 272_000, 712_000, 200)
    );
    assert_eq!(
        (job.worst.slot, job.worst.used, job.worst.predicted),
        (64, 2000, 1000)
    );
}

/// Slots with equal use above their prediction name the first as the worst, and a memory peak
/// reached in several seconds is the first's.
#[test]
fn equal_misses_name_the_first_slot_and_the_first_second() {
    let prediction = read_prediction(&prediction(
        cpu_curve(0, &slot_values(1000, &[])),
        json!({
            "flatMib": "0",
            "basis": "PREDICTION_BASIS_CURVE",
            "curveMib": slot_values(100, &[(0, 30), (2, 40)]),
        }),
    ));
    let job = job_cpu(&prediction, &[2000, 2000, 2000, 2000]);
    assert_eq!(
        (job.worst.slot, job.worst.used, job.worst.predicted),
        (0, 2000, 1000)
    );
    let memory = job_memory(&prediction, &[10, 50, 50, 50, 50]);
    assert_eq!(
        (memory.short, memory.peak, memory.predicted_at_peak),
        (20, 50, 30)
    );
}

/// A curve job's host projection adds the job's curve only when its host booked it by its
/// curve, and its flat number otherwise: what the host judged it to book.
#[test]
fn a_host_adds_the_curve_only_of_a_job_it_booked_by_its_curve() {
    let job = |name: &str, host: &str, by_curve: bool| {
        let mut cpu = cpu_curve(1000, &[4000; 65]);
        cpu["judgedByCurve"] = json!(by_curve);
        let mut job = record(
            name,
            host,
            &json!({
                "startedAtMs": "10000",
                "cpuSeries": series(1, &[80; 2], 2_000_000),
                "prediction": prediction(cpu, memory_flat(1)),
            }),
        );
        job["prediction"]["hostCpu"] = projection(slot_values(0, &[]), 0);
        job
    };
    let report = said(&[job("flat", "g", false), job("curve", "h", true)]);
    assert!(
        report.contains("| flat | 1 | g | 10000 | 0 | 1.00 | 5.00 | 4.00 |\n"),
        "{report}"
    );
    assert!(
        report.contains("| curve | 1 | h | 10000 | 0 | 4.00 | 5.00 | 1.00 |\n"),
        "{report}"
    );
}

/// A job of class `class` on host `h` that used `points` sixteenths of a core each second, placed
/// with the CPU prediction `cpu`.
fn cpu_job(job: &str, class: &str, points: &[u64], cpu: Value) -> Value {
    record(
        job,
        "h",
        &json!({
            "className": class,
            "cpuSeries": series(1, points, points.len() as u64 * 1_000_000),
            "prediction": prediction(cpu, memory_flat(0)),
        }),
    )
}

/// A CPU prediction of a kind curve of `curve` millicores in every slot, booked by it.
fn cpu_kind_booked(curve: u64) -> Value {
    let mut cpu = cpu_curve(1000, &[curve; 65]);
    cpu["kindCurveMillis"] = json!(vec![curve; 65]);
    cpu
}

/// A CPU prediction of the flat number 1000 with a kind curve of `curve` millicores in every
/// slot that booked nothing.
fn cpu_kind_shadow(curve: u64) -> Value {
    let mut cpu = cpu_flat(1000);
    cpu["kindCurveMillis"] = json!(vec![curve.to_string(); 65]);
    cpu
}

/// Class-curve placements are counted against all placements, a run overran when its peak is
/// more than 25% above the curve's, exactly 25% above did not, and the CPU above the curve is
/// summed either way.
#[test]
fn a_class_curve_run_overran_when_its_peak_is_over_a_quarter_above_the_curve() {
    let report = said(&[
        cpu_job("o", "c1", &[32, 32], cpu_curve(1000, &[1000; 65])),
        cpu_job("n", "c2", &[32, 32], cpu_curve(1000, &[1600; 65])),
        flat_job("f", "c3", &[16], 1000),
    ]);
    let expected = kinds(
        "2 | 66.6% | 2 | 1 | 50.0% | 2.80",
        &no_kinds(3),
        &no_kinds(3),
        "",
    );
    assert_eq!(section(&report), expected);
}

/// The curve's peak is taken over the slots a run's seconds reach: a later slot's higher value
/// does not count for a short run.
#[test]
fn the_curve_peak_is_over_the_slots_the_run_reaches() {
    let curve = slot_values(1000, &[(10, 9000)]);
    let report = said(&[cpu_job("s", "c", &[64, 64], cpu_curve(1000, &curve))]);
    let expected = kinds(
        "1 | 100.0% | 1 | 1 | 100.0% | 6.00",
        &no_kinds(1),
        &no_kinds(1),
        "",
    );
    assert_eq!(section(&report), expected);
}

/// A kind curve that booked a job and one that only shadowed it are counted apart, with the
/// classes that had them, and a placement with no series counts as a placement but not a run.
#[test]
fn kind_curves_booked_and_in_shadow_are_counted_apart_by_class() {
    let report = said(&[
        cpu_job("b", "k1", &[32, 48], cpu_kind_booked(2000)),
        cpu_job("s1", "k2", &[16, 16, 16], cpu_kind_shadow(4000)),
        record(
            "s2",
            "h",
            &json!({
                "className": "k2",
                "prediction": prediction(cpu_kind_shadow(4000), memory_flat(0)),
            }),
        ),
    ]);
    let expected = kinds(
        &no_kinds(3),
        "1 | 33.3% | 1 | 1 | 100.0% | 1.00",
        "2 | 66.6% | 1 | 0 | 0.0% | 0.00",
        "| k1 | booked | 1 | 33.3% | 1 | 1 | 100.0% | 1.00 |\n\
         | k2 | shadow | 2 | 66.6% | 1 | 0 | 0.0% | 0.00 |\n",
    );
    assert_eq!(section(&report), expected);
}

/// A kind curve that is the basis of a job its host did not book by curve (`--placement-curves
/// shadow`, or a host the curve hosts do not name) was only judged by: it counts in shadow, not
/// as booked.
#[test]
fn a_kind_curve_its_host_did_not_book_by_counts_in_shadow() {
    let mut cpu = cpu_kind_booked(2000);
    cpu["judgedByCurve"] = json!(false);
    let report = said(&[cpu_job("j", "k3", &[32, 48], cpu)]);
    let expected = kinds(
        &no_kinds(1),
        &no_kinds(1),
        "1 | 100.0% | 1 | 1 | 100.0% | 1.00",
        "| k3 | shadow | 1 | 100.0% | 1 | 1 | 100.0% | 1.00 |\n",
    );
    assert_eq!(section(&report), expected);
}

/// A prediction reads its kind curve as a list of 65 numbers, JSON numbers or strings; a record
/// without one reads as before, and one of another length leaves only that field off.
#[test]
fn the_kind_curve_is_read_whole_or_left_off_and_the_prediction_stays_readable() {
    let none = read_prediction(&whole());
    assert!(none.cpu.kind_curve.is_none());

    let with = |kind: Value| {
        let mut cpu = cpu_flat(1000);
        cpu["kindCurveMillis"] = kind;
        read_prediction(&prediction(cpu, memory_flat(0)))
    };
    let read = with(json!(vec!["1500"; 65]));
    assert_eq!(read.cpu.basis, CpuBasis::NoProfile);
    assert_eq!(
        read.cpu.kind_curve.map(|curve| curve.as_slice().to_vec()),
        Some(vec![1500; 65])
    );
    let numbers = with(json!(vec![7; 65]));
    assert_eq!(
        numbers
            .cpu
            .kind_curve
            .map(|curve| curve.as_slice().to_vec()),
        Some(vec![7; 65])
    );
    let short = with(json!(vec![7; 64]));
    assert_eq!(short.cpu.basis, CpuBasis::NoProfile);
    assert!(short.cpu.kind_curve.is_none());
    assert!(with(json!([])).cpu.kind_curve.is_none());
}
