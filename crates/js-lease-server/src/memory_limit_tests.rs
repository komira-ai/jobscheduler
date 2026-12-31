//! The memory limit the server reads at its start, over a system laid out in a test's directory:
//! which of its cgroups' `memory.max` and the host's memory it takes, what it leaves out, and the
//! budget of the class profiles it logs.

use std::path::Path;

use js_testkit::dir::TestDir;

use super::{MemoryLimit, Source, profile_budget, read};
use crate::api::rig::{Lines, process_sink};

const GIB: u64 = 1 << 30;

/// A scratch system root for the test `name`.
fn root(name: &str) -> TestDir {
    let base = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../target/memory_limit");
    TestDir::under(base, name)
}

/// Writes `text` at `path` under `root`, making its directories.
fn write(root: &Path, path: &str, text: &str) {
    let path = root.join(path);
    std::fs::create_dir_all(path.parent().expect("a file has a directory")).unwrap();
    std::fs::write(path, text).unwrap();
}

/// A `proc/meminfo` whose `MemTotal` is `bytes`.
fn meminfo(root: &Path, bytes: u64) {
    let text = format!(
        "MemTotal:       {} kB\nMemFree:         1024 kB\nMemAvailable:    2048 kB\n",
        bytes / 1024
    );
    write(root, "proc/meminfo", &text);
}

/// A process in the cgroup `/system.slice/js.service` of a host of `host` bytes, with the
/// `memory.max` of its own cgroup and of its parent as given.
fn in_cgroup(root: &Path, host: u64, (own, parent): (&str, &str)) {
    write(root, "proc/self/cgroup", "0::/system.slice/js.service\n");
    write(
        root,
        "sys/fs/cgroup/system.slice/js.service/memory.max",
        own,
    );
    write(root, "sys/fs/cgroup/system.slice/memory.max", parent);
    meminfo(root, host);
}

fn limit(bytes: u64, source: Source) -> Option<MemoryLimit> {
    Some(MemoryLimit { bytes, source })
}

/// Asserts that the limit is the lowest `memory.max` of the process's cgroup and the cgroups above
/// it, `max` setting none, below the host's memory; that a cgroup limit above the host's memory
/// (or equal to it) gives the host's (or the cgroup's); and that a container whose cgroup is the
/// root of its namespace reads the root's. Catches a limit read from the own cgroup alone (a
/// parent's lower limit is the one that holds), `max` read as a number, and a cgroup limit taken
/// over a smaller host.
#[test]
fn the_limit_is_the_lowest_cgroup_memory_max_and_the_host_memory() {
    let dir = root("lowest");
    in_cgroup(dir.path(), 64 * GIB, ("max\n", "8589934592\n"));
    assert_eq!(read(dir.path()), limit(8 * GIB, Source::Cgroup));
    in_cgroup(dir.path(), 64 * GIB, ("4294967296\n", "8589934592\n"));
    assert_eq!(read(dir.path()), limit(4 * GIB, Source::Cgroup));
    in_cgroup(dir.path(), 4 * GIB, ("max\n", "8589934592\n"));
    assert_eq!(read(dir.path()), limit(4 * GIB, Source::Host));
    in_cgroup(dir.path(), 8 * GIB, ("max\n", "8589934592\n"));
    assert_eq!(read(dir.path()), limit(8 * GIB, Source::Cgroup));

    let container = root("container");
    write(container.path(), "proc/self/cgroup", "0::/\n");
    write(container.path(), "sys/fs/cgroup/memory.max", "2147483648\n");
    meminfo(container.path(), 64 * GIB);
    assert_eq!(read(container.path()), limit(2 * GIB, Source::Cgroup));
}

/// Asserts that the host's memory is the limit when no cgroup sets one: every `memory.max` is
/// `max`, one does not parse, the process's cgroup file has no cgroup v2 line, or it is absent.
/// Catches a limit of 0 or of the largest number for `max`, a start refused over one unreadable
/// file, and a cgroup v1 hierarchy read as v2.
#[test]
fn with_no_cgroup_limit_the_limit_is_the_host_memory() {
    let host = limit(16 * GIB, Source::Host);
    let dir = root("no_cgroup_limit");
    in_cgroup(dir.path(), 16 * GIB, ("max\n", "max\n"));
    assert_eq!(read(dir.path()), host);
    in_cgroup(dir.path(), 16 * GIB, ("lots\n", "max\n"));
    assert_eq!(read(dir.path()), host);
    write(
        dir.path(),
        "proc/self/cgroup",
        "12:memory:/js\n1:name=systemd:/js\n",
    );
    assert_eq!(read(dir.path()), host);
    std::fs::remove_file(dir.path().join("proc/self/cgroup")).unwrap();
    assert_eq!(read(dir.path()), host);
}

/// Asserts that with neither a cgroup limit nor a host memory that reads there is no limit: no
/// procfs at all, a `meminfo` with no `MemTotal` line, one not in kB, and one that is not a
/// number. Catches a limit made up when none was read.
#[test]
fn with_nothing_readable_there_is_no_limit() {
    let dir = root("nothing");
    assert_eq!(read(dir.path()), None);
    for text in [
        "MemFree:  1024 kB\n",
        "MemTotal: 1024 MB\n",
        "MemTotal: lots kB\n",
    ] {
        write(dir.path(), "proc/meminfo", text);
        assert_eq!(read(dir.path()), None, "{text}");
    }
}

/// Asserts the start's line of the budget: a quarter of the limit read, with the limit, where it
/// was read and the keep window, in full; and with no limit, a warning naming the root and no
/// budget. Catches a budget logged other than the one the placer is given, a source left out, and
/// a start with no limit that bounds the profiles by a figure of its own.
#[test]
fn the_start_logs_the_budget_it_derives_from_the_limit() {
    let dir = root("logged");
    in_cgroup(dir.path(), 64 * GIB, ("max\n", "8589934592\n"));
    let lines = Lines::default();
    process_sink();
    let subscriber = tracing_subscriber::fmt()
        .with_writer(lines.clone())
        .with_ansi(false)
        .without_time()
        .with_target(false)
        .finish();
    let guard = tracing::subscriber::set_default(subscriber);
    let budget = profile_budget(dir.path(), 90);
    let empty = root("logged_empty");
    let none = profile_budget(empty.path(), 90);
    drop(guard);
    assert_eq!(budget.bytes(), Some(2 * GIB));
    assert_eq!(none.bytes(), None);
    let text = lines.take();
    let logged: Vec<&str> = text.lines().collect();
    let first = " INFO the class profiles hold at most this share of the server's memory limit \
                 limit_bytes=8589934592 source=cgroup budget_bytes=2147483648 keep_days=90";
    let second = format!(
        " WARN no memory limit of the server could be read: the class profiles are not bounded \
         root={}",
        empty.path().display()
    );
    assert_eq!(logged, [first, second.as_str()], "{text}");
    assert_eq!(Source::Host.to_string(), "meminfo");
}
