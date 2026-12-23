//! The sampler over fake files, and the clocks.

use js_agent::usage::{
    LeaseCgroup, LeaseSample, MonotonicClock, Sample, SampleError, Sampler, UsageClock,
};

use super::StepClock;
use crate::support::FakeFiles;

const ACTIONS: &str = "/sys/fs/cgroup/actions";

fn cpu_stat(usage: u64) -> String {
    format!("usage_usec {usage}\nuser_usec 1\nsystem_usec 2\n")
}

/// A `/proc/stat` of two CPUs whose `cpu` line sums `user nice system idle iowait irq softirq
/// steal guest guest_nice` to 150 busy ticks (1.5 s): 100 + 2 + 30 + 4 + 6 + 8, with idle,
/// iowait and the guest times (already in user and nice) left out.
const PROC_STAT: &str = "cpu  100 2 30 9999 50 4 6 8 70 1\ncpu0 50 1 15 5000 25 2 3 4 35 0\n\
cpu1 50 1 15 4999 25 2 3 4 35 1\nintr 12345 0 0\nctxt 999\n";

fn memory_stat(inactive: u64, active: u64) -> String {
    format!(
        "anon 1\nactive_anon 11\ninactive_anon 12\ninactive_file {inactive}\nactive_file {active}\n"
    )
}

/// The node's files: usage, current, inactive, active and `cpu.max`.
fn node(usage: u64, current: u64, inactive: u64, active: u64, cpu_max: &str) -> FakeFiles {
    FakeFiles::default()
        .with(&format!("{ACTIONS}/cpu.stat"), &cpu_stat(usage))
        .with(
            &format!("{ACTIONS}/memory.current"),
            &format!("{current}\n"),
        )
        .with(
            &format!("{ACTIONS}/memory.stat"),
            &memory_stat(inactive, active),
        )
        .with(&format!("{ACTIONS}/cpu.max"), cpu_max)
        .with("/proc/stat", PROC_STAT)
}

fn with_lease(files: FakeFiles, dir: &str, usage: u64, current: u64, inactive: u64) -> FakeFiles {
    files
        .with(&format!("{dir}/cpu.stat"), &cpu_stat(usage))
        .with(&format!("{dir}/memory.current"), &format!("{current}\n"))
        .with(&format!("{dir}/memory.stat"), &memory_stat(inactive, 0))
}

fn cgroup(id: &str, started: u64) -> LeaseCgroup {
    LeaseCgroup {
        lease_id: id.to_owned(),
        dir: format!("{ACTIONS}/{id}"),
        started_usec: started,
    }
}

fn sample(files: FakeFiles, leases: &[LeaseCgroup]) -> Result<Sample, SampleError> {
    Sampler::new(files, ACTIONS).sample(&StepClock::at(777), leases)
}

/// Asserts every field of a sample with distinct values everywhere, and that the clock was
/// read once however many leases there are. It catches swapped inactive and active file
/// values, a working set read from the wrong directory, a clock read per lease and a lost
/// `started_usec`.
#[test]
fn a_sample_reads_every_field() {
    let files = node(1000, 5000, 700, 300, "max 100000\n");
    let files = with_lease(files, &format!("{ACTIONS}/a"), 40, 900, 50);
    let files = with_lease(files, &format!("{ACTIONS}/b"), 41, 1000, 10);
    let clock = StepClock::at(777);
    let got = Sampler::new(files, ACTIONS)
        .sample(&clock, &[cgroup("a", 111), cgroup("b", 222)])
        .unwrap();
    let lease = |id: &str, started, cpu, ws| LeaseSample {
        lease_id: id.to_owned(),
        started_usec: started,
        cpu_usage_usec: cpu,
        working_set_bytes: ws,
    };
    assert_eq!(
        got,
        Sample {
            mono_usec: 777,
            cpu_usage_usec: 1000,
            host_cpu_usec: 1_500_000,
            host_cpu_pressure_some_usec: None,
            actions_oom_events: None,
            working_set_bytes: 4300,
            host_nonfile_bytes: None,
            host_swap_used_bytes: None,
            jobs_memory_bytes: None,
            nonjob_memory_bytes: None,
            agent_rss_bytes: None,
            active_file_bytes: 300,
            cpu_limited: false,
            leases: vec![lease("a", 111, 40, 850), lease("b", 222, 41, 990)],
            unreadable_leases: 0,
        }
    );
    assert_eq!(clock.reads(), 1);
}

