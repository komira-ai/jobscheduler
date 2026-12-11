//! Tests of a job's result and the retention sweep.

use super::*;
use crate::suite::full_spec;

fn at(secs: u64) -> StoreTime {
    StoreTime::from_duration(Duration::from_secs(secs))
}

/// The stream lengths every output of these tests reports.
const LENGTHS: LogLengths = LogLengths {
    stdout_bytes: 2_621_440,
    stderr_bytes: 100,
    stdout_dropped: 0,
    stderr_dropped: 7,
};

fn job(text: &str, state: JobState, retention_ends: Option<StoreTime>) -> JobRecord {
    JobRecord {
        id: JobId::parse(text).expect("an id"),
        spec: full_spec(),
        priority: 0,
        state,
        submitted_at: at(1),
        placed_at: Some(at(2)),
        started_at: Some(at(3)),
        ended_at: None,
        host: None,
        cancel_requested: false,
        cancel_requested_at: None,
        result: None,
        retention_ends,
        deadline_floor: None,
        client: None,
        failed_prepares: 0,
        prepare_bars: std::collections::BTreeMap::new(),
        held_refusals: Vec::new(),
        capacity_refusals: Vec::new(),
        input_refusals: Vec::new(),
        queue: crate::QueueTrail::default(),
        carried: crate::codec::Carried::default(),
        start_failure_detail: None,
        lost_cause: None,
        retry_memory_bytes: None,
        class: crate::JobClass::Default,
        attempt: crate::AttemptTrail::default(),
    }
}

fn output(stdout: &str) -> Output {
    Output {
        stdout: stdout.to_owned(),
        stderr: "err".to_owned(),
        truncated: false,
        usage: Some(ResourceUsage {
            cpu_time: Duration::from_millis(1500),
            peak_memory_bytes: 4096,
            cpu_throttle: None,
            cpu_pressure_some: None,
            cpu_peak: None,
            peak_swap_bytes: None,
            peak_open_files: None,
        }),
        logs: Some(LENGTHS),
        cpu_series: Some(series()),
        memory_series: Some(memory_series()),
    }
}

fn series() -> CpuSeries {
    CpuSeries::new(4, vec![8, 16], 6_000_000, false).expect("a series")
}

fn memory_series() -> MemorySeries {
    MemorySeries::new(2, vec![300, 400], 6_000_000, false).expect("a series")
}

// Catches an end mapped to the wrong state or reason (a clean exit read as failed, a wall
// limit read as an exit, a cancel without its reason, a host-memory kill read as the job's
// own memory stop or a plain exit), an exit code dropped or invented, the reported stream
// lengths or CPU or memory series dropped, a result made for a job lost or failed to start,
// and a lost cause kept on an end other than a silent host's, or not kept on that one.
#[test]
fn every_end_has_its_state_and_its_result() {
    let cases = [
        (
            JobEnd::Exited {
                exit_code: 0,
                output: output("ok"),
            },
            JobState::Succeeded,
            Some((ResultReason::Exit, Some(0))),
        ),
        (
            JobEnd::Exited {
                exit_code: 3,
                output: output("ok"),
            },
            JobState::Failed,
            Some((ResultReason::Exit, Some(3))),
        ),
        (
            JobEnd::WallLimit {
                exit_code: Some(137),
                output: output("ok"),
            },
            JobState::Failed,
            Some((ResultReason::WallLimit, Some(137))),
        ),
        (
            JobEnd::Memory {
                exit_code: None,
                output: output("ok"),
            },
            JobState::Failed,
            Some((ResultReason::Memory, None)),
        ),
        (
            JobEnd::HostMemory {
                exit_code: Some(137),
                output: output("ok"),
            },
            JobState::Failed,
            Some((ResultReason::HostMemory, Some(137))),
        ),
        (
            JobEnd::Cancelled {
                exit_code: Some(143),
                output: output("ok"),
            },
            JobState::Cancelled,
            Some((ResultReason::Cancelled, Some(143))),
        ),
        (JobEnd::Lost, JobState::Lost, None),
        (JobEnd::HostSilent, JobState::Lost, None),
        (
            JobEnd::FailedToStart(StartFailure::StartTimeout),
            JobState::FailedToStart(StartFailure::StartTimeout),
            None,
        ),
    ];
    let retention = Retention::new(Duration::from_secs(60)).expect("a window");
    for (end, state, said) in cases {
        assert_eq!(end.state(), state, "{end:?}");
        let record = ended(
            job("e", JobState::Running, None),
            end.clone(),
            at(9),
            retention,
        );
        assert_eq!(record.state, state, "{end:?}");
        assert_eq!(record.ended_at, Some(at(9)), "{end:?}");
        assert_eq!(record.retention_ends, Some(at(69)), "{end:?}");
        let cause = matches!(end, JobEnd::HostSilent).then_some(LostCause::HostSilent);
        assert_eq!(record.lost_cause, cause, "{end:?}");
        let got = record
            .result
            .as_ref()
            .map(|result| (result.reason, result.exit_code));
        assert_eq!(got, said, "{end:?}");
        if let Some(result) = record.result {
            assert_eq!(
                result,
                JobResult {
                    exit_code: result.exit_code,
                    reason: result.reason,
                    stdout_tail: "ok".to_owned(),
                    stderr_tail: "err".to_owned(),
                    truncated: false,
                    timing: JobTiming {
                        queued_at: at(1),
                        placed_at: Some(at(2)),
                        started_at: Some(at(3)),
                        ended_at: at(9),
                    },
                    usage: Some(ResourceUsage {
                        cpu_time: Duration::from_millis(1500),
                        peak_memory_bytes: 4096,
                        cpu_throttle: None,
                        cpu_pressure_some: None,
                        cpu_peak: None,
                        peak_swap_bytes: None,
                        peak_open_files: None,
                    }),
                    logs: Some(LENGTHS),
                    cpu_series: Some(series()),
                    memory_series: Some(memory_series()),
                    input_failure: None,
                },
                "{end:?}"
            );
        }
    }
}

