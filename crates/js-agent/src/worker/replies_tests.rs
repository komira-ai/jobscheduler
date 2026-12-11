use js_agent_wire::Taint;

use super::describe;
use crate::lifecycle::{Event, Finding};

fn taint(reason: &str, check: Option<&str>, run: Option<&str>) -> Taint {
    Taint {
        reason: reason.to_owned(),
        run_id: run.map(str::to_owned),
        check: check.map(str::to_owned),
    }
}

fn tainted(taint: Taint, detail: Option<&str>) -> Event {
    Event::Tainted {
        taint,
        detail: detail.map(str::to_owned),
    }
}

/// Asserts the line of a new taint for each combination of what the taint and the finding
/// have: the reason alone, with the check, with the run, with both, and with a detail after
/// them. It catches a line that is the debug text of the event, one that leaves a part out
/// or keeps a part that is not there.
#[test]
fn a_new_taint_is_one_line_with_the_reason_the_check_the_run_and_the_detail() {
    let events = [
        tainted(taint("check-owed", None, None), None),
        tainted(taint("cleanup-failed", Some("scratch-failed"), None), None),
        tainted(taint("host-job", None, Some("r1")), None),
        tainted(
            taint("residue", Some("process-as-job-user"), Some("r1")),
            None,
        ),
        tainted(
            taint("residue", Some("process-as-job-user"), Some("r1")),
            Some("pid 41 (sleep, state S) is running after job r1"),
        ),
        tainted(taint("unchecked", None, None), Some("no /proc")),
    ];
    assert_eq!(
        describe(&events),
        [
            "tainted: check-owed",
            "tainted: cleanup-failed (check scratch-failed)",
            "tainted: host-job (run r1)",
            "tainted: residue (check process-as-job-user, run r1)",
            "tainted: residue (check process-as-job-user, run r1): pid 41 (sleep, state S) \
             is running after job r1",
            "tainted: unchecked: no /proc",
        ]
    );
}

/// Asserts that the detail of a taint is one line whatever the host called a process or a
/// mount: each control character, a line break included, is a space. It catches a log line
/// that a name with a newline splits in two.
#[test]
fn the_detail_of_a_taint_is_one_line() {
    let event = tainted(taint("residue", None, None), Some("comm a\nb\r\x1b[0m\tz"));
    assert_eq!(describe(&[event]), ["tainted: residue: comm a b  [0m z"]);
}

/// Asserts that every other event is still its debug text after `job: `. It catches a change
/// of the lines the log and the tests already read.
#[test]
fn another_event_is_its_debug_text() {
    let finding = Finding {
        run_id: Some("r1".to_owned()),
        code: "kernel-module-changed",
        message: "loaded zram".to_owned(),
    };
    let lines = describe(&[Event::Finding(finding)]);
    assert_eq!(
        lines,
        [
            "job: Finding(Finding { run_id: Some(\"r1\"), code: \"kernel-module-changed\", \
          message: \"loaded zram\" })"
        ]
    );
}

/// A job's booking of a quarter core and 16 GiB, with its sizing when `sized`.
fn quarter_core(sized: bool) -> crate::lifecycle::JobBooking {
    crate::lifecycle::JobBooking {
        cpu_millis: 250,
        memory_bytes: 16 << 30,
        sizing: sized.then(|| js_agent_wire::StartSizing {
            class: Some("root.crates.js-sched.js-sched".to_owned()),
            cpu: js_agent_wire::BookedFrom::Class,
            memory: js_agent_wire::BookedFrom::Cold,
        }),
    }
}

/// Asserts the whole line of a job's result, word for word: the booking, the size class and
/// the sources of the CPU and the memory, what the group used (its swap peak among it), and its
/// throttle counts with the throttled share in thousandths. It catches a result line without the booking or the
/// sizing beside the usage (the roll-out compares them per class), a share that is not the
/// throttled periods over all periods, and words out of their fixed order.
#[test]
fn a_result_is_one_line_of_its_booking_its_sizing_its_usage_and_its_throttled_share() {
    let usage = js_agent_wire::JobUsage {
        peak_memory_bytes: 3 << 30,
        cpu_usage_usec: 12_300_000,
        cpu_throttle: Some(js_agent_wire::CpuThrottle {
            periods: 5597,
            throttled_periods: 5585,
        }),
        cpu_pressure_some_usec: Some(9_000_000),
        cpu_peak: Some(js_agent_wire::CpuPeak {
            millicores: 20_000,
            window_usec: 5_000_000,
        }),
        peak_swap_bytes: Some(1 << 29),
        peak_open_files: None,
    };
    let event = Event::ResultReady {
        run_id: "k1-344439-0".to_owned(),
        booked: quarter_core(true),
        usage: Some(usage),
    };
    assert_eq!(
        describe(&[event]),
        [
            "job: result run=k1-344439-0 cpu_millis=250 memory_bytes=17179869184 \
             class=root.crates.js-sched.js-sched cpu_from=class memory_from=cold \
             cpu_usage_usec=12300000 peak_memory_bytes=3221225472 cpu_periods=5597 \
             cpu_throttled_periods=5585 throttled_permille=997 cpu_pressure_some_usec=9000000 \
             cpu_peak_millicores=20000 peak_swap_bytes=536870912"
        ]
    );
}

