//! The judge of the host's contract tests (`memory_reading` and `slice_containment`, the VM
//! tests of this package), on its own: the `/proc/meminfo` fixtures and the reading each must
//! give, the judge of the readings an agent's heartbeats carried, the readers of the kernel's
//! cgroup counters and OOM records, the judge of a slice's containment, and the slice test's
//! sizes against the package's own slice drop-in and the BUCK file that books its VM. Nothing here
//! waits, starts a program or opens a socket.

use js_blackbox::{
    BOOKED_BYTES, Containment, FIXTURES, GIB_KIB, INTACT, JOBS, JobEnd, NEIGHBOUR_BYTES, Neighbour,
    OomKill, READINGS_EACH, Reading, SLAB_KIB, SLICE, TOUCHED_BYTES, VM_CPUS, VM_MEMORY_GIB,
    VMM_ALLOWANCE_MIB, containment_problems, lease_of, memory_events, oom_kill, reading_problems,
};

const GIB: u64 = 1 << 30;

/// The readings, in bytes, of the three fixtures: 118 GiB, 136 GiB and 0.
const SLAB: u64 = 118 * GIB;
const NO_SLAB: u64 = 136 * GIB;
const OVER: u64 = 0;

/// The reading an agent that counts the reclaimable slab as held reports for the third fixture.
const OVER_WITH_SLAB: u64 = 26 * GIB;

/// Asserts the first fixture's file, byte for byte: the kernel's layout, the lines the reading
/// reads, and `SwapCached` after `Cached`, as the kernel writes them, so a reader that matches a
/// line's end and keeps the last match reads the swap cache's 0. Catches a fixture whose text says
/// other numbers than the reading is judged by.
#[test]
fn a_fixture_is_written_as_the_kernel_writes_meminfo() {
    let want = [
        "MemTotal:       268435456 kB",
        "MemFree:         2097152 kB",
        "MemAvailable:   144703488 kB",
        "Buffers:         1048576 kB",
        "Cached:         125829120 kB",
        "SwapCached:            0 kB",
        "SwapTotal:             0 kB",
        "SwapFree:              0 kB",
        "Shmem:           3145728 kB",
        "Slab:           19136512 kB",
        "SReclaimable:   18874368 kB",
        "SUnreclaim:       262144 kB",
    ]
    .map(|line| format!("{line}\n"))
    .concat();
    assert_eq!(FIXTURES[0].meminfo.text(), want);
}

/// Asserts the reading of each fixture: 256 GiB less 2 GiB free, less 118 GiB of page cache that
/// is not shared memory, less 18 GiB of reclaimable slab, is 118 GiB; its twin with no slab reads
/// exactly the 18 GiB of slab more; and slab larger than what is left reads 0, not a wrapped
/// number. Catches a reading that keeps the slab (the first two would be equal) and one that
/// does not stop at 0.
#[test]
fn the_reading_is_memory_less_free_less_page_cache_less_reclaimable_slab() {
    let held: Vec<u64> = FIXTURES.iter().map(|f| f.meminfo.held_bytes()).collect();
    assert_eq!(held, [SLAB, NO_SLAB, OVER]);
    assert_eq!(NO_SLAB - SLAB, SLAB_KIB * 1024);
    assert_eq!(SLAB_KIB, 18 * GIB_KIB);
    assert_eq!(
        FIXTURES.map(|f| f.name),
        ["slab", "no slab", "slab over the rest"]
    );
}

fn beat(bound: usize, host_nonfile_bytes: u64) -> Reading {
    Reading {
        bound,
        host_nonfile_bytes: Some(host_nonfile_bytes),
    }
}

