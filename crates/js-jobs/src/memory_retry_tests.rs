//! The rule of a retry for memory: how much the next attempt books, and every end of the rule.

use std::collections::BTreeMap;

use js_state::StoreTime;
use js_types::Resources;

use super::*;
use crate::codec::Carried;
use crate::record::JobState;
use crate::suite::{full_spec, job_id};
use crate::{AttemptTrail, JobSpec, QueueTrail};

const GIB: u64 = 1 << 30;

/// A running job that needs `needs`, an earlier retry for memory having asked for `asked`.
fn job(needs: Needs, asked: Option<u64>) -> JobRecord {
    JobRecord {
        id: job_id("job-a"),
        spec: JobSpec {
            needs,
            ..full_spec()
        },
        priority: 0,
        state: JobState::Running,
        submitted_at: StoreTime::default(),
        placed_at: None,
        started_at: None,
        ended_at: None,
        host: None,
        cancel_requested: false,
        cancel_requested_at: None,
        result: None,
        start_failure_detail: None,
        lost_cause: None,
        retry_memory_bytes: asked,
        retention_ends: None,
        deadline_floor: None,
        client: None,
        failed_prepares: 0,
        prepare_bars: BTreeMap::new(),
        held_refusals: Vec::new(),
        capacity_refusals: Vec::new(),
        queue: QueueTrail::default(),
        attempt: AttemptTrail::default(),
        queue_from: None,
        queue_lead_secs: 0,
        rerun_taken: false,
        carried: Carried::default(),
    }
}

/// What a job that names `cpu` millicores and `memory` bytes needs.
fn shape(cpu: u64, memory: u64) -> Needs {
    Needs::Shape(Resources::new(cpu, memory, 0, None).expect("resources"))
}

/// A share of the host that books `memory` bytes.
fn booking(memory: u64) -> Booked {
    Booked::Shape {
        cpu_millis: 1000,
        memory_bytes: memory,
        disk_bytes: 0,
        accelerators: 0,
    }
}

// Catches a step other than twice the larger of the booking and what was held, one that ignores
// what was held, and one that overflows at the largest booking.
#[test]
fn the_next_booking_is_twice_the_larger_of_the_booking_and_what_it_held() {
    let cases = [
        (GIB, None, 2 * GIB),
        (GIB, Some(GIB / 2), 2 * GIB),
        (GIB, Some(3 * GIB / 2), 3 * GIB),
        (0, Some(GIB), 2 * GIB),
        (0, None, 0),
        (u64::MAX, None, u64::MAX),
        (u64::MAX / 2 + 1, None, u64::MAX),
    ];
    for (booked, held, next) in cases {
        assert_eq!(after_kill(booked, held), next, "{booked} {held:?}");
    }
}

// Catches a kill of a history-sized job that is not run again, one run again at no more memory,
// and a first kill held to an earlier floor it never had: the job leaves its memory (and its CPU,
// or names the CPU alone) to the history, held at least its booking or reported nothing held.
#[test]
fn a_history_sized_job_killed_at_or_above_its_booking_runs_again_with_more() {
    let cases = [
        (shape(0, 0), None, None, 4 * GIB, 8 * GIB),
        (shape(1500, 0), None, Some(4 * GIB), 4 * GIB, 8 * GIB),
        (shape(0, 0), None, Some(6 * GIB), 4 * GIB, 12 * GIB),
        (
            shape(0, 0),
            Some(8 * GIB),
            Some(8 * GIB + 1),
            8 * GIB,
            16 * GIB + 2,
        ),
        (shape(0, 0), Some(8 * GIB), None, 9 * GIB, 18 * GIB),
        (shape(0, 0), None, Some(GIB), 0, 2 * GIB),
    ];
    for (needs, asked, held, booked, at_least) in cases {
        let job = job(needs, asked);
        assert_eq!(
            memory_retry(&job, booking(booked), held),
            MemoryRetry::Retry { booked, at_least },
            "{asked:?} {held:?} {booked}"
        );
    }
}

