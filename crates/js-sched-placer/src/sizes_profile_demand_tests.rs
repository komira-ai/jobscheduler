//! How far over its cores a host's readings showed it, and the series a class learns of a run
//! its host squeezed. Hosts of 88 cores; every clock is the test's.

use js_types::sched::usage::NodeLoad;

use super::{MOST_PERMILLE, MOST_WINDOWS, ONE, Read, Squeeze, Squeezes, Window, permille, squeeze};
use crate::engine::rig::{Tables, at, host};
use crate::sizes::Curves;
use crate::sizes::curve_rig::series_run;

/// The cores of a host of the tests, in millicores.
const CORES: u64 = 88_000;

/// A host's agent: its counters, which each reading carries forward.
struct Agent {
    seq: u64,
    mono_usec: u64,
    cpu_usec: u64,
    waited_usec: u64,
}

impl Agent {
    /// An agent whose pressure counter has started (a counter at 0 reads as none).
    fn new() -> Self {
        Self {
            seq: 1,
            mono_usec: 1_000_000,
            cpu_usec: 0,
            waited_usec: 1_000,
        }
    }

    /// The reading its counters make now.
    fn load(&self) -> NodeLoad {
        NodeLoad {
            seq: self.seq,
            mono_usec: self.mono_usec,
            cpu_usage_usec: self.cpu_usec,
            cpu_pressure_some_total_usec: self.waited_usec,
            ..NodeLoad::default()
        }
    }

    /// The reading after `ms` more milliseconds in which the host was `busy` millicores busy and
    /// some task waited for a CPU `waited` thousandths of the time.
    fn after(&mut self, ms: u64, busy: u64, waited: u64) -> NodeLoad {
        self.seq += 1;
        self.mono_usec += ms * 1_000;
        self.cpu_usec += busy * ms;
        self.waited_usec += ms * waited;
        self.load()
    }
}

/// A series of a point a second of `points` over `secs` seconds.
fn read(points: Vec<u32>, granularity_secs: u32, run_usec: u64) -> Read {
    Read {
        granularity_secs,
        points,
        run_usec,
        partial: false,
    }
}

/// `n` points of `value`, then `m` of `then`.
fn steps((n, value): (usize, u32), (m, then): (usize, u32)) -> Vec<u32> {
    let mut points = vec![value; n];
    points.extend(std::iter::repeat_n(then, m));
    points
}

/// The CPU a series holds, in sixteenths of a core-millisecond: each point over the
/// milliseconds it covers, the last over what is left of the run.
fn work(read: &Read) -> u64 {
    let g = u64::from(read.granularity_secs) * 1_000;
    let run_ms = read.run_usec / 1_000;
    read.points
        .iter()
        .enumerate()
        .map(|(i, point)| {
            let from = i as u64 * g;
            u64::from(*point) * (run_ms.min(from + g) - from)
        })
        .sum()
}

/// The windows `squeezes` keeps of `on`.
fn windows(squeezes: &Squeezes, on: &str) -> Vec<Window> {
    squeezes
        .hosts
        .get(&host(on))
        .map_or_else(Vec::new, |kept| kept.windows.iter().copied().collect())
}

/// Asserts the series a run its host squeezed throughout by 1.6 is learned as: a job that asks
/// 32 cores for 10 s and then 2 cores for 30 s, on a host whose readings show 140.8 cores
/// demanded of its 88 (88 busy, and some task waiting for a CPU 60% of the time), got 20 cores
/// for 16 s and 1.25 cores for 48 s; read back, it is its 32 cores for 10 s and 2 cores for 30 s
/// again, a run of 40 s, its CPU the same. Catches a run learned as its host gave it (the
/// squeezed burst and the longer run), one scaled up and not shortened (it books 32 cores for
/// 16 s, more CPU than the run did), and one shortened and not scaled.
#[test]
fn a_run_its_host_squeezed_is_learned_as_it_would_have_run_with_room() {
    let mut squeezes = Squeezes::default();
    let mut agent = Agent::new();
    squeezes.heard(&host("a"), &agent.load(), CORES, at(10_000));
    squeezes.heard(
        &host("a"),
        &agent.after(64_000, CORES, 600),
        CORES,
        at(74_000),
    );
    assert_eq!(
        windows(&squeezes, "a"),
        [Window {
            from_ms: 10_000,
            to_ms: 74_000,
            permille: 1_600
        }]
    );
    let squeeze = Squeeze {
        start_ms: 10_000,
        cores: CORES,
        windows: windows(&squeezes, "a"),
    };
    let got = read(steps((16, 320), (48, 20)), 1, 64_000_000);
    let asked = squeeze.demand(&got).expect("its host squeezed it");
    assert_eq!(asked, read(steps((10, 512), (30, 32)), 1, 40_000_000));
    assert_eq!(work(&asked), work(&got));
}

