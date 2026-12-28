# =============================================================================
# test_cgroup.mojo: what the process may use of the machine
# (js_agent_host.cgroup).
#
# Ports the behaviour of crates/js-agent/src/container.rs as
# crates/js-agent/tests/agent/container.rs shows it, at the functions that
# make it: `cpu_millis` and `memory_bytes` over recorded files (js_agent_host.
# fake FakeFiles), the cgroup v1 `warning`, and the parsers `quota_millis`,
# `limit_bytes`, `allowed_cpus` and `cpus_in` by table. A limit only ever
# lowers what the host has: no limit is "nothing found", and a file that
# cannot be read or parsed is no limit.
#
# Catches: an agent in a container that offers the whole node, a walk up the
# cgroup path that starts at the parent or stops early, a limit that is not
# the lowest of the path, a `max`, zero period, word or empty file taken as a
# number, a reversed range of CPUs taken for a count, a count that overflows,
# the cgroup v1 warning given for v2 or hybrid files (or not given for v1),
# and a leading `+`, a sign or an extra word read as Rust's parse does not.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_agent_host.cgroup import (
    allowed_cpus,
    cpu_millis,
    cpus_in,
    limit_bytes,
    memory_bytes,
    quota_millis,
    warning,
)
from js_agent_host.fake import FakeFiles

comptime GIB: UInt64 = 1 << 30
comptime MAX: UInt64 = 0xFFFFFFFFFFFFFFFF
comptime V1_WARNING = "/proc/self/cgroup is cgroup v1, whose limits are not read; offering the machine's totals"
comptime V1_TEXT = "12:cpu,cpuacct:/docker/abc\n1:name=systemd:/docker/abc\n"


def _opt(value: Optional[UInt64]) -> String:
    """The number, or `none`, so one equality shows both."""
    if value:
        return String(value.value())
    return String("none")


def _in(path: String) -> FakeFiles:
    """The files of a process in the cgroup `path` (version 2)."""
    return FakeFiles().with_file("/proc/self/cgroup", "0::" + path + "\n")


def _status(list: String) -> String:
    """The `/proc/self/status` of a process pinned to the CPUs `list`."""
    return "Name:\tjs-agent\nCpus_allowed:\tff\nCpus_allowed_list:\t" + list + "\nMems_allowed:\t1\n"


def _cpu(files: FakeFiles) -> String:
    """`cpu_millis` of the files as text."""
    return _opt(cpu_millis(files))


def _memory(files: FakeFiles) -> String:
    """`memory_bytes` of the files as text."""
    return _opt(memory_bytes(files))


def _pinned(list: String) -> String:
    """`cpu_millis` of a process on no cgroup limit pinned to `list`."""
    return _cpu(FakeFiles().with_file("/proc/self/status", _status(list)))


# ---- the limits of the cgroup ------------------------------------------------------


def test_no_files_give_no_limit() raises:
    """With no file at all neither the CPUs nor the memory is limited.

    Catches: a missing file taken for a limit of zero."""
    assert_equal(_cpu(FakeFiles()), "none")
    assert_equal(_memory(FakeFiles()), "none")


def test_a_cgroup_quota_and_memory_limit_lower_the_offer() raises:
    """`cpu.max` of `200000 100000` is two CPUs (2000 millis), `150000 100000`
    is 1500, and `memory.max` is taken as bytes.

    Catches: an agent in a container that offers the whole node."""
    var files = _in("/").with_file("/sys/fs/cgroup/cpu.max", "200000 100000\n").with_file(
        "/sys/fs/cgroup/memory.max", "4294967296\n"
    )
    assert_equal(_cpu(files), "2000")
    assert_equal(_memory(files), String(4 * GIB))
    var fractional = _in("/").with_file("/sys/fs/cgroup/cpu.max", "150000 100000\n")
    assert_equal(_cpu(fractional), "1500")
    assert_equal(_memory(fractional), "none")


