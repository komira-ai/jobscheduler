# =============================================================================
# test_process.mojo: the process collector over a procfs the test writes in a
# scratch directory (js_server_metrics.process).
#
# Ported from crates/js-lease-server/src/metrics/process_tests.rs, case for case:
# the four figures, two collectors of one process, a figure that cannot be read
# and the text. No test reads the host's own procfs for a figure.
# =============================================================================

from std.os import remove, rmdir
from std.testing import assert_equal, assert_false, assert_true

from js_server_metrics import (
    PROCFS,
    Process,
    Reading,
    Span,
    same_reading,
    write_process,
)
from js_server_metrics.process import parse_u64
from js_server_metrics.testing import (
    BOOT,
    host_stat,
    known,
    known_procfs,
    known_stat,
    procfs_of,
    scratch,
    stat_line,
    status_text,
)


def _with(
    base: Reading,
    cpu: Bool = True,
    fds: Bool = True,
    resident: Bool = True,
    started: Bool = True,
) -> Reading:
    """`base` with the figures not asked for left out."""
    return Reading(
        base.cpu.copy() if cpu else Optional[Span](),
        base.open_fds if fds else Optional[UInt64](),
        base.resident_bytes if resident else Optional[UInt64](),
        base.started.copy() if started else Optional[Span](),
    )


def _case(
    name: String,
    stat: Optional[String],
    status: Optional[String],
    host: Optional[String],
    want: Reading,
) raises:
    var root = procfs_of(stat, status, host, 3)
    var read = Process.start(root).read()
    assert_true(same_reading(read, want), name)


def test_the_four_figures_are_read_from_the_procfs() raises:
    """The CPU time is the user and the system ticks added, a hundred a second
    (3.75 s), the resident memory the `VmRSS` KiB as bytes, the open
    descriptors the entries of `self/fd`, and the start time the boot time with
    the start's ticks after it; the process's name holds spaces and a `)`, so
    a field counted from the first one would read the wrong one."""
    var read = Process.start(known_procfs()).read()
    assert_true(same_reading(read, known()))
    assert_equal(read.cpu.value().secs, 3)
    assert_equal(read.open_fds.value(), 3)
    assert_equal(read.resident_bytes.value(), 10485760)
    assert_equal(read.started.value().secs, BOOT + 123)


def test_two_collectors_of_one_process_give_the_same_start_time() raises:
    """Two collectors of one process give the same start time, though the
    second starts after the process ran on, and the start time stays as read
    when the host's `stat` is gone."""
    var root = known_procfs()
    var first = Process.start(root)
    with open(root + "/self/stat", "w") as f:
        f.write(stat_line("js (lease) server", "900", "300", "12345"))
    with open(root + "/self/status", "w") as f:
        f.write(status_text("16384 kB"))
    var second = Process.start(root)
    remove(root + "/stat")
    var a = first.read()
    var b = second.read()
    assert_true(a.started.value() == known().started.value())
    assert_true(b.started.value() == known().started.value())
    assert_true(a.cpu.value() == Span(12, 0))
    assert_equal(a.resident_bytes.value(), 16 << 20)
    assert_true(same_reading(a, b))


def test_with_no_procfs_at_all_nothing_is_read() raises:
    """A host with no procfs gives no figure, each `None`."""
    var read = Process.start(scratch()).read()
    assert_false(Bool(read.cpu))
    assert_false(Bool(read.open_fds))
    assert_false(Bool(read.resident_bytes))
    assert_false(Bool(read.started))


