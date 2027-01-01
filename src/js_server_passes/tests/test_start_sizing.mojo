# =============================================================================
# test_start_sizing.mojo: what a start says of where its booking came from
# (`sizing_of`): the job's size class and which history gave its CPU and its
# memory.
#
# The port of the tests of crates/js-lease-server/src/job_start_tests.rs
# `a_job_that_names_both_has_both_named`,
# `a_job_that_names_its_cpu_has_its_memory_from_the_history`,
# `a_job_that_names_its_memory_has_its_cpu_from_the_history`,
# `a_job_that_names_neither_on_an_allocation_without_history_is_unknown`,
# `a_whole_host_job_sends_no_sizing` and `the_sizing_names_the_jobs_size_class`.
#
# Differences from the Rust tests: the cases of a loop are built in the body of
# a loop over indices.
# Catches: a named dimension credited to a history; a mapping that swaps two
# histories or credits the memory the job did not name to the job; the two
# dimensions read from each other's field; a guess in place of the unknown; a
# sizing sent for a booking no history sized; a class that is not the key the
# history is learned under.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Booked, Needs, SizedFrom
from js_placer import class_name
from js_types import Labels, TextMap
from js_wire import BookedFrom

from js_server_passes.start import sizing_of
from js_server_passes.testing_start import allow_list, build, sized_records


def _sources(cpu: UInt64, memory: UInt64, from_: Optional[SizedFrom], want_cpu: BookedFrom, want_memory: BookedFrom) raises:
    """Asserts the sources of the sizing of a job that asks `cpu` and `memory`
    for an allocation sized `from_`."""
    var made = sized_records(cpu, memory, from_)
    var sizing = sizing_of(made[0], made[1]).value().copy()
    assert_true(sizing.cpu == want_cpu)
    assert_true(sizing.memory == want_memory)


def test_a_job_that_names_both_has_both_named() raises:
    _sources(
        2000, UInt64(1) << 30, Optional[SizedFrom](SizedFrom.Cold), BookedFrom.Named, BookedFrom.Named
    )


def test_a_job_that_names_its_cpu_has_its_memory_from_the_history() raises:
    _sources(2000, 0, Optional[SizedFrom](SizedFrom.Class), BookedFrom.Named, BookedFrom.Class)
    _sources(2000, 0, Optional[SizedFrom](SizedFrom.Fallback), BookedFrom.Named, BookedFrom.Fallback)
    _sources(2000, 0, Optional[SizedFrom](SizedFrom.Cold), BookedFrom.Named, BookedFrom.Cold)
    _sources(2000, 0, Optional[SizedFrom](SizedFrom.OverCap), BookedFrom.Named, BookedFrom.OverCap)


def test_a_job_that_names_its_memory_has_its_cpu_from_the_history() raises:
    _sources(0, UInt64(1) << 30, Optional[SizedFrom](SizedFrom.Class), BookedFrom.Class, BookedFrom.Named)


def test_a_job_that_names_neither_on_an_allocation_without_history_is_unknown() raises:
    _sources(0, 0, None, BookedFrom.Unknown, BookedFrom.Unknown)


def test_a_whole_host_job_sends_no_sizing() raises:
    var made = sized_records(0, 0, Optional[SizedFrom](SizedFrom.Cold))
    var job = made[0].copy()
    job.spec.needs = Needs.whole_host()
    assert_false(Bool(sizing_of(job, made[1])))
    var other = sized_records(0, 0, None)
    var allocation = other[1].copy()
    allocation.booked = Booked.whole_host()
    assert_false(Bool(sizing_of(other[0], allocation)))


def test_the_sizing_names_the_jobs_size_class() raises:
    var made = sized_records(0, 0, Optional[SizedFrom](SizedFrom.Class))
    var job = made[0].copy()
    var labels = TextMap()
    _ = labels.insert("size-class", "compile")
    job.spec.labels = Labels.from_caller(labels)
    var sizing = sizing_of(job, made[1]).value().copy()
    assert_equal(sizing.class_.value(), "compile")
    var start = build(job, made[1], allow_list())
    assert_true(start.sizing.value() == sizing)

    job.spec.labels = Labels()
    var unlabelled = sizing_of(job, made[1]).value().copy()
    assert_equal(unlabelled.class_.value(), class_name(job))
    assert_true(unlabelled.class_.value().startswith("run-"))


def main() raises:
    test_a_job_that_names_both_has_both_named()
    test_a_job_that_names_its_cpu_has_its_memory_from_the_history()
    test_a_job_that_names_its_memory_has_its_cpu_from_the_history()
    test_a_job_that_names_neither_on_an_allocation_without_history_is_unknown()
    test_a_whole_host_job_sends_no_sizing()
    test_the_sizing_names_the_jobs_size_class()
    print("test_start_sizing: PASS")
