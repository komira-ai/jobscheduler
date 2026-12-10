//! A job's open files, summed over its processes, against its share of the table.

use super::{OverShare, over_share};
use crate::mac_usage::ProcUsage;

/// The share of each process of a job in these cases (its `RLIMIT_NOFILE`), and of the job.
const PER_PROCESS: u64 = 400;
const SHARE: u64 = 400;

/// A process that holds `files` open files.
fn holding(files: u64) -> ProcUsage {
    ProcUsage {
        open_files: files,
        ..ProcUsage::default()
    }
}

/// A stand-in job of three processes, each holding 300 open files, under its `RLIMIT_NOFILE`
/// of 400: each is within its own limit, and together they hold 900, past the job's share of
/// 400, which the check names with the full message. Catches a check of each process alone
/// (none is past 400), the very hole of a per-process limit, and a sum that leaves a process
/// out.
#[test]
fn a_job_whose_processes_each_within_their_limit_pass_its_share_together_is_over() {
    let job = [holding(300), holding(300), holding(300)];
    assert!(job.iter().all(|process| process.open_files < PER_PROCESS));
    let over = over_share(SHARE, &job).expect("over its share");
    assert_eq!(
        over,
        OverShare {
            held: 900,
            share: SHARE,
            processes: 3,
            most: 300,
        }
    );
    assert_eq!(
        over.to_string(),
        "its 3 processes held 900 open files together, more than its share of the host's \
         open-file table, 400 (the most in one process: 300)"
    );
}

/// The edges: a job whose processes hold exactly its share, one file under it, or nothing
/// (no process, or processes with none open) is within it; one file over is past it, and the
/// largest process is the one named. Catches a check that stops a job at its share (`>=`),
/// one that lets it pass by one, and an empty sample read as over.
#[test]
fn a_job_at_its_share_is_within_it_and_one_file_past_is_over() {
    let within: [&[ProcUsage]; 4] = [
        &[holding(200), holding(200)],
        &[holding(399)],
        &[],
        &[holding(0), holding(0)],
    ];
    for job in within {
        assert_eq!(over_share(SHARE, job), None, "{job:?}");
    }
    let over = over_share(SHARE, &[holding(1), holding(400)]).expect("one past");
    assert_eq!((over.held, over.processes, over.most), (401, 2, 400));
}

/// A sum that would pass `u64::MAX` (which no host holds, but a count read wrong could) is
/// held at it and still read as over. Catches an overflow that wraps a huge sum to a small
/// one, within the share.
#[test]
fn a_sum_past_the_largest_count_is_held_there_and_over() {
    let over = over_share(SHARE, &[holding(u64::MAX), holding(1)]).expect("over");
    assert_eq!((over.held, over.most), (u64::MAX, u64::MAX));
}