/// Asserts that a run is learned as recorded when its host's readings show it at or under its
/// cores: 80 cores busy with none waiting, 88 busy with none waiting (the boundary), and 80 busy
/// with some task waiting 10% of the time (88 demanded) each keep a window of 1, and a run in
/// them is not changed. Catches a squeeze read from busy cores alone above 1 or below it, and a
/// run on a host with room learned as other than recorded.
#[test]
fn a_host_at_or_under_its_cores_squeezes_no_run() {
    let mut squeezes = Squeezes::default();
    let mut agent = Agent::new();
    squeezes.heard(&host("a"), &agent.load(), CORES, at(0));
    for (n, (busy, waited)) in [(80_000, 0), (CORES, 0), (80_000, 100)].iter().enumerate() {
        let to = (n as u64 + 1) * 5_000;
        squeezes.heard(
            &host("a"),
            &agent.after(5_000, *busy, *waited),
            CORES,
            at(to),
        );
    }
    let kept = windows(&squeezes, "a");
    assert_eq!(
        kept.iter().map(|w| w.permille).collect::<Vec<_>>(),
        [ONE, ONE, ONE]
    );
    let squeeze = Squeeze {
        start_ms: 0,
        cores: CORES,
        windows: kept,
    };
    let got = read(steps((5, 320), (10, 20)), 1, 15_000_000);
    assert_eq!(squeeze.demand(&got), None);
}

/// Asserts the bounds of a squeeze: 88 cores busy and some task waiting all the time is 2 (the
/// most the demand counts of busy cores), demand of three times the cores is held at 2, a host of
/// no cores reads 1, and a demand under the cores reads 1. Catches a squeeze that is not held,
/// and one that divides by no cores.
#[test]
fn a_squeeze_is_held_between_one_and_two() {
    assert_eq!(squeeze(176_000, CORES), MOST_PERMILLE);
    assert_eq!(squeeze(264_000, CORES), MOST_PERMILLE);
    assert_eq!(squeeze(132_000, CORES), 1_500);
    assert_eq!(squeeze(132_000, 0), ONE);
    assert_eq!(squeeze(44_000, CORES), ONE);
}

/// Asserts that only the seconds a window over the cores covers are changed: a run of 64 s
/// whose first 16 s were squeezed by 1.6 and whose last 48 s no window covers (the host was not
/// heard then) is learned as 32 cores for 10 s, then its 48 s at 1.25 cores as recorded, a run
/// of 58 s; and a point half in a window of 2 and half in none is read at 1.5, the mean of its
/// seconds. Catches a squeeze spread over the whole run, and a second no window covers read at
/// the squeeze of its neighbours.
#[test]
fn seconds_no_window_covers_are_learned_as_recorded() {
    let first = Window {
        from_ms: 0,
        to_ms: 16_000,
        permille: 1_600,
    };
    let squeeze = Squeeze {
        start_ms: 0,
        cores: CORES,
        windows: vec![first],
    };
    let got = read(steps((16, 320), (48, 20)), 1, 64_000_000);
    let asked = squeeze.demand(&got).expect("squeezed at its start");
    assert_eq!(asked, read(steps((10, 512), (48, 20)), 1, 58_000_000));
    assert_eq!(work(&asked), work(&got));

    let half = Window {
        from_ms: 1_000,
        to_ms: 3_000,
        permille: MOST_PERMILLE,
    };
    let squeeze = Squeeze {
        start_ms: 0,
        cores: CORES,
        windows: vec![half],
    };
    assert_eq!(squeeze.over(0, 2), 1_500);
    assert_eq!(squeeze.over(2, 2), 1_500);
    assert_eq!(squeeze.over(4, 2), ONE);
}

/// Asserts a coarse series is put back on its own granularity: eight points of 2 s at 10 cores
/// over a run of 15 s (its last point covers 1 s), squeezed by 2 throughout, is learned as four
/// points of 2 s at 20 cores over 7.5 s (its last point covering 1.5 s), its CPU the same.
/// Catches points put back on seconds, and a last point read over a whole point.
#[test]
fn a_coarse_series_is_put_back_on_its_own_granularity() {
    let squeeze = Squeeze {
        start_ms: 0,
        cores: CORES,
        windows: vec![Window {
            from_ms: 0,
            to_ms: 15_000,
            permille: MOST_PERMILLE,
        }],
    };
    let got = read(vec![160; 8], 2, 15_000_000);
    let asked = squeeze.demand(&got).expect("squeezed");
    assert_eq!(asked, read(vec![320; 4], 2, 7_500_000));
    assert_eq!(work(&asked), work(&got));
}