// Catches an agent's refusal kept without its code (or with it as a result), its failure
// read as another, an input failure read as the job's own end (its reason, its code or
// its exit code lost), and a code kept on an end that has none.
#[test]
fn a_refusal_keeps_its_code_and_an_input_failure_its_reason() {
    let retention = Retention::new(Duration::from_secs(60)).expect("a window");
    let end = |end: JobEnd| ended(job("e", JobState::Starting, None), end, at(9), retention);
    for failure in [StartFailure::InputUnavailable, StartFailure::AgentRefused] {
        let refused = end(JobEnd::Refused {
            failure,
            detail: "input-not-allowed".to_owned(),
        });
        assert_eq!(refused.state, JobState::FailedToStart(failure));
        assert_eq!(
            refused.start_failure_detail.as_deref(),
            Some("input-not-allowed")
        );
        assert_eq!(refused.result, None);
    }
    let failed = end(JobEnd::InputFailed {
        exit_code: Some(0),
        input_failure: "input-unreadable".to_owned(),
        output: output("ok"),
    });
    assert_eq!(failed.state, JobState::Failed);
    assert_eq!(failed.start_failure_detail, None);
    let result = failed.result.expect("a result");
    assert_eq!(
        (
            result.reason,
            result.exit_code,
            result.input_failure.as_deref()
        ),
        (ResultReason::InputFailed, Some(0), Some("input-unreadable"))
    );
    let timed_out = end(JobEnd::FailedToStart(StartFailure::StartTimeout));
    assert_eq!(timed_out.start_failure_detail, None);
}

// Catches a cap that is not enforced, one that keeps the head instead of the tail, a cut
// that splits a character, a tail at the cap read as cut, and a flag the host set that
// the store drops.
#[test]
fn a_tail_is_cut_to_its_last_bytes_on_a_character_boundary() {
    let at_cap = "a".repeat(MAX_LOG_STREAM_LEN);
    assert_eq!(tail_of(at_cap.clone()), (at_cap.clone(), false));
    assert_eq!(tail_of(String::new()), (String::new(), false));

    // One byte over, with the first character two bytes long: the cut would fall inside
    // it, so it moves to the character after, and the last character (three bytes) is
    // kept whole.
    let body = "a".repeat(MAX_LOG_STREAM_LEN - 4);
    let over = format!("é{body}€");
    assert_eq!(over.len(), MAX_LOG_STREAM_LEN + 1);
    let (kept, cut) = tail_of(over);
    assert_eq!(kept, format!("{body}€"));
    assert!(cut);
    assert!(kept.len() <= MAX_LOG_STREAM_LEN);

    // One byte over, all one byte long: exactly the cap is kept.
    let (kept, cut) = tail_of(format!("x{at_cap}"));
    assert_eq!((kept, cut), (at_cap, true));

    // The host's own flag is kept when nothing is cut here.
    let flagged = Output {
        truncated: true,
        ..output("short")
    };
    let end = JobEnd::Exited {
        exit_code: 0,
        output: flagged,
    };
    let record = ended(
        job("t", JobState::Running, None),
        end,
        at(9),
        Retention::DEFAULT,
    );
    assert_eq!(record.result.map(|result| result.truncated), Some(true));
}

// Catches a window below the minimum (zero included) accepted, the minimum itself refused,
// and a default other than seven days.
#[test]
fn a_window_is_at_least_a_minute_and_seven_days_by_default() {
    assert_eq!(
        Retention::new(Duration::ZERO),
        Err(RetentionError {
            window: Duration::ZERO
        })
    );
    let just_under = Duration::from_secs(60) - Duration::from_nanos(1);
    assert_eq!(
        Retention::new(just_under),
        Err(RetentionError { window: just_under })
    );
    assert_eq!(
        Retention::new(Duration::from_secs(60)).map(Retention::window),
        Ok(Duration::from_secs(60))
    );
    assert_eq!(Retention::default().window(), Duration::from_secs(604_800));
    assert_eq!(
        RetentionError {
            window: Duration::ZERO
        }
        .to_string(),
        "a retention window of 0ns is shorter than the minimum of one minute"
    );
}