/// Asserts that the readings of an agent that reports the contract pass: each file's reading,
/// with the previous file's in heartbeats sampled before the switch, and heartbeats with no
/// reading ignored.
#[test]
fn readings_that_follow_each_file_pass() {
    let mut beats = vec![
        Reading {
            bound: 0,
            host_nonfile_bytes: None,
        },
        beat(0, SLAB),
        beat(0, SLAB),
        beat(0, SLAB),
        beat(1, SLAB),
        beat(1, NO_SLAB),
        beat(1, NO_SLAB),
        beat(1, NO_SLAB),
        beat(2, NO_SLAB),
        beat(2, OVER),
        beat(2, OVER),
        beat(2, OVER),
    ];
    assert_eq!(reading_problems(&FIXTURES, &beats), Vec::<String>::new());
    beats.push(Reading {
        bound: 2,
        host_nonfile_bytes: None,
    });
    assert_eq!(reading_problems(&FIXTURES, &beats), Vec::<String>::new());
}

/// Asserts what is said of the readings an agent that counts the reclaimable slab as held
/// reports (as the agent did before it took `SReclaimable` out): with the slab bound, 136 GiB,
/// the twin's reading; with slab over the rest, 26 GiB. Each wrong heartbeat is named with what
/// it reported and what the contract gives, and each file whose reading never came is named.
#[test]
fn readings_that_keep_the_slab_are_named_with_the_reading_they_should_have_been() {
    let beats = [
        beat(0, NO_SLAB),
        beat(1, NO_SLAB),
        beat(1, NO_SLAB),
        beat(1, NO_SLAB),
        beat(2, OVER_WITH_SLAB),
    ];
    let rule = "MemTotal - MemFree - (Buffers + Cached - Shmem) - SReclaimable, at least 0";
    assert_eq!(
        reading_problems(&FIXTURES, &beats),
        [
            format!(
                "heartbeat 0, with the fixture `slab` bound over /proc/meminfo, reported host_nonfile_bytes {NO_SLAB} (136.00 GiB), not {SLAB} (118.00 GiB): {rule}"
            ),
            format!(
                "heartbeat 4, with the fixture `slab over the rest` bound over /proc/meminfo, reported host_nonfile_bytes {OVER_WITH_SLAB} (26.00 GiB), not 0 (0.00 GiB): {rule}"
            ),
            format!(
                "0 heartbeats reported the reading of the fixture `slab`, {SLAB} bytes (118.00 GiB); the test waits for {READINGS_EACH}"
            ),
            format!(
                "0 heartbeats reported the reading of the fixture `slab over the rest`, 0 bytes (0.00 GiB); the test waits for {READINGS_EACH}"
            ),
        ]
    );
}

/// Asserts that the previous file's reading is let through only until the new file's has come: a
/// reading that goes back to it after is named. Catches an agent that reads `/proc/meminfo` once
/// and keeps a stale reading beside a fresh one.
#[test]
fn the_previous_files_reading_after_the_new_files_is_named() {
    let mut beats: Vec<Reading> = (0..READINGS_EACH).map(|_| beat(0, SLAB)).collect();
    beats.extend((0..READINGS_EACH).map(|_| beat(1, NO_SLAB)));
    beats.push(beat(1, SLAB));
    beats.extend((0..READINGS_EACH).map(|_| beat(2, OVER)));
    let at = 2 * READINGS_EACH;
    assert_eq!(
        reading_problems(&FIXTURES, &beats),
        [format!(
            "heartbeat {at}, with the fixture `no slab` bound over /proc/meminfo, reported host_nonfile_bytes {SLAB} (118.00 GiB), not {NO_SLAB} (136.00 GiB): MemTotal - MemFree - (Buffers + Cached - Shmem) - SReclaimable, at least 0"
        )]
    );
}

/// Asserts that a heartbeat labelled with a file the test does not have is named, and that no
/// heartbeat at all (an agent that never sends a reading) names each file's missing readings.
#[test]
fn a_heartbeat_past_the_fixtures_and_no_reading_at_all_are_named() {
    assert_eq!(
        reading_problems(&FIXTURES[..1], &[beat(1, SLAB), beat(0, SLAB)]),
        [
            "heartbeat 0 came while fixture 1 was bound, and there are 1 fixtures".to_owned(),
            format!(
                "1 heartbeats reported the reading of the fixture `slab`, {SLAB} bytes (118.00 GiB); the test waits for {READINGS_EACH}"
            ),
        ]
    );
    assert_eq!(reading_problems(&FIXTURES, &[]).len(), FIXTURES.len());
}

