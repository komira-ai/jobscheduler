# =============================================================================
# test_program.mojo: the real-process pieces of `js-watch` that a test can run:
# the real sleeper and the program's arguments. `main_program` exits the
# process, so it is the one function the binary build holds.
# =============================================================================

from std.sys import argv
from std.testing import assert_equal

from js_watch import Sleeper, ThreadSleeper
from js_watch.program import (
    MillisecondSleep,
    ThreadMillis,
    program_args,
    program_args_from,
    sleep_through,
    wait_millis,
)


struct _Recorder(Copyable, MillisecondSleep, Movable):
    var asked: List[Int]

    def __init__(out self):
        self.asked = List[Int]()

    def sleep_ms(mut self, ms: Int):
        self.asked.append(ms)


def _wait[S: Sleeper](mut sleeper: S, ns: UInt64):
    sleeper.sleep(ns)


def test_the_sleeper_asks_its_backend_for_each_wait_in_milliseconds() raises:
    # ThreadSleeper.sleep itself, through a recording backend: each wait is
    # asked once, rounded up to the millisecond, in order.
    var sleeper = ThreadSleeper[_Recorder](_Recorder())
    _wait(sleeper, 1)
    _wait(sleeper, 1_500_000)
    _wait(sleeper, 0)
    _wait(sleeper, 2_000_000)
    assert_equal(len(sleeper.backend.asked), 4)
    assert_equal(sleeper.backend.asked[0], 1)
    assert_equal(sleeper.backend.asked[1], 2)
    assert_equal(sleeper.backend.asked[2], 0)
    assert_equal(sleeper.backend.asked[3], 2)


def test_the_program_sleeper_waits_through_the_thread_backend() raises:
    # The program's sleeper over the real backend: a 0 ns and a 1 ns wait
    # return (no time is measured); what is asked is held by the test above.
    var sleeper = ThreadSleeper(ThreadMillis())
    _wait(sleeper, 0)
    _wait(sleeper, 1)
    var real = ThreadMillis()
    real.sleep_ms(0)


def test_a_wait_is_asked_in_milliseconds_rounded_up() raises:
    var rec = _Recorder()
    sleep_through(rec, 1)
    sleep_through(rec, 1_500_000)
    sleep_through(rec, 0)
    assert_equal(len(rec.asked), 3)
    assert_equal(rec.asked[0], 1)
    assert_equal(rec.asked[1], 2)
    assert_equal(rec.asked[2], 0)
    assert_equal(wait_millis(1_000_000), 1)
    assert_equal(wait_millis(1_000_001), 2)


def test_the_program_arguments_leave_out_the_program_name() raises:
    var all = List[String]()
    all.append("js-watch")
    all.append("run")
    all.append("--config")
    all.append("x.toml")
    var rest = program_args_from(all)
    assert_equal(len(rest), 3)
    assert_equal(rest[0], "run")
    assert_equal(rest[1], "--config")
    assert_equal(rest[2], "x.toml")


def test_a_lone_program_name_leaves_no_arguments() raises:
    var only = List[String]()
    only.append("js-watch")
    assert_equal(len(program_args_from(only)), 0)
    assert_equal(len(program_args_from(List[String]())), 0)


def test_the_running_programs_arguments_are_its_argv_after_the_name() raises:
    var real = argv()
    var rest = program_args()
    assert_equal(len(rest), len(real) - 1)
    for i in range(len(rest)):
        assert_equal(rest[i], String(real[i + 1]))


def main() raises:
    test_the_sleeper_asks_its_backend_for_each_wait_in_milliseconds()
    test_the_program_sleeper_waits_through_the_thread_backend()
    test_a_wait_is_asked_in_milliseconds_rounded_up()
    test_the_program_arguments_leave_out_the_program_name()
    test_a_lone_program_name_leaves_no_arguments()
    test_the_running_programs_arguments_are_its_argv_after_the_name()
    print("test_program: PASS")