def test_a_limit_of_max_is_no_limit() raises:
    """`max 100000` and `max` lower nothing: no number is found.

    Catches: `max` read as a number or as zero."""
    var open = _in("/").with_file("/sys/fs/cgroup/cpu.max", "max 100000\n").with_file(
        "/sys/fs/cgroup/memory.max", "max\n"
    )
    assert_equal(_cpu(open), "none")
    assert_equal(_memory(open), "none")


def test_the_lowest_limit_on_the_way_to_the_root_wins() raises:
    """In `/kube/pod/ctr` the own cgroup says four CPUs and no memory limit,
    its parent 1.5 CPUs and 1 GiB, its grandparent 2 GiB: the offer is 1500
    millis and 1 GiB.

    Catches: a limit of a parent that does not bind the process, or the first
    limit found taken instead of the lowest."""
    var files = (
        _in("/kube/pod/ctr")
        .with_file("/sys/fs/cgroup/kube/pod/ctr/cpu.max", "400000 100000\n")
        .with_file("/sys/fs/cgroup/kube/pod/ctr/memory.max", "max\n")
        .with_file("/sys/fs/cgroup/kube/pod/cpu.max", "150000 100000\n")
        .with_file("/sys/fs/cgroup/kube/pod/memory.max", "1073741824\n")
        .with_file("/sys/fs/cgroup/kube/memory.max", "2147483648\n")
    )
    assert_equal(_cpu(files), "1500")
    assert_equal(_memory(files), String(GIB))


def test_the_containers_own_limit_wins_when_it_is_the_lowest() raises:
    """The own cgroup's 0.5 CPU and 512 MiB are below its parent's and
    grandparent's.

    Catches: a walk up the path that starts at the parent."""
    var files = (
        _in("/kube/pod/ctr")
        .with_file("/sys/fs/cgroup/kube/pod/ctr/cpu.max", "50000 100000\n")
        .with_file("/sys/fs/cgroup/kube/pod/ctr/memory.max", "536870912\n")
        .with_file("/sys/fs/cgroup/kube/pod/cpu.max", "150000 100000\n")
        .with_file("/sys/fs/cgroup/kube/pod/memory.max", "1073741824\n")
        .with_file("/sys/fs/cgroup/kube/memory.max", "2147483648\n")
    )
    assert_equal(_cpu(files), "500")
    assert_equal(_memory(files), String(GIB / 2))


def test_the_root_of_the_hierarchy_binds_too() raises:
    """A limit on `/sys/fs/cgroup` itself counts for a process deep in the
    tree, and when it is the lowest it wins.

    Catches: a walk that stops one level above the root."""
    var files = (
        _in("/a/b")
        .with_file("/sys/fs/cgroup/a/b/memory.max", "2147483648\n")
        .with_file("/sys/fs/cgroup/memory.max", "1073741824\n")
        .with_file("/sys/fs/cgroup/cpu.max", "100000 100000\n")
    )
    assert_equal(_memory(files), String(GIB))
    assert_equal(_cpu(files), "1000")


def test_the_slice_cap_is_the_memory_a_jobs_service_inherits() raises:
    """An agent in `/jobscheduler.slice/js-agent-crun.service` with the slice
    capped at 234 GiB and its own unit uncapped has the slice's bytes; with the
    slice at 2 GiB and the root at 1 GiB it has 1 GiB.

    Catches: a host whose jobs the kernel holds to a cap the placer never
    hears of."""
    var unit = "/jobscheduler.slice/js-agent-crun.service"
    var capped = (
        _in(unit)
        .with_file("/sys/fs/cgroup/jobscheduler.slice/memory.max", String(234 * GIB) + "\n")
        .with_file("/sys/fs/cgroup/jobscheduler.slice/js-agent-crun.service/memory.max", "max\n")
    )
    assert_equal(_memory(capped), String(234 * GIB))
    var lower = (
        _in(unit)
        .with_file("/sys/fs/cgroup/jobscheduler.slice/memory.max", "2147483648\n")
        .with_file("/sys/fs/cgroup/memory.max", "1073741824\n")
    )
    assert_equal(_memory(lower), String(GIB))