/// Asserts the reader of a cgroup's `memory.events`: each counter by name, a line that is not a
/// name and a number left out.
#[test]
fn memory_events_are_read_by_name() {
    let events =
        memory_events("low 0\nhigh 0\nmax 12\noom 3\noom_kill 2\nbroken\noom_group_kill x\n");
    assert_eq!(
        events.into_iter().collect::<Vec<_>>(),
        [
            ("high".to_owned(), 0),
            ("low".to_owned(), 0),
            ("max".to_owned(), 12),
            ("oom".to_owned(), 3),
            ("oom_kill".to_owned(), 2),
        ]
    );
}

/// Asserts the reader of the kernel's OOM record: a kill at a cgroup's limit (with a comma inside
/// `mems_allowed`), a kill of the whole host, which names no cgroup's limit, a record with no
/// prefix, and a record that is no OOM kill.
#[test]
fn an_oom_kill_is_read_from_the_kernels_record() {
    assert_eq!(
        oom_kill(
            "6,2201,48123456,-;oom-kill:constraint=CONSTRAINT_MEMCG,nodemask=(null),cpuset=/,mems_allowed=0,2,oom_memcg=/jobscheduler.slice,task_memcg=/jobscheduler.slice/js-agent-crun.service/actions/l1/ctr,task=hog,pid=812,uid=200000\n"
        ),
        Some(OomKill {
            constraint: "CONSTRAINT_MEMCG".to_owned(),
            oom_memcg: "/jobscheduler.slice".to_owned(),
            task_memcg: "/jobscheduler.slice/js-agent-crun.service/actions/l1/ctr".to_owned(),
            task: "hog".to_owned(),
        })
    );
    assert_eq!(
        oom_kill(
            "oom-kill:constraint=CONSTRAINT_NONE,nodemask=(null),cpuset=/,mems_allowed=0,global_oom,task_memcg=/system.slice/x.service,task=x,pid=9,uid=0"
        ),
        Some(OomKill {
            constraint: "CONSTRAINT_NONE".to_owned(),
            oom_memcg: String::new(),
            task_memcg: "/system.slice/x.service".to_owned(),
            task: "x".to_owned(),
        })
    );
    assert_eq!(
        oom_kill("4,2202,48123457,-;Memory cgroup out of memory: Killed process 812 (hog)"),
        None
    );
}

/// Asserts the lease of a kill is the cgroup above the container's own, and a cgroup that is no
/// container's is its own lease.
#[test]
fn a_kills_lease_is_its_containers_parent() {
    assert_eq!(
        lease_of("/jobscheduler.slice/a/actions/l1/ctr"),
        "/jobscheduler.slice/a/actions/l1"
    );
    assert_eq!(
        lease_of("/system.slice/x.service"),
        "/system.slice/x.service"
    );
}

const TOTAL: u64 = 12 << 30;
const MAX: u64 = 10 << 30;

fn kill_in(lease: &str) -> OomKill {
    OomKill {
        constraint: "CONSTRAINT_MEMCG".to_owned(),
        oom_memcg: SLICE.to_owned(),
        task_memcg: format!("{SLICE}/js-agent-crun.service/actions/{lease}/ctr"),
        task: "hog".to_owned(),
    }
}

fn end(job: &str, outcome: &str, host_memory: bool) -> JobEnd {
    JobEnd {
        job_id: job.to_owned(),
        outcome: outcome.to_owned(),
        exit_code: Some(137),
        host_memory,
    }
}

