//! The judge of the placement contract tests, on its own: the replay profile and the bounds it
//! gives, the ledger's verdict on placements written out here, the reader of the server's
//! metrics on text written out here, and the packer on tarballs made here. Nothing here waits,
//! starts a program or opens a socket.

use std::io::{Read, Write};

use flate2::Compression;
use flate2::read::GzDecoder;
use flate2::write::GzEncoder;
use js_server_blackbox::profile::{
    COMPILE_PEAK_MEAN_MILLIS, COMPILE_TEACH, Class, GIB, HOSTS, JobName, LINK_CHUNK, LINK_TEACH,
    MIB, Phase, Script, YOUNG_TEACH, compile_cpu_ceiling, cpu_capacity_millis, link_memory_ceiling,
    link_memory_floor, round_up, schedulable_bytes, young_per_host,
};
use js_server_blackbox::scrape::{self, BOOKED_PEAK};
use js_server_blackbox::{Booked, Ledger, Reading, deb, kept_across, repack};
use tar::{Archive, Builder, EntryType, Header};

const H1: &str = HOSTS[0];
const H2: &str = HOSTS[1];

fn id(class: Class, phase: Phase, index: u32) -> String {
    JobName::new(class, phase, index).id()
}

fn booked(cpu_millis: u64, memory_bytes: u64) -> Booked {
    Booked {
        cpu_millis,
        memory_bytes,
    }
}

// ---- the profile -----------------------------------------------------------------------------

/// Every class's name reads back as the class, and nothing else reads as one.
#[test]
fn a_class_is_named_by_its_history_key_and_read_back() {
    let classes = [
        Class::Compile,
        Class::Link,
        Class::Young,
        Class::Small,
        Class::Steady,
        Class::Filler,
        Class::Kept(1),
        Class::Kept(9),
    ];
    for class in classes {
        assert_eq!(Class::parse(&class.name()), Some(class), "{class:?}");
    }
    assert_eq!(Class::Kept(3).name(), "kept3");
    for other in ["kept0", "kept10", "keptx", "kept", "compiles", ""] {
        assert_eq!(Class::parse(other), None, "{other}");
    }
}

/// A job's id names its class, phase and number, and reads back; an id of another shape does
/// not read as a job of the test.
#[test]
fn a_job_id_names_its_class_phase_and_number() {
    let name = JobName::new(Class::Compile, Phase::Burst, 7);
    assert_eq!(name.id(), "compile-burst-00007");
    for phase in [Phase::Teach, Phase::Burst, Phase::Probe, Phase::Run] {
        let name = JobName::new(Class::Kept(2), phase, 12_345);
        assert_eq!(JobName::parse(&name.id()), Some(name));
    }
    for other in [
        "compile-burst-7",
        "compile-burst-0000x",
        "compile-burst-00007-again",
        "compile-later-00007",
        "nothing-burst-00007",
        "compile-burst",
        "compile",
    ] {
        assert_eq!(JobName::parse(other), None, "{other}");
    }
}

/// The bimodal class's teaching holds 15 heavy runs of 96, in the first two chunks of 32 and
/// none in the last (so a booking from its last 32 runs alone sees none), and its burst five of
/// 30, first; no other class has a heavy run.
#[test]
fn the_bimodal_class_is_heavy_in_fifteen_percent_of_its_runs_in_two_chunks() {
    let heavy = |phase, range: std::ops::Range<u32>| {
        range
            .filter(|i| JobName::new(Class::Link, phase, *i).heavy())
            .count()
    };
    assert_eq!(heavy(Phase::Teach, 0..LINK_TEACH), 15);
    assert_eq!(heavy(Phase::Teach, 0..LINK_CHUNK), 7);
    assert_eq!(heavy(Phase::Teach, LINK_CHUNK..2 * LINK_CHUNK), 8);
    assert_eq!(heavy(Phase::Teach, 2 * LINK_CHUNK..LINK_TEACH), 0);
    assert_eq!(heavy(Phase::Burst, 0..30), 5);
    assert_eq!(heavy(Phase::Burst, 0..5), 5);
    assert_eq!(heavy(Phase::Run, 0..30), 0);
    assert!(!JobName::new(Class::Compile, Phase::Teach, 4).heavy());
    let peaks: Vec<u64> = [2, 3, 9, 10, 36, 43, 44]
        .into_iter()
        .map(|i| {
            JobName::new(Class::Link, Phase::Teach, i)
                .script()
                .peak_memory_bytes()
                / MIB
        })
        .collect();
    assert_eq!(
        peaks,
        [
            8192,
            31 * 1024,
            29 * 1024,
            7936,
            28 * 1024,
            31 * 1024,
            8192 - 256 + 4 * 128
        ]
    );
}

