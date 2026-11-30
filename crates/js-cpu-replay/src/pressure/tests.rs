use serde_json::{Value, json};

use super::blame::{Tally, WINDOW_MS, blame};
use super::bound::{By, judge, rank};
use super::samples::{epoch_ms, parse};
use super::*;

/// The header of a series with every column `pressure` reads, and one it does not.
const HEAD: &str = "time_utc\thost\tcpu_psi_some_avg10\tcpu_psi_some_avg60\tload1\tcores\t\
    cpu_measured_millicores\tcpu_capacity_millicores\tts_version\n";

/// 2026-11-30T03:57:20Z, in milliseconds since the epoch.
const T: u64 = 1_796_011_040_000;

/// The row of `host` at `time` with the cells `cells` after the host, tab-separated.
fn line(time: &str, host: &str, cells: &str) -> String {
    format!("{time}\t{host}\t{cells}\n")
}

/// The time `minutes` minutes after 2026-11-30T03:00:00Z, as a row writes it.
fn at(minutes: u64) -> String {
    format!("2026-11-30T{:02}:{:02}:00Z", 3 + minutes / 60, minutes % 60)
}

/// A series of `host` with one row a minute of pressure `avg60`, each value in turn.
fn pressure(host: &str, avg60: &[&str]) -> String {
    avg60
        .iter()
        .enumerate()
        .map(|(minute, value)| line(&at(minute as u64), host, &format!("1.0\t{value}\t\t\t\t")))
        .collect()
}

/// Each host of the series `samples`: its name, what it is judged by and whether it passed.
fn hosts_of(samples: &str) -> Vec<(String, By, bool)> {
    let read = parse(samples).unwrap();
    judge(&read)
        .iter()
        .map(|(name, host)| ((*name).to_owned(), host.by, host.passed()))
        .collect()
}

// --- the time of a row ---

/// A time reads to its milliseconds since the epoch, with and without a fraction of a second.
#[test]
fn a_time_reads_to_its_milliseconds_since_the_epoch() {
    assert_eq!(epoch_ms("2026-11-30T03:57:20Z"), Some(T));
    assert_eq!(epoch_ms("1970-01-01T00:00:00Z"), Some(0));
    assert_eq!(epoch_ms("2026-11-30T03:57:20.5Z"), Some(T + 500));
    assert_eq!(epoch_ms("2026-11-30T03:57:20.25Z"), Some(T + 250));
    assert_eq!(epoch_ms("2026-11-30T03:57:20.123Z"), Some(T + 123));
    assert_eq!(epoch_ms("2026-11-30T03:57:20.123999Z"), Some(T + 123));
    assert_eq!(epoch_ms("2026-01-01T00:00:00Z"), Some(1_767_225_600_000));
    assert_eq!(epoch_ms("2026-03-01T00:01:00Z"), Some(1_772_323_260_000));
}

/// February has 29 days in a year divisible by 4, but not by 100 unless also by 400.
#[test]
fn the_leap_day_is_a_date_only_in_a_leap_year() {
    assert_eq!(epoch_ms("2000-02-29T23:59:59Z"), Some(951_868_799_000));
    assert_eq!(epoch_ms("2028-02-29T12:00:00Z"), Some(1_835_438_400_000));
    assert_eq!(epoch_ms("2027-02-29T00:00:00Z"), None);
    assert_eq!(epoch_ms("2100-02-29T00:00:00Z"), None);
    assert_eq!(epoch_ms("2026-04-31T00:00:00Z"), None);
    assert!(epoch_ms("2026-04-30T00:00:00Z").is_some());
    assert!(epoch_ms("2026-01-31T00:00:00Z").is_some());
}

/// A time not of the form, out of range or before 1970 does not read.
#[test]
fn a_time_not_of_the_form_does_not_read() {
    let refused = [
        "",
        "2026-11-30T03:57:20",
        "2026-11-30T03:57Z",
        "2026-11-30 03:57:20Z",
        "2026/11-30T03:57:20Z",
        "2026-11/30T03:57:20Z",
        "2026-11-30T03-57:20Z",
        "2026-11-30T03:57-20Z",
        "2026-1a-30T03:57:20Z",
        "2026-11-30T03:57:2éZ",
        "2026-11-30T03:57:éZ",
        "2026-11-30T03:57:20.Z",
        "2026-11-30T03:57:20.5aZ",
        "2026-11-30T03:57:205Z",
        "2026-11-30T03:57:20+00:00",
        "1969-12-31T23:59:59Z",
        "2026-00-30T03:57:20Z",
        "2026-13-30T03:57:20Z",
        "2026-11-00T03:57:20Z",
        "2026-11-31T03:57:20Z",
        "2026-11-30T24:00:00Z",
        "2026-11-30T03:60:00Z",
        "2026-11-30T03:57:60Z",
    ];
    for text in refused {
        assert_eq!(epoch_ms(text), None, "{text}");
    }
}