/// A run that keeps the contract: two leases killed at the slice's limit, reported as such, the
/// other three jobs stopped by the test, the agent beating, the neighbour intact.
fn contained() -> Containment {
    Containment {
        mem_total_bytes: TOTAL,
        slice_max: format!("{MAX}\n"),
        samples: 40,
        sampled_peak: MAX - 4096,
        peak: MAX,
        slice_ooms: 2,
        slice_oom_kills: 2,
        kills: vec![kill_in("l1"), kill_in("l2"), kill_in("l2")],
        ends: vec![
            end("hog-1", "failed", true),
            end("hog-2", "failed", true),
            end("hog-3", "killed", false),
            end("hog-4", "killed", false),
            end("hog-5", "killed", false),
        ],
        started: 5,
        missed: Vec::new(),
        beats_after: 3,
        agent_state: "active".to_owned(),
        agent_restarts: 0,
        neighbour: Neighbour {
            status: Some(0),
            verdict: INTACT.to_owned(),
            oom_kills: 0,
            restarts: 0,
        },
    }
}

/// Asserts that a run that keeps the contract passes, a kill counted once per lease however many
/// records the kernel wrote for it.
#[test]
fn a_contained_run_passes() {
    assert_eq!(containment_problems(&contained()), Vec::<String>::new());
}

/// Asserts what is said of a run on a package whose slice has no limit (as before the package
/// shipped its slice drop-in): `memory.max` is `max`, the kernel killed a job for the whole
/// host's memory, and the agent's report of it matches no kill at the slice's limit. Each line is
/// asserted whole.
#[test]
fn a_slice_with_no_limit_and_a_kill_of_the_whole_host_are_named() {
    let mut seen = contained();
    seen.slice_max = "max\n".to_owned();
    seen.slice_ooms = 0;
    seen.slice_oom_kills = 1;
    seen.kills = vec![OomKill {
        constraint: "CONSTRAINT_NONE".to_owned(),
        oom_memcg: String::new(),
        task_memcg: format!("{SLICE}/js-agent-crun.service/actions/l1/ctr"),
        task: "hog".to_owned(),
    }];
    seen.ends[1] = end("hog-2", "killed", false);
    assert_eq!(
        containment_problems(&seen),
        [
            format!(
                "/jobscheduler.slice: memory.max is \"max\", no limit below the guest's {TOTAL} bytes: its jobs take the memory of every unit outside it"
            ),
            "/jobscheduler.slice: memory.events grew by oom 0 and oom_kill 1: the jobs never reached its limit, so the test proved nothing".to_owned(),
            "the kernel killed hog in /jobscheduler.slice/js-agent-crun.service/actions/l1/ctr with constraint CONSTRAINT_NONE at \"\": not a kill at the slice's limit of a process in the slice".to_owned(),
        ]
    );
}

/// Asserts that a limit at or above the guest's memory is no limit, and that a slice whose limit
/// the load never reached (no `oom_kill`) proved nothing.
#[test]
fn a_limit_above_the_guest_and_a_limit_never_reached_are_named() {
    let mut seen = contained();
    seen.slice_max = TOTAL.to_string();
    seen.slice_oom_kills = 0;
    assert_eq!(
        containment_problems(&seen),
        [
            format!(
                "/jobscheduler.slice: memory.max is \"{TOTAL}\", no limit below the guest's {TOTAL} bytes: its jobs take the memory of every unit outside it"
            ),
            "/jobscheduler.slice: memory.events grew by oom 2 and oom_kill 0: the jobs never reached its limit, so the test proved nothing".to_owned(),
        ]
    );
}

/// Asserts that a read of the slice's memory over its limit, a peak over it, and a run in which
/// the slice was never read are each named.
#[test]
fn memory_over_the_limit_and_no_reading_are_named() {
    let mut seen = contained();
    seen.sampled_peak = MAX + 1;
    seen.peak = MAX + 8192;
    assert_eq!(
        containment_problems(&seen),
        [
            format!(
                "/jobscheduler.slice: memory.current read {} bytes, over its memory.max of {MAX}",
                MAX + 1
            ),
            format!(
                "/jobscheduler.slice: memory.peak is {} bytes, over its memory.max of {MAX}",
                MAX + 8192
            ),
        ]
    );
    let mut unread = contained();
    unread.samples = 0;
    assert_eq!(
        containment_problems(&unread),
        ["/jobscheduler.slice: memory.current was never read while the jobs ran"]
    );
}