def test_a_file_that_is_no_number_is_skipped_but_the_others_count() raises:
    """`lots` or an empty file at one level is not a limit, and a number at
    another level still binds.

    Catches: one bad file that hides the limits above it, or a bad file that
    is read as zero."""
    for bad in ["lots\n", "", "max\n", "-1\n", "1.5\n"]:
        var files = (
            _in("/a/b")
            .with_file("/sys/fs/cgroup/a/b/memory.max", String(bad))
            .with_file("/sys/fs/cgroup/a/memory.max", "4096\n")
        )
        assert_equal(_memory(files), "4096", String(bad))


def test_unknown_limits_are_ignored() raises:
    """A zero period, text where a number should be, one word, and an empty
    file offer the host's totals (no limit found).

    Catches: files the agent cannot read that end the start."""
    var odd = _in("/").with_file("/sys/fs/cgroup/cpu.max", "100000 0\n").with_file(
        "/sys/fs/cgroup/memory.max", "lots\n"
    )
    assert_equal(_cpu(odd), "none")
    assert_equal(_memory(odd), "none")
    assert_equal(_cpu(_in("/").with_file("/sys/fs/cgroup/cpu.max", "many few\n")), "none")
    assert_equal(_cpu(_in("/").with_file("/sys/fs/cgroup/cpu.max", "100000\n")), "none")
    var empty = _in("/").with_file("/sys/fs/cgroup/cpu.max", "").with_file("/sys/fs/cgroup/memory.max", "")
    assert_equal(_cpu(empty), "none")
    assert_equal(_memory(empty), "none")


def test_cgroup_v1_lines_give_no_limit() raises:
    """A process with version 1 lines only gets no limit, though the
    version 2 files exist.

    Catches: v2 files read for a v1 process."""
    var v1 = (
        FakeFiles()
        .with_file("/proc/self/cgroup", V1_TEXT)
        .with_file("/sys/fs/cgroup/cpu.max", "100000 100000\n")
        .with_file("/sys/fs/cgroup/memory.max", "1073741824\n")
    )
    assert_equal(_cpu(v1), "none")
    assert_equal(_memory(v1), "none")
    var none_listed = (
        FakeFiles()
        .with_file("/sys/fs/cgroup/cpu.max", "100000 100000\n")
        .with_file("/sys/fs/cgroup/memory.max", "1073741824\n")
    )
    assert_equal(_cpu(none_listed), "none")
    assert_equal(_memory(none_listed), "none")


def test_a_hybrid_file_uses_its_version_2_line_and_the_first_one() raises:
    """With version 1 lines and a `0::` line the `0::` path is the cgroup; of
    two `0::` lines the first counts.

    Catches: a hybrid host read as v1, or the last line read."""
    var hybrid = (
        FakeFiles()
        .with_file("/proc/self/cgroup", V1_TEXT + "0::/x\n0::/y\n")
        .with_file("/sys/fs/cgroup/x/memory.max", "1000\n")
        .with_file("/sys/fs/cgroup/y/memory.max", "10\n")
    )
    assert_equal(_memory(hybrid), "1000")


def test_empty_parts_of_the_path_are_skipped_and_an_empty_path_is_the_root() raises:
    """`/a//b/` is the cgroup `/a/b`, and an empty path after `0::` is the
    root: its limits are read.

    Catches: a doubled slash that makes a directory that does not exist."""
    var doubled = (
        _in("/a//b/")
        .with_file("/sys/fs/cgroup/a/b/memory.max", "300\n")
        .with_file("/sys/fs/cgroup/a/memory.max", "200\n")
        .with_file("/sys/fs/cgroup/memory.max", "400\n")
    )
    assert_equal(_memory(doubled), "200")
    var empty = _in("").with_file("/sys/fs/cgroup/memory.max", "400\n")
    assert_equal(_memory(empty), "400")


