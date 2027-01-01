# =============================================================================
# test_sizes_held_history.mojo: what the history of a sizes shows while a teaching of the ended jobs is begun and not taught (`held_history` of testing_stored.mojo). The job tables on the in-memory fake, every clock the test's.
#
# Covers js_placer/testing_stored.mojo (`held_history`, `booked_as`) and js_placer/sizes_observe_on.mojo (`freed_run`): a run freed while a teaching is begun is held with what it booked, and the teaching taught leaves nothing held. Not a port of a Rust test: the Rust tests read the same fields of the history by its `Debug` text.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_placer import BRIDGE_PAGES, JobSizes, begin_teaching, teach
from js_placer.sizes_observe_on import freed_run
from js_placer.sizes_class import Curves
from js_placer.testing import Tables, at
from js_placer.testing_curves import queued_of, teach_both
from js_placer.testing_sizes import GIB, MODULE_COLD, booked, exited, runs
from js_placer.testing_stored import booked_as, held_history, sizes_in

comptime SECOND_NS: UInt64 = 1_000_000_000


# Behaviour: a history with no teaching begun shows nothing held; once a teaching is begun, a run freed
# is held with the job it ran as and what it booked, and the history shows it; once the teaching is
# taught, nothing is held again. Catches a run freed during a teaching that is taught at once or
# forgotten, which a start that taught the ended jobs would not do.
def test_a_run_freed_during_a_teaching_is_held_until_it_is_taught() raises:
    var tables = Tables()
    var sizes = JobSizes.with_cold(MODULE_COLD)
    assert_true(" held=None " in held_history(sizes))
    var teaching = begin_teaching(tables.jobs, sizes, at(0), BRIDGE_PAGES)
    var end = exited(0, 2 * GIB, 30 * SECOND_NS)
    var job = runs(tables, "held", 1, "build", booked(2000, 4 * GIB), end)[0].copy()
    freed_run(sizes, job^, booked(2000, 4 * GIB))
    var during = held_history(sizes)
    assert_true(" held=Some(runs=held-0,Booked(" in during, during)
    assert_false(" held=None " in during)
    _ = teach(sizes, teaching^, at(0))
    assert_true(" held=None " in held_history(sizes))


# Behaviour: what a history books for a job of a class it has no profile of, and of a class that has both
# curves, as `booked_as` reads it: a history that keeps no profiles, and one that keeps them but knows
# no such class, book the job with no curve and no stored class; a class taught 24 runs that each record
# both series books it by a CPU curve and a memory curve, and the history shows the class it holds.
# Catches a booking read of the wrong class, and a history that shows no class it keeps.
def test_a_job_is_booked_by_the_curves_of_its_class_and_by_none_when_it_has_none() raises:
    var tables = Tables()
    var probe = queued_of(tables, "probe", "unknown")
    assert_true(" None None None " in booked_as(sizes_in(Curves.Off), probe))
    var on = sizes_in(Curves.On)
    assert_true(" None None None " in booked_as(on, probe))
    var cpu = UInt16(4)
    var memory = UInt32(40_960)
    teach_both(on, tables, "big", 24, cpu, memory, 100)
    var job = queued_of(tables, "known", "big")
    var text = booked_as(on, job)
    assert_true(" Some(JobCurve(" in text, text)
    assert_true(" Some(MemoryCurve(" in text, text)
    assert_false(" None None None " in text, text)
    assert_true("=Some(" in held_history(on))


def main() raises:
    test_a_run_freed_during_a_teaching_is_held_until_it_is_taught()
    test_a_job_is_booked_by_the_curves_of_its_class_and_by_none_when_it_has_none()
    print("test_sizes_held_history: PASS")