// --- the series ---

/// A row's readings are read by their columns' names, in any order; a column `pressure` does not
/// read is left, an empty cell is no reading and blank lines are skipped.
#[test]
fn a_row_is_read_by_its_columns_names() {
    let text = format!(
        "\n{HEAD}{}\n{}",
        line(&at(0), "h", "1.5\t22.44\t129.19\t88\t\t\t0.3.221"),
        line(&at(1), "m", "\t\t\t\t90000\t100000\t"),
    );
    let read = parse(&text).unwrap();
    assert_eq!(read.len(), 2);
    let (first, second) = (&read[0], &read[1]);
    assert_eq!(
        (first.at_ms, first.time.as_str()),
        (T - 57 * 60_000 - 20_000, "2026-11-30T03:00:00Z")
    );
    assert_eq!(first.host, "h");
    assert_eq!((first.avg10, first.avg60), (Some(1.5), Some(22.44)));
    assert_eq!((first.load1, first.cores), (Some(129.19), Some(88.0)));
    assert_eq!((first.measured, first.capacity), (None, None));
    assert_eq!(
        (second.avg10, second.avg60, second.load1, second.cores),
        (None, None, None, None)
    );
    assert_eq!(
        (second.measured, second.capacity),
        (Some(90_000.0), Some(100_000.0))
    );
    let reordered = format!("host\tcpu_psi_some_avg60\ttime_utc\nh\t85\t{}\n", at(0));
    let read = parse(&reordered).unwrap();
    assert_eq!(
        (read[0].host.as_str(), read[0].avg60, read[0].avg10),
        ("h", Some(85.0), None)
    );
}

/// A row shorter than the header has no reading in its missing cells.
#[test]
fn a_short_row_has_no_reading_in_its_missing_cells() {
    let read = parse(&format!("{HEAD}{}\t{}\t2\n", at(0), "h")).unwrap();
    assert_eq!((read[0].avg10, read[0].avg60), (Some(2.0), None));
}

/// A series without a time or a host column, or with no line at all, is refused by the missing
/// column's name.
#[test]
fn a_header_without_a_time_or_a_host_is_refused() {
    assert_eq!(parse(""), Err(PressureError::Header("time_utc")));
    assert_eq!(
        parse("host\tload1\n"),
        Err(PressureError::Header("time_utc"))
    );
    assert_eq!(
        parse("time_utc\tload1\n"),
        Err(PressureError::Header("host"))
    );
    assert_eq!(
        PressureError::Header("host").to_string(),
        "the samples' header names no `host` column"
    );
}

/// A row with no time, a time that does not read, no host or a number that is not a finite
/// number of at least 0 is refused with its line, its column and its cell.
#[test]
fn a_cell_that_does_not_read_is_refused_with_its_line() {
    let cell = |line, column, value: &str| PressureError::Cell {
        line,
        column,
        value: value.to_owned(),
    };
    let head = "time_utc\thost\tload1\n";
    let refused = [
        (format!("{head}\th\t1\n"), cell(2, "time_utc", "")),
        (
            format!("{head}\n\nyesterday\th\t1\n"),
            cell(4, "time_utc", "yesterday"),
        ),
        (format!("{head}{}\t\t1\n", at(0)), cell(2, "host", "")),
        (format!("{head}{}\th\tx\n", at(0)), cell(2, "load1", "x")),
        (format!("{head}{}\th\t-1\n", at(0)), cell(2, "load1", "-1")),
        (
            format!("{head}{}\th\tinf\n", at(0)),
            cell(2, "load1", "inf"),
        ),
        (
            format!("{head}{}\th\tNaN\n", at(0)),
            cell(2, "load1", "NaN"),
        ),
    ];
    for (text, error) in refused {
        assert_eq!(parse(&text), Err(error), "{text}");
    }
    assert_eq!(
        cell(4, "load1", "x").to_string(),
        "samples line 4: `load1` does not read: \"x\""
    );
}