def test_an_unreadable_proc_cgroup_gives_no_limit() raises:
    """With `/proc/self/cgroup` unreadable the limits are not looked for.

    Catches: a limit read from a guessed path."""
    var files = FakeFiles().with_file("/sys/fs/cgroup/memory.max", "10\n")
    assert_equal(_memory(files), "none")


# ---- the CPUs the process may run on -------------------------------------------------


def test_the_allowed_cpu_list_lowers_the_cpu_count() raises:
    """Ranges and single CPUs are counted: `0-1,4` is 3000 millis, `5` 1000,
    `0-7` 8000.

    Catches: a count that takes a range for one CPU or ignores a single one."""
    assert_equal(_pinned("0-1,4"), "3000")
    assert_equal(_pinned("5"), "1000")
    assert_equal(_pinned("0-7"), "8000")
    assert_equal(_pinned("0-63"), "64000")


def test_the_lower_of_the_affinity_and_the_quota_wins() raises:
    """With a two-CPU quota, a four-CPU pin gives 2000 and a one-CPU pin 1000.

    Catches: the quota or the pin always taken."""
    var four = (
        _in("/")
        .with_file("/proc/self/status", _status("0-3"))
        .with_file("/sys/fs/cgroup/cpu.max", "200000 100000")
    )
    assert_equal(_cpu(four), "2000")
    var one = (
        _in("/")
        .with_file("/proc/self/status", _status("0"))
        .with_file("/sys/fs/cgroup/cpu.max", "200000 100000")
    )
    assert_equal(_cpu(one), "1000")


def test_a_malformed_allowed_list_is_no_limit_and_the_quota_stays() raises:
    """A reversed range, a word, an empty value, an open range and an empty
    entry give no pin; a valid quota still binds.

    Catches: a bad list that ends the start or hides the quota."""
    for list in ["3-1", "x", "", "1-", "0,,2", "0-2,x"]:
        assert_equal(_pinned(String(list)), "none", String(list))
        var with_quota = (
            _in("/")
            .with_file("/proc/self/status", _status(String(list)))
            .with_file("/sys/fs/cgroup/cpu.max", "200000 100000")
        )
        assert_equal(_cpu(with_quota), "2000", String(list))
    var no_line = FakeFiles().with_file("/proc/self/status", "Name:\tjs-agent\n")
    assert_equal(_cpu(no_line), "none")


def test_a_list_that_overflows_the_count_saturates() raises:
    """Two ranges of every CPU of a u64 add up to the largest number, and
    the millis saturate too, without a panic.

    Catches: an overflow in the sum or in the thousandths."""
    var all = "0-" + String(MAX) + ",0-" + String(MAX)
    assert_equal(_pinned(all), String(MAX))
    assert_equal(_opt(allowed_cpus(_status(all))), String(MAX))


# ---- the warning -----------------------------------------------------------------------


def test_cgroup_v1_is_warned_about_and_only_then() raises:
    """A file of version 1 lines gives the warning; a hybrid file with a `0::`
    line, a pure version 2 file, a file of blank lines, an empty file and an
    absent file say nothing.

    Catches: a warning for v2, or none for v1."""
    var warned = warning(FakeFiles().with_file("/proc/self/cgroup", V1_TEXT))
    assert_equal(warned.value(), V1_WARNING)
    assert_false(Bool(warning(FakeFiles().with_file("/proc/self/cgroup", V1_TEXT + "0::/\n"))))
    assert_false(Bool(warning(FakeFiles().with_file("/proc/self/cgroup", "0::/\n"))))
    assert_false(Bool(warning(FakeFiles().with_file("/proc/self/cgroup", "\n"))))
    assert_false(Bool(warning(FakeFiles().with_file("/proc/self/cgroup", " \n\t\n"))))
    assert_false(Bool(warning(FakeFiles().with_file("/proc/self/cgroup", ""))))
    assert_false(Bool(warning(FakeFiles())))


