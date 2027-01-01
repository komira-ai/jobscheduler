use super::*;

/// A run that arrives at `arrive_ms` of class `class`, ran `wall_ms`, with nothing else known:
/// exit 0, asked nothing, booked a core and 1 GiB, on host 0.
pub(crate) fn run(arrive_ms: u64, wall_ms: u64, class: u32) -> Run {
    Run {
        arrive_ms,
        wait_ms: 0,
        start_ms: 0,
        wall_ms,
        end: RunEnd::Ok,
        class,
        target: None,
        kind: None,
        client: 0,
        priority: 0,
        asked_milli: 0,
        asked_mib: 0,
        wall_limit_secs: 3600,
        booked_milli: 1000,
        booked_mib: 1024,
        host: 0,
        cpu_usec: 0,
        peak_mib: 0,
        peak_swap_mib: None,
        cpu_series: None,
        memory_series: None,
        waited_usec: None,
    }
}

/// Runs of two hosts, one with a memory cap, and a name.
fn runs_of(runs: Vec<Run>) -> Runs {
    Runs {
        origin_ms: 1_798_416_000_000,
        window_ms: (3_600_000, 7_200_000),
        hosts: vec![
            Host {
                cpu_millis: 88_000,
                memory_bytes: 256 << 30,
                swap_bytes: 64 << 30,
                memory_cap_bytes: Some(250 << 30),
            },
            Host {
                cpu_millis: 112_000,
                memory_bytes: 384 << 30,
                swap_bytes: 0,
                memory_cap_bytes: None,
            },
        ],
        names: BTreeMap::from([(2, "mojo_compile".to_owned())]),
        runs,
    }
}

/// A run that carries every field, its series included.
fn full_run() -> Run {
    let mut memory = MemorySeries::new(2, vec![100, 2048, 4096], 5_500_000, true).unwrap();
    memory.counts_swap = true;
    Run {
        wait_ms: 1500,
        start_ms: 250,
        end: RunEnd::HostMemory,
        target: Some(1),
        kind: Some(2),
        client: 3,
        priority: -2,
        asked_milli: 4000,
        asked_mib: 8192,
        wall_limit_secs: 600,
        booked_milli: 4000,
        booked_mib: 8192,
        host: 1,
        cpu_usec: 9_000_000,
        peak_mib: 4096,
        peak_swap_mib: Some(12),
        cpu_series: CpuSeries::new(1, vec![16, 32, 8], 3_000_000, false),
        memory_series: Some(memory),
        waited_usec: Some(700_000),
        ..run(10, 5500, 0)
    }
}

#[test]
fn runs_read_back_what_was_written() {
    let unswapped = Run {
        memory_series: MemorySeries::new(1, Vec::new(), 0, false),
        ..run(20, 1, 4)
    };
    let runs = runs_of(vec![run(0, 10, 0), full_run(), unswapped]);
    let text = write(&runs);
    assert_eq!(parse(&text), Ok(runs));
}

#[test]
fn a_file_of_runs_is_written_as_its_header_and_its_lines_say() {
    let text = write(&runs_of(vec![full_run()]));
    let expected = "# js-cpu-replay runs 1\n\
                    # origin-ms 1798416000000\n\
                    # window-ms 3600000 7200000\n\
                    # host 88000 274877906944 68719476736 268435456000\n\
                    # host 112000 412316860416 0 -\n\
                    # name 2 mojo_compile\n\
                    10\t1500\t250\t5500\thost-memory\t0\t1\t2\t3\t-2\t4000\t8192\t600\t4000\t8192\t1\t\
                    9000000\t4096\t12\t1:3000000:whole:16,32,8\t2:5500000:partial:swap:100,2048,4096\t700000\n";
    assert_eq!(text, expected);
}

#[test]
fn a_run_line_of_the_first_version_without_its_waiting_reads_as_waiting_not_known() {
    let text = write(&runs_of(vec![full_run()]));
    let first = text.replace("\t700000\n", "\n");
    assert_eq!(
        first.lines().last().unwrap().split('\t').count(),
        FIELDS - 1
    );
    let runs = parse(&first).unwrap();
    let expected = Run {
        waited_usec: None,
        ..full_run()
    };
    assert_eq!(runs.runs, [expected]);
}

