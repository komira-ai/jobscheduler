//! The judge of the host's contract tests (`memory_reading` and `slice_containment`, the VM
//! tests of this package), on its own: the `/proc/meminfo` fixtures and the reading each must
//! give, the judge of the readings an agent's heartbeats carried, the readers of the kernel's
//! cgroup counters and OOM records, the judge of the jobs' swap margin, and the slice test's
//! sizes against the package's own slice drop-in and the BUCK file that books its VM. Nothing here
//! waits, starts a program or opens a socket.

use js_blackbox::{
    ACTIONS, BOOKED_BYTES, FIXTURES, GIB_KIB, INTACT, JOBS, JobEnd, NEIGHBOUR_BYTES,
    NEIGHBOUR_MIN_BYTES, Neighbour, OomKill, PAGES_IN_A_ROUND, RANDOM_PAGES, READINGS_EACH,
    Reading, SLAB_KIB, SLICE, SWAP_BYTES, SYSTEM_ALLOWANCE_BYTES, SwapMargin, TOUCHED_BYTES,
    VM_CPUS, VM_MEMORY_GIB, VMM_ALLOWANCE_MIB, memory_events, oom_kill, reading_problems,
    swap_margin_problems,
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

/// Asserts the reader of a cgroup's `memory.events` and `memory.stat`: each counter by name, a
/// line that is not a name and a number left out.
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

/// The guest's memory, in bytes: what the VM books less the VMM's allowance.
const GUEST: u64 = (VM_MEMORY_GIB << 30) - (VMM_ALLOWANCE_MIB << 20);

fn end(job: &str, outcome: &str, host_memory: bool) -> JobEnd {
    JobEnd {
        job_id: job.to_owned(),
        outcome: outcome.to_owned(),
        exit_code: Some(137),
        host_memory,
    }
}

/// A run that keeps the contract: no limit on the slice, writeback on, the jobs' memory in zswap
/// and on the swap file, no kill, every job ended by the test's stop, the agent beating, the
/// neighbour intact and never swapped.
fn margined() -> SwapMargin {
    SwapMargin {
        slice_max: "max\n".to_owned(),
        writeback: "1\n".to_owned(),
        samples: 240,
        zswapped_peak: 300 << 20,
        swap_file_peak: 900 << 20,
        slice_ooms: 0,
        slice_oom_kills: 0,
        kills: Vec::new(),
        ends: (1..=4)
            .map(|n| end(&format!("hog-{n}"), "killed", false))
            .collect(),
        started: 4,
        missed: Vec::new(),
        beats_after: 3,
        agent_state: "active".to_owned(),
        agent_restarts: 0,
        neighbour: Neighbour {
            status: Some(0),
            verdict: INTACT.to_owned(),
            oom_kills: 0,
            restarts: 0,
            swap_peak: 0,
        },
    }
}

/// Asserts that a run that keeps the contract passes.
#[test]
fn a_run_with_the_swap_as_the_margin_passes() {
    assert_eq!(swap_margin_problems(&margined()), Vec::<String>::new());
}

/// Asserts what is said of a run on a package of before (its slice drop-in's `MemoryMax=85%`,
/// the agent's writeback 0): `memory.max` is a number, `memory.zswap.writeback` reads 0, nothing
/// reached the swap file, the slice's limit was reached and the kernel killed a job at it, which
/// the agent reported as a kill for the host's memory. Each line is asserted whole.
#[test]
fn a_slice_with_a_limit_and_writeback_off_and_its_kill_are_named() {
    let mut seen = margined();
    seen.slice_max = "3554627584\n".to_owned();
    seen.writeback = "0\n".to_owned();
    seen.swap_file_peak = 0;
    seen.slice_ooms = 1;
    seen.slice_oom_kills = 1;
    seen.kills = vec![OomKill {
        constraint: "CONSTRAINT_MEMCG".to_owned(),
        oom_memcg: SLICE.to_owned(),
        task_memcg: format!("{ACTIONS}/l1/ctr"),
        task: "hog".to_owned(),
    }];
    seen.ends[0] = end("hog-1", "failed", true);
    assert_eq!(
        swap_margin_problems(&seen),
        [
            "/jobscheduler.slice: memory.max is \"3554627584\", not \"max\": the jobs' slice has a limit, and the kernel ends a job when the jobs reach it".to_owned(),
            "/jobscheduler.slice/js-agent-crun.service/actions: memory.zswap.writeback is \"0\", not \"1\": the jobs' pages zswap cannot keep stay in memory".to_owned(),
            format!(
                "/jobscheduler.slice: zswap held at most {} bytes of the jobs' memory and the swap file 0: the jobs' memory never went to both, so the test proved nothing",
                300 << 20
            ),
            "/jobscheduler.slice: memory.events grew by oom 1 and oom_kill 1".to_owned(),
            "the kernel killed hog in /jobscheduler.slice/js-agent-crun.service/actions/l1/ctr with constraint CONSTRAINT_MEMCG at \"/jobscheduler.slice\"".to_owned(),
            "job hog-1 ended failed (exit Some(137), killed for the host's memory: true): not the stop the test sent".to_owned(),
        ]
    );
}

/// Asserts that a kill of the whole host (no cgroup's limit: writeback off with no limit, zswap
/// full) is named even when the slice's own counters did not grow, as is the job the agent
/// reported killed for the host's memory; and that the slice's `oom_kill` growing alone, as it
/// does at such a kill (the slice had no OOM of its own), is named too.
#[test]
fn a_kill_of_the_whole_host_is_named() {
    let mut seen = margined();
    seen.kills = vec![OomKill {
        constraint: "CONSTRAINT_NONE".to_owned(),
        oom_memcg: String::new(),
        task_memcg: format!("{ACTIONS}/l2/ctr"),
        task: "hog".to_owned(),
    }];
    seen.ends[1] = end("hog-2", "failed", true);
    assert_eq!(
        swap_margin_problems(&seen),
        [
            "the kernel killed hog in /jobscheduler.slice/js-agent-crun.service/actions/l2/ctr with constraint CONSTRAINT_NONE at \"\"".to_owned(),
            "job hog-2 ended failed (exit Some(137), killed for the host's memory: true): not the stop the test sent".to_owned(),
        ]
    );
    let mut counted = margined();
    counted.slice_oom_kills = 1;
    assert_eq!(
        swap_margin_problems(&counted),
        ["/jobscheduler.slice: memory.events grew by oom 0 and oom_kill 1"]
    );
}

/// Asserts that a load that never pressed the guest's memory proved nothing: no read of the
/// slice's memory, and no memory in zswap or none on the swap file, are each named.
#[test]
fn a_load_that_never_reached_zswap_or_the_swap_file_is_named() {
    let line = |zswap: u64, file: u64| {
        format!(
            "/jobscheduler.slice: zswap held at most {zswap} bytes of the jobs' memory and the swap file {file}: the jobs' memory never went to both, so the test proved nothing"
        )
    };
    let mut unread = margined();
    unread.samples = 0;
    unread.zswapped_peak = 0;
    unread.swap_file_peak = 0;
    assert_eq!(
        swap_margin_problems(&unread),
        [
            "/jobscheduler.slice: its memory was never read while the jobs ran".to_owned(),
            line(0, 0),
        ]
    );
    let mut no_zswap = margined();
    no_zswap.zswapped_peak = 0;
    assert_eq!(swap_margin_problems(&no_zswap), [line(0, 900 << 20)]);
    let mut no_file = margined();
    no_file.swap_file_peak = 0;
    assert_eq!(swap_margin_problems(&no_file), [line(300 << 20, 0)]);
}

/// Asserts what is said of the agent's reports: a job whose end is not reported, a job that
/// ended on its own (exited 0) and one ended for running out of memory, each not the test's stop.
#[test]
fn the_agents_reports_of_the_ends_are_judged() {
    let mut seen = margined();
    seen.ends = vec![
        end("hog-1", "killed", false),
        end("hog-2", "out_of_memory", false),
        JobEnd {
            exit_code: Some(0),
            ..end("hog-3", "succeeded", false)
        },
    ];
    assert_eq!(
        swap_margin_problems(&seen),
        [
            "the agent reported the end of 3 of the 4 jobs started".to_owned(),
            "job hog-2 ended out_of_memory (exit Some(137), killed for the host's memory: false): not the stop the test sent".to_owned(),
            "job hog-3 ended succeeded (exit Some(0), killed for the host's memory: false): not the stop the test sent".to_owned(),
        ]
    );
}

/// Asserts that a wait of the run that ran out is named first, as the wait said it, even when
/// what was read passes.
#[test]
fn a_wait_that_ran_out_is_named() {
    let mut seen = margined();
    let ran_out = "the jobs holding the 4294967296 bytes they touch: not seen within 1200s: 3221225472 bytes held";
    seen.missed = vec![ran_out.to_owned()];
    assert_eq!(swap_margin_problems(&seen), [ran_out]);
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
    let mut silent = margined();
    silent.beats_after = 0;
    assert_eq!(swap_margin_problems(&silent), [line(0, "active", 0)]);
    let mut failed = margined();
    failed.agent_state = "failed".to_owned();
    assert_eq!(swap_margin_problems(&failed), [line(3, "failed", 0)]);
    let mut restarted = margined();
    restarted.agent_restarts = 1;
    assert_eq!(swap_margin_problems(&restarted), [line(3, "active", 1)]);
}

/// Asserts that a neighbour that did not end 0, whose block changed, that was OOM killed, that
/// was restarted, or any of whose memory was swapped out, is named, each alone.
#[test]
fn a_neighbour_that_was_hurt_is_named() {
    let line = |status: Option<i64>, verdict: &str, kills: u64, restarts: u64, swap: u64| {
        format!(
            "the neighbour outside the slice ended {status:?} saying {verdict:?}, with {kills} OOM kills, {restarts} restarts and up to {swap} bytes of its memory swapped out"
        )
    };
    let mut never = margined();
    never.neighbour.status = None;
    assert_eq!(swap_margin_problems(&never), [line(None, INTACT, 0, 0, 0)]);
    let mut changed = margined();
    changed.neighbour.verdict = "page 7 changed".to_owned();
    assert_eq!(
        swap_margin_problems(&changed),
        [line(Some(0), "page 7 changed", 0, 0, 0)]
    );
    let mut killed = margined();
    killed.neighbour.oom_kills = 1;
    assert_eq!(
        swap_margin_problems(&killed),
        [line(Some(0), INTACT, 1, 0, 0)]
    );
    let mut restarted = margined();
    restarted.neighbour.restarts = 2;
    assert_eq!(
        swap_margin_problems(&restarted),
        [line(Some(0), INTACT, 0, 2, 0)]
    );
    let mut swapped = margined();
    swapped.neighbour.swap_peak = 4096;
    assert_eq!(
        swap_margin_problems(&swapped),
        [line(Some(0), INTACT, 0, 0, 4096)]
    );
}

/// The packaged slice drop-in's text.
fn packaged_dropin() -> String {
    let at = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../packaging/js-agent/deb/jobscheduler-slice.conf");
    std::fs::read_to_string(&at).unwrap_or_else(|e| panic!("read {}: {e}", at.display()))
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
/// books: the BUCK file books [`VM_CPUS`] and [`VM_MEMORY_GIB`]; the drop-in sets the slice no
/// `MemoryMax=` (else the kernel would end a job at it and the test could not pass); the jobs
/// together touch more than the guest's memory (so their memory must leave it), while what they
/// touch, the neighbour and the guest's own [`SYSTEM_ALLOWANCE_BYTES`] fit in the guest's memory
/// and its swap file (so a kill is the package's failure, not the load's); the bookings fit in the
/// guest's memory (so the agent admits them all); most of each job's pages are ones zswap cannot
/// keep (so some must reach the swap file); and the neighbour's floor holds its block. Catches a
/// drop-in or a load that would let the test pass without the swap file taking the jobs' memory.
#[test]
fn the_slice_tests_load_is_over_the_guests_memory_and_within_its_swap() {
    let test = buck_test("slice_containment");
    assert!(test.contains(&format!("    cpus = {VM_CPUS},")), "{test:?}");
    assert!(
        test.contains(&format!("    memory_gib = {VM_MEMORY_GIB},")),
        "{test:?}"
    );
    let dropin = packaged_dropin();
    assert!(
        !dropin
            .lines()
            .any(|line| line.trim_start().starts_with("MemoryMax=")),
        "{dropin}"
    );
    let jobs = u64::try_from(JOBS).unwrap_or(u64::MAX);
    assert!(
        jobs * TOUCHED_BYTES > GUEST,
        "{jobs} x {TOUCHED_BYTES} {GUEST}"
    );
    let load = jobs * TOUCHED_BYTES + NEIGHBOUR_MIN_BYTES + SYSTEM_ALLOWANCE_BYTES;
    assert!(load < GUEST + SWAP_BYTES, "{load} {GUEST} + {SWAP_BYTES}");
    assert!(
        jobs * BOOKED_BYTES < GUEST,
        "{jobs} x {BOOKED_BYTES} {GUEST}"
    );
    // Sizes of constants alone, checked as the test is compiled.
    const {
        assert!(2 * RANDOM_PAGES > PAGES_IN_A_ROUND);
        assert!(NEIGHBOUR_MIN_BYTES > NEIGHBOUR_BYTES);
        assert!(NEIGHBOUR_MIN_BYTES < GUEST / 8);
    };
}
