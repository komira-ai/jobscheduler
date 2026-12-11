//! The open-file budget of a Mac's jobs: each slot's share of half of `kern.maxfiles`, held to
//! the kernel's per-process cap and to the agent's own hard limit, and refused below the floor.
//! The host's limits are stand-ins for the agent's `sysctl` reads, so every case runs anywhere.

use std::num::NonZeroU32;

use js_mac_pool::open_files::{Bound, BudgetError, HostFiles, MIN_PER_PROCESS, ParseError, budget};

/// The limits of the Apple silicon Macs of the farm: `kern.maxfiles` 491,520 and
/// `kern.maxfilesperproc` 245,760.
const FARM_MAC: HostFiles = HostFiles {
    max_files: 491_520,
    max_files_per_proc: 245_760,
};

/// The hard limit the agent's plist gives it, which the jobs it starts inherit.
const AGENT_HARD: Option<u64> = Some(65_536);

fn slots(count: u32) -> NonZeroU32 {
    NonZeroU32::new(count).unwrap()
}

/// A farm Mac with the pool's 100 slots: each process of a job gets 2457 open files, so the
/// 100 slots together hold 245,700, within the half of the table the jobs get, and the host
/// keeps the other 245,820. Catches a budget that hands every job the agent's 65,536 (100 such
/// jobs would ask for thirteen times the table) or that splits the whole table among the slots.
#[test]
fn each_slot_gets_its_share_of_half_the_table() {
    let got = budget(FARM_MAC, AGENT_HARD, slots(100)).unwrap();
    assert_eq!(got.per_process(), 2457);
    assert_eq!(got.bound(), Bound::Share);
    assert_eq!(got.slots(), slots(100));
    assert_eq!(got.jobs_total(), 245_700);
    assert_eq!(got.host_keeps(), 245_820);
}

/// For every slot count from 1 to 4000, on the farm's table and on the hosted runner's smaller
/// one, the budget either holds the sum over the slots within half of `kern.maxfiles` with at
/// least the floor for each, or it is refused because the share is below the floor. Catches a
/// rounding that lets the sum pass half the table, and a floor that lets a share below it
/// through.
#[test]
fn the_sum_over_the_slots_never_passes_half_the_table() {
    let small = HostFiles {
        max_files: 122_880,
        max_files_per_proc: 61_440,
    };
    for host in [FARM_MAC, small] {
        for count in 1..=4000 {
            match budget(host, AGENT_HARD, slots(count)) {
                Ok(got) => {
                    assert!(got.jobs_total() <= host.max_files / 2, "{count}: {got}");
                    assert_eq!(got.jobs_total(), got.per_process() * u64::from(count));
                    assert!(got.per_process() >= MIN_PER_PROCESS, "{count}: {got}");
                }
                Err(BudgetError::BelowFloor { per_process, .. }) => {
                    assert_eq!(per_process, host.max_files / 2 / u64::from(count));
                    assert!(per_process < MIN_PER_PROCESS, "{count}");
                }
            }
        }
    }
}

/// One slot's share (half the table, 245,760) is more than the agent may give: the supervisor
/// drops root before it sets the limit, and a process that is not root cannot raise its hard
/// limit, so the share is held to the agent's own 65,536. Catches a limit the supervisor would
/// fail to set, which would fail every start.
#[test]
fn the_share_is_held_to_the_agents_own_hard_limit() {
    let got = budget(FARM_MAC, AGENT_HARD, slots(1)).unwrap();
    assert_eq!((got.per_process(), got.bound()), (65_536, Bound::Agent));
    assert_eq!(got.jobs_total(), 65_536);
    // An agent limit equal to the share or to the per-process cap holds nothing: the share, or
    // the cap, is named.
    let got = budget(FARM_MAC, Some(61_440), slots(4)).unwrap();
    assert_eq!((got.per_process(), got.bound()), (61_440, Bound::Share));
    let capped = HostFiles {
        max_files_per_proc: 10_240,
        ..FARM_MAC
    };
    let got = budget(capped, Some(10_240), slots(1)).unwrap();
    assert_eq!(
        (got.per_process(), got.bound()),
        (10_240, Bound::PerProcess)
    );
}