#[test]
fn every_end_reads_back_as_its_word() {
    for end in RunEnd::ALL {
        let runs = runs_of(vec![Run {
            end,
            ..run(0, 1, 0)
        }]);
        assert_eq!(parse(&write(&runs)).unwrap().runs[0].end, end);
    }
    let words: Vec<&str> = RunEnd::ALL.iter().map(|end| end.word()).collect();
    assert_eq!(
        words,
        ["ok", "failed", "memory", "host-memory", "cancelled"]
    );
}

#[test]
fn a_file_with_no_host_name_or_run_reads_as_empty() {
    let runs = Runs {
        origin_ms: 5,
        window_ms: (0, 0),
        ..Runs::default()
    };
    assert_eq!(
        write(&runs),
        "# js-cpu-replay runs 1\n# origin-ms 5\n# window-ms 0 0\n"
    );
    assert_eq!(parse(&write(&runs)), Ok(runs));
}

/// The error of `text`.
fn error(text: &str) -> RunsError {
    parse(text).unwrap_err()
}

/// The error at line `line` saying `what`.
fn at(line: usize, what: &'static str) -> RunsError {
    RunsError::Line { line, what }
}

#[test]
fn a_file_without_the_header_does_not_read() {
    assert_eq!(error(""), RunsError::Header);
    assert_eq!(error("# js-cpu-replay trace 2\n"), RunsError::Header);
}

#[test]
fn an_origin_that_is_missing_or_not_one_number_does_not_read() {
    let what = "not `# origin-ms <n>`";
    for origin in ["", "# origin 5\n", "# origin-ms x\n", "# origin-ms 1 2\n"] {
        let text = format!("{HEADER}\n{origin}# window-ms 0 1\n");
        assert_eq!(error(&text), at(2, what), "{origin:?}");
    }
}

#[test]
fn a_window_that_is_missing_not_two_numbers_or_backwards_does_not_read() {
    let what = "not `# window-ms <from> <to>` with from at or before to";
    for window in [
        "",
        "# window 0 1\n",
        "# window-ms 1\n",
        "# window-ms 0 y\n",
        "# window-ms 2 1\n",
    ] {
        let text = format!("{HEADER}\n# origin-ms 0\n{window}");
        assert_eq!(error(&text), at(3, what), "{window:?}");
    }
}

/// The header lines of a file with no host, at origin 0 and window 0 to 10.
const OPENING: &str = "# js-cpu-replay runs 1\n# origin-ms 0\n# window-ms 0 10\n";

#[test]
fn a_host_line_with_a_field_that_does_not_read_is_refused() {
    let good = ["1", "2", "3", "-"];
    for field in 0..good.len() {
        let mut fields = good;
        fields[field] = "x";
        let text = format!("{OPENING}# host {}\n", fields.join(" "));
        assert_eq!(error(&text), at(4, "not a host"), "field {field}");
    }
    let short = format!("{OPENING}# host 1 2 3\n");
    assert_eq!(error(&short), at(4, "not a host"));
}

#[test]
fn a_host_after_a_name_or_a_run_is_refused() {
    let after_name = format!("{OPENING}# name 0 kind\n# host 1 2 3 -\n");
    assert_eq!(error(&after_name), at(5, "a host after a name or a run"));
    let line = write(&runs_of(vec![run(0, 1, 0)]));
    let line = line.lines().last().unwrap();
    let after_run = format!("{OPENING}{line}\n# host 1 2 3 -\n");
    assert_eq!(error(&after_run), at(5, "a host after a name or a run"));
}

#[test]
fn a_name_that_does_not_read_or_follows_a_run_is_refused() {
    for name in ["# name kind\n", "# name x kind\n"] {
        assert_eq!(error(&format!("{OPENING}{name}")), at(4, "not a name"));
    }
    let line = write(&runs_of(vec![run(0, 1, 0)]));
    let line = line.lines().last().unwrap();
    let after_run = format!("{OPENING}{line}\n# name 0 kind\n");
    assert_eq!(error(&after_run), at(5, "a name after a run"));
}

/// The line of [`full_run`].
fn full_line() -> String {
    let text = write(&runs_of(vec![full_run()]));
    text.lines().last().unwrap().to_owned()
}