/// Asserts that what is not known is `-` and never a zero: a result with no usage (a job that
/// never ran) and no sizing (a run start, an older server), and a usage without throttle
/// counts. It catches an unknown written as a measured 0, which would read as a job its host
/// never throttled.
#[test]
fn what_a_result_does_not_know_is_a_dash() {
    let unknown = Event::ResultReady {
        run_id: "r1".to_owned(),
        booked: quarter_core(false),
        usage: None,
    };
    let unthrottled = Event::ResultReady {
        run_id: "r2".to_owned(),
        booked: quarter_core(false),
        usage: Some(js_agent_wire::JobUsage {
            peak_memory_bytes: 1,
            cpu_usage_usec: 2,
            cpu_throttle: None,
            cpu_pressure_some_usec: None,
            cpu_peak: None,
            peak_swap_bytes: None,
            peak_open_files: None,
        }),
    };
    assert_eq!(
        describe(&[unknown, unthrottled]),
        [
            "job: result run=r1 cpu_millis=250 memory_bytes=17179869184 class=- cpu_from=- \
             memory_from=- cpu_usage_usec=- peak_memory_bytes=- cpu_periods=- \
             cpu_throttled_periods=- throttled_permille=- cpu_pressure_some_usec=- cpu_peak_millicores=- \
             peak_swap_bytes=-",
            "job: result run=r2 cpu_millis=250 memory_bytes=17179869184 class=- cpu_from=- \
             memory_from=- cpu_usage_usec=2 peak_memory_bytes=1 cpu_periods=- \
             cpu_throttled_periods=- throttled_permille=- cpu_pressure_some_usec=- cpu_peak_millicores=- \
             peak_swap_bytes=-",
        ]
    );
}

/// Asserts the class word of a result line for each kind of class: a one-word class as it is
/// (slashes and a colon kept), a build target's full name with its kind words in double
/// quotes as sent, a `"` and a `\` in a class escaped by a `\`, and a class that is `-` quoted
/// so it does not read as no class. Catches a class whose spaces would split it into words
/// the replay reads as other fields, and a class cut, lowered or hashed in the journal.
#[test]
fn a_result_line_names_the_class_whole_quoting_one_that_is_not_one_word() {
    let line = |class: &str| {
        let mut booked = quarter_core(false);
        booked.sizing = Some(js_agent_wire::StartSizing {
            class: Some(class.to_owned()),
            cpu: js_agent_wire::BookedFrom::Class,
            memory: js_agent_wire::BookedFrom::Cold,
        });
        let event = Event::ResultReady {
            run_id: "r1".to_owned(),
            booked,
            usage: None,
        };
        describe(&[event]).remove(0)
    };
    let word = |line: String| {
        let (_, after) = line.split_once(" class=").unwrap();
        let (class, _) = after.split_once(" cpu_from=class").unwrap();
        class.to_owned()
    };
    for (class, written) in [
        ("cell//pkg:name", "cell//pkg:name"),
        (
            "komira//src/json:json mojo_compile build",
            "\"komira//src/json:json mojo_compile build\"",
        ),
        ("say \"hi\" a\\b", "\"say \\\"hi\\\" a\\\\b\""),
        ("-", "\"-\""),
    ] {
        assert_eq!(word(line(class)), written, "{class}");
    }
}

/// Asserts that the line of a start carries its booking and its sizing beside its timeline,
/// and is followed by the line of its step durations, which for a start with no stamps says
/// `-` for each figure. It catches a start line that says when the job started but not what it
/// booked or where the booking came from.
#[test]
fn a_start_is_logged_with_its_booking_and_its_sizing() {
    let event = Event::Started {
        run_id: "r1".to_owned(),
        timeline: crate::lifecycle::StartTimeline::default(),
        booked: quarter_core(true),
    };
    assert_eq!(
        describe(&[event]),
        [
            "job: Started { run_id: \"r1\", timeline: StartTimeline { received_ms: 0, \
             placed_at_ms: None, received_at_ms: None, steps: [], runtime: [], lookup: None }, booked: \
             JobBooking { cpu_millis: 250, memory_bytes: 17179869184, sizing: Some(StartSizing \
             { class: Some(\"root.crates.js-sched.js-sched\"), cpu: Class, memory: Cold }) } }",
            "job: start run=r1 placed_to_received_ms=- start_ms=-",
        ]
    );
}