/// Asserts which readings make a window and how long a host keeps them: a host's first reading
/// makes none; a reading whose sequence does not move on (its agent restarted) makes none and is
/// the base of the next; windows ending an hour before the newest go; at most [`MOST_WINDOWS`]
/// are kept, the oldest going first; another host's readings make windows of its own; and a host
/// forgotten keeps none. Catches a window across an agent's restart, a history that grows without
/// end, and one host's readings read as another's.
#[test]
fn a_host_keeps_its_windows_for_an_hour_and_no_more_than_the_most() {
    let mut squeezes = Squeezes::default();
    let agent = Agent::new();
    squeezes.heard(&host("a"), &agent.load(), CORES, at(0));
    assert_eq!(windows(&squeezes, "a"), []);
    let restarted = NodeLoad {
        seq: 1,
        ..agent.load()
    };
    squeezes.heard(&host("a"), &restarted, CORES, at(5_000));
    assert_eq!(windows(&squeezes, "a"), [], "no window across a restart");
    let mut agent = Agent::new();
    squeezes.heard(
        &host("a"),
        &agent.after(5_000, CORES, 500),
        CORES,
        at(10_000),
    );
    assert_eq!(
        windows(&squeezes, "a"),
        [Window {
            from_ms: 5_000,
            to_ms: 10_000,
            permille: 1_500
        }]
    );
    let mut b = Agent::new();
    squeezes.heard(&host("b"), &b.load(), CORES, at(0));
    squeezes.heard(&host("b"), &b.after(10_000, 44_000, 0), CORES, at(10_000));
    assert_eq!(windows(&squeezes, "b").len(), 1);
    assert_eq!(windows(&squeezes, "a").len(), 1);

    // An hour and a millisecond after the first window ended, it goes.
    let later = 10_000 + 3_600_001;
    squeezes.heard(&host("a"), &agent.after(5_000, CORES, 0), CORES, at(later));
    assert_eq!(
        windows(&squeezes, "a"),
        [Window {
            from_ms: 10_000,
            to_ms: later,
            permille: ONE
        }]
    );

    let mut now = later;
    for _ in 0..MOST_WINDOWS + 3 {
        now += 100;
        squeezes.heard(&host("a"), &agent.after(100, CORES, 0), CORES, at(now));
    }
    let kept = windows(&squeezes, "a");
    assert_eq!(kept.len(), MOST_WINDOWS);
    assert_eq!(kept[0].from_ms, later + 300);
    assert_eq!(kept[MOST_WINDOWS - 1].to_ms, now);

    squeezes.forget(&host("a"));
    assert_eq!(windows(&squeezes, "a"), []);
    assert_eq!(windows(&squeezes, "b").len(), 1);
}

/// 88 cores, in sixteenths of a core: every core of a host of the tests.
const ALL: u32 = 1_408;

/// A window from 0 to `to_ms` at a squeeze of 2.
fn doubled(to_ms: u64) -> Vec<Window> {
    vec![Window {
        from_ms: 0,
        to_ms,
        permille: MOST_PERMILLE,
    }]
}

/// Asserts that no point is learned above its host's cores: a run recorded at all 88 cores for
/// 40 s on a host twice over its cores got every core it could use, and is learned as recorded;
/// a run at 60 cores for 30 s is read at the squeeze that brings it to the 88 cores, not at 120,
/// over the seconds that hold its work (30 s x 60 cores over 88, 20.46 s, every point at the 88
/// cores); and a run at 88 cores for 10 s then 2 cores for 30 s keeps its burst and has its tail
/// read at 4 cores over 15 s.
/// Catches a point times the squeeze with no ceiling (176 cores, twice any host), a ceiling that
/// drops the CPU the run did, and a ceiling applied to the whole run where one point reached it.
#[test]
fn a_point_is_never_learned_above_its_hosts_cores() {
    let squeeze = Squeeze {
        start_ms: 0,
        cores: CORES,
        windows: doubled(64_000),
    };
    let full = read(vec![ALL; 40], 1, 40_000_000);
    assert_eq!(squeeze.held(u64::from(ALL), MOST_PERMILLE), ONE);
    assert_eq!(
        squeeze.demand(&full),
        None,
        "all of the host is all it asked"
    );

    let sixty = read(vec![960; 30], 1, 30_000_000);
    let asked = squeeze.demand(&sixty).expect("squeezed below its cores");
    assert_eq!(squeeze.held(960, MOST_PERMILLE), 1_466);
    assert!(asked.points.iter().all(|point| *point <= ALL), "{asked:?}");
    assert_eq!(asked.points.len(), 21);
    assert_eq!(asked.run_usec, 20_460_000);
    assert_eq!(asked.points, [ALL; 21]);
    let (before, after) = (work(&sixty), work(&asked));
    assert!(before.abs_diff(after) * 1_000 <= before, "{before} {after}");

    let burst = read(steps((10, ALL), (30, 32)), 1, 40_000_000);
    let asked = squeeze.demand(&burst).expect("its tail was squeezed");
    assert_eq!(asked, read(steps((10, ALL), (15, 64)), 1, 25_000_000));
    assert_eq!(work(&asked), work(&burst));
}