def test_the_warning_is_for_a_line_that_does_not_start_with_zero_colons() raises:
    """A single v1 line, blank lines around it, and a `0::` that is not at the
    start of its line all warn.

    Catches: a search for `0::` anywhere in the file."""
    var one = warning(FakeFiles().with_file("/proc/self/cgroup", "\n12:memory:/docker/abc\n\n"))
    assert_equal(one.value(), V1_WARNING)
    var inside = warning(FakeFiles().with_file("/proc/self/cgroup", "1:name=systemd:0::/\n"))
    assert_equal(inside.value(), V1_WARNING)
    var indented = warning(FakeFiles().with_file("/proc/self/cgroup", " 0::/\n"))
    assert_equal(indented.value(), V1_WARNING)


# ---- the parsers -------------------------------------------------------------------------


def test_a_quota_is_microseconds_over_the_period_in_thousandths() raises:
    """`cpu.max` is `<quota> <period>`: quota times 1000 over the period.

    Catches: a quota that is not scaled to thousandths."""
    assert_equal(_opt(quota_millis("200000 100000\n")), "2000")
    assert_equal(_opt(quota_millis("150000 100000")), "1500")
    assert_equal(_opt(quota_millis("50000 100000")), "500")
    assert_equal(_opt(quota_millis("1 1000000")), "0")
    assert_equal(_opt(quota_millis("100000 100000")), "1000")
    assert_equal(_opt(quota_millis("100000 0100000")), "1000")


def test_a_quota_without_a_number_or_a_period_is_nothing() raises:
    """`max 100000`, a zero period, one word, two words that are no numbers, a
    negative quota, a number past u64 and the empty text give no quota.

    Catches: a division by zero, or `max` taken as a number."""
    for text in [
        "max 100000",
        "100000 0",
        "100000",
        "many few",
        "-1 100000",
        "100000 -1",
        "100000 max",
        "18446744073709551616 100000",
        "100000 18446744073709551616",
        "",
        "  \n",
    ]:
        assert_equal(_opt(quota_millis(String(text))), "none", String(text))


def test_a_quota_reads_as_rust_parses_it() raises:
    """A leading `+` is part of a number, any white space splits (tabs, runs of
    blanks, a trailing newline), a third word is ignored, and the product
    saturates.

    Catches: a `+` refused, a split on one blank only, a multiplication that
    wraps."""
    assert_equal(_opt(quota_millis("+200000 +100000")), "2000")
    assert_equal(_opt(quota_millis("200000\t100000")), "2000")
    assert_equal(_opt(quota_millis("  200000   100000  \n")), "2000")
    assert_equal(_opt(quota_millis("200000 100000 extra")), "2000")
    assert_equal(_opt(quota_millis("18446744073709551615 1")), String(MAX))
    assert_equal(_opt(quota_millis("18446744073709551615 100000")), "184467440737095")


def test_a_memory_limit_is_a_number_of_bytes_or_nothing() raises:
    """`memory.max` is a number of bytes (trimmed), or `max`, or nothing.

    Catches: `max` taken as a number, a sign or fraction taken as one."""
    assert_equal(_opt(limit_bytes("4294967296\n")), "4294967296")
    assert_equal(_opt(limit_bytes("0")), "0")
    assert_equal(_opt(limit_bytes("  7  \n")), "7")
    assert_equal(_opt(limit_bytes("+7")), "7")
    assert_equal(_opt(limit_bytes("18446744073709551615")), String(MAX))
    for text in ["max\n", "lots", "", " ", "-1", "7 8", "1.5", "18446744073709551616", "0x10"]:
        assert_equal(_opt(limit_bytes(String(text))), "none", String(text))