/// Asserts that the line of a start carries the stamps of the lookup it waited on with the
/// two spans they give, under the start's id (a job's id for a job start, the key that joins
/// it with the server's line of the job): asked at 1000, begun at 1030 and ended at 1075 is
/// 30 in the pool's queue and 45 to open. A clock that stepped back gives spans of 0, not a
/// wrapped number. Catches a start line without its lookup, and spans that are not the
/// stamps' differences.
#[test]
fn a_start_is_logged_with_the_stamps_of_its_lookup() {
    let started = |queued_at_ms, started_at_ms, ended_at_ms| Event::Started {
        run_id: "job-7".to_owned(),
        timeline: crate::lifecycle::StartTimeline {
            lookup: Some(crate::lifecycle::LookupStamps {
                queued_at_ms,
                started_at_ms,
                ended_at_ms,
            }),
            ..crate::lifecycle::StartTimeline::default()
        },
        booked: crate::lifecycle::JobBooking::default(),
    };
    assert_eq!(
        describe(&[started(1000, 1030, 1075), started(1030, 1000, 990)]),
        [
            "job: Started { run_id: \"job-7\", timeline: StartTimeline { received_ms: 0, \
             placed_at_ms: None, received_at_ms: None, steps: [], runtime: [], lookup: \
             Some(LookupStamps { queued_at_ms: 1000, started_at_ms: 1030, ended_at_ms: 1075, \
             queue_ms: 30, open_ms: 45 }) }, booked: JobBooking { cpu_millis: 0, \
             memory_bytes: 0, sizing: None } }",
            "job: start run=job-7 placed_to_received_ms=- start_ms=-",
            "job: Started { run_id: \"job-7\", timeline: StartTimeline { received_ms: 0, \
             placed_at_ms: None, received_at_ms: None, steps: [], runtime: [], lookup: \
             Some(LookupStamps { queued_at_ms: 1030, started_at_ms: 1000, ended_at_ms: 990, \
             queue_ms: 0, open_ms: 0 }) }, booked: JobBooking { cpu_millis: 0, \
             memory_bytes: 0, sizing: None } }",
            "job: start run=job-7 placed_to_received_ms=- start_ms=-",
        ]
    );
}

/// The event of a start of `run_id` placed at `placed_at_ms` and arrived at `received_at_ms`
/// (Unix time), whose steps were done at `steps` after its arrival.
fn started_with(
    run_id: &str,
    (placed_at_ms, received_at_ms): (Option<u64>, Option<u64>),
    steps: &[(&'static str, u64)],
) -> Event {
    Event::Started {
        run_id: run_id.to_owned(),
        timeline: crate::lifecycle::StartTimeline {
            received_ms: 7_000,
            placed_at_ms,
            received_at_ms,
            steps: steps.to_vec(),
            ..crate::lifecycle::StartTimeline::default()
        },
        booked: crate::lifecycle::JobBooking::default(),
    }
}

/// Asserts the line of a start's step durations, one per start after its own line: the time
/// from the placement to the arrival (450 ms), each step's time since the step before it, the
/// first since the arrival (taken 2, admitted 3, dirs 25, ready 1, created 159), and the time
/// from the arrival to the last step (190). A host whose clock is behind the server's gives a
/// negative placement-to-arrival figure, not a wrapped one; a step marked before the step
/// before it gives 0; a start with no Unix time on the host, or none from the server, says `-`
/// there. It catches durations that are the steps' offsets from the arrival and not their
/// differences, a total that is not the last step's offset, and a skew that wraps.
#[test]
fn a_start_is_followed_by_the_line_of_its_step_durations() {
    let steps = [
        ("taken", 2),
        ("admitted", 5),
        ("dirs", 30),
        ("ready", 31),
        ("created", 190),
    ];
    let events = [
        started_with("job-1", (Some(1_000_000), Some(1_000_450)), &steps),
        started_with(
            "job-2",
            (Some(1_000_500), Some(1_000_200)),
            &[("taken", 10), ("admitted", 4)],
        ),
        started_with("job-3", (Some(1_000_000), None), &[("taken", 1)]),
        started_with("job-4", (None, Some(1_000_000)), &[]),
    ];
    let lines = describe(&events);
    let durations: Vec<&str> = lines
        .iter()
        .skip(1)
        .step_by(2)
        .map(String::as_str)
        .collect();
    assert_eq!(
        durations,
        [
            "job: start run=job-1 placed_to_received_ms=450 taken_ms=2 admitted_ms=3 dirs_ms=25 \
             ready_ms=1 created_ms=159 start_ms=190",
            "job: start run=job-2 placed_to_received_ms=-300 taken_ms=10 admitted_ms=0 start_ms=4",
            "job: start run=job-3 placed_to_received_ms=- taken_ms=1 start_ms=1",
            "job: start run=job-4 placed_to_received_ms=- start_ms=-",
        ]
    );
    assert_eq!(lines.len(), 8);
    assert!(
        lines[0].starts_with("job: Started { run_id: \"job-1\""),
        "{}",
        lines[0]
    );
}