/// Asserts that a kill at another cgroup's limit, and a kill at the slice's limit of a process
/// outside it, are each named, and that the agent's reported kills are then not those the kernel
/// made in the slice.
#[test]
fn a_kill_at_another_limit_or_outside_the_slice_is_named() {
    let mut seen = contained();
    seen.kills = vec![
        kill_in("l1"),
        OomKill {
            oom_memcg: format!("{SLICE}/js-agent-crun.service/actions/l2"),
            ..kill_in("l2")
        },
        OomKill {
            task_memcg: "/system.slice/js-blackbox-neighbour.service".to_owned(),
            task: "neighbour".to_owned(),
            ..kill_in("l3")
        },
    ];
    assert_eq!(
        containment_problems(&seen),
        [
            "the kernel killed hog in /jobscheduler.slice/js-agent-crun.service/actions/l2/ctr with constraint CONSTRAINT_MEMCG at \"/jobscheduler.slice/js-agent-crun.service/actions/l2\": not a kill at the slice's limit of a process in the slice".to_owned(),
            "the kernel killed neighbour in /system.slice/js-blackbox-neighbour.service with constraint CONSTRAINT_MEMCG at \"/jobscheduler.slice\": not a kill at the slice's limit of a process in the slice".to_owned(),
            "the agent reported 2 jobs killed for the host's memory; the kernel killed in 3 leases: {\"/jobscheduler.slice/js-agent-crun.service/actions/l1\", \"/jobscheduler.slice/js-agent-crun.service/actions/l2\", \"/system.slice/js-blackbox-neighbour.service\"}".to_owned(),
        ]
    );
}

/// Asserts what is said of the agent's reports: no kill logged at all, a job whose end is not
/// reported, and a job reported failed that is neither a kill for the host's memory nor the stop
/// the test sent (as a job killed at a limit of its own would be, `out_of_memory`).
#[test]
fn the_agents_reports_of_the_kills_and_the_ends_are_judged() {
    let mut seen = contained();
    seen.kills.clear();
    seen.ends = vec![
        end("hog-1", "failed", true),
        end("hog-2", "out_of_memory", false),
        end("hog-3", "killed", false),
        end("hog-4", "killed", false),
    ];
    assert_eq!(
        containment_problems(&seen),
        [
            "the agent reported 1 jobs killed for the host's memory; the kernel killed in 0 leases: {}".to_owned(),
            "the agent reported the end of 4 of the 5 jobs started".to_owned(),
            "job hog-2 ended out_of_memory (exit Some(137)): neither a kill for the host's memory nor the stop the test sent".to_owned(),
        ]
    );
}

/// Asserts that a wait of the run that ran out is named first, as the wait said it, even when
/// what was read passes.
#[test]
fn a_wait_that_ran_out_is_named() {
    let mut seen = contained();
    let ran_out =
        "the agent's heartbeats after the last result: not seen within 120s: 1 heartbeats";
    seen.missed = vec![ran_out.to_owned()];
    assert_eq!(containment_problems(&seen), [ran_out]);
}

/// Asserts that an agent that stopped beating, whose unit is not active, or that was restarted
/// is named, each alone.
#[test]
fn an_agent_that_stopped_or_restarted_is_named() {
    let line = |beats: u32, state: &str, restarts: u64| {
        format!(
            "the agent beat {beats} times after the last result; its unit is {state} and restarted {restarts} times"
        )
    };
    let mut silent = contained();
    silent.beats_after = 0;
    assert_eq!(containment_problems(&silent), [line(0, "active", 0)]);
    let mut failed = contained();
    failed.agent_state = "failed".to_owned();
    assert_eq!(containment_problems(&failed), [line(3, "failed", 0)]);
    let mut restarted = contained();
    restarted.agent_restarts = 1;
    assert_eq!(containment_problems(&restarted), [line(3, "active", 1)]);
}