/// Asserts that a file cache larger than `memory.current` gives a working set of 0 for the
/// node and for a lease. It catches a raw subtraction, which would panic or wrap.
#[test]
fn inactive_file_above_current_gives_a_zero_working_set() {
    let files = with_lease(
        node(1, 10, 50, 0, "max 1\n"),
        &format!("{ACTIONS}/a"),
        2,
        100,
        500,
    );
    let got = sample(files, &[cgroup("a", 0)]).unwrap();
    assert_eq!(got.working_set_bytes, 0);
    assert_eq!(got.leases[0].working_set_bytes, 0);
}

/// Asserts that the node's CPU is the parent's counter in three samples while a lease's
/// directory disappears and the parent keeps rising. It catches a node counter that is the
/// sum of the leases, which falls when a lease is removed.
#[test]
fn node_counter_is_the_parents_not_the_leases_sum() {
    let a = format!("{ACTIONS}/a");
    let b = format!("{ACTIONS}/b");
    let leases = [cgroup("a", 0), cgroup("b", 0)];
    let both = with_lease(
        with_lease(node(1000, 1, 0, 0, "max 1\n"), &a, 40, 1, 0),
        &b,
        41,
        1,
        0,
    );
    let first = sample(both, &leases).unwrap();
    assert_eq!((first.cpu_usage_usec, first.leases.len()), (1000, 2));

    let gone = node(1100, 1, 0, 0, "max 1\n");
    let second = sample(with_lease(gone, &a, 50, 1, 0), &leases).unwrap();
    assert_eq!((second.cpu_usage_usec, second.leases.len()), (1100, 1));

    let third = sample(node(1200, 1, 0, 0, "max 1\n"), &leases).unwrap();
    assert_eq!((third.cpu_usage_usec, third.leases.len()), (1200, 0));
    assert_eq!(third.unreadable_leases, 2);
}

/// Asserts that a lease with no files and a lease with unparsable ones are left out and
/// counted while the good lease and the node survive, and that each of the three files of
/// a lease, missing or garbled, takes the lease out alone. It catches a sample that fails
/// as a whole and a lease that is dropped without being counted.
#[test]
fn an_unreadable_lease_is_skipped_and_counted() {
    let good = format!("{ACTIONS}/good");
    let bad = format!("{ACTIONS}/bad");
    let base = with_lease(node(1, 1, 0, 0, "max 1\n"), &good, 5, 6, 1);
    let garbage = base
        .clone()
        .with(&format!("{bad}/cpu.stat"), "usage_usec x\n");
    let got = sample(
        garbage,
        &[cgroup("good", 9), cgroup("bad", 9), cgroup("none", 9)],
    )
    .unwrap();
    assert_eq!(got.unreadable_leases, 2);
    assert_eq!(got.leases.len(), 1);
    assert_eq!(got.leases[0].lease_id, "good");
    assert_eq!(got.cpu_usage_usec, 1);

    for file in ["cpu.stat", "memory.current", "memory.stat"] {
        let path = format!("{good}/{file}");
        for broken in [base.clone().without(&path), base.clone().with(&path, "x\n")] {
            let got = sample(broken, &[cgroup("good", 9)]).unwrap();
            assert_eq!((got.leases.len(), got.unreadable_leases), (0, 1), "{file}");
        }
    }
}

/// Asserts that each of the node's three files, removed and then garbled, is an error of
/// its own variant, that `memory.stat` without either cache key is the same error, that the
/// text is fixed, and that no zeros are invented. It catches a swallowed failure (a bogus
/// baseline of zero) and a wrong variant.
#[test]
fn an_unreadable_node_file_is_an_error() {
    let whole = node(1, 2, 0, 0, "max 1\n");
    let cases = [
        ("cpu.stat", SampleError::NodeCpuStat),
        ("memory.current", SampleError::NodeMemoryCurrent),
        ("memory.stat", SampleError::NodeMemoryStat),
    ];
    for (file, error) in cases {
        let path = format!("{ACTIONS}/{file}");
        assert_eq!(sample(whole.clone().without(&path), &[]), Err(error));
        assert_eq!(
            sample(whole.clone().with(&path, "garbage\n"), &[]),
            Err(error)
        );
    }
    let stat = format!("{ACTIONS}/memory.stat");
    let only_inactive = whole.clone().with(&stat, "inactive_file 1\n");
    assert_eq!(sample(only_inactive, &[]), Err(SampleError::NodeMemoryStat));
    let only_active = whole.with(&stat, "active_file 1\n");
    assert_eq!(sample(only_active, &[]), Err(SampleError::NodeMemoryStat));

    assert_eq!(
        SampleError::NodeCpuStat.to_string(),
        "the node cpu.stat cannot be read"
    );
    assert_eq!(
        SampleError::NodeMemoryCurrent.to_string(),
        "the node memory.current cannot be read"
    );
    assert_eq!(
        SampleError::NodeMemoryStat.to_string(),
        "the node memory.stat cannot be read"
    );
}