// Catches a sweep that lists a job one instant early, misses one at its end, lists one
// with no retention end, or reorders what it is given.
#[test]
fn the_sweep_lists_exactly_the_jobs_at_or_past_their_end() {
    let jobs = [
        job("late", JobState::Succeeded, Some(at(10))),
        job("live", JobState::Running, None),
        job("early", JobState::Failed, Some(at(5))),
        job("later", JobState::Cancelled, Some(at(11))),
    ];
    let ids = |texts: &[&str]| -> Vec<JobId> {
        texts
            .iter()
            .map(|text| JobId::parse(text).expect("an id"))
            .collect()
    };
    assert_eq!(sweep(&jobs, at(4)), ids(&[]));
    assert_eq!(sweep(&jobs, at(5)), ids(&["early"]));
    assert_eq!(sweep(&jobs, at(10)), ids(&["late", "early"]));
    assert_eq!(sweep(&jobs, at(u64::MAX)), ids(&["late", "early", "later"]));
}

// Catches a raise from the stored end (stored plus grace) instead of from the boot, a
// raise that lowers a later end, and one that gives a live job a retention end.
#[test]
fn a_raise_at_boot_lifts_an_earlier_end_to_the_boot_plus_the_grace() {
    let boot = at(1000);
    let early = job("early", JobState::Succeeded, Some(at(10)));
    assert_eq!(
        raised_at_boot(&early, boot),
        Some(JobRecord {
            retention_ends: Some(at(1120)),
            ..early.clone()
        })
    );
    let at_floor = job("floor", JobState::Succeeded, Some(at(1120)));
    assert_eq!(raised_at_boot(&at_floor, boot), None);
    let later = job("later", JobState::Succeeded, Some(at(5000)));
    assert_eq!(raised_at_boot(&later, boot), None);
    let live = job("live", JobState::Queued, None);
    assert_eq!(raised_at_boot(&live, boot), None);
}

// Catches a floor added to the stored one (stretching a wait on every boot), a floor
// that lowers a later one, and a floor on a job that waits for nothing: running, ended.
#[test]
fn a_floor_at_boot_is_the_boot_plus_the_grace_for_a_waiting_job_only() {
    let boot = at(1000);
    let floored = |state, floor| JobRecord {
        deadline_floor: floor,
        ..job("j", state, None)
    };
    for state in [JobState::Queued, JobState::Placed, JobState::Starting] {
        assert_eq!(
            floored_at_boot(&floored(state, None), boot),
            Some(floored(state, Some(at(1120)))),
            "{state:?}"
        );
        assert_eq!(
            floored_at_boot(&floored(state, Some(at(1119))), boot),
            Some(floored(state, Some(at(1120)))),
            "{state:?}: an earlier floor is raised to the boot plus the grace, not past it"
        );
        assert_eq!(floored_at_boot(&floored(state, Some(at(1120))), boot), None);
        assert_eq!(floored_at_boot(&floored(state, Some(at(9000))), boot), None);
    }
    for state in [
        JobState::Running,
        JobState::Succeeded,
        JobState::Lost,
        JobState::FailedToStart(StartFailure::NoCapacity),
    ] {
        assert_eq!(
            floored_at_boot(&floored(state, None), boot),
            None,
            "{state:?}"
        );
    }
}
// Catches the most a job held read from one measure alone (the group's peak, which counts the
// page cache a memory limit counts too, or the non-file series, which a poll may miss), and a
// result with neither read as holding something.
#[test]
fn the_most_memory_held_is_the_larger_of_the_groups_peak_and_the_series_peak() {
    let usage = |peak_memory_bytes| ResourceUsage {
        cpu_time: Duration::ZERO,
        peak_memory_bytes,
        cpu_throttle: None,
        cpu_pressure_some: None,
        cpu_peak: None,
        peak_swap_bytes: None,
        peak_open_files: None,
    };
    let series = |mib| MemorySeries::new(1, vec![1, mib, 2], 3_000_000, false);
    let cases = [
        (None, None, None),
        (Some(usage(5 << 20)), None, Some(5 << 20)),
        (None, series(7), Some(7 << 20)),
        (Some(usage(5 << 20)), series(7), Some(7 << 20)),
        (Some(usage(9 << 20)), series(7), Some(9 << 20)),
    ];
    for (usage, memory_series, most) in cases {
        let output = Output {
            usage,
            memory_series,
            ..Output::default()
        };
        assert_eq!(output.most_memory_bytes(), most, "{output:?}");
        let result = JobResult {
            exit_code: Some(137),
            reason: ResultReason::Memory,
            stdout_tail: String::new(),
            stderr_tail: String::new(),
            truncated: false,
            timing: JobTiming {
                queued_at: at(1),
                placed_at: None,
                started_at: None,
                ended_at: at(2),
            },
            usage: output.usage,
            logs: None,
            cpu_series: None,
            memory_series: output.memory_series.clone(),
            input_failure: None,
        };
        assert_eq!(result.most_memory_bytes(), most, "{result:?}");
    }
}