#[test]
fn a_run_with_a_field_that_does_not_read_is_refused() {
    let line = full_line();
    let fields: Vec<&str> = line.split('\t').collect();
    assert_eq!(fields.len(), FIELDS);
    for field in 0..FIELDS {
        let mut changed = fields.clone();
        changed[field] = "x";
        let text = format!("{OPENING}{}\n", changed.join("\t"));
        assert_eq!(error(&text), at(4, NOT_A_RUN), "field {field}");
    }
    // One field fewer is a line of the first version; two fewer, or one more, is no run.
    let short = format!("{OPENING}{}\n", fields[..FIELDS - 2].join("\t"));
    assert_eq!(error(&short), at(4, NOT_A_RUN));
    let long = format!("{OPENING}{}\t0\n", fields.join("\t"));
    assert_eq!(error(&long), at(4, NOT_A_RUN));
}

#[test]
fn a_run_that_arrives_before_the_line_above_is_refused() {
    let text = write(&runs_of(vec![run(5, 1, 0), run(5, 1, 0)]));
    let mut lines: Vec<String> = text.lines().map(str::to_owned).collect();
    let last = lines.len() - 1;
    lines[last] = lines[last].replacen('5', "4", 1);
    let text = lines.join("\n");
    assert_eq!(
        error(&text),
        at(lines.len(), "it arrives before the line above it")
    );
}

#[test]
fn a_memory_series_reads_only_when_well_formed() {
    assert_eq!(memory_series_of("-"), Some(None));
    let read = memory_series_of("4:100:whole:noswap:").unwrap().unwrap();
    assert_eq!(read, MemorySeries::new(4, Vec::new(), 100, false).unwrap());
    for text in [
        "4:100:whole:noswap",
        "4:100:half:noswap:1",
        "4:100:whole:maybe:1",
        "4:100:whole:noswap:1,x",
        "3:100:whole:noswap:1",
        "x:100:whole:noswap:1",
        "4:x:whole:noswap:1",
    ] {
        assert_eq!(memory_series_of(text), None, "{text}");
    }
}

#[test]
fn a_run_ends_after_its_arrival_wait_start_delay_and_wall_time() {
    assert_eq!(full_run().end_ms(), 10 + 1500 + 250 + 5500);
}

/// The error of the file of the one run `run`, and the number of its line.
fn error_of_run(run: Run) -> (RunsError, usize) {
    let text = write(&runs_of(vec![run]));
    (error(&text), text.lines().count())
}

#[test]
fn a_run_whose_end_passes_the_largest_time_is_refused_naming_the_field_that_takes_it_past() {
    let max = u64::MAX;
    let times = |arrive_ms, wait_ms, start_ms, wall_ms| Run {
        wait_ms,
        start_ms,
        ..run(arrive_ms, wall_ms, 0)
    };
    for (run, field) in [
        (
            times(max, 1, 0, 0),
            "wait_ms takes its end past u64::MAX ms",
        ),
        (
            times(max - 1, 1, 1, 0),
            "start_ms takes its end past u64::MAX ms",
        ),
        (
            times(max - 2, 1, 1, 1),
            "wall_ms takes its end past u64::MAX ms",
        ),
        (
            times(0, max, 0, 1),
            "wall_ms takes its end past u64::MAX ms",
        ),
    ] {
        let (error, line) = error_of_run(run);
        assert_eq!(error, at(line, field));
        assert_eq!(error.to_string(), format!("line {line}: {field}"));
    }
}

#[test]
fn a_run_that_ends_at_the_largest_time_reads() {
    let last = Run {
        wait_ms: 1,
        start_ms: 1,
        ..run(u64::MAX - 3, 1, 0)
    };
    let runs = parse(&write(&runs_of(vec![last]))).unwrap();
    assert_eq!(runs.runs[0].end_ms(), u64::MAX);
}

#[test]
fn a_run_made_in_code_whose_end_passes_the_largest_time_ends_after_every_other_run() {
    let past = Run {
        wait_ms: 2,
        ..run(u64::MAX - 1, 0, 0)
    };
    assert_eq!(past.end_ms(), u64::MAX);
}