/// Asserts the clock is read once, right after `cpu.stat` and before the other files: not
/// at all when `cpu.stat` fails, and once when a later file fails. It catches a reading
/// taken before the counter it is paired with.
#[test]
fn the_clock_is_read_after_the_node_cpu_stat() {
    let whole = node(1, 2, 0, 0, "max 1\n");
    let clock = StepClock::at(5);
    let sampler = Sampler::new(
        whole.clone().without(&format!("{ACTIONS}/cpu.stat")),
        ACTIONS,
    );
    assert!(sampler.sample(&clock, &[]).is_err());
    assert_eq!(clock.reads(), 0);
    let sampler = Sampler::new(whole.without(&format!("{ACTIONS}/memory.current")), ACTIONS);
    assert!(sampler.sample(&clock, &[]).is_err());
    assert_eq!(clock.reads(), 1);
}

/// Asserts `cpu.max`: `max` is not limited and a quota is limited, and a file that is
/// absent or unparsable fails the sample with its own error instead of a guessed value.
/// It catches a made-up `actions_cpu_limited` on the wire for a node whose limit is unknown.
#[test]
fn cpu_max_that_cannot_be_read_fails_the_sample() {
    let limited = |files: FakeFiles| sample(files, &[]).unwrap().cpu_limited;
    let whole = node(1, 2, 0, 0, "max 100000\n");
    assert!(!limited(whole.clone()));
    assert!(limited(
        whole
            .clone()
            .with(&format!("{ACTIONS}/cpu.max"), "50000 100000\n")
    ));
    let missing = whole.clone().without(&format!("{ACTIONS}/cpu.max"));
    assert_eq!(sample(missing, &[]), Err(SampleError::NodeCpuMax));
    let junk = whole.with(&format!("{ACTIONS}/cpu.max"), "x\n");
    assert_eq!(sample(junk, &[]), Err(SampleError::NodeCpuMax));
}

/// Asserts a thousand readings of the production clock never go back.
/// Both constructors give a clock. It
/// cannot catch a wall clock; the next test guards that.
#[test]
fn monotonic_clock_does_not_go_back() {
    for clock in [MonotonicClock::new(), MonotonicClock::default()] {
        let mut last = clock.now_usec();
        for _ in 0..1000 {
            let now = clock.now_usec();
            assert!(now >= last);
            last = now;
        }
    }
}

/// Asserts that no source of the module names a wall clock. It is a crude guard that turns
/// red the day one slips in, which no behaviour test would notice.
#[test]
fn usage_sources_use_no_wall_clock() {
    let sources = [
        include_str!("../../../src/usage/binner.rs"),
        include_str!("../../../src/usage/cgroup.rs"),
        include_str!("../../../src/usage/clock.rs"),
        include_str!("../../../src/usage/mod.rs"),
        include_str!("../../../src/usage/sampler.rs"),
        include_str!("../../../../js-agent-usage/src/binner.rs"),
        include_str!("../../../../js-agent-usage/src/lib.rs"),
        include_str!("../../../../js-agent-usage/src/sample.rs"),
    ];
    let banned = [["System", "Time"].concat(), ["UNIX", "_EPOCH"].concat()];
    for source in sources {
        for word in &banned {
            assert!(!source.contains(word.as_str()), "{word}");
        }
    }
}