// --- the bound ---

/// The nearest rank: the `ceil(n p)`-th smallest, the smallest for a rank of 0, none of nothing.
#[test]
fn the_percentile_is_the_nearest_rank() {
    let twenty: Vec<f64> = (1..=20).map(f64::from).rev().collect();
    assert_eq!(rank(twenty.clone(), 950), Some(19.0));
    assert_eq!(rank(twenty.clone(), 1000), Some(20.0));
    assert_eq!(rank(twenty.clone(), 500), Some(10.0));
    assert_eq!(rank(twenty, 0), Some(1.0));
    let twenty_one: Vec<f64> = (1..=21).map(f64::from).collect();
    assert_eq!(rank(twenty_one, 950), Some(20.0));
    assert_eq!(rank(vec![7.0], 950), Some(7.0));
    assert_eq!(rank(Vec::new(), 950), None);
}

/// A host whose minute pressure is 30% but for one sample at 85% fails: its 95th percentile is
/// under 50%, and a sample is over 80%.
#[test]
fn one_sample_at_85_percent_fails_the_host() {
    let mut values = vec!["30"; 20];
    values.push("85");
    let text = format!("{HEAD}{}", pressure("h", &values));
    let checked = check(&text, None, 10).unwrap();
    assert_eq!((checked.hosts, checked.failed), (1, 1));
    let read = parse(&text).unwrap();
    let host = &judge(&read)["h"];
    assert_eq!(
        (host.p95, host.max, host.over_max()),
        (Some(30.0), Some(85.0), 1)
    );
    assert!(!host.passed());
    assert_eq!(
        host.over().collect::<Vec<_>>(),
        [epoch_ms(&at(20)).unwrap()]
    );
}

/// The pressure bound's edges: a 95th percentile of exactly 50% fails and one just under passes;
/// a sample of exactly 80% passes and one just over fails.
#[test]
fn the_pressure_bound_holds_under_50_and_at_most_80() {
    let passes = |values: &[&str]| hosts_of(&format!("{HEAD}{}", pressure("h", values)))[0].2;
    let twenty_then = |last| {
        let mut values = vec!["10"; 20];
        values.push(last);
        values
    };
    assert!(!passes(&["50"]));
    assert!(passes(&["49.99"]));
    assert!(passes(&twenty_then("80")));
    assert!(!passes(&twenty_then("80.01")));
    assert!(!passes(&["10", "60"]));
}

/// A host with no pressure but a measured CPU and a capacity is judged by their ratio, whose
/// 95th percentile may be at most 1.00; a capacity of 0 or a missing half is no reading.
#[test]
fn a_host_without_pressure_is_judged_by_its_measured_cpu() {
    let row = |minute, measured: &str, capacity: &str| {
        line(&at(minute), "m", &format!("\t\t\t\t{measured}\t{capacity}"))
    };
    let at_most = format!("{HEAD}{}{}", row(0, "100", "100"), row(1, "50", "100"));
    assert_eq!(hosts_of(&at_most), [("m".to_owned(), By::Measured, true)]);
    let over = format!("{HEAD}{}{}", row(0, "101", "100"), row(1, "50", "100"));
    assert_eq!(hosts_of(&over), [("m".to_owned(), By::Measured, false)]);
    let read = parse(&over).unwrap();
    let host = &judge(&read)["m"];
    assert_eq!(
        (host.p95, host.max, host.over_max()),
        (Some(1.01), Some(1.01), 0)
    );
    assert_eq!(host.over().collect::<Vec<_>>(), [epoch_ms(&at(0)).unwrap()]);
    let unread = format!(
        "{HEAD}{}{}{}",
        row(0, "100", "0"),
        row(1, "", "100"),
        row(2, "100", "")
    );
    assert_eq!(hosts_of(&unread), [("m".to_owned(), By::Nothing, false)]);
}

