//! The process collector over a procfs the test writes in a scratch directory: the figures it
//! reads, the start time it keeps, the figures it cannot read, and the text it writes. No test
//! here reads the host's own procfs.

use std::time::Duration;

use js_testkit::dir::TestDir;

use super::process::{Process, Reading, write};

/// The boot time of the hosts of these tests, in seconds since the Unix epoch.
const BOOT: u64 = 1_800_000_000;

/// A `self/stat` line of a process named `comm` that spent `utime` and `stime` ticks and
/// started `start` ticks after boot, `[utime, stime, start]`; every other field is 0. Fields
/// are numbered as proc(5) numbers them, the pid first.
fn stat_line(comm: &str, [utime, stime, start]: [&str; 3]) -> String {
    let mut fields = vec!["0"; 50];
    fields[0] = "S";
    for (number, value) in [(14, utime), (15, stime), (22, start)] {
        fields[number - 3] = value;
    }
    format!("4242 ({comm}) {}\n", fields.join(" "))
}

/// A `self/status` whose `VmRSS` line reads `rss`.
fn status(rss: &str) -> String {
    format!("Name:\tjs-lease-server\nVmPeak:\t  99999 kB\nVmRSS:\t{rss}\nThreads:\t9\n")
}

/// The host's `stat`, booted at `btime`.
fn host_stat(btime: &str) -> String {
    format!("cpu  1 2 3 4\nintr 9\nctxt 7\nbtime {btime}\nprocesses 12\n")
}

/// The files of a procfs the tests write: `self/stat`, `self/status` and the host's `stat`
/// (each absent for `None`), and how many entries `self/fd` holds.
struct Files<'a> {
    stat: Option<&'a str>,
    status: Option<&'a str>,
    host: Option<&'a str>,
    fds: usize,
}

/// A procfs of `files` in a scratch directory named for `name`.
fn procfs_of(name: &str, files: &Files<'_>) -> TestDir {
    let dir = TestDir::under(std::env::temp_dir(), &format!("procfs-{name}"));
    std::fs::create_dir_all(dir.join("self/fd")).unwrap();
    for fd in 0..files.fds {
        std::fs::write(dir.join(format!("self/fd/{fd}")), "").unwrap();
    }
    let written = [
        ("self/stat", files.stat),
        ("self/status", files.status),
        ("stat", files.host),
    ];
    for (file, text) in written {
        if let Some(text) = text {
            std::fs::write(dir.join(file), text).unwrap();
        }
    }
    dir
}

/// The `self/stat` of [`procfs`].
fn known_stat() -> String {
    stat_line("js (lease) server", ["250", "125", "12345"])
}

/// The procfs of a process named with spaces and parentheses (`js (lease) server`) that spent
/// 2.5 s of user time and 1.25 s of system time, started 123.45 s after a boot at [`BOOT`],
/// holds 10 MiB resident and three descriptors: what [`known`] reads.
pub(super) fn procfs(name: &str) -> TestDir {
    let (stat, rss, host) = (known_stat(), status("   10240 kB"), host_stat("1800000000"));
    let files = Files {
        stat: Some(&stat),
        status: Some(&rss),
        host: Some(&host),
        fds: 3,
    };
    procfs_of(name, &files)
}

/// What the collector reads of [`procfs`].
pub(super) fn known() -> Reading {
    Reading {
        cpu: Some(Duration::from_millis(3750)),
        open_fds: Some(3),
        resident_bytes: Some(10 << 20),
        started: Some(Duration::from_secs(BOOT) + Duration::from_millis(123_450)),
    }
}

/// A reading of nothing.
const NONE: Reading = Reading {
    cpu: None,
    open_fds: None,
    resident_bytes: None,
    started: None,
};

