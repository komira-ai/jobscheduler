//! What a curve host's reading charges when some task waited for a CPU: the cores the newest window
//! was busy, and the waiting only as far as it is beyond the cores that stood idle. A task that
//! waited while a core of the host was idle was not short of a core; a host with every core busy
//! and work still queued is full. The host here has 112 cores (112 000 m, the limit of a curve
//! host) and one running job of no class, charged its flat figure for its life and in every
//! reading; each window is 5 s, and the host's pressure counter (the `some` total of
//! `/proc/pressure/cpu`, which counts from boot) starts above 0.

use js_jobs::{JobRecord, Needs};
use js_sched::RefusalKind;
use js_types::Resources;
use js_types::sched::usage::NodeLoad;

use super::{MIB, NOW_MS, live, mode, reading, refusal, walk};
use crate::curves::CurveSettings;
use crate::engine::Engine;
use crate::engine::rig::{Tables, at, capped_shape, host};
use crate::sizes::Curves;

/// The cores of the host, its limit as a curve host: 112 000 m.
const CORES: u64 = 112_000;

/// One window, in microseconds.
const WINDOW_USEC: u64 = 5_000_000;

/// The host's pressure counter at the baseline: what it held at boot and has waited since.
const SINCE_BOOT_USEC: u64 = 7_000_000_000;

/// One window of the host: `busy` millicores over its 5 s, in which some task waited for a CPU
/// `waited_permille` thousandths of the window.
type Window = (u64, u64);

/// A curve host `a` of 112 cores and 256 GiB holding one running job of `held` millicores, 60 s
/// old, read at a baseline and then over `windows` in order (5 s each, the newest closing at
/// [`NOW_MS`]).
fn host_read(held: u64, windows: &[Window]) -> Engine {
    let mut engine =
        Engine::build(mode(Curves::On), at(0)).with_curve_settings(CurveSettings::default());
    engine.host_up(&host("a"), &capped_shape(CORES, 256 << 30), at(0));
    live(&mut engine, "a", ("held", held), (None, Some(60_000)));
    let count = u64::try_from(windows.len()).unwrap();
    let mut used = 0;
    let mut pressure = SINCE_BOOT_USEC;
    let baseline = NodeLoad {
        cpu_pressure_some_total_usec: pressure,
        ..reading(1, used)
    };
    engine.heard(&host("a"), Some(&baseline), at(NOW_MS - count * 5_000));
    for (seq, (busy, waited_permille)) in (2..).zip(windows) {
        used += busy;
        pressure += WINDOW_USEC * waited_permille / 1_000;
        let load = NodeLoad {
            cpu_pressure_some_total_usec: pressure,
            ..reading(seq, used)
        };
        let closes = NOW_MS - (count + 1 - seq) * 5_000;
        engine.heard(&host("a"), Some(&load), at(closes));
    }
    engine
}

/// A queued job of `cpu` millicores, which has no class and so no curve.
fn job_of(tables: &Tables, cpu: u64) -> JobRecord {
    let needs = Needs::Shape(Resources::new(cpu, MIB, 0, None).unwrap());
    tables.submit_with("queued", needs, 600)
}

/// The sum of host `a` now, as the walk at [`NOW_MS`] builds it.
fn sum_now(engine: &mut Engine) -> u64 {
    engine.book.curves.clear();
    engine.table_of(&host("a"), at(NOW_MS)).total_at(0)
}

/// Whether a job of `cpu` millicores is placed on `a`, and the `cpu-curve` refusal it was given if
/// not: the job, what the host counted, what the job added and the limit.
fn ask(engine: &mut Engine, cpu: u64) -> (bool, Option<(String, u64, u64, u64)>) {
    let tables = Tables::new();
    let job = job_of(&tables, cpu);
    let (placed, _) = walk(engine, std::slice::from_ref(&job), (&["a"], NOW_MS));
    let refused = refusal(engine, "a", RefusalKind::CpuCurve);
    (placed.contains_key(&job.id), refused)
}

/// Asserts that a host whose cores are not all busy is charged what it used, though tasks waited:
/// 60 of 112 cores busy over two windows, in each of which some task waited 900 thousandths of the
/// window, under a job of 60 000 m. The waiting (54 000 m) is beyond the 52 000 m of idle cores by
/// 2000 m, so the host reads 62 000 m, not the 114 000 m of busy plus waiting, and a job of 4000 m
/// is placed. Catches a reading that adds the whole waited share to the busy cores, which charges
/// a host with 52 idle cores above its 112 and leaves those cores idle while jobs wait.
#[test]
fn a_host_with_idle_cores_where_tasks_waited_is_charged_what_it_used_and_takes_a_job() {
    let mut engine = host_read(60_000, &[(60_000, 900), (60_000, 900)]);
    assert_eq!(sum_now(&mut engine), 62_000);
    assert_eq!(ask(&mut engine, 4_000), (true, None));
}