/// A host with pressure in any row is judged by its pressure alone, its other rows counted
/// as rows without it; a host with no reading at all fails.
#[test]
fn a_host_with_pressure_in_any_row_is_judged_by_its_pressure() {
    let text = format!(
        "{HEAD}{}{}{}",
        line(&at(0), "h", "\t10\t\t\t500\t100"),
        line(&at(1), "h", "\t\t\t\t500\t100"),
        line(&at(2), "silent", "\t\t\t\t\t"),
    );
    assert_eq!(
        hosts_of(&text),
        [
            ("h".to_owned(), By::Pressure, true),
            ("silent".to_owned(), By::Nothing, false),
        ]
    );
    let checked = check(&text, None, 10).unwrap();
    assert!(
        checked
            .report
            .contains("| h | cpu some avg60 | 2 | 1 | 10.00% | 10.00% | 0 | - | - | - | PASS |"),
        "{}",
        checked.report
    );
    assert!(
        checked
            .report
            .contains("| silent | no reading | 1 | 1 | - | - | - | - | - | - | FAIL |"),
        "{}",
        checked.report
    );
}

/// load1 over the cores is its median and largest, cores of 0 or a missing half left out, and
/// judges nothing; avg10 is its largest and judges nothing.
#[test]
fn load1_and_avg10_are_recorded_and_not_judged() {
    let text = format!(
        "{HEAD}{}{}{}{}{}",
        line(&at(0), "h", "90\t10\t176\t88\t\t"),
        line(&at(1), "h", "95.5\t10\t575\t88\t\t"),
        line(&at(2), "h", "\t10\t88\t88\t\t"),
        line(&at(3), "h", "\t10\t88\t0\t\t"),
        line(&at(4), "h", "\t10\t\t88\t\t"),
    );
    let read = parse(&text).unwrap();
    let host = &judge(&read)["h"];
    assert_eq!(host.avg10_max, Some(95.5));
    let (p50, max) = host.load.unwrap();
    assert_eq!(p50, 2.0);
    assert!((max - 575.0 / 88.0).abs() < 1e-9, "{max}");
    assert!(host.passed());
}

// --- the report ---

/// The whole report of a passing host and a failing one over a week, without the records.
#[test]
fn the_report_lists_each_host_with_its_verdict() {
    let text = format!(
        "{HEAD}{}{}{}",
        line("2026-11-23T03:00:00Z", "b|c", "1\t12.5\t100\t50\t\t"),
        line("2026-11-30T03:00:00Z", "b|c", "2\t20\t150\t50\t\t"),
        line("2026-11-30T03:00:00Z", "m", "\t\t\t\t120\t100"),
    );
    let checked = check(&text, None, 10).unwrap();
    assert_eq!((checked.hosts, checked.failed), (2, 1));
    let expected = "# Host load\n\n3 rows of 2 hosts, 2026-11-23T03:00:00Z to 2026-11-30T03:00:00Z \
        (168.0 h).\n\nThe bound: a host that reports its CPU pressure passes when the 95th \
        percentile of its `some avg60` is under 50% and no sample is over 80%; one that does not (a \
        Mac) passes when the 95th percentile of its measured CPU over its capacity is at most 1.00; \
        a host with neither fails. avg10 and load1 over the cores are recorded and not judged.\n\n\
        | host | judged by | rows | rows without it | p95 | max | over 80% | avg10 max | \
        load1/cores p50 | load1/cores max | verdict |\n\
        |---|---|--:|--:|--:|--:|--:|--:|--:|--:|---|\n\
        | b\\|c | cpu some avg60 | 2 | 0 | 20.00% | 20.00% | 0 | 2.00 | 2.00 | 3.00 | PASS |\n\
        | m | measured / capacity | 1 | 0 | 1.20 | 1.20 | - | - | - | - | FAIL |\n\
        \nHost load: FAIL, 1 of 2 hosts.\n";
    assert_eq!(checked.report, expected);
}

/// A window under seven days says so; all hosts passing says PASS; a series with no row says
/// FAIL with no host.
#[test]
fn the_report_says_a_short_window_and_the_verdict() {
    let text = format!("{HEAD}{}", pressure("h", &["10", "20"]));
    let checked = check(&text, None, 10).unwrap();
    assert_eq!((checked.hosts, checked.failed), (1, 0));
    assert!(checked.report.contains(
        "2 rows of 1 hosts, 2026-11-30T03:00:00Z to 2026-11-30T03:01:00Z (0.0 h).\nThe window is \
         shorter than the 7 days the bound is measured over.\n"
    ), "{}", checked.report);
    assert!(
        checked
            .report
            .ends_with("\nHost load: PASS, 1 of 1 hosts.\n"),
        "{}",
        checked.report
    );
    let empty = check(HEAD, None, 10).unwrap();
    assert_eq!((empty.hosts, empty.failed), (0, 0));
    assert!(
        empty.report.starts_with("# Host load\n\nNo rows.\n"),
        "{}",
        empty.report
    );
    assert!(
        empty
            .report
            .ends_with("\nHost load: FAIL, no host has a row.\n"),
        "{}",
        empty.report
    );
}