/// Asserts the four figures of a procfs: the CPU time is the user and the system ticks added,
/// a hundred a second (3.75 s), the resident memory the `VmRSS` KiB as bytes, the open
/// descriptors the entries of `self/fd`, and the start time the boot time with the start's
/// ticks after it. The process's name holds spaces and a `)`, so a field counted from the
/// first `)` (or by splitting the whole line) would read the wrong one. It catches a field
/// number off by one, KiB written as bytes, ticks written as seconds, and a name that shifts
/// the fields.
#[test]
fn the_four_figures_are_read_from_the_procfs() {
    let procfs = procfs("figures");
    assert_eq!(Process::start(&procfs).read(), known());
}

/// Asserts that two collectors of one process give the same start time, though the second
/// starts after the process ran on (its CPU time and memory grew, which each reads at its own
/// read), and that the start time stays as read when the collector started after the host's
/// `stat` is gone. It catches a start time taken from when the collector started, which would
/// make every restart of the metrics a restart of the server, and a start time that a failed
/// read at a scrape drops.
#[test]
fn two_collectors_of_one_process_give_the_same_start_time() {
    let procfs = procfs("twice");
    let first = Process::start(&procfs);
    let ran_on = stat_line("js (lease) server", ["900", "300", "12345"]);
    std::fs::write(procfs.join("self/stat"), ran_on).unwrap();
    std::fs::write(procfs.join("self/status"), status("16384 kB")).unwrap();
    let second = Process::start(&procfs);
    std::fs::remove_file(procfs.join("stat")).unwrap();
    let (first, second) = (first.read(), second.read());
    assert_eq!(first.started, known().started);
    assert_eq!(second.started, known().started);
    assert_eq!(first.cpu, Some(Duration::from_secs(12)));
    assert_eq!(first.resident_bytes, Some(16 << 20));
    assert_eq!(first, second);
}

