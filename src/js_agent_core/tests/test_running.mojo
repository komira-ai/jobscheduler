# =============================================================================
# test_running.mojo: what the running agent program says of itself
# (js_agent_core.running): the start in whole seconds, the `GET /version`
# body, the start line.
#
# Ports the tests of crates/js-agent/src/running_tests.rs that need no
# handover files (`the_start_is_whole_seconds_of_the_clock_and_the_body_says_
# both_lines`, `the_start_line_says_how_the_process_came_to_be`) and the
# start-time case of crates/js-agent/tests/agent/running.rs. The start that
# reads and removes the handover, version and drain-bound files (`announce`)
# is not ported: those files belong to the lifecycle's handover, which no
# Mojo package has yet.
#
# Catches: a start taken in milliseconds, a missing start said as 0, a body
# whose lines are not ended by a newline, a start line that names the wrong
# version, drops the process id or says nothing of a handover from an agent
# that named no version.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_agent_core.running import Previous, Running, SystemUnixClock, UnixClock, start_line


@fieldwise_init
struct _Fixed(UnixClock, Copyable, Movable):
    """A clock whose Unix time is as given."""

    var at: Optional[UInt64]

    def unix_ms(self) -> Optional[UInt64]:
        return self.at.copy()


def test_the_start_is_whole_seconds_of_the_clock() raises:
    """The start is the clock's Unix time in whole seconds: the milliseconds
    are cut, not rounded.

    Catches: a start sent in milliseconds, and one rounded up."""
    var known = Running.at_start("1.2.3", _Fixed(Optional[UInt64](UInt64(1_800_000_123_999))))
    assert_equal(known.version, "1.2.3")
    assert_true(Bool(known.started_secs))
    assert_equal(known.started_secs.value(), UInt64(1_800_000_123))
    var exact = Running.at_start("1.2.3", _Fixed(Optional[UInt64](UInt64(1_800_000_000_000))))
    assert_equal(exact.started_secs.value(), UInt64(1_800_000_000))
    var early = Running.at_start("1.2.3", _Fixed(Optional[UInt64](UInt64(999))))
    assert_equal(early.started_secs.value(), UInt64(0))


def test_a_clock_with_no_unix_time_gives_no_start() raises:
    """A clock that gives no Unix time gives a start of none, never 0.

    Catches: a missing time said as 0."""
    var unknown = Running.at_start("1.2.3", _Fixed(None))
    assert_false(Bool(unknown.started_secs))


def test_the_body_says_both_lines() raises:
    """`GET /version` answers `version <v>` and `started <secs>`, each line
    ended by a newline, and `started unknown` for a start that is not known.

    Catches: a body without its final newline, and a missing start said as a
    number."""
    var known = Running(String("1.2.3"), Optional[UInt64](UInt64(1_800_000_123)))
    assert_equal(known.body(), "version 1.2.3\nstarted 1800000123\n")
    var unknown = Running(String("1.2.3"), None)
    assert_equal(unknown.body(), "version 1.2.3\nstarted unknown\n")
    var zero = Running(String("0.0.1"), Optional[UInt64](UInt64(0)))
    assert_equal(zero.body(), "version 0.0.1\nstarted 0\n")


def test_a_running_value_equals_another_of_the_same_version_and_start() raises:
    """Two values are equal when version and start are.

    Catches: an equality that ignores the start or the version."""
    var a = Running(String("1.2.3"), Optional[UInt64](UInt64(5)))
    var same = Running(String("1.2.3"), Optional[UInt64](UInt64(5)))
    var later = Running(String("1.2.3"), Optional[UInt64](UInt64(6)))
    var other = Running(String("1.2.4"), Optional[UInt64](UInt64(5)))
    var none = Running(String("1.2.3"), None)
    assert_true(a == same)
    assert_false(a == later)
    assert_false(a == other)
    assert_false(a == none)
    assert_true(a != later)


def test_the_system_clock_gives_a_start() raises:
    """The clock of the machine gives a Unix time, so the body names a start
    in seconds. Only that it is given is asserted, never its value.

    Catches: a system clock that gives none."""
    var now = Running.at_start("9.9.9", SystemUnixClock())
    assert_true(Bool(now.started_secs))
    assert_true(now.body().startswith("version 9.9.9\nstarted "))
    assert_false(now.body().endswith("unknown\n"))


def test_the_start_line_says_how_the_process_came_to_be() raises:
    """The start line of each way a process can start: fresh, handed over from
    a named version, and handed over from an agent that named none.

    Catches: a line that names the wrong version, drops the process id, or
    says nothing of a handover from an agent that left no version."""
    assert_equal(
        start_line("1.2.3", 42, Previous.fresh()),
        "js-agent: starting 1.2.3 pid 42 (fresh)",
    )
    assert_equal(
        start_line("1.2.3", 42, Previous.handed_over(Optional[String](String("1.2.2")))),
        "js-agent: starting 1.2.3 pid 42 (handed over from 1.2.2)",
    )
    assert_equal(
        start_line("1.2.3", 42, Previous.handed_over(None)),
        "js-agent: starting 1.2.3 pid 42 (handed over from an agent that named no version)",
    )


def main() raises:
    test_the_start_is_whole_seconds_of_the_clock()
    test_a_clock_with_no_unix_time_gives_no_start()
    test_the_body_says_both_lines()
    test_a_running_value_equals_another_of_the_same_version_and_start()
    test_the_system_clock_gives_a_start()
    test_the_start_line_says_how_the_process_came_to_be()
    print("test_running: PASS")