/// Asserts the ceiling's boundaries: a point at half the cores under a squeeze of 2 reaches the
/// cores exactly and is read at the whole squeeze; a point above the cores (a reading the host's
/// cores do not explain) is learned as recorded, never lowered; a point of 0 keeps the squeeze;
/// and on a host of unknown cores (0) no point is raised. Catches a ceiling one unit off, a
/// squeeze below 1, and a division by a point of 0.
#[test]
fn the_ceiling_holds_at_the_cores_and_never_lowers_a_point() {
    let squeeze = Squeeze {
        start_ms: 0,
        cores: CORES,
        windows: doubled(64_000),
    };
    assert_eq!(
        squeeze.held(u64::from(ALL / 2), MOST_PERMILLE),
        MOST_PERMILLE
    );
    assert_eq!(squeeze.held(u64::from(ALL / 2) + 1, MOST_PERMILLE), 1_997);
    assert_eq!(squeeze.held(u64::from(ALL) * 2, MOST_PERMILLE), ONE);
    assert_eq!(squeeze.held(0, MOST_PERMILLE), MOST_PERMILLE);
    let half = read(vec![ALL / 2; 8], 1, 8_000_000);
    let asked = squeeze.demand(&half).expect("squeezed");
    assert_eq!(asked, read(vec![ALL; 4], 1, 4_000_000));

    let unknown = Squeeze {
        start_ms: 0,
        cores: 0,
        windows: doubled(64_000),
    };
    assert_eq!(unknown.held(320, MOST_PERMILLE), ONE);
    assert_eq!(unknown.demand(&half), None);
}

/// The check line a run of 600 s at 8 cores (128 sixteenths, a point every 8 s: 75 points; a
/// CPU series holds at most 128, at a granularity that is a power of two) on host `a`
/// logs when it is freed while serving, the host heard over the run as `over` says: a reading at
/// its start and one at its end (both heard once it ended, at the farm times they were taken), `busy` millicores busy and some task waiting for a CPU `waited`
/// thousandths of the time; `None`: the host never heard.
fn check_line(over: Option<(u64, u64)>) -> String {
    let (lines, _guard) = super::super::tests::capture();
    let tables = Tables::new();
    let mut sizes = super::super::tests::sizes_with(Curves::Shadow);
    let mut agent = Agent::new();
    let job = series_run(&tables, ("r", "c"), (&[128; 75], 8));
    // The run lasted its series' 600 s up to the end its result records: the readings bound
    // exactly that span, as the squeeze reads it.
    let end = crate::sizes::millis(job.result.as_ref().unwrap().timing.ended_at.as_duration());
    let start = end - 600_000;
    if let Some((busy, waited)) = over {
        sizes.host_read(&host("a"), &agent.load(), CORES, at(start));
        let load = agent.after(end - start, busy, waited);
        sizes.host_read(&host("a"), &load, CORES, at(end));
    }
    sizes.freed_run(job, super::super::tests::bk());
    let checked: Vec<String> = lines
        .taken()
        .into_iter()
        .filter(|line| line.contains("a run was checked against its class's profile"))
        .collect();
    assert_eq!(checked.len(), 1, "{checked:?}");
    checked[0].clone()
}