/// With no hard limit of the agent's own (`RLIM_INFINITY`), a share above the kernel's
/// per-process cap is held to the cap; one below it is the share. When the share equals the
/// cap the share is named. Catches a limit above `kern.maxfilesperproc`, which `setrlimit`
/// refuses.
#[test]
fn the_share_is_held_to_the_kernels_per_process_cap() {
    let capped = HostFiles {
        max_files_per_proc: 10_240,
        ..FARM_MAC
    };
    let got = budget(capped, None, slots(2)).unwrap();
    assert_eq!(
        (got.per_process(), got.bound()),
        (10_240, Bound::PerProcess)
    );
    let got = budget(FARM_MAC, None, slots(4)).unwrap();
    assert_eq!((got.per_process(), got.bound()), (61_440, Bound::Share));
    let got = budget(FARM_MAC, None, slots(1)).unwrap();
    assert_eq!((got.per_process(), got.bound()), (245_760, Bound::Share));
}

/// A share below the floor is refused, whichever bound holds it: too many slots for the
/// table, a per-process cap below it, or an agent whose own hard limit is below it; each by
/// its full message. Catches an agent that would start jobs with fewer open files than any
/// macOS program is written for.
#[test]
fn a_share_below_the_floor_is_refused_by_name() {
    let refused = budget(FARM_MAC, AGENT_HARD, slots(961)).unwrap_err();
    assert_eq!(
        refused,
        BudgetError::BelowFloor {
            per_process: 255,
            bound: Bound::Share,
            slots: slots(961),
            max_files: 491_520,
        }
    );
    assert_eq!(
        refused.to_string(),
        "961 slots leave each process of a job 255 open files (the slots' share of half of \
         kern.maxfiles 491520), below the 256 launchd gives a program: give fewer slots"
    );
    let low_cap = HostFiles {
        max_files_per_proc: 100,
        ..FARM_MAC
    };
    assert_eq!(
        budget(low_cap, AGENT_HARD, slots(1))
            .unwrap_err()
            .to_string(),
        "1 slots leave each process of a job 100 open files (kern.maxfilesperproc), below the \
         256 launchd gives a program: give fewer slots"
    );
    assert_eq!(
        budget(FARM_MAC, Some(255), slots(1))
            .unwrap_err()
            .to_string(),
        "1 slots leave each process of a job 255 open files (the agent's own hard limit), below \
         the 256 launchd gives a program: give fewer slots"
    );
    let empty = HostFiles {
        max_files: 0,
        max_files_per_proc: 0,
    };
    assert!(matches!(
        budget(empty, None, slots(1)),
        Err(BudgetError::BelowFloor { per_process: 0, .. })
    ));
}

/// The line the agent logs at start says the limit, what holds it, the slots, the sum, the
/// table and what the host keeps.
#[test]
fn the_report_says_the_budget() {
    let got = budget(FARM_MAC, AGENT_HARD, slots(100)).unwrap();
    assert_eq!(
        got.to_string(),
        "2457 open files for each process of a job (RLIMIT_NOFILE, soft and hard), held by the \
         slots' share of half of kern.maxfiles: 100 slots x 2457 = 245700 of kern.maxfiles \
         491520; the host keeps 245820"
    );
    let got = budget(FARM_MAC, AGENT_HARD, slots(1)).unwrap();
    assert_eq!(
        got.to_string(),
        "65536 open files for each process of a job (RLIMIT_NOFILE, soft and hard), held by the \
         agent's own hard limit: 1 slots x 65536 = 65536 of kern.maxfiles 491520; the host keeps \
         425984"
    );
}

/// What `sysctl -n kern.maxfiles kern.maxfilesperproc` prints reads as the two limits, in that
/// order, spaces around each ignored; an answer of one line, three lines, a word, a negative
/// number or nothing is refused with the full message naming the text. Catches an agent that
/// would take a half-read answer as a limit of its own making.
#[test]
fn the_sysctl_answer_reads_as_the_two_limits_or_is_refused_by_name() {
    assert_eq!(HostFiles::parse("491520\n245760\n"), Ok(FARM_MAC));
    assert_eq!(HostFiles::parse(" 491520 \n245760"), Ok(FARM_MAC));
    for text in [
        "491520\n",
        "491520\n245760\n1\n",
        "many\n245760\n",
        "-1\n245760\n",
        "",
    ] {
        assert_eq!(
            HostFiles::parse(text),
            Err(ParseError(text.to_owned())),
            "{text:?}"
        );
    }
    assert_eq!(
        HostFiles::parse("491520\n").unwrap_err().to_string(),
        "not kern.maxfiles and kern.maxfilesperproc, two numbers on two lines: \"491520\\n\""
    );
}