/// The heavy-tail class's runs: 48 s at 0.625 cores but for five seconds from the twentieth at
/// 20 to 38 cores, a mean of about 3.6 cores; its burst's runs are the same.
#[test]
fn the_heavy_tail_class_averages_about_three_point_six_cores_with_peaks_of_20_to_38() {
    let script = JobName::new(Class::Compile, Phase::Teach, 0).script();
    assert_eq!(script.wall_ms, 48_000);
    assert_eq!(script.cpu_points.len(), 48);
    assert_eq!(script.cpu_points[19], 10);
    assert_eq!(script.cpu_points[20..25], [320; 5]);
    assert_eq!(script.cpu_points[25], 10);
    assert_eq!(script.memory_mib, 2048);
    let peaks: Vec<u64> = (0..19)
        .map(|i| {
            JobName::new(Class::Compile, Phase::Teach, i)
                .script()
                .cpu_peak_millicores()
        })
        .collect();
    assert_eq!(peaks.iter().min(), Some(&20_000));
    assert_eq!(peaks.iter().max(), Some(&38_000));
    let means: u64 = (0..COMPILE_TEACH)
        .map(|i| {
            JobName::new(Class::Compile, Phase::Teach, i)
                .script()
                .mean_cpu_millis()
        })
        .sum();
    let mean = means / u64::from(COMPILE_TEACH);
    assert!((3_400..=3_800).contains(&mean), "{mean}");
    assert_eq!(
        JobName::new(Class::Compile, Phase::Burst, 3).script(),
        JobName::new(Class::Compile, Phase::Teach, 3).script()
    );
}

/// Each other class's runs, as a stand-in agent reports them.
#[test]
fn each_class_runs_as_its_script_says() {
    let script = |class, phase, index| JobName::new(class, phase, index).script();
    let constant = |secs: usize, cores16: u16, mib: u32| Script {
        wall_ms: secs as u64 * 1000,
        cpu_points: vec![cores16; secs],
        memory_mib: mib,
    };
    assert_eq!(script(Class::Link, Phase::Teach, 0), constant(4, 16, 7936));
    assert_eq!(
        script(Class::Link, Phase::Burst, 9),
        constant(10, 16, 8192 - 256 + 4 * 128)
    );
    assert_eq!(script(Class::Link, Phase::Probe, 0), constant(4, 16, 7936));
    assert_eq!(script(Class::Young, Phase::Teach, 0), constant(2, 16, 1024));
    assert_eq!(
        script(Class::Young, Phase::Teach, YOUNG_TEACH - 1),
        constant(40, 16, 47_616)
    );
    assert_eq!(
        script(Class::Young, Phase::Burst, 0),
        constant(40, 16, 47_616)
    );
    assert_eq!(script(Class::Small, Phase::Burst, 0), constant(2, 8, 1024));
    assert_eq!(script(Class::Steady, Phase::Run, 0), constant(2, 8, 1024));
    assert_eq!(
        script(Class::Kept(3), Phase::Teach, 0),
        constant(2, 48, 3072)
    );
    let filler = script(Class::Filler, Phase::Run, 0);
    assert_eq!(filler.wall_ms, 0);
    assert_eq!(filler.cpu_points, [4]);
    assert_eq!(filler.peak_window_secs(), 1);
    assert_eq!(filler.cpu_peak_millicores(), 250);
}

/// What a script reports: its CPU time is the sum of its series, its memory series holds its
/// memory each second, its peak is the largest five-second mean (the whole run when shorter).
#[test]
fn a_script_reports_its_usage_and_series() {
    let script = Script {
        wall_ms: 3000,
        cpu_points: vec![16, 32, 48],
        memory_mib: 5,
    };
    assert_eq!(script.cpu_usage_usec(), 6_000_000);
    assert_eq!(script.peak_memory_bytes(), 5 * MIB);
    assert_eq!(script.memory_points(), [5, 5, 5]);
    assert_eq!(script.run_usec(), 3_000_000);
    assert_eq!(script.peak_window_secs(), 3);
    assert_eq!(script.cpu_peak_millicores(), 2000);
    assert_eq!(script.mean_cpu_millis(), 2000);
    let empty = Script {
        wall_ms: 0,
        cpu_points: Vec::new(),
        memory_mib: 0,
    };
    assert_eq!(empty.peak_window_secs(), 1);
    assert_eq!(empty.cpu_peak_millicores(), 0);
    assert_eq!(empty.mean_cpu_millis(), 0);
    let uneven = Script {
        wall_ms: 1000,
        cpu_points: vec![1],
        memory_mib: 0,
    };
    assert_eq!(uneven.mean_cpu_millis(), 63);
}

