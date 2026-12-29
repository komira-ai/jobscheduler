# Ported from the inline test of crates/js-registry/src/placer.rs.

from std.testing import assert_false, assert_true

from js_registry import NullPlacer, OrderedMap, Placer
from js_registry.testing import TestPlacer, host
from js_types import Resources, Shape, TextMap


# (ported)
def test_a_placer_that_takes_the_defaults_holds_nothing() raises:
    var id = host("a")
    var shape = Shape.new(Resources.new(1000, UInt64(1) << 30, 0, Optional[String]()), TextMap())
    var placer = NullPlacer()
    placer.host_up(id, shape)
    placer.host_reshaped(id, shape)
    placer.heard(id, None)
    var jobs = OrderedMap[String, UInt64]()
    jobs.insert("job-1", UInt64(1) << 30)
    placer.jobs_memory(id, jobs)
    placer.host_gone(id)
    assert_false(placer.holds_work_on(id))


def test_a_test_placer_holds_what_it_is_told_to_and_records_calls() raises:
    var placer = TestPlacer()
    var copy = placer.copy()
    var id = host("a")
    copy.hold(id)
    copy.hold(id)
    assert_true(placer.holds_work_on(id))
    placer.release(id)
    assert_false(copy.holds_work_on(id))
    var shape = Shape.new(Resources.new(1000, UInt64(1) << 30, 0, Optional[String]()), TextMap())
    placer.host_up(id, shape)
    placer.host_reshaped(id, shape)
    placer.heard(id, None)
    placer.jobs_memory(id, OrderedMap[String, UInt64]())
    placer.host_gone(id)
    assert_true(len(copy.ups()) == 1 and len(copy.reshaped()) == 1 and len(copy.reshaped_shapes()) == 1)
    assert_true(len(copy.heard_hosts()) == 1 and len(copy.readings()) == 1 and len(copy.jobs_told()) == 1)
    assert_true(len(copy.gone_hosts()) == 1)


def main() raises:
    test_a_placer_that_takes_the_defaults_holds_nothing()
    test_a_test_placer_holds_what_it_is_told_to_and_records_calls()
    print("test_placer: PASS")
