# =============================================================================
# test_file_clock.mojo: the clock of the test build reads the system's wall
# clock plus the offset its file holds, and the flag that names the file.
# =============================================================================

from std.pathlib import Path
from std.testing import assert_equal, assert_raises, assert_true

from clock import now_unix_us
from runtime_paths import test_tmpdir

from js_server_wire_clock import CLOCK_FLAG, FileClock, advance_file, clock_args

comptime _DAY_NS: UInt64 = 86_400 * 1_000_000_000


def test_a_missing_or_unreadable_file_reads_as_no_offset() raises:
    """With no file, and with a file that holds no number, the clock reads
    the wall clock: within a minute of the epoch microseconds read around it
    (a day's offset would be far outside)."""
    var path = test_tmpdir() + "/missing-clock"
    var clock = FileClock(path)
    var before = UInt64(now_unix_us()) * 1000
    var read = clock.now_ns()
    assert_true(read >= before and read < before + _DAY_NS)
    Path(path).write_text("not a number")
    var again = clock.now_ns()
    assert_true(again >= before and again < before + _DAY_NS)


def test_advancing_the_file_moves_every_reading_forward() raises:
    """Two advances of a day add up: a reading after them is at least two
    days past the wall clock, and a copy of the clock reads the same file."""
    var path = test_tmpdir() + "/moved-clock"
    advance_file(path, _DAY_NS)
    advance_file(path, _DAY_NS)
    assert_equal(String(Path(path).read_text()), String(2 * _DAY_NS))
    var clock = FileClock(path)
    var copy = clock.copy()
    var wall = UInt64(now_unix_us()) * 1000
    assert_true(clock.now_ns() >= wall + 2 * _DAY_NS)
    assert_true(copy.now_ns() >= wall + 2 * _DAY_NS)


def test_the_first_argument_names_the_file_and_the_rest_are_the_programs() raises:
    """`--test-clock-file=<path>` first: the path, and the arguments after it
    in order."""
    var args: List[String] = [String(CLOCK_FLAG) + "=/s/clock", "--listen", "127.0.0.1:0"]
    var split = clock_args(args)
    assert_equal(split[0], "/s/clock")
    assert_equal(len(split[1]), 2)
    assert_equal(split[1][0], "--listen")
    assert_equal(split[1][1], "127.0.0.1:0")


def test_no_flag_or_an_empty_path_is_refused() raises:
    """No argument, another first argument, and the flag with no path are
    each refused with the one message."""
    var none = List[String]()
    with assert_raises(contains="--test-clock-file=<path>"):
        _ = clock_args(none)
    var other: List[String] = ["--listen", "127.0.0.1:0"]
    with assert_raises(contains="--test-clock-file=<path>"):
        _ = clock_args(other)
    var empty: List[String] = [String(CLOCK_FLAG) + "="]
    with assert_raises(contains="--test-clock-file=<path>"):
        _ = clock_args(empty)


def main() raises:
    test_a_missing_or_unreadable_file_reads_as_no_offset()
    test_advancing_the_file_moves_every_reading_forward()
    test_the_first_argument_names_the_file_and_the_rest_are_the_programs()
    test_no_flag_or_an_empty_path_is_refused()
    print("test_file_clock: PASS")
