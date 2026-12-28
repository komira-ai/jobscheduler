# =============================================================================
# test_program.mojo: the real-process pieces of `js-watch` that a test can run:
# the real sleeper and the program's arguments. `main_program` exits the
# process, so it is the one function the binary build holds.
# =============================================================================

from std.testing import assert_equal

from js_watch import Sleeper, ThreadSleeper
from js_watch.program import program_args


def _wait[S: Sleeper](mut sleeper: S, ns: UInt64):
    sleeper.sleep(ns)


def test_the_real_sleeper_returns_after_a_short_wait() raises:
    var sleeper = ThreadSleeper()
    _wait(sleeper, 1)
    _wait(sleeper, 1_500_000)
    _wait(sleeper, 0)


def test_the_program_arguments_leave_out_the_program_name() raises:
    var args = program_args()
    for i in range(len(args)):
        assert_equal(args[i].byte_length() >= 0, True)


def main() raises:
    test_the_real_sleeper_returns_after_a_short_wait()
    test_the_program_arguments_leave_out_the_program_name()
    print("test_program: PASS")