/// The CPU a job is expected to use each second: its class's mean then, the heavy-tail class's
/// peak mean in its peak seconds, nothing once its run ended.
#[test]
fn a_job_is_expected_to_use_its_class_mean_each_second_and_nothing_after_its_end() {
    let compile = JobName::new(Class::Compile, Phase::Burst, 0);
    assert_eq!(compile.expected_cpu_millis(0), 625);
    assert_eq!(compile.expected_cpu_millis(20), COMPILE_PEAK_MEAN_MILLIS);
    assert_eq!(compile.expected_cpu_millis(24), COMPILE_PEAK_MEAN_MILLIS);
    assert_eq!(compile.expected_cpu_millis(25), 625);
    assert_eq!(compile.expected_cpu_millis(48), 0);
    assert_eq!(compile.expected_cpu_millis(u64::MAX), 0);
    let link = JobName::new(Class::Link, Phase::Burst, 0);
    assert_eq!(link.expected_cpu_millis(9), 1000);
    assert_eq!(link.expected_cpu_millis(10), 0);
}

/// The bounds, as numbers: the heavy-tail class books at most its largest run's mean rounded up
/// to a quarter core (4.75 cores, its peaks' 90th percentile being 36); the bimodal class at
/// least its heavy peak and at most that peak with its margin; a host holds at most four young
/// jobs (46.5 GiB each of 230.4 GiB); a host's CPU is 88 cores times 1.1.
#[test]
fn the_bounds_follow_from_the_profile_and_the_sizing_rules() {
    assert_eq!(compile_cpu_ceiling(), 4750);
    assert_eq!(link_memory_floor(), 31 * GIB);
    assert_eq!(link_memory_ceiling(), 37 * GIB + 512 * MIB);
    assert_eq!(schedulable_bytes(), 256 * GIB * 9 / 10);
    assert_eq!(young_per_host(), 4);
    assert_eq!(cpu_capacity_millis(), 96_800);
    assert_eq!(round_up(1, 250), 250);
    assert_eq!(round_up(250, 250), 250);
    assert_eq!(round_up(0, 250), 0);
}

// ---- the ledger ------------------------------------------------------------------------------

/// The runs that teach a class are not judged: a cold booking is no breach.
#[test]
fn a_teaching_run_is_placed_and_not_judged() {
    let mut ledger = Ledger::new();
    let cold = booked(4000, 16 * GIB);
    for i in 0..20 {
        let job = id(Class::Link, Phase::Teach, i);
        assert_eq!(ledger.place(H1, &job, 0, cold), Ok(()));
    }
    assert_eq!((ledger.placed(), ledger.judged()), (20, 0));
    assert_eq!(
        (ledger.on(H1), ledger.on(H2), ledger.running()),
        (20, 0, 20)
    );
}

/// A heavy-tail job booked past its class's means is a breach, naming its peaks.
#[test]
fn a_heavy_tail_job_booked_at_its_peaks_is_a_breach() {
    let mut ledger = Ledger::new();
    let job = id(Class::Compile, Phase::Burst, 0);
    assert_eq!(ledger.place(H1, &job, 0, booked(4750, 2 * GIB)), Ok(()));
    let job = id(Class::Compile, Phase::Burst, 1);
    assert_eq!(
        ledger.place(H1, &job, 0, booked(36_000, 2 * GIB)),
        Err("compile-burst-00001 on placer-node-1: booked 36000 millicores, above the 4750 the heavy-tail class's runs average at most: its peaks were booked".to_owned())
    );
    assert_eq!(ledger.judged(), 2);
}