/// Asserts that a lease's usage is read only from a group below the actions group, and that
/// the direct runner's `<lease>/ctr` is one: the lease at `<lease>/ctr` and the one at an
/// engine's scope are sampled; a lease whose directory is in another tree, only looks like
/// the actions group by name, is the actions group itself or has a `..` is counted as
/// unreadable, though its files are there and would parse. It catches a sampler that reads
/// whatever directory it is given: a lease then reports another tree's (or the whole
/// node's) usage as its own.
#[test]
fn only_groups_below_the_actions_group_are_sampled() {
    let lease = |id: &str, dir: String| LeaseCgroup {
        lease_id: id.to_owned(),
        dir,
        started_usec: 5,
    };
    let sampled = [
        format!("{ACTIONS}/lease-1/ctr"),
        format!("{ACTIONS}/libpod-ab.scope/container"),
    ];
    let refused = [
        "/sys/fs/cgroup/actions-old/lease-2/ctr".to_owned(),
        "/sys/fs/cgroup/other/lease-3/ctr".to_owned(),
        ACTIONS.to_owned(),
        format!("{ACTIONS}/../other/ctr"),
    ];
    let mut files = node(1000, 5000, 700, 300, "max 100000\n");
    let mut leases = Vec::new();
    for (at, dir) in sampled.iter().chain(&refused).enumerate() {
        files = with_lease(files, dir, 40, 900, 50);
        leases.push(lease(&format!("l{at}"), dir.clone()));
    }
    let got = sample(files, &leases).unwrap();
    let ids: Vec<&str> = got.leases.iter().map(|l| l.lease_id.as_str()).collect();
    assert_eq!(ids, ["l0", "l1"]);
    assert_eq!(got.unreadable_leases, 4);
}

/// Asserts that a host whose `/proc/stat` cannot be read, or has no `cpu` line, gives no
/// sample, with the host's reason, even when every cgroup file of the node can be read. It
/// catches a host counter invented as 0 beside a real actions counter.
#[test]
fn a_host_without_a_readable_proc_stat_gives_no_sample() {
    let unreadable = FakeFiles::default()
        .with(&format!("{ACTIONS}/cpu.stat"), &cpu_stat(1))
        .with(&format!("{ACTIONS}/memory.current"), "1\n")
        .with(&format!("{ACTIONS}/memory.stat"), &memory_stat(0, 0))
        .with(&format!("{ACTIONS}/cpu.max"), "max 100000\n");
    let no_cpu_line = unreadable.clone().with("/proc/stat", "intr 1\n");
    for files in [unreadable, no_cpu_line] {
        assert_eq!(sample(files, &[]), Err(SampleError::HostCpuStat));
    }
    assert_eq!(
        SampleError::HostCpuStat.to_string(),
        "the host /proc/stat cannot be read"
    );
}

/// Asserts that a sample carries the `some` total of the host's `/proc/pressure/cpu`, which
/// admission reads to see demand above the host's cores, and that a host whose pressure file
/// cannot be read, or holds no `some` line, gives a sample without it and with every other
/// field as before. It catches a pressure invented as 0, a missing pressure failing the
/// sample, and the `full` line read for `some`.
#[test]
fn a_sample_carries_the_hosts_cpu_pressure_when_it_can_be_read() {
    let pressure = "some avg10=1.00 avg60=2.00 avg300=3.00 total=4321\n\
                    full avg10=0.00 avg60=0.00 avg300=0.00 total=99\n";
    let without = sample(node(1000, 5000, 700, 300, "max 100000\n"), &[]).unwrap();
    assert_eq!(without.host_cpu_pressure_some_usec, None);
    let files = node(1000, 5000, 700, 300, "max 100000\n").with("/proc/pressure/cpu", pressure);
    let with = sample(files, &[]).unwrap();
    assert_eq!(
        with,
        Sample {
            host_cpu_pressure_some_usec: Some(4321),
            ..without.clone()
        }
    );
    let files = node(1000, 5000, 700, 300, "max 100000\n").with("/proc/pressure/cpu", "junk\n");
    assert_eq!(sample(files, &[]).unwrap(), without);
}

/// Asserts that a sample carries the `oom` count of the actions group's `memory.events.local`
/// (the group's own limit, not a lease's), and that a missing file, a file with no `oom` line
/// and an `oom` line that is not a number each give a sample without it and with every other
/// field as before. It catches the `oom_kill` or `oom_group_kill` line read for `oom`, a
/// count invented as 0, and a missing file failing the sample.
#[test]
fn a_sample_carries_the_actions_groups_oom_count_when_it_can_be_read() {
    let events = "low 0\nhigh 0\nmax 12\noom 5\noom_kill 4\noom_group_kill 1\n";
    let without = sample(node(1000, 5000, 700, 300, "max 100000\n"), &[]).unwrap();
    assert_eq!(without.actions_oom_events, None);
    let files = node(1000, 5000, 700, 300, "max 100000\n")
        .with(&format!("{ACTIONS}/memory.events.local"), events);
    assert_eq!(
        sample(files, &[]).unwrap(),
        Sample {
            actions_oom_events: Some(5),
            ..without.clone()
        }
    );
    for text in ["low 0\noom_kill 4\n", "oom many\n", ""] {
        let files = node(1000, 5000, 700, 300, "max 100000\n")
            .with(&format!("{ACTIONS}/memory.events.local"), text);
        assert_eq!(sample(files, &[]).unwrap(), without, "{text:?}");
    }
}

