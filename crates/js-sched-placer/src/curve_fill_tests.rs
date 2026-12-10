//! How a fill compares, and from when a job's memory charge fits a host's memory charge
//! ([`HostCharge`]), on charges the tests write out slot by slot.

use js_sizing::{MEMORY_SLOTS, START_SLOTS};

use super::super::super::memory_room::HostCharge;
use super::Fill;

const GIB: u64 = 1 << 30;

/// A host of 100 GiB whose running jobs are charged `held` GiB for the first `slots` slots ahead
/// and nothing after, with nothing else in use.
fn host(held: u64, slots: usize) -> HostCharge {
    let mut jobs = vec![0; MEMORY_SLOTS];
    jobs[..slots].fill(held * GIB);
    HostCharge {
        jobs,
        leases: 0,
        residual: 0,
        limit: 100 * GIB,
    }
}

/// A job charged `gib` at every slot of its age.
fn job(gib: u64) -> Vec<u64> {
    vec![gib * GIB; MEMORY_SLOTS]
}

/// Asserts that a fill compares as the fraction it is: a third below a half, two quarters equal to
/// one half, and a limit of 0 read as 1, so nothing of nothing is empty and 5 of nothing is fuller
/// than 4 of 1. Catches a fill compared by what it uses alone, or by its limit alone, and one that
/// divides by a limit of 0.
#[test]
fn a_fill_compares_as_the_share_of_its_limit_it_takes() {
    assert!(Fill::new(1, 3) < Fill::new(1, 2));
    assert_eq!(Fill::new(2, 4), Fill::new(1, 2));
    assert!(Fill::new(3, 4) > Fill::new(2, 3));
    assert_eq!(Fill::new(0, 0), Fill::new(0, 5));
    assert!(Fill::new(5, 0) > Fill::new(4, 1));
    assert_eq!(
        Fill::new(1, 2).partial_cmp(&Fill::new(1, 2)),
        Some(std::cmp::Ordering::Equal)
    );
}

/// Asserts that a host's memory fill is its fullest slot of `H(k) + B(k)` of its schedulable
/// memory: 60 GiB held for 10 slots and a job of 30 GiB fill the host to 90 of its 100 GiB, the
/// same as a host holding 90 GiB with nothing added; and a job charged for fewer slots than the
/// host's charge reads nothing past its last slot, while a host with no slot at all reads its
/// leases and residual. Catches a fill of the host's charge alone, of the job's alone, or of the
/// host's charge at its emptiest slot.
#[test]
fn a_hosts_memory_fill_is_its_fullest_slot_with_the_job_added() {
    let busy = host(60, 10);
    assert_eq!(busy.fill(&job(30)), Fill::new(90 * GIB, 100 * GIB));
    assert_eq!(host(90, 10).fill(&[]), Fill::new(90 * GIB, 100 * GIB));
    assert_eq!(busy.fill(&[50 * GIB]), Fill::new(110 * GIB, 100 * GIB));
    let bare = HostCharge {
        jobs: Vec::new(),
        leases: GIB,
        residual: 2 * GIB,
        limit: 100 * GIB,
    };
    assert_eq!(bare.fill(&[]), Fill::new(3 * GIB, 100 * GIB));
}

/// A host of 100 GiB whose running jobs are charged 70 GiB at each slot ahead of `slots` and
/// nothing at the others, with nothing else in use.
fn held_at(slots: &[usize]) -> HostCharge {
    let mut charge = host(0, 0);
    for slot in slots {
        charge.jobs[*slot] = 70 * GIB;
    }
    charge
}

/// A job charged 40 GiB for its first `slots` slots and nothing after.
fn short(slots: usize) -> Vec<u64> {
    let mut charge = vec![0; MEMORY_SLOTS];
    charge[..slots].fill(40 * GIB);
    charge
}

/// Asserts the first slot from which a job's memory charge fits a host's: at once when it fits
/// now (60 GiB held, a job of 40); from the 20th slot when 70 GiB are held for the next 20 slots
/// (the boundary: 70 + 40 is over the 100 GiB, 0 + 40 is not), and from the last start slot when
/// they are held for all but it; from no slot of the first 128 s when the 70 GiB are held at every
/// slot ahead, nor when the job alone is above the host. A job's charge is shifted to its start:
/// beside 70 GiB held at slots 5 to 9 only, a job charged 40 GiB for its first 2 slots fits at
/// once, and one charged 40 GiB at every slot of its age only from the 10th. Catches a start read
/// from the host's charge now alone, one that does not shift the job's charge, and one that tells
/// a start past the first 128 s.
#[test]
fn a_jobs_memory_start_is_the_first_slot_from_which_it_fits_at_every_slot() {
    assert_eq!(host(60, 20).earliest(&job(40)), Some(0));
    assert_eq!(host(70, 20).earliest(&job(40)), Some(20));
    assert_eq!(
        host(70, START_SLOTS - 1).earliest(&job(40)),
        Some(START_SLOTS - 1)
    );
    assert_eq!(host(70, MEMORY_SLOTS).earliest(&job(40)), None);
    assert_eq!(host(0, 0).earliest(&job(101)), None);
    let middle = held_at(&[5, 6, 7, 8, 9]);
    assert_eq!(middle.earliest(&short(2)), Some(0));
    assert_eq!(middle.earliest(&job(40)), Some(10));
}

/// Asserts that a start shifts a job's charge over the host's first tail span by its age: beside
/// 70 GiB held at slots 0 to 59 and at the first tail span (from 128 s), a job charged 40 GiB for
/// its first 2 slots fits from the 60th slot, its charge ending before 128 s, while one charged at
/// every slot of its age fits from none, its later slots reaching the tail span from every start.
/// Catches a shift that reads the host's charge at the job's own slot index rather than at its
/// shifted age (the short job would never fit beside the 70 GiB at slots 0 and 1), and one that
/// lets a job's later slots pass a tail span the host holds.
#[test]
fn a_jobs_memory_start_reads_the_hosts_tail_span_at_the_jobs_shifted_age() {
    let slots: Vec<usize> = (0..60).chain([START_SLOTS]).collect();
    let held = held_at(&slots);
    assert_eq!(held.earliest(&short(2)), Some(60));
    assert_eq!(held.earliest(&job(40)), None);
}