/// A bimodal job booked below its heavy runs, or past its largest run with its margin, is a
/// breach; between the two it is not.
#[test]
fn a_bimodal_job_is_booked_between_its_heavy_peak_and_that_peak_with_its_margin() {
    let mut ledger = Ledger::new();
    let under = ledger.place(
        H1,
        &id(Class::Link, Phase::Burst, 0),
        0,
        booked(1000, 10 * GIB),
    );
    assert_eq!(
        under,
        Err("link-burst-00000 on placer-node-1: booked 10.00 GiB of memory, below the 31.00 GiB the bimodal class's heavy runs hold".to_owned())
    );
    let over = ledger.place(
        H2,
        &id(Class::Link, Phase::Burst, 1),
        0,
        booked(1000, 44 * GIB),
    );
    assert_eq!(
        over,
        Err("link-burst-00001 on placer-node-2: booked 44.00 GiB of memory, above the 37.50 GiB of the bimodal class's largest run with its margin".to_owned())
    );
    let job = id(Class::Link, Phase::Burst, 2);
    assert_eq!(ledger.place(H2, &job, 0, booked(1000, 37 * GIB)), Ok(()));
}

/// A host whose burst jobs hold more at their peaks than it may book is a breach.
#[test]
fn a_host_whose_jobs_peaks_pass_its_bookable_memory_is_a_breach() {
    let mut ledger = Ledger::new();
    let fits = booked(1000, 36 * GIB);
    // The five heavy jobs (146 GiB) and ten light ones (80 GiB) fit; the eleventh light one
    // passes 230.4 GiB.
    for i in 0..15 {
        assert_eq!(
            ledger.place(H1, &id(Class::Link, Phase::Burst, i), 0, fits),
            Ok(()),
            "{i}"
        );
    }
    let job = id(Class::Link, Phase::Burst, 15);
    assert_eq!(
        ledger.place(H1, &job, 0, fits),
        Err("placer-node-1, once link-burst-00015 was placed: its jobs hold 233.75 GiB of memory at their peaks, above the 230.39 GiB it may book (16 jobs)".to_owned())
    );
    // Another host's jobs, and the teaching runs, are not counted.
    assert_eq!(
        ledger.place(H2, &id(Class::Link, Phase::Burst, 16), 0, fits),
        Ok(())
    );
    assert!(ledger.end(&job));
    assert!(!ledger.end(&job));
    assert_eq!(ledger.place(H1, &job, 0, fits), Err("placer-node-1, once link-burst-00015 was placed: its jobs hold 233.75 GiB of memory at their peaks, above the 230.39 GiB it may book (16 jobs)".to_owned()));
}

/// A fifth young job of one class on a host is a breach: its long run does not fit beside four.
#[test]
fn a_fifth_young_job_on_a_host_is_a_breach() {
    let mut ledger = Ledger::new();
    let cheap = booked(1000, GIB);
    for i in 0..4 {
        assert_eq!(
            ledger.place(H1, &id(Class::Young, Phase::Burst, i), 0, cheap),
            Ok(())
        );
    }
    assert_eq!(
        ledger.place(H1, &id(Class::Young, Phase::Burst, 4), 0, cheap),
        Err("placer-node-1, once young-burst-00004 was placed: it holds 5 young jobs of one class, above the 4 whose long runs fit its memory".to_owned())
    );
    assert_eq!(
        ledger.place(H2, &id(Class::Young, Phase::Burst, 5), 0, cheap),
        Ok(())
    );
}

/// Heavy-tail jobs started together peak together: four fit a host's cores times the slack and
/// one peak, a fifth does not; started where their peaks miss each other, they fit.
#[test]
fn heavy_tail_jobs_whose_peaks_meet_past_the_hosts_cores_are_a_breach() {
    let mut ledger = Ledger::new();
    let each = booked(3750, 2 * GIB);
    for i in 0..4 {
        assert_eq!(
            ledger.place(H1, &id(Class::Compile, Phase::Burst, i), 1000, each),
            Ok(())
        );
    }
    assert_eq!(
        ledger.place(H1, &id(Class::Compile, Phase::Burst, 4), 1000, each),
        Err("placer-node-1, once compile-burst-00004 was placed: its jobs are expected to use 145000 millicores 20 s on, above its cores times the slack and one peak (125800)".to_owned())
    );
    let mut spread = Ledger::new();
    for i in 0..12 {
        let at = u64::from(i) * 5000;
        assert_eq!(
            spread.place(H2, &id(Class::Compile, Phase::Burst, i), at, each),
            Ok(()),
            "{i}"
        );
    }
}