/// Each job's share of the table, which the agent holds the sum over the job's processes to,
/// is its slot's share of half of `kern.maxfiles`, whatever holds each process lower: 2457
/// with the pool's 100 slots (the process's share too); 245,760 with one slot, while each
/// process is held to the agent's 65,536 or, with no agent limit, to the kernel's per-process
/// cap of 245,760 (equal there); and 61,440 on the hosted runner's 122,880 table with one slot.
/// Catches a job's share taken from the per-process limit (one slot's job of many processes
/// would be stopped at 65,536 while its slot's share of the table is free) and one taken from
/// the whole table.
#[test]
fn each_job_gets_its_slots_share_of_half_the_table_whatever_holds_each_process() {
    let runner = HostFiles {
        max_files: 122_880,
        max_files_per_proc: 61_440,
    };
    let cases = [
        (FARM_MAC, AGENT_HARD, 100, 2457, 2457),
        (FARM_MAC, AGENT_HARD, 1, 65_536, 245_760),
        (FARM_MAC, None, 1, 245_760, 245_760),
        (runner, AGENT_HARD, 1, 61_440, 61_440),
    ];
    for (host, agent, count, per_process, per_job) in cases {
        let got = budget(host, agent, slots(count)).unwrap();
        assert_eq!(
            (got.per_process(), got.per_job()),
            (per_process, per_job),
            "{host:?} {agent:?} {count}"
        );
    }
}

/// For every slot count from 1 to 4000, on the farm's table and on the hosted runner's, the
/// jobs' shares over every slot fit half of `kern.maxfiles`, and no job's share is below what
/// one of its processes may hold. Catches a job's share that lets the slots together pass the
/// jobs' half of the table, and one below the per-process limit (a job of one process would
/// then be stopped while it is within its `RLIMIT_NOFILE`).
#[test]
fn the_jobs_shares_over_the_slots_never_pass_half_the_table() {
    let runner = HostFiles {
        max_files: 122_880,
        max_files_per_proc: 61_440,
    };
    for host in [FARM_MAC, runner] {
        for count in 1..=4000 {
            let Ok(got) = budget(host, AGENT_HARD, slots(count)) else {
                continue;
            };
            assert!(
                got.per_job() * u64::from(count) <= host.max_files / 2,
                "{host:?} {count}"
            );
            assert!(got.per_job() >= got.per_process(), "{host:?} {count}");
        }
    }
}

/// The table the server books jobs' open files out of, on a farm Mac with 100 slots: a budget
/// of half `kern.maxfiles` (245,760), at most the agent's own 65,536 for one job, and each
/// slot's share (2,457) for a job that asks for none. With no agent limit the most for one job
/// is `kern.maxfilesperproc`, and on a host whose `kern.maxfilesperproc` is above half the
/// table, half the table. Catches a job charged more than `setrlimit` lets its processes be
/// given, and a budget that is the slots' share and not the half the jobs get.
#[test]
fn the_booked_table_is_half_the_table_with_one_job_held_to_what_setrlimit_takes() {
    let got = budget(FARM_MAC, AGENT_HARD, slots(100)).unwrap();
    assert_eq!(got.jobs_budget(), 245_760);
    assert_eq!(got.most_per_job(), 65_536);
    assert_eq!(got.per_process(), 2457);
    let unheld = budget(FARM_MAC, None, slots(100)).unwrap();
    assert_eq!(unheld.most_per_job(), 245_760);
    let small = HostFiles {
        max_files: 122_880,
        max_files_per_proc: 61_440,
    };
    let got = budget(small, None, slots(10)).unwrap();
    assert_eq!((got.jobs_budget(), got.most_per_job()), (61_440, 61_440));
    let wide = HostFiles {
        max_files: 1_000,
        max_files_per_proc: 900,
    };
    let got = budget(wide, None, slots(1)).unwrap();
    assert_eq!((got.jobs_budget(), got.most_per_job()), (500, 500));
}
