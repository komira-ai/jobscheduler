# =============================================================================
# test_curve_kind.mojo: a job whose class has no CPU curve, under
# `--placement-kind-curves shadow`, books flat, however shaped its kind is.
# The rig is that of the curve room's tests.
#
# The port of crates/js-sched-placer/src/curve_kind_tests.rs: the test
# only_a_job_that_leaves_its_cpu_at_0_books_the_curve_of_its_own_class.
#
# Differences from the Rust test: the placements of a walk are compared as the
# text `job@host`.
#
# Catches a curve applied to a named CPU and a curve read from a fallback class
# under `shadow` (`on`, the default, books the kind's curve).
# =============================================================================

from js_placer.curves import CurveSettings
from js_placer.sizes_class import Curves
from js_placer.sizes_kind import KindCurves
from js_placer.testing import Tables
from js_placer.testing_curve_room import MIB, NOW_MS, assert_texts, bursts, job_of, jobs_of, mode, names_of, walk
from js_placer.testing_curves import queued_falling_back


# Asserts that a job that names its CPU books it flat (no curve, even of a class that passes its checks), and that, under
# `--placement-kind-curves shadow`, a job whose own class is cold books flat though the class it falls back to is shaped.
def test_only_a_job_that_leaves_its_cpu_at_0_books_the_curve_of_its_own_class() raises:
    var tables = Tables()
    var shadow = CurveSettings()
    shadow.kinds = KindCurves.Shadow
    var engine = bursts(tables, mode(Curves.On), shadow^, names_of("a"))
    var named = job_of(tables, "named", 1_000, MIB)
    var walked = walk(engine, jobs_of(named), names_of("a"), NOW_MS)
    assert_texts(walked.placed_text(), names_of("named@a"), "a named CPU books flat")

    var falling = queued_falling_back(tables, "falls-back", "cold", "early")
    walked = walk(engine, jobs_of(falling), names_of("a"), NOW_MS)
    assert_texts(walked.placed_text(), names_of("falls-back@a"), "its own class is cold: flat")


def main() raises:
    test_only_a_job_that_leaves_its_cpu_at_0_books_the_curve_of_its_own_class()
    print("test_curve_kind: PASS")