// --- the work over the bound ---

/// A CPU series of `seconds` seconds at `sixteenths` sixteenths of a core.
fn cpu_series(seconds: u64, sixteenths: u64) -> Value {
    json!({
        "granularitySecs": 1,
        "points": vec![sixteenths; seconds as usize],
        "runUsec": (seconds * 1_000_000).to_string(),
    })
}

/// A prediction of `basis` (its curve at `curve` millicores every slot), flat at `flat`,
/// booked by its curve when `by_curve`.
fn predicted(basis: &str, curve: u64, flat: u64, by_curve: bool) -> Value {
    json!({
        "atMs": "1",
        "cpu": {
            "basis": basis,
            "flatMillis": flat.to_string(),
            "curveMillis": vec![curve; 65],
            "judgedByCurve": by_curve,
        },
        "memory": { "basis": "PREDICTION_BASIS_NO_PROFILE", "flatMib": "1" },
    })
}

/// The series of the tests of the work over the bound: `hot` fails with one sample at 85% at
/// `T`, `cool` passes, `silent` fails with no reading and `mac` fails over its capacity at `T`.
fn hot_series() -> String {
    format!(
        "{HEAD}{}{}{}{}{}",
        line("2026-11-30T03:57:20Z", "hot", "\t85\t\t\t\t"),
        line("2026-11-30T03:52:20Z", "hot", "\t40\t\t\t\t"),
        line("2026-11-30T03:57:20Z", "cool", "\t5\t\t\t\t"),
        line("2026-11-30T03:57:20Z", "silent", "\t\t\t\t\t"),
        line("2026-11-30T03:57:20Z", "mac", "\t\t\t\t300\t100"),
    )
}

/// One record per line, as `js usage --json` prints them.
fn lines(records: &[Value]) -> String {
    records.iter().map(|record| format!("{record}\n")).collect()
}

/// The tally of `class` on `host`.
fn tally<'a>(blamed: &'a blame::Blamed, host: &str, class: &str) -> &'a Tally {
    &blamed.hosts[host][class]
}

/// The minute before a sample over the percentile counts each class's seconds in it: a series
/// where it has one, else its mean; booked by its curve when its host booked it by the curve,
/// else what the record booked, else the prediction's flat number, else nothing.
#[test]
fn the_classes_on_a_failed_host_are_tallied_in_the_minute_before_each_sample() {
    let records = [
        // 40 s at 2 cores from 30 s before the sample, booked 1 core: 30 s in the minute.
        json!({"jobId": "a", "hostId": "hot", "className": "build", "startedAtMs": (T - 30_000).to_string(),
               "runMs": "40000", "booked": {"cpuMillis": "1000"}, "cpuSeries": cpu_series(40, 32)}),
        // No start: ended 50 s before the sample after 20 s, a mean of 1 core, booked by its
        // curve at 1.5 cores: its last 10 s are in the minute.
        json!({"jobId": "b", "hostId": "hot", "className": "test", "endedAtMs": (T - 50_000).to_string(),
               "runMs": "20000", "used": {"cpuUsec": "20000000"},
               "prediction": predicted("PREDICTION_BASIS_CURVE", 1500, 9000, true)}),
        // A curve its host did not book it by: its flat number, 0.4 cores, for 5 s at 2 cores.
        json!({"jobId": "c", "hostId": "hot", "className": "test", "startedAtMs": (T - 10_000).to_string(),
               "runMs": "5000", "used": {"cpuUsec": "10000000"},
               "prediction": predicted("PREDICTION_BASIS_CURVE", 1500, 400, false)}),
        // No class, no booking, no prediction: booked nothing, 1 s at half a core.
        json!({"jobId": "d", "hostId": "hot", "startedAtMs": (T - 5_000).to_string(),
               "runMs": "1000", "used": {"cpuUsec": "500000"}}),
        // A named prediction with a booking: what the record booked, 3 cores, 2 s at 0 cores.
        json!({"jobId": "e", "hostId": "hot", "className": "named", "startedAtMs": (T - 3_000).to_string(),
               "runMs": "2000", "booked": {"cpuMillis": "3000"},
               "prediction": predicted("PREDICTION_BASIS_NAMED", 0, 700, true)}),
    ];
    let blamed = blame(&judge(&parse(&hot_series()).unwrap()), &lines(&records)).unwrap();
    assert_eq!(
        (blamed.records, blamed.duplicates, blamed.untimed),
        (5, 0, 0)
    );
    let build = tally(&blamed, "hot", "build");
    assert_eq!(
        (build.runs, build.used, build.booked, build.over),
        (1, 60_000, 30_000, 30_000)
    );
    assert_eq!(build.samples.len(), 1);
    let test = tally(&blamed, "hot", "test");
    assert_eq!(
        (test.runs, test.used, test.booked, test.over),
        (2, 20_000, 17_000, 8_000)
    );
    let none = tally(&blamed, "hot", "");
    assert_eq!(
        (none.runs, none.used, none.booked, none.over),
        (1, 500, 0, 500)
    );
    let named = tally(&blamed, "hot", "named");
    assert_eq!(
        (named.runs, named.used, named.booked, named.over),
        (1, 0, 6_000, 0)
    );
    assert_eq!(blamed.hosts.keys().collect::<Vec<_>>(), ["hot", "mac"]);
    assert!(blamed.hosts["mac"].is_empty());
}