def test_the_allowed_list_is_found_by_its_line() raises:
    """The `Cpus_allowed_list:` line is found among the others (the
    `Cpus_allowed:` mask is not it), its value is trimmed, and the first such
    line counts.

    Catches: the mask read as the list, or a list that needs a tab."""
    assert_equal(_opt(allowed_cpus(_status("0-3"))), "4")
    assert_equal(_opt(allowed_cpus("Cpus_allowed_list:0-3\n")), "4")
    assert_equal(_opt(allowed_cpus("Cpus_allowed_list:\t 0-3 \n")), "4")
    assert_equal(_opt(allowed_cpus("Cpus_allowed_list: 0-3,5-5\n")), "5")
    assert_equal(_opt(allowed_cpus("Cpus_allowed_list: 0\nCpus_allowed_list: 0-9\n")), "1")
    assert_equal(_opt(allowed_cpus("Cpus_allowed:\tff\n")), "none")
    assert_equal(_opt(allowed_cpus("")), "none")
    assert_equal(_opt(allowed_cpus("Name:\tjs-agent\n")), "none")


def test_one_bad_entry_voids_the_whole_list() raises:
    """A list is valid only when every entry is: one reversed range, word or
    empty entry makes the list no limit.

    Catches: a list whose good entries are summed past a bad one."""
    assert_equal(_opt(allowed_cpus(_status("0-3,7-4"))), "none")
    assert_equal(_opt(allowed_cpus(_status("0-3,x"))), "none")
    assert_equal(_opt(allowed_cpus(_status("0-3,"))), "none")
    assert_equal(_opt(allowed_cpus(_status(",0-3"))), "none")
    assert_equal(_opt(allowed_cpus(_status("0-3, 5"))), "none")


def test_an_entry_is_one_cpu_or_an_inclusive_range() raises:
    """`5` is one CPU, `2-4` three, `4-4` one, `4-2` is not a range; signs and
    a second dash are not read.

    Catches: a range counted exclusively, or a reversed one counted."""
    assert_equal(_opt(cpus_in("5")), "1")
    assert_equal(_opt(cpus_in("2-4")), "3")
    assert_equal(_opt(cpus_in("4-4")), "1")
    assert_equal(_opt(cpus_in("0-0")), "1")
    assert_equal(_opt(cpus_in("4-2")), "none")
    assert_equal(_opt(cpus_in("+1-+3")), "3")
    for text in ["", "-", "-1", "1-", "1-2-3", "a", "a-b", "1 - 3", "0-18446744073709551616"]:
        assert_equal(_opt(cpus_in(String(text))), "none", String(text))
    assert_equal(_opt(cpus_in("0-18446744073709551615")), String(MAX))


def main() raises:
    test_no_files_give_no_limit()
    test_a_cgroup_quota_and_memory_limit_lower_the_offer()
    test_a_limit_of_max_is_no_limit()
    test_the_lowest_limit_on_the_way_to_the_root_wins()
    test_the_containers_own_limit_wins_when_it_is_the_lowest()
    test_the_root_of_the_hierarchy_binds_too()
    test_the_slice_cap_is_the_memory_a_jobs_service_inherits()
    test_a_file_that_is_no_number_is_skipped_but_the_others_count()
    test_unknown_limits_are_ignored()
    test_cgroup_v1_lines_give_no_limit()
    test_a_hybrid_file_uses_its_version_2_line_and_the_first_one()
    test_empty_parts_of_the_path_are_skipped_and_an_empty_path_is_the_root()
    test_an_unreadable_proc_cgroup_gives_no_limit()
    test_the_allowed_cpu_list_lowers_the_cpu_count()
    test_the_lower_of_the_affinity_and_the_quota_wins()
    test_a_malformed_allowed_list_is_no_limit_and_the_quota_stays()
    test_a_list_that_overflows_the_count_saturates()
    test_cgroup_v1_is_warned_about_and_only_then()
    test_the_warning_is_for_a_line_that_does_not_start_with_zero_colons()
    test_a_quota_is_microseconds_over_the_period_in_thousandths()
    test_a_quota_without_a_number_or_a_period_is_nothing()
    test_a_quota_reads_as_rust_parses_it()
    test_a_memory_limit_is_a_number_of_bytes_or_nothing()
    test_the_allowed_list_is_found_by_its_line()
    test_one_bad_entry_voids_the_whole_list()
    test_an_entry_is_one_cpu_or_an_inclusive_range()
    print("test_cgroup: PASS")