/// A start the test cannot account for is a breach: a job it did not submit, a host it does not
/// play, a job started again while it runs.
#[test]
fn a_start_the_test_did_not_ask_for_is_a_breach() {
    let mut ledger = Ledger::new();
    let cheap = booked(1000, GIB);
    assert_eq!(
        ledger.place(H1, "someone-elses-job", 0, cheap),
        Err(
            "placer-node-1 was told to start someone-elses-job, a job this test did not submit"
                .to_owned()
        )
    );
    let job = id(Class::Small, Phase::Burst, 0);
    assert_eq!(
        ledger.place("node-9", &job, 0, cheap),
        Err("small-burst-00000 was started on node-9, a host this test does not play".to_owned())
    );
    assert_eq!(ledger.place(H1, &job, 0, cheap), Ok(()));
    assert_eq!(
        ledger.place(H2, &job, 0, cheap),
        Err(
            "small-burst-00000 was started on placer-node-2 while it runs on placer-node-1"
                .to_owned()
        )
    );
}

/// A restart keeps what the server books by when both readings are the same; a change of the
/// curve count or of the booking is said.
#[test]
fn a_restart_keeps_the_curve_count_and_the_booking() {
    let before = Reading {
        curve_classes: 7,
        booking: booked(1000, GIB),
    };
    assert_eq!(kept_across(before, before), Ok(()));
    let lost = Reading {
        curve_classes: 1,
        ..before
    };
    assert_eq!(
        kept_across(before, lost),
        Err("7 classes booked a curve before the restart and 1 at its first readiness".to_owned())
    );
    let cold = Reading {
        booking: booked(4000, 16 * GIB),
        ..before
    };
    assert_eq!(
        kept_across(before, cold),
        Err("the probed class was booked 1000 millicores and 1.00 GiB before the restart, and 4000 millicores and 16.00 GiB at its first readiness".to_owned())
    );
}

// ---- the metrics -----------------------------------------------------------------------------

const METRICS: &str = "# HELP js_jobs Jobs.\n\
# TYPE js_jobs gauge\n\
js_jobs{state=\"queued\"} 12\n\
js_jobs{state=\"running\"} 3\n\
js_jobs_total 99\n\
# TYPE js_curve_classes gauge\n\
js_curve_classes{state=\"curve\"} 7\n\
js_curve_classes{state=\"flat\"} 2\n\
# TYPE js_host_cpu_booked_peak_millicores gauge\n\
js_host_cpu_booked_peak_millicores{host=\"placer-node-1\"} 96000\n\
js_host_cpu_booked_peak_millicores{host=\"placer-node-2\"} 1250\n\
js_uptime 5\n";

/// A sample is read by its family and labels; another family, even one whose name starts with
/// it, is not.
#[test]
fn a_sample_is_read_by_its_family_and_labels() {
    assert_eq!(
        scrape::value(METRICS, "js_jobs", &[("state", "queued")]),
        Some(12.0)
    );
    assert_eq!(
        scrape::value(METRICS, "js_jobs", &[("state", "lost")]),
        None
    );
    assert_eq!(
        scrape::value(METRICS, "js_curve_classes", &[("state", "curve")]),
        Some(7.0)
    );
    assert_eq!(scrape::value(METRICS, "js_uptime", &[]), Some(5.0));
    assert_eq!(scrape::samples(METRICS, "js_jobs").len(), 2);
    assert_eq!(scrape::samples(METRICS, "js_jobs_total")[0].value, 99.0);
    assert!(scrape::declares(METRICS, "js_jobs"));
    assert!(!scrape::declares(METRICS, "js_uptime"));
}

/// A line that does not read is passed over: an unclosed brace, an unquoted label, a label
/// with no `=`, no value, a value that is not a number. Empty labels and a trailing comma read.
#[test]
fn a_line_that_does_not_read_is_passed_over() {
    let text = "m{a=\"x\" 1\nm{a=x} 2\nm{a} 3\nm{a=\"x\"}\nm{a=\"x\"} many\nm{} 4\nm{a=\"y\",} 5\n";
    let read: Vec<f64> = scrape::samples(text, "m")
        .into_iter()
        .map(|s| s.value)
        .collect();
    assert_eq!(read, [4.0, 5.0]);
    assert_eq!(scrape::value(text, "m", &[("a", "y")]), Some(5.0));
}