/// Asserts that a burst that has ended stops refusing in the next window: a window of 110 of 112
/// cores busy in which some task waited half the window refuses a job of 4000 m (55 000 m waiting
/// beyond 2000 m idle: 163 000 m counted); the next window, 40 cores busy with the same share
/// waited (20 000 m waiting, within the 72 000 m idle), reads 40 000 m and places it. Catches the
/// burst held for a window after it ended, and a waiting share charged on a host gone quiet.
#[test]
fn a_burst_that_has_ended_stops_refusing_in_the_next_window() {
    let mut burst = host_read(40_000, &[(40_000, 0), (110_000, 500)]);
    assert_eq!(sum_now(&mut burst), 163_000);
    let refused = ("queued".to_owned(), 163_000, 4_000, CORES);
    assert_eq!(ask(&mut burst, 4_000), (false, Some(refused)));

    let mut after = host_read(40_000, &[(40_000, 0), (110_000, 500), (40_000, 500)]);
    assert_eq!(sum_now(&mut after), 40_000);
    assert_eq!(ask(&mut after, 4_000), (true, None));
}

/// Asserts that a host with every core busy and work still queued is full: 112 of 112 cores busy,
/// some task waiting half the window (56 000 m, no core idle to take any of it), reads 168 000 m
/// and refuses a job of 4000 m with that counted; the same host at 111 cores busy (1000 m idle)
/// reads 111 000 m and 54 500 m of waiting beyond its idle core, 165 500 m, and refuses it too.
/// Catches a reading taken from busy cores alone, which never exceeds the host's cores, so a
/// saturated host takes more; and a rule that counts the waiting only at exactly every core busy,
/// which a host one core short of that would escape.
#[test]
fn a_host_with_every_core_busy_and_tasks_waiting_refuses_a_job() {
    for (busy, read) in [(112_000, 168_000), (111_000, 165_500)] {
        let mut engine = host_read(60_000, &[(busy, 500)]);
        assert_eq!(sum_now(&mut engine), read, "{busy} m busy");
        let refused = ("queued".to_owned(), read, 4_000, CORES);
        assert_eq!(
            ask(&mut engine, 4_000),
            (false, Some(refused)),
            "{busy} m busy"
        );
    }
}

/// Asserts that a host where no task waited reads its busy cores, whatever they are, and a host
/// whose waiting exactly fills its idle cores reads its busy cores too: 100 of 112 busy with none
/// waiting reads 100 000 m and takes a job of 12 000 m (112 000 m) and refuses one of 12 001 m;
/// 56 busy with half the window waited (28 000 m) has 56 000 m idle and reads 56 000 m; 80 busy
/// with 400 thousandths waited (32 000 m) has exactly 32 000 m idle and reads 80 000 m. Catches a
/// waiting share counted before the idle cores are full, and a limit other than the host's cores.
#[test]
fn a_host_whose_waiting_fits_its_idle_cores_reads_its_busy_cores() {
    for (cpu, fits) in [(12_000, true), (12_001, false)] {
        let mut engine = host_read(60_000, &[(100_000, 0)]);
        assert_eq!(sum_now(&mut engine), 100_000);
        let (placed, _) = ask(&mut engine, cpu);
        assert_eq!(placed, fits, "{cpu} m");
    }
    for (busy, waited_permille) in [(56_000, 500), (80_000, 400)] {
        let mut engine = host_read(60_000, &[(busy, waited_permille)]);
        assert_eq!(sum_now(&mut engine), busy, "{busy} m busy");
    }
}

/// Asserts that a host near its cores with many tasks waiting is charged the waiting beyond its
/// few idle cores, and refuses a job that does not fit beside it: 100 of 112 cores busy, some task
/// waiting 900 thousandths of the window (90 000 m, 78 000 m beyond the 12 000 m idle), reads
/// 178 000 m and refuses a job of 4000 m with that counted. With 200 thousandths waited (20 000 m,
/// 8000 m beyond) it reads 108 000 m: a job of 4000 m fills it to its 112 000 m and is placed, one
/// of 4001 m is refused. Catches a rule that forgives the waiting of a host that is not quite full,
/// which a host over-booked for CPU a few cores short of its limit would escape.
#[test]
fn a_host_near_its_cores_with_tasks_waiting_refuses_a_job_that_does_not_fit() {
    let mut heavy = host_read(60_000, &[(100_000, 900)]);
    assert_eq!(sum_now(&mut heavy), 178_000);
    let refused = ("queued".to_owned(), 178_000, 4_000, CORES);
    assert_eq!(ask(&mut heavy, 4_000), (false, Some(refused)));

    for (cpu, fits) in [(4_000, true), (4_001, false)] {
        let mut engine = host_read(60_000, &[(100_000, 200)]);
        assert_eq!(sum_now(&mut engine), 108_000, "{cpu} m");
        let (placed, refused) = ask(&mut engine, cpu);
        assert_eq!(placed, fits, "{cpu} m");
        let expected = (!fits).then(|| ("queued".to_owned(), 108_000, cpu, CORES));
        assert_eq!(refused, expected, "{cpu} m");
    }
}