// Catches a booking the client gave changed by the service: a job that names its memory (with or
// without its CPU), and one that books the whole host, end at their first kill.
#[test]
fn a_job_that_names_its_memory_or_books_the_whole_host_ends_at_its_kill() {
    let cases = [
        (shape(0, 2 * GIB), booking(2 * GIB)),
        (shape(1500, 2 * GIB), booking(2 * GIB)),
        (Needs::WholeHost, Booked::WholeHost),
        (Needs::WholeHost, booking(2 * GIB)),
        (shape(0, 0), Booked::WholeHost),
    ];
    for (needs, booked) in cases {
        let job = job(needs.clone(), None);
        assert_eq!(
            memory_retry(&job, booked, Some(4 * GIB)),
            MemoryRetry::End(MemoryEnd::Named),
            "{needs:?} {booked:?}"
        );
    }
}

// Catches a kill below its booking (a limit the job set itself) run again, which would double the
// booking up to the largest host for a limit no booking moves; a kill exactly at its booking is
// the booking's.
#[test]
fn a_kill_below_the_booking_ends_the_job() {
    let job = job(shape(0, 0), None);
    assert_eq!(
        memory_retry(&job, booking(4 * GIB), Some(4 * GIB - 1)),
        MemoryRetry::End(MemoryEnd::BelowBooking {
            booked: 4 * GIB,
            held: 4 * GIB - 1,
        })
    );
    assert!(matches!(
        memory_retry(&job, booking(4 * GIB), Some(4 * GIB)),
        MemoryRetry::Retry { .. }
    ));
}

// Catches the bound: an attempt booked less than the last kill asked for (the most a host has)
// ends the job, so retries stop once the booking stops growing; one booked exactly what was asked
// for runs again.
#[test]
fn an_attempt_booked_less_than_the_last_kill_asked_for_ends_the_job() {
    let job = job(shape(0, 0), Some(16 * GIB));
    assert_eq!(
        memory_retry(&job, booking(12 * GIB), None),
        MemoryRetry::End(MemoryEnd::NoLargerHost {
            booked: 12 * GIB,
            asked: 16 * GIB,
        })
    );
    assert_eq!(
        memory_retry(&job, booking(16 * GIB), None),
        MemoryRetry::Retry {
            booked: 16 * GIB,
            at_least: 32 * GIB,
        }
    );
}

// Catches a retry with nothing to step up from (no booking, nothing held) and one at a booking no
// doubling passes, either of which would run the job again at the same size.
#[test]
fn a_booking_that_cannot_grow_ends_the_job() {
    let job = job(shape(0, 0), None);
    assert_eq!(
        memory_retry(&job, booking(0), None),
        MemoryRetry::End(MemoryEnd::Unbooked)
    );
    assert_eq!(
        memory_retry(&job, booking(0), Some(0)),
        MemoryRetry::End(MemoryEnd::Unbooked)
    );
    assert_eq!(
        memory_retry(&job, booking(u64::MAX), None),
        MemoryRetry::End(MemoryEnd::NoLargerHost {
            booked: u64::MAX,
            asked: u64::MAX,
        })
    );
}

// Catches the bound counted wrong: from a 1 GiB booking on hosts of 256 GiB, a job that every
// attempt kills runs 9 attempts with growing bookings (each the step the last asked for, held at
// the host) and the 10th kill, at the host's whole memory again, ends it.
#[test]
fn a_job_no_host_fits_ends_after_the_doublings_to_the_largest_host() {
    let host = 256 * GIB;
    let mut job = job(shape(0, 0), None);
    let mut booked = GIB;
    let mut bookings = Vec::new();
    loop {
        bookings.push(booked);
        match memory_retry(&job, booking(booked), Some(booked)) {
            MemoryRetry::Retry { at_least, .. } => {
                job.retry_memory_bytes = Some(at_least);
                booked = at_least.min(host);
            }
            MemoryRetry::End(why) => {
                assert_eq!(
                    why,
                    MemoryEnd::NoLargerHost {
                        booked: host,
                        asked: 2 * host,
                    }
                );
                break;
            }
        }
    }
    let gib: Vec<u64> = bookings.iter().map(|bytes| bytes / GIB).collect();
    assert_eq!(gib, [1, 2, 4, 8, 16, 32, 64, 128, 256, 256]);
}