/// The server's fullest booked CPU slot of each host is held to a limit; past it the host is
/// named, and a server that writes no such family books no CPU curve.
#[test]
fn the_servers_booked_cpu_curve_is_held_to_the_hosts_cores_times_the_slack() {
    assert_eq!(scrape::booked_peaks_within(METRICS, 96_800), Ok(()));
    assert_eq!(
        scrape::booked_peaks_within(METRICS, 90_000),
        Err("the server booked the CPU curve of placer-node-1 at 96000 millicores in its fullest slot, above its cores times the slack (90000)".to_owned())
    );
    let unnamed = format!("# TYPE {BOOKED_PEAK} gauge\n{BOOKED_PEAK} 100\n");
    assert_eq!(
        scrape::booked_peaks_within(&unnamed, 50),
        Err("the server booked the CPU curve of a host at 100 millicores in its fullest slot, above its cores times the slack (50)".to_owned())
    );
    assert_eq!(
        scrape::booked_peaks_within("js_jobs{state=\"queued\"} 1\n", 96_800),
        Err("the server writes no js_host_cpu_booked_peak_millicores: it books no CPU curve under --placement-curves on".to_owned())
    );
}

// ---- the packer ------------------------------------------------------------------------------

/// A tar entry written with its name set by hand, so a test can write what the tar writer
/// refuses (an absolute path, a `..`).
fn raw(tar: &mut Builder<Vec<u8>>, name: &str, kind: EntryType, link: &str, data: &[u8]) {
    let mut header = Header::new_gnu();
    header.set_entry_type(kind);
    header.set_mode(0o640);
    header.set_size(data.len() as u64);
    let gnu = header.as_gnu_mut().expect("a GNU header");
    gnu.name[..name.len()].copy_from_slice(name.as_bytes());
    gnu.linkname[..link.len()].copy_from_slice(link.as_bytes());
    header.set_cksum();
    tar.append(&header, data).expect("an entry");
}

fn gz(tar: Builder<Vec<u8>>) -> Vec<u8> {
    let mut out = GzEncoder::new(Vec::new(), Compression::default());
    out.write_all(&tar.into_inner().expect("the tar"))
        .expect("gzip");
    out.finish().expect("gzip")
}

/// The members of the `ar` archive `bytes`, by name.
fn members(bytes: &[u8]) -> Vec<(String, Vec<u8>)> {
    assert!(bytes.starts_with(b"!<arch>\n"));
    let mut at = 8;
    let mut out = Vec::new();
    while at < bytes.len() {
        let head = std::str::from_utf8(&bytes[at..at + 60]).expect("a text header");
        assert!(head.ends_with("`\n"), "{head:?}");
        assert_eq!(
            &head[16..48],
            format!("{:<12}0     0     100644  ", deb::MTIME)
        );
        let size: usize = head[48..58].trim().parse().expect("a size");
        let name = head[..16].trim().to_owned();
        out.push((name, bytes[at + 60..at + 60 + size].to_vec()));
        at += 60 + size + size % 2;
    }
    out
}

/// What a tar holds: each entry's path, kind, mode, owner, time, link and bytes.
fn listing(tar_gz: &[u8]) -> Vec<(String, EntryType, u32, String, Vec<u8>)> {
    let mut archive = Archive::new(GzDecoder::new(tar_gz));
    let mut out = Vec::new();
    for entry in archive.entries().expect("entries") {
        let mut entry = entry.expect("an entry");
        let header = entry.header().clone();
        assert_eq!((header.uid().unwrap(), header.gid().unwrap()), (0, 0));
        assert_eq!(header.mtime().unwrap(), deb::MTIME);
        let link = entry
            .link_name()
            .unwrap()
            .map(|l| l.display().to_string())
            .unwrap_or_default();
        let path = entry.path().unwrap().display().to_string();
        let path = path
            .trim_start_matches("./")
            .trim_end_matches('/')
            .to_owned();
        let mut bytes = Vec::new();
        entry.read_to_end(&mut bytes).unwrap();
        out.push((
            path,
            header.entry_type(),
            header.mode().unwrap(),
            link,
            bytes,
        ));
    }
    out
}