/// Asserts that a neighbour that did not end 0, whose block changed, that was OOM killed, or that
/// was restarted, is named, each alone.
#[test]
fn a_neighbour_that_was_hurt_is_named() {
    let line = |status: Option<i64>, verdict: &str, kills: u64, restarts: u64| {
        format!(
            "the neighbour outside the slice ended {status:?} saying {verdict:?}, with {kills} OOM kills and {restarts} restarts"
        )
    };
    let mut never = contained();
    never.neighbour.status = None;
    assert_eq!(containment_problems(&never), [line(None, INTACT, 0, 0)]);
    let mut changed = contained();
    changed.neighbour.verdict = "page 7 changed".to_owned();
    assert_eq!(
        containment_problems(&changed),
        [line(Some(0), "page 7 changed", 0, 0)]
    );
    let mut killed = contained();
    killed.neighbour.oom_kills = 1;
    assert_eq!(containment_problems(&killed), [line(Some(0), INTACT, 1, 0)]);
    let mut restarted = contained();
    restarted.neighbour.restarts = 2;
    assert_eq!(
        containment_problems(&restarted),
        [line(Some(0), INTACT, 0, 2)]
    );
}

/// The packaged slice drop-in's `MemoryMax=`, a percent of the memory, read from the file the
/// package installs.
fn packaged_percent() -> u64 {
    let at = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../packaging/js-agent/deb/jobscheduler-slice.conf");
    let text =
        std::fs::read_to_string(&at).unwrap_or_else(|e| panic!("read {}: {e}", at.display()));
    let value = text
        .lines()
        .find_map(|line| line.strip_prefix("MemoryMax="))
        .unwrap_or_else(|| panic!("{}: no MemoryMax=", at.display()));
    value
        .strip_suffix('%')
        .and_then(|n| n.parse().ok())
        .unwrap_or_else(|| panic!("{}: MemoryMax={value} is not a percent", at.display()))
}

/// The lines of the `blackbox_test` called `name` in this package's BUCK file, up to its `)`.
fn buck_test(name: &str) -> Vec<String> {
    let at = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("BUCK");
    let text =
        std::fs::read_to_string(&at).unwrap_or_else(|e| panic!("read {}: {e}", at.display()));
    let head = format!("blackbox_test(\n    name = \"{name}\",\n");
    let from = text
        .find(&head)
        .unwrap_or_else(|| panic!("BUCK has no blackbox_test {name}"));
    text[from..]
        .lines()
        .take_while(|line| *line != ")")
        .map(str::to_owned)
        .collect()
}

/// Asserts the slice test's load against the package's own drop-in on the VM the BUCK file
/// books: the BUCK file books [`VM_CPUS`] and [`VM_MEMORY_GIB`]; one job's touch fits under the
/// slice's limit, the five together are over it (so the limit is reached), the five bookings fit
/// under it (so the agent admits them all), and what is left outside the slice holds the
/// neighbour. Catches a drop-in or a booking that would let the test pass without reaching the
/// limit.
#[test]
fn the_slice_tests_load_is_over_the_packaged_limit_on_the_vm_it_books() {
    let test = buck_test("slice_containment");
    assert!(test.contains(&format!("    cpus = {VM_CPUS},")), "{test:?}");
    assert!(
        test.contains(&format!("    memory_gib = {VM_MEMORY_GIB},")),
        "{test:?}"
    );
    let guest = (VM_MEMORY_GIB << 30) - (VMM_ALLOWANCE_MIB << 20);
    let limit = guest / 100 * packaged_percent();
    let jobs = u64::try_from(JOBS).unwrap_or(u64::MAX);
    assert!(TOUCHED_BYTES < limit, "{TOUCHED_BYTES} {limit}");
    assert!(
        jobs * TOUCHED_BYTES > limit,
        "{jobs} x {TOUCHED_BYTES} {limit}"
    );
    assert!(
        jobs * BOOKED_BYTES < limit,
        "{jobs} x {BOOKED_BYTES} {limit}"
    );
    assert!(
        NEIGHBOUR_BYTES < (guest - limit) / 4,
        "{NEIGHBOUR_BYTES} {guest} {limit}"
    );
    assert_eq!(TOUCHED_BYTES, 3 * BOOKED_BYTES);
}