def test_a_figure_that_cannot_be_read_is_none_and_leaves_the_others() raises:
    """A `self/stat` with no `)`, cut short, with a CPU field that is not a
    number or overflows, no `self/status` or one with no usable `VmRSS`, a host
    `stat` without a usable `btime` each leaves that figure `None` and the
    others as read."""
    var stat = known_stat()
    var rss = status_text("   10240 kB")
    var booted = host_stat("1800000000")
    var max = String(UInt64.MAX)
    var cut_line = stat_line("js", "250", "125", "0")
    var words = cut_line.split()
    var cut = String()
    for i in range(15):
        if i > 0:
            cut += " "
        cut += String(words[i])
    var s = Optional[String](stat)
    var r = Optional[String](rss)
    var h = Optional[String](booted)
    var base = known()
    _case("no-paren", Optional[String]("4242 js S 1 2 3"), r, h, _with(base, cpu=False, started=False))
    _case("cut", Optional[String](cut), r, h, _with(base, started=False))
    _case("cpu-not-a-number", Optional[String](stat_line("js", "2x5", "125", "12345")), r, h, _with(base, cpu=False))
    _case("stime-not-a-number", Optional[String](stat_line("js", "250", "1x5", "12345")), r, h, _with(base, cpu=False))
    _case("cpu-overflow", Optional[String](stat_line("js", max, "125", "12345")), r, h, _with(base, cpu=False))
    _case("start-overflow", Optional[String](stat_line("js", "250", "125", max)), r, h, _with(base, started=False))
    _case("no-status", s, Optional[String](), h, _with(base, resident=False))
    _case("no-vmrss", s, Optional[String]("Name:\tjs\n"), h, _with(base, resident=False))
    _case("rss-unit", s, Optional[String](status_text("10 mB")), h, _with(base, resident=False))
    _case("rss-not-a-number", s, Optional[String](status_text("ten kB")), h, _with(base, resident=False))
    _case("rss-overflow", s, Optional[String](status_text(max + " kB")), h, _with(base, resident=False))
    _case("no-btime", s, r, Optional[String]("cpu 1 2 3\n"), _with(base, started=False))
    _case("bad-btime", s, r, Optional[String](host_stat("soon")), _with(base, started=False))
    _case("boot-overflow", s, r, Optional[String](host_stat(max)), _with(base, started=False))
    _case("no-stat-file", Optional[String](), r, h, _with(base, cpu=False, started=False))
    var no_fd = procfs_of(s, r, h, -1)
    assert_true(same_reading(Process.start(no_fd).read(), _with(base, fds=False)))
    var empty_fd = procfs_of(s, r, h, 0)
    assert_equal(Process.start(empty_fd).read().open_fds.value(), 0)


def test_a_number_is_its_digits_and_a_plus_and_nothing_else() raises:
    """A number is digits with one leading `+` allowed; empty text, another
    byte and an overflow are none."""
    assert_equal(parse_u64("0").value(), 0)
    assert_equal(parse_u64("+12").value(), 12)
    assert_equal(parse_u64("18446744073709551615").value(), UInt64.MAX)
    assert_false(Bool(parse_u64("18446744073709551616")))
    assert_false(Bool(parse_u64("")))
    assert_false(Bool(parse_u64("+")))
    assert_false(Bool(parse_u64("1 2")))
    assert_false(Bool(parse_u64("-1")))


def test_the_figures_are_written_in_the_text_format() raises:
    """The four families are written with their HELP and TYPE lines in the
    standard collector's order, the CPU time and the start time in seconds
    with their fraction, and no sample for a figure not read."""
    var cpu = "# HELP process_cpu_seconds_total The CPU time the server process spent, user and system, in seconds, from its /proc/self/stat.\n# TYPE process_cpu_seconds_total counter\n"
    var fds = "# HELP process_open_fds The file descriptors the server process holds open, the entries of its /proc/self/fd.\n# TYPE process_open_fds gauge\n"
    var resident = "# HELP process_resident_memory_bytes The resident memory of the server process, in bytes, the VmRSS of its /proc/self/status.\n# TYPE process_resident_memory_bytes gauge\n"
    var start = "# HELP process_start_time_seconds When the server process started, in seconds since the Unix epoch, from the host's boot time and its /proc/self/stat. A change between two scrapes is a restart.\n# TYPE process_start_time_seconds gauge\n"
    var read = String()
    write_process(read, known())
    assert_equal(
        read,
        cpu
        + "process_cpu_seconds_total 3.75\n"
        + fds
        + "process_open_fds 3\n"
        + resident
        + "process_resident_memory_bytes 10485760\n"
        + start
        + "process_start_time_seconds 1800000123.45\n",
    )
    var unread = String()
    write_process(unread, Reading(Optional[Span](), Optional[UInt64](), Optional[UInt64](), Optional[Span]()))
    assert_equal(unread, cpu + fds + resident + start)


def test_a_collector_of_this_process_reads_the_hosts_procfs() raises:
    """The collector of this process is the one over `/proc`; its figures are
    the host's and are not asserted."""
    assert_equal(Process.of_this_process().root, String(PROCFS))


def main() raises:
    test_the_four_figures_are_read_from_the_procfs()
    test_two_collectors_of_one_process_give_the_same_start_time()
    test_with_no_procfs_at_all_nothing_is_read()
    test_a_figure_that_cannot_be_read_is_none_and_leaves_the_others()
    test_a_number_is_its_digits_and_a_plus_and_nothing_else()
    test_the_figures_are_written_in_the_text_format()
    test_a_collector_of_this_process_reads_the_hosts_procfs()
    print("test_process: PASS")