/// Asserts that with no procfs at all (a host such as macOS) nothing is read, and that each
/// figure that cannot be read is `None` and leaves the others as read: a `self/stat` with no
/// `)`, cut short after field 15, with a user or a system CPU field that is not a number, or whose CPU ticks
/// overflow; no `self/status`, or one with no `VmRSS` line, a `VmRSS` in another unit or not a
/// number, or one that overflows as bytes; a host `stat` without its `btime` line or with one
/// that is not a number, or whose boot time and start overflow; and no `self/fd`. It catches a
/// figure that cannot be read written as 0, an overflow that panics, and one bad figure that
/// drops the others.
#[test]
fn a_figure_that_cannot_be_read_is_none_and_leaves_the_others() {
    let empty = TestDir::under(std::env::temp_dir(), "procfs-none");
    assert_eq!(Process::start(&empty).read(), NONE);
    let stat = known_stat();
    let rss = status("   10240 kB");
    let booted = host_stat("1800000000");
    let all = Files {
        stat: Some(&stat),
        status: Some(&rss),
        host: Some(&booted),
        fds: 3,
    };
    let max = u64::MAX.to_string();
    let max = max.as_str();
    let cut = stat_line("js", ["250", "125", "0"]);
    let cut = cut
        .split_whitespace()
        .take(15)
        .collect::<Vec<_>>()
        .join(" ");
    let no_cpu = stat_line("js", ["2x5", "125", "12345"]);
    let no_stime = stat_line("js", ["250", "1x5", "12345"]);
    let cpu_overflow = stat_line("js", [max, "125", "12345"]);
    let start_overflow = stat_line("js", ["250", "125", max]);
    let rss_in_mb = status("10 mB");
    let rss_nan = status("ten kB");
    let rss_overflow = status(&format!("{max} kB"));
    let no_btime = "cpu 1 2 3\n";
    let bad_btime = host_stat("soon");
    let boot_overflow = host_stat(max);
    let known = known();
    let no_start = Reading {
        started: None,
        ..known
    };
    let no_resident = Reading {
        resident_bytes: None,
        ..known
    };
    let cpu_start_none = Reading {
        cpu: None,
        started: None,
        ..known
    };
    let cases = [
        (
            "no-paren",
            Files {
                stat: Some("4242 js S 1 2 3"),
                ..all
            },
            cpu_start_none,
        ),
        (
            "cut",
            Files {
                stat: Some(&cut),
                ..all
            },
            no_start,
        ),
        (
            "cpu-not-a-number",
            Files {
                stat: Some(&no_cpu),
                ..all
            },
            Reading { cpu: None, ..known },
        ),
        (
            "stime-not-a-number",
            Files {
                stat: Some(&no_stime),
                ..all
            },
            Reading { cpu: None, ..known },
        ),
        (
            "cpu-overflow",
            Files {
                stat: Some(&cpu_overflow),
                ..all
            },
            Reading { cpu: None, ..known },
        ),
        (
            "start-overflow",
            Files {
                stat: Some(&start_overflow),
                ..all
            },
            no_start,
        ),
        (
            "no-status",
            Files {
                status: None,
                ..all
            },
            no_resident,
        ),
        (
            "no-vmrss",
            Files {
                status: Some("Name:\tjs\n"),
                ..all
            },
            no_resident,
        ),
        (
            "rss-unit",
            Files {
                status: Some(&rss_in_mb),
                ..all
            },
            no_resident,
        ),
        (
            "rss-not-a-number",
            Files {
                status: Some(&rss_nan),
                ..all
            },
            no_resident,
        ),
        (
            "rss-overflow",
            Files {
                status: Some(&rss_overflow),
                ..all
            },
            no_resident,
        ),
        (
            "no-btime",
            Files {
                host: Some(no_btime),
                ..all
            },
            no_start,
        ),
        (
            "bad-btime",
            Files {
                host: Some(&bad_btime),
                ..all
            },
            no_start,
        ),
        (
            "boot-overflow",
            Files {
                host: Some(&boot_overflow),
                ..all
            },
            no_start,
        ),
    ];
    for (name, files, want) in cases {
        let procfs = procfs_of(name, &files);
        assert_eq!(Process::start(&procfs).read(), want, "{name}");
    }
    let procfs = procfs("no-fd");
    std::fs::remove_dir_all(procfs.join("self/fd")).unwrap();
    let read = Process::start(&procfs).read();
    assert_eq!(
        read,
        Reading {
            open_fds: None,
            ..known
        }
    );
}

/// Asserts the whole text of the four families, read and unread: each with its `HELP` and
/// `TYPE` lines in the standard collector's order, the CPU time and the start time in
/// seconds with their fraction, and no sample for a figure not read. It catches a family
/// missing, renamed, of the wrong type or out of order, a figure written in the wrong unit,
/// and a figure not read written as 0.
#[test]
fn the_figures_are_written_in_the_text_format() {
    let cpu = "# HELP process_cpu_seconds_total The CPU time the server process spent, user and system, in seconds, from its /proc/self/stat.\n# TYPE process_cpu_seconds_total counter\n";
    let fds = "# HELP process_open_fds The file descriptors the server process holds open, the entries of its /proc/self/fd.\n# TYPE process_open_fds gauge\n";
    let resident = "# HELP process_resident_memory_bytes The resident memory of the server process, in bytes, the VmRSS of its /proc/self/status.\n# TYPE process_resident_memory_bytes gauge\n";
    let start = "# HELP process_start_time_seconds When the server process started, in seconds since the Unix epoch, from the host's boot time and its /proc/self/stat. A change between two scrapes is a restart.\n# TYPE process_start_time_seconds gauge\n";
    let mut read = String::new();
    write(&mut read, &known());
    assert_eq!(
        read,
        format!(
            "{cpu}process_cpu_seconds_total 3.75\n{fds}process_open_fds 3\n{resident}process_resident_memory_bytes 10485760\n{start}process_start_time_seconds 1800000123.45\n"
        )
    );
    let mut unread = String::new();
    write(&mut unread, &NONE);
    assert_eq!(unread, format!("{cpu}{fds}{resident}{start}"));
}