/// Asserts that a sample carries the agent's own resident memory, the `VmRSS` of the fake
/// `/proc/self/status` in bytes, none when the file is missing, none when it has no such line,
/// and that the rest of the sample stands in each case. Catches a status file whose absence
/// fails the whole sample, a zero invented for a missing line, and kibibytes kept as bytes.
#[test]
fn a_sample_carries_the_agents_resident_memory_when_its_status_reads() {
    let files = node(1000, 5000, 700, 300, "max 100000\n");
    let missing = sample(files.clone(), &[]).unwrap();
    assert_eq!(missing.agent_rss_bytes, None);
    let no_line = files.clone().with("/proc/self/status", "Name:\tjs-agent\n");
    assert_eq!(sample(no_line, &[]).unwrap().agent_rss_bytes, None);
    let status = "Name:\tjs-agent\nVmRSS:\t   5000 kB\n";
    let present = sample(files.with("/proc/self/status", status), &[]).unwrap();
    assert_eq!(present.agent_rss_bytes, Some(5000 * 1024));
    assert_eq!(present.cpu_usage_usec, missing.cpu_usage_usec);
}

/// Asserts the sample's jobs' memory is the actions group's figure as a job's memory series
/// counts it, a page in zswap once at its whole size: the group holds 2 GiB of anonymous
/// memory in RAM, 3 GiB in zswap compressed to 1 GiB (`memory.current` 3 GiB, `zswap` 1 GiB)
/// and 1 GiB in the swap file (`memory.swap.current` 4 GiB, the zswap pages holding slots),
/// 1 GiB of page cache that stays out, so it reads 6 GiB: not 3 GiB (swap left out) nor 7 GiB
/// (the compressed copies counted beside their pages). A `memory.swap.current` that is missing
/// or not a number leaves the swap out, as the series does for a job (the 3 GiB of RAM,
/// compressed copies included); a `memory.stat` without `file` or `shmem` gives none, and the
/// rest of the sample stands. Catches zswap counted twice, the swap lost, and a zero invented.
#[test]
fn a_sample_carries_the_jobs_memory_with_zswap_counted_once() {
    let gib = 1_u64 << 30;
    let stat = format!(
        "anon {}\nfile {gib}\nshmem 0\nzswap {gib}\nzswapped {}\ninactive_file 700\nactive_file {gib}\n",
        2 * gib,
        3 * gib
    );
    let files = node(1000, 4 * gib, 700, 300, "max 100000\n")
        .with(&format!("{ACTIONS}/memory.stat"), &stat)
        .with(
            &format!("{ACTIONS}/memory.swap.current"),
            &format!("{}\n", 4 * gib),
        );
    let held = sample(files.clone(), &[]).unwrap();
    assert_eq!(held.jobs_memory_bytes, Some(6 * gib));
    let no_swap_file = node(1000, 4 * gib, 700, 300, "max 100000\n")
        .with(&format!("{ACTIONS}/memory.stat"), &stat);
    let alone = sample(no_swap_file, &[]).unwrap();
    assert_eq!(alone.jobs_memory_bytes, Some(3 * gib));
    let garbled = files
        .clone()
        .with(&format!("{ACTIONS}/memory.swap.current"), "x\n");
    assert_eq!(
        sample(garbled, &[]).unwrap().jobs_memory_bytes,
        Some(3 * gib)
    );
    let plain = sample(node(1000, 5000, 700, 300, "max 100000\n"), &[]).unwrap();
    assert_eq!(plain.jobs_memory_bytes, None);
    assert_eq!(plain.cpu_usage_usec, held.cpu_usage_usec);
}

/// A `/proc/meminfo` whose host non-file memory is 630000 KiB: 1000000 total less 200000 free,
/// less 140000 of cache (10000 buffers and 150000 cached, less 20000 shared) and less 30000
/// of reclaimable slab; swap of 8 GiB with 2 GiB free.
const MEMINFO: &str = "MemTotal:       1000000 kB\nMemFree:         200000 kB\nBuffers:          10000 kB\n\
Cached:          150000 kB\nShmem:            20000 kB\nSReclaimable:     30000 kB\n\
SwapTotal:      8388608 kB\nSwapFree:       2097152 kB\n";

const KIB: u64 = 1024;

