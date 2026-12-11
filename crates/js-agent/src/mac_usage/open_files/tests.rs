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

/// Asserts that a run is held to the charge its label carries (16384, above the slot's share
/// of 2457), and to `otherwise` (the slot's share) when it carries none, or a label that is not
/// a number above zero. Catches a job held to an equal per-slot share whatever the server
/// charged it, which stops a job that asked for 16384 at 2458, and a malformed label read as a
/// charge of zero, which would stop every run at its first descriptor.
#[test]
fn a_run_is_held_to_the_charge_its_label_carries_else_its_slots_share() {
    use std::collections::BTreeMap;

    use super::{OPEN_FILES_LABEL, charge_of};

    let labelled = |text: &str| BTreeMap::from([(OPEN_FILES_LABEL.to_owned(), text.to_owned())]);
    assert_eq!(charge_of(&labelled("16384"), Some(2_457)), Some(16_384));
    assert_eq!(charge_of(&labelled("16384"), None), Some(16_384));
    assert_eq!(charge_of(&BTreeMap::new(), Some(2_457)), Some(2_457));
    assert_eq!(charge_of(&BTreeMap::new(), None), None);
    for bad in ["0", "", "-1", "lots", "18446744073709551616"] {
        assert_eq!(
            charge_of(&labelled(bad), Some(2_457)),
            Some(2_457),
            "{bad:?}"
        );
    }
    let charge = charge_of(&labelled("16384"), Some(2_457)).unwrap();
    let job = [holding(8_000), holding(8_384)];
    assert_eq!(
        over_share(charge, &job),
        None,
        "16384 together is within its charge"
    );
    let job = [holding(8_000), holding(8_385)];
    assert_eq!(over_share(charge, &job).map(|over| over.held), Some(16_385));
}

/// Asserts the table a farm Mac with 100 slots reports: a budget of 245760 (half of its
/// `kern.maxfiles` of 491520), at most 65536 for one job (the agent's own hard limit, which
/// `setrlimit` cannot pass), and the slot's share of 2457 as the default; and that it reads
/// back from the hello's capabilities as the same table. Catches a table whose default is above
/// what one job may hold, which the server would refuse whole, and a budget of the slots'
/// share rather than half the table.
#[test]
fn a_mac_reports_half_its_table_its_per_job_ceiling_and_its_slots_share() {
    use std::collections::BTreeMap;
    use std::num::NonZeroU32;

    use js_caps::HostOpenFiles;
    use js_mac_pool::open_files::{HostFiles, budget};

    use super::table_of;

    let host = HostFiles {
        max_files: 491_520,
        max_files_per_proc: 245_760,
    };
    let slots = NonZeroU32::new(100).unwrap();
    let table = table_of(&budget(host, Some(65_536), slots).unwrap()).unwrap();
    assert_eq!(table, HostOpenFiles::new(245_760, 65_536, 2_457).unwrap());
    let mut capabilities = BTreeMap::new();
    table.insert_into(&mut capabilities);
    assert_eq!(HostOpenFiles::of(&capabilities), Some(table));
}