/// A host's minutes are those before its samples over the percentile only: a sample under it
/// adds none, and a second in two overlapping minutes counts once.
#[test]
fn a_second_counts_once_and_only_in_the_minutes_over() {
    let text = format!(
        "{HEAD}{}{}{}",
        line("2026-11-30T03:57:20Z", "hot", "\t85\t\t\t\t"),
        line("2026-11-30T03:56:50Z", "hot", "\t90\t\t\t\t"),
        line("2026-11-30T03:50:00Z", "hot", "\t49\t\t\t\t"),
    );
    // From 120 s before the last sample to it: the two minutes over cover its last 90 s.
    let records = [json!({"jobId": "a", "hostId": "hot", "className": "build",
        "startedAtMs": (T - 120_000).to_string(), "runMs": "120000",
        "booked": {"cpuMillis": "0"}, "cpuSeries": cpu_series(120, 16)})];
    let blamed = blame(&judge(&parse(&text).unwrap()), &lines(&records)).unwrap();
    let build = tally(&blamed, "hot", "build");
    assert_eq!(
        (build.runs, build.samples.len(), build.used),
        (1, 2, 90_000)
    );
    assert_eq!(WINDOW_MS, 60_000);
}

/// Records left out: a repeat of a job and attempt, one with no time (no start and no end, an
/// end with no run time, or an end before its run time), a run of no seconds, a run outside
/// every minute, and a run on a host that passed or is not in the series.
#[test]
fn records_without_a_time_or_a_minute_over_are_left_out() {
    let records = [
        json!({"jobId": "a", "hostId": "hot", "className": "x", "startedAtMs": (T - 1_000).to_string(), "runMs": "1000"}),
        json!({"jobId": "a", "hostId": "hot", "className": "y", "startedAtMs": (T - 1_000).to_string(), "runMs": "1000"}),
        json!({"jobId": "a", "attempt": 2, "hostId": "hot", "className": "z", "startedAtMs": (T - 1_000).to_string(), "runMs": "0"}),
        json!({"jobId": "b", "hostId": "hot", "className": "y", "runMs": "1000"}),
        json!({"jobId": "c", "hostId": "hot", "className": "y", "endedAtMs": (T - 1_000).to_string()}),
        json!({"jobId": "d", "hostId": "hot", "className": "y", "endedAtMs": "5", "runMs": "1000"}),
        json!({"jobId": "e", "hostId": "hot", "className": "y", "startedAtMs": (T - 200_000).to_string(), "runMs": "1000"}),
        json!({"jobId": "f", "hostId": "cool", "className": "y", "startedAtMs": (T - 1_000).to_string(), "runMs": "1000"}),
        json!({"jobId": "g", "hostId": "elsewhere", "className": "y", "startedAtMs": (T - 1_000).to_string(), "runMs": "1000"}),
    ];
    let page = format!("{}\n\n", json!({"records": records[..3].to_vec()}));
    // Two records with no job id are two runs, not a run and its repeat.
    let anonymous = json!({"hostId": "hot", "className": "w", "startedAtMs": (T - 1_000).to_string(), "runMs": "1000"});
    let text = format!(
        "{page}{}{}",
        lines(&records[3..]),
        lines(&[anonymous.clone(), anonymous])
    );
    let blamed = blame(&judge(&parse(&hot_series()).unwrap()), &text).unwrap();
    assert_eq!(
        (blamed.records, blamed.duplicates, blamed.untimed),
        (11, 1, 3)
    );
    assert_eq!(blamed.hosts["hot"].keys().collect::<Vec<_>>(), ["w", "x"]);
    assert_eq!(tally(&blamed, "hot", "w").runs, 2);
    assert_eq!(tally(&blamed, "hot", "x").used, 0);
}