/// Asserts that the check line logs the run's recorded mean and its host's squeeze beside the
/// mean its class learned, after the line's other fields. A run of 600 s at 8 cores on a host
/// whose windows read a squeeze of 1.25 (88 cores busy, some task waiting a quarter of the time:
/// 110 cores demanded) is learned as 10 cores for 480 s, and its line carries
/// `cpu_mean_millicores=10000`, `cpu_recorded_mean_millicores=8000` and
/// `cpu_squeeze_permille=1250`. The same run on a host at 80 of its 88 cores with nothing waiting,
/// and on a host the server never heard, is learned as recorded and carries 8000, 8000 and 1000.
/// Catches a line that does not say what the run recorded or how far its host was squeezed, a
/// recorded mean taken from the learned series, and new fields put among the old ones (a reader
/// that matches the old fields in order would miss them).
#[test]
fn check_line_logs_recorded_mean_beside_learned() {
    let squeezed = check_line(Some((CORES, 250)));
    assert!(
        squeezed.contains(" cpu_mean_millicores=10000 "),
        "{squeezed}"
    );
    assert!(
        squeezed.ends_with(" cpu_recorded_mean_millicores=8000 cpu_squeeze_permille=1250"),
        "{squeezed}"
    );
    for over in [Some((80_000, 0)), None] {
        let line = check_line(over);
        assert!(line.contains(" cpu_mean_millicores=8000 "), "{line}");
        assert!(
            line.ends_with(" cpu_recorded_mean_millicores=8000 cpu_squeeze_permille=1000"),
            "{over:?}: {line}"
        );
    }
}

/// Asserts that the recorded mean the check line logs is the mean the learner reads of the same
/// series ([`js_sizing::Checked::actual_mean`]): for a series of whole points, one whose last
/// point the run ends inside (2 s points, a run of 3 s: 16 for 2 s and 32 for 1 s, 21 rounded),
/// one whose run ends past its last point (held to it: 24), one whose run ends before its last
/// point starts (held to a second of it: 21), one whose mean rounds half up (5 and 6 over 2 s: 5.5, 6), and
/// a granularity of 0 (read as 1). A series with no point has no seconds and no mean. Catches a
/// mean over the points' count rather than the run's seconds, a last point read whole, and a mean
/// rounded another way than the learner's, any of which would log a recorded mean other than the
/// learned one on a host that was not squeezed.
#[test]
fn the_recorded_mean_is_the_mean_the_learner_reads() {
    let series = [
        read(vec![16; 10], 1, 10_000_000),
        read(vec![16, 32], 2, 3_000_000),
        read(vec![16, 32], 2, 9_000_000),
        read(vec![16, 32], 2, 500_000),
        read(vec![5, 6], 1, 2_000_000),
        read(vec![8, 24, 40], 0, 3_000_000),
    ];
    let means: Vec<Option<u32>> = series.iter().map(Read::mean).collect();
    assert_eq!(
        means,
        [Some(16), Some(21), Some(24), Some(21), Some(6), Some(24)]
    );
    for read in &series {
        let mut profile = js_sizing::Profile::new(js_sizing::CPU_UNIT);
        let run = js_sizing::RunSeries {
            granularity_secs: read.granularity_secs,
            points: &read.points,
            run_usec: read.run_usec,
        };
        let learned = profile.check_and_learn(run, 0, true).actual_mean;
        assert_eq!(read.mean(), Some(learned), "{read:?}");
    }
    let empty = read(Vec::new(), 2, 4_000_000);
    assert_eq!((empty.secs(), empty.mean()), (0, None));
}

/// Asserts the squeeze the check line logs for a run: its host's windows weighted by how much of
/// the run's seconds each covers, 1 where none does. A run of 600 s whose first 300 s a window of
/// 1.25 covers reads 1.125; whose whole run it covers, 1.25; a run on a host never heard reads 1;
/// and a series with no point reads its host over its first second. Catches a squeeze taken from
/// the first or the last window alone, one not weighted by time, and a division by a run of no
/// seconds.
#[test]
fn a_runs_squeeze_is_its_hosts_windows_over_its_seconds() {
    let windows = |to_ms| {
        vec![Window {
            from_ms: 0,
            to_ms,
            permille: 1_250,
        }]
    };
    let squeeze = |to_ms| Squeeze {
        start_ms: 0,
        cores: CORES,
        windows: windows(to_ms),
    };
    let run = read(vec![128; 300], 2, 600_000_000);
    assert_eq!(permille(Some(&squeeze(300_000)), &run), 1_125);
    assert_eq!(permille(Some(&squeeze(600_000)), &run), 1_250);
    assert_eq!(permille(None, &run), ONE);
    let empty = read(Vec::new(), 2, 0);
    assert_eq!(permille(Some(&squeeze(600_000)), &empty), 1_250);
}