/// A tarball becomes a Debian package of its entries below the prefix, its top directory
/// stripped: directories, files with their modes, symbolic links as they are, a hard link as a
/// copy of its file, every entry root's and dated alike.
#[test]
fn a_tarball_is_repacked_below_the_prefix_as_a_debian_package() {
    let mut tar = Builder::new(Vec::new());
    raw(&mut tar, "server-1.0/", EntryType::Directory, "", b"");
    raw(&mut tar, "server-1.0/bin/", EntryType::Directory, "", b"");
    raw(
        &mut tar,
        "./server-1.0/bin/run",
        EntryType::Regular,
        "",
        b"#!run\n",
    );
    raw(
        &mut tar,
        "server-1.0/lib.so",
        EntryType::Symlink,
        "lib.so.1",
        b"",
    );
    raw(
        &mut tar,
        "server-1.0/again",
        EntryType::Link,
        "server-1.0/bin/run",
        b"",
    );
    let package =
        repack(&gz(tar), 1, "opt/blackbox/server", "js-blackbox-server").expect("a package");
    let parts = members(&package);
    let names: Vec<&str> = parts.iter().map(|(name, _)| name.as_str()).collect();
    assert_eq!(names, ["debian-binary", "control.tar.gz", "data.tar.gz"]);
    assert_eq!(parts[0].1, b"2.0\n");
    let control = listing(&parts[1].1);
    assert_eq!(control.len(), 1);
    assert_eq!(control[0].0, "control");
    let text = String::from_utf8(control[0].4.clone()).unwrap();
    assert!(
        text.starts_with("Package: js-blackbox-server\nVersion: 0\nArchitecture: amd64\n"),
        "{text}"
    );
    let data = listing(&parts[2].1);
    let summary: Vec<(&str, EntryType, u32, &str, &[u8])> = data
        .iter()
        .map(|(p, k, m, l, b)| (p.as_str(), *k, *m, l.as_str(), b.as_slice()))
        .collect();
    assert_eq!(
        summary,
        [
            ("opt", EntryType::Directory, 0o755, "", &b""[..]),
            ("opt/blackbox", EntryType::Directory, 0o755, "", b""),
            ("opt/blackbox/server", EntryType::Directory, 0o755, "", b""),
            (
                "opt/blackbox/server/bin",
                EntryType::Directory,
                0o640,
                "",
                b""
            ),
            (
                "opt/blackbox/server/bin/run",
                EntryType::Regular,
                0o640,
                "",
                b"#!run\n"
            ),
            (
                "opt/blackbox/server/lib.so",
                EntryType::Symlink,
                0o777,
                "lib.so.1",
                b""
            ),
            (
                "opt/blackbox/server/again",
                EntryType::Regular,
                0o640,
                "",
                b"#!run\n"
            ),
        ]
    );
}

/// What the packer refuses, each named: what is not a gzip'd tarball, a prefix that climbs out
/// of the root, an entry outside the package, a link to an absolute path or to nothing, a hard link to no file before it, and an
/// entry of another kind.
#[test]
fn the_packer_refuses_what_would_land_outside_the_package_or_cannot_be_unpacked() {
    assert!(
        repack(b"not a tarball", 0, "opt", "p")
            .unwrap_err()
            .starts_with("the tarball: ")
    );
    let mut tar = Builder::new(Vec::new());
    raw(&mut tar, "top/", EntryType::Directory, "", b"");
    assert!(
        repack(&gz(tar), 1, "../opt", "p")
            .unwrap_err()
            .starts_with("the package: ")
    );
    let refused = |name: &str, kind: EntryType, link: &str| {
        let mut tar = Builder::new(Vec::new());
        raw(&mut tar, "top/", EntryType::Directory, "", b"");
        raw(&mut tar, name, kind, link, b"");
        repack(&gz(tar), 1, "opt", "p").unwrap_err()
    };
    assert_eq!(
        refused("/etc/passwd", EntryType::Regular, ""),
        "/etc/passwd: a path outside the package"
    );
    assert_eq!(
        refused("top/../../x", EntryType::Regular, ""),
        "top/../../x: a path outside the package"
    );
    assert_eq!(
        refused("top/l", EntryType::Symlink, "/etc/passwd"),
        "top/l: a link to the absolute path /etc/passwd"
    );
    assert_eq!(
        refused("top/l", EntryType::Symlink, ""),
        "top/l: a link that names nothing"
    );
    assert_eq!(
        refused("top/h", EntryType::Link, "top/missing"),
        "top/h: a hard link to top/missing, which no file before it is"
    );
    assert_eq!(
        refused("top/f", EntryType::Fifo, ""),
        "top/f: an entry of a kind not unpacked (Fifo)"
    );
}