/// The actions group's `memory.stat` of the host above: non-file memory of 390000 KiB
/// (`memory.current` 500000 less 90000 of file beyond shared memory and 20000 of reclaimable
/// slab), 30000 compressed in zswap, and `extra` lines after.
fn group_stat(extra: &str) -> String {
    let k = KIB;
    format!(
        "anon 1\nfile {}\nshmem {}\nslab_reclaimable {}\nzswap {}\ninactive_file 700\n\
         active_file 300\n{extra}",
        100_000 * k,
        10_000 * k,
        20_000 * k,
        30_000 * k
    )
}

/// The node's files with the host's meminfo, the group's `memory.current` of 500000 KiB, its
/// `stat` and a `memory.swap.current` of `swap`.
fn outside_files(stat: &str, swap: u64) -> FakeFiles {
    node(1000, 500_000 * KIB, 700, 300, "max 100000\n")
        .with("/proc/meminfo", MEMINFO)
        .with(&format!("{ACTIONS}/memory.stat"), stat)
        .with(
            &format!("{ACTIONS}/memory.swap.current"),
            &format!("{swap}\n"),
        )
}

/// Asserts the sample's memory outside the jobs is the host's non-file memory (630000 KiB) less
/// the group's non-file memory with its zswap copies (390000 KiB) less its swap cache (5000
/// KiB), 235000 KiB exactly, and that it stays the same when the group's pages in swap grow from
/// 1 GiB to 6 GiB while the jobs' memory grows with them. Catches swapped pages taken off the
/// host figure, the swap cache or the zswap copies left in, and the figure lost.
#[test]
fn a_sample_carries_the_memory_outside_the_jobs_and_ignores_swapped_pages() {
    let stat = group_stat(&format!("swapcached {}\n", 5_000 * KIB));
    let gib = 1_u64 << 30;
    let small = sample(outside_files(&stat, gib), &[]).unwrap();
    let large = sample(outside_files(&stat, 6 * gib), &[]).unwrap();
    assert_eq!(small.nonjob_memory_bytes, Some(235_000 * KIB));
    assert_eq!(large.nonjob_memory_bytes, Some(235_000 * KIB));
    assert_eq!(small.host_nonfile_bytes, Some(630_000 * KIB));
    assert_eq!(
        small.jobs_memory_bytes,
        Some(360_000 * KIB + gib),
        "non-file less zswap, plus swap"
    );
    assert_eq!(large.jobs_memory_bytes, Some(360_000 * KIB + 6 * gib));
}

/// Asserts a group holding more than the host's non-file memory clamps the figure to 0, and a
/// `memory.stat` without `swapcached` (or with a garbled one) takes nothing off for it. Catches
/// an underflow and a missing key that loses the sample's figure.
#[test]
fn the_memory_outside_the_jobs_clamps_at_zero_and_counts_a_missing_swap_cache_as_nothing() {
    let stat = group_stat("");
    let got = sample(outside_files(&stat, 0), &[]).unwrap();
    assert_eq!(got.nonjob_memory_bytes, Some(240_000 * KIB));
    let garbled = group_stat("swapcached many\n");
    let got = sample(outside_files(&garbled, 0), &[]).unwrap();
    assert_eq!(got.nonjob_memory_bytes, Some(240_000 * KIB));
    let huge = group_stat(&format!("swapcached {}\n", 900_000 * KIB));
    let got = sample(outside_files(&huge, 0), &[]).unwrap();
    assert_eq!(got.nonjob_memory_bytes, Some(0));
}

/// Asserts an unreadable `/proc/meminfo` gives no figure outside the jobs while the jobs'
/// memory stays, and a `memory.stat` without `file` gives neither. Catches a zero invented for
/// a missing host figure and one missing input costing the other series.
#[test]
fn the_memory_outside_the_jobs_is_none_without_its_inputs() {
    let stat = group_stat("");
    let no_meminfo = node(1000, 500_000 * KIB, 700, 300, "max 100000\n")
        .with(&format!("{ACTIONS}/memory.stat"), &stat);
    let got = sample(no_meminfo, &[]).unwrap();
    assert_eq!(got.nonjob_memory_bytes, None);
    assert_eq!(got.jobs_memory_bytes, Some(390_000 * KIB));
    let no_file = outside_files("inactive_file 700\nactive_file 300\nshmem 1\n", 0);
    let got = sample(no_file, &[]).unwrap();
    assert_eq!(got.nonjob_memory_bytes, None);
    assert_eq!(got.jobs_memory_bytes, None);
}