/// A line of the records that is not a JSON object is refused with its number.
#[test]
fn a_record_line_that_is_not_an_object_is_refused() {
    let hosts = judge(&[]);
    assert_eq!(
        blame(&hosts, "{}\nnot json\n"),
        Err(PressureError::Record { line: 2 })
    );
    assert_eq!(
        blame(&hosts, "[1]\n"),
        Err(PressureError::Record { line: 1 })
    );
    assert_eq!(
        PressureError::Record { line: 2 }.to_string(),
        "records line 2: not a JSON object"
    );
    assert_eq!(
        check(&hot_series(), Some("x\n"), 10),
        Err(PressureError::Record { line: 1 })
    );
}

/// The section of the work over the bound: each failed host with a minute over, its classes by
/// the CPU used above their booking, then by the CPU used, then by name, `top` of them.
#[test]
fn the_report_names_the_classes_of_each_host_over_the_bound() {
    let at = |job: &str, class: &str, sixteenths: u64, booked: u64| {
        json!({"jobId": job, "hostId": "hot", "className": class, "startedAtMs": (T - 10_000).to_string(),
               "runMs": "10000", "booked": {"cpuMillis": booked.to_string()}, "cpuSeries": cpu_series(10, sixteenths)})
    };
    let records = [
        at("a", "small|over", 32, 1000),
        at("b", "big", 160, 0),
        at("c", "", 16, 0),
        at("d", "tie", 16, 0),
        at("e", "cut", 1, 0),
    ];
    let checked = check(&hot_series(), Some(&lines(&records)), 4).unwrap();
    assert_eq!((checked.hosts, checked.failed), (4, 3));
    let section = &checked.report[checked.report.find("\n## Work").unwrap()..];
    let expected = "\n## Work on the hosts over the bound\n\n5 records, 0 repeated, 0 with no start \
        and no run time. Each failed host's samples at or above 50% (measured over capacity: over \
        1.00), the minute before each; per class the minutes it ran in, its runs, the CPU they used \
        and were booked there and the CPU used above the booking, second by second.\n\
        \n### hot\n\n1 minutes over; records ran in 1 of them.\n\n\
        | class | minutes | runs | used core-s | booked core-s | used above booked core-s |\n\
        |---|--:|--:|--:|--:|--:|\n\
        | big | 1 | 1 | 100.00 | 0.00 | 100.00 |\n\
        | small\\|over | 1 | 1 | 20.00 | 10.00 | 10.00 |\n\
        | (none) | 1 | 1 | 10.00 | 0.00 | 10.00 |\n\
        | tie | 1 | 1 | 10.00 | 0.00 | 10.00 |\n\
        \n### mac\n\n1 minutes over; records ran in 0 of them.\n\n\
        | class | minutes | runs | used core-s | booked core-s | used above booked core-s |\n\
        |---|--:|--:|--:|--:|--:|\n";
    assert_eq!(section, expected);
    let none = check(&format!("{HEAD}{}", pressure("h", &["10"])), Some(""), 4).unwrap();
    assert!(
        none.report
            .ends_with("second by second.\n\nNo host failed with a sample over the percentile.\n"),
        "{}",
        none.report
    );
}

/// A host that answered one sample of many is judged by that sample alone: the rows it did not
/// answer are left out and counted, not failed.
#[test]
fn rows_a_host_did_not_answer_are_left_out_of_its_verdict() {
    let mut text = format!("{HEAD}{}", line(&at(0), "h", "\t5\t\t\t\t"));
    for minute in 1..=30 {
        text.push_str(&line(&at(minute), "h", "\t\t\t\t\t"));
    }
    let checked = check(&text, None, 10).unwrap();
    assert_eq!((checked.hosts, checked.failed), (1, 0));
    assert!(
        checked
            .report
            .contains("| h | cpu some avg60 | 31 | 30 | 5.00% | 5.00% | 0 |"),
        "{}",
        checked.report
    );
}