#[test]
fn a_run_whose_cpu_or_memory_series_has_a_granularity_of_zero_is_refused() {
    let line = full_line();
    let fields: Vec<&str> = line.split('\t').collect();
    // The CPU series and the memory series, the two fields before the last.
    let (cpu, memory) = (FIELDS - 3, FIELDS - 2);
    assert_eq!(fields[cpu], "1:3000000:whole:16,32,8");
    assert_eq!(fields[memory], "2:5500000:partial:swap:100,2048,4096");
    for (field, zero) in [
        (cpu, "0:3000000:whole:16,32,8"),
        (memory, "0:5500000:partial:swap:100,2048,4096"),
    ] {
        let mut changed = fields.clone();
        changed[field] = zero;
        let text = format!("{OPENING}{}\n", changed.join("\t"));
        assert_eq!(error(&text), at(4, NOT_A_RUN), "field {field}");
    }
}

/// The arrivals of `runs`, in order.
fn arrivals(runs: &Runs) -> Vec<u64> {
    runs.runs.iter().map(|run| run.arrive_ms).collect()
}

#[test]
fn only_the_last_runs_of_each_class_target_and_kind_that_recur_are_kept_before_the_cut() {
    let with = |arrive_ms: u64, class: u32, target: Option<u32>, kind: Option<u32>| Run {
        target,
        kind,
        ..run(arrive_ms, 100, class)
    };
    let mut runs = runs_of(vec![
        // Class 1: three runs before the cut; the last two stay.
        with(0, 1, None, None),
        with(10, 1, None, None),
        with(20, 1, None, None),
        // Class 2: its first run is the third of its class to end, and stays as the only run
        // of target 5.
        with(30, 2, Some(5), None),
        with(40, 2, None, None),
        with(50, 2, None, None),
        // Kind 6: classes 3 and 4 recur in no later run, so their runs stay only as the kind's
        // last two.
        with(60, 3, None, Some(6)),
        with(70, 4, None, Some(6)),
        with(80, 4, None, Some(6)),
        // Class 7 recurs in no later run: its run goes.
        with(90, 7, None, None),
        // Ends at the cut (1000 + 100): kept whatever its class.
        with(1000, 1, None, None),
        // After the cut: class 2, target 5 and kind 6 recur.
        with(2000, 2, None, None),
        with(3000, 8, Some(5), None),
        with(4000, 9, None, Some(6)),
    ]);
    runs.keep_last_taught(1100, 2);
    assert_eq!(
        arrivals(&runs),
        [10, 20, 30, 40, 50, 70, 80, 1000, 2000, 3000, 4000]
    );
    // Keeping one: class 1's last, class 2's last and target 5's only run, and kind 6's last.
    runs.keep_last_taught(1100, 1);
    assert_eq!(arrivals(&runs), [20, 30, 50, 80, 1000, 2000, 3000, 4000]);
    // Keeping none drops every run before the cut.
    runs.keep_last_taught(1100, 0);
    assert_eq!(arrivals(&runs), [1000, 2000, 3000, 4000]);
}

#[test]
fn of_two_runs_that_end_together_the_later_in_the_file_is_kept() {
    let mut runs = runs_of(vec![run(0, 100, 1), run(0, 100, 1), run(5000, 100, 1)]);
    runs.runs[1].client = 7;
    runs.keep_last_taught(1000, 1);
    assert_eq!(arrivals(&runs), [0, 5000]);
    assert_eq!(runs.runs[0].client, 7);
}

#[test]
fn keeping_hosts_keeps_their_runs_and_numbers_them_again_in_order() {
    let mut runs = runs_of(Vec::new());
    let third = Host {
        cpu_millis: 4000,
        ..runs.hosts[0]
    };
    runs.hosts.push(third);
    runs.runs = (0..3)
        .map(|host| Run {
            host,
            ..run(u64::from(host), 100, host)
        })
        .collect();
    assert_eq!(runs.hosts_run_on(), BTreeSet::from([0, 1, 2]));
    runs.keep_hosts(&BTreeSet::from([0, 2, 9]));
    assert_eq!(
        runs.hosts
            .iter()
            .map(|host| host.cpu_millis)
            .collect::<Vec<_>>(),
        [88_000, 4000]
    );
    assert_eq!(
        runs.runs
            .iter()
            .map(|run| (run.class, run.host))
            .collect::<Vec<_>>(),
        [(0, 0), (2, 1)]
    );
    assert_eq!(runs.hosts_run_on(), BTreeSet::from([0, 1]));
    runs.keep_hosts(&BTreeSet::new());
    assert!(runs.hosts.is_empty() && runs.runs.is_empty());
}
