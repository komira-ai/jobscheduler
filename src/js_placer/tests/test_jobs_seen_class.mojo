# =============================================================================
# test_jobs_seen_class.mojo: a pass tells its metrics the class of each job it placed, through the wrapper every pass reports through, on job tables over the in-memory fake.
#
# Covers js_placer/placer_passes.mojo (`place_jobs_with`) and seen.mojo (`Watched`); the port of crates/js-sched-placer/src/jobs_seen_class_tests.rs. `the_pass_wrapper_passes_each_placement_on_as_it_was_told` is in test_seen.mojo.
#
# Differences from Rust:
#
#   - The metrics are `testing_seen.Sink`, which keeps the class of each job told with one and how many were told without.
#   - The placer's clock and the job store's clock are two `ManualClock`s moved to 2000 ms by hand.
# =============================================================================

from std.testing import assert_equal, assert_true

from clock import ManualClock
from js_jobs import ClientName, JobClass, JobRecord, Needs, NewJob
from js_placer import OpenHost
from js_placer.engine import Settings
from js_placer.pass_sinks import JobHosts
from js_placer.placer import SchedPlacer
from js_placer.placer_passes import place_jobs_with
from js_placer.testing import Tables, host, spec_of
from js_placer.testing_engine import candidate
from js_placer.testing_seen import Sink
from js_sched.ordered import OrderedMap
from js_types import HostId, JobId, Resources
from js_types.sched.usage import NodeLoad
from js_whole import WholeNodeConfig


def _submit(tables: Tables, name: String, class_: JobClass) raises:
    """Records the job `name` of `class_`, booking one core, in `tables`."""
    var resources = Resources.new(1000, UInt64(1) << 30, 0, Optional[String]())
    var new = NewJob(
        id=Optional[JobId](JobId.parse(name)),
        spec=spec_of(Needs.shape(resources^), 600),
        priority=0,
        client=Optional[ClientName](),
    )
    _ = tables.jobs.insert_queued_classed(new, class_, Optional[JobRecord]())


# Behaviour: a pass that places a job of each class tells its metrics each job's class, and
# tells none of them without one. Catches a pass, or the wrapper it reports through, that
# drops the class (each job then counted as of no class), and one that tells another job's.
def test_a_pass_tells_its_metrics_the_class_of_each_job_it_placed() raises:
    var clock = ManualClock()
    var placer = SchedPlacer[ManualClock](Settings(), clock.copy())
    placer.host_up(host("a"), candidate("a", List[UInt64]()).shape)
    var tables = Tables()
    tables.set_ms(1_000)
    _submit(tables, "one-plain", JobClass.Default)
    _submit(tables, "two-check", JobClass.PrCheck)
    _submit(tables, "three-release", JobClass.Release)
    clock.advance_ns(UInt64(2_000) * 1_000_000)
    tables.set_ms(2_000)
    placer.heard(host("a"), Optional[NodeLoad]())
    var offered = OrderedMap[HostId, OpenHost]()
    offered.insert(host("a"), OpenHost())
    var hello = List[HostId]()
    hello.append(host("a"))
    var hosts = JobHosts(offered^, hello^, List[HostId](), Optional[WholeNodeConfig]())
    var told = Sink()
    var placed = place_jobs_with(placer, tables.jobs, hosts, told.copy(), told.copy())
    assert_equal(len(placed), 3, "the three jobs were not placed")
    var classes = told.classes()
    assert_equal(len(classes), 3)
    var default_seen = False
    var check_seen = False
    var release_seen = False
    for class_ in classes:
        if class_ == JobClass.Default:
            default_seen = True
        elif class_ == JobClass.PrCheck:
            check_seen = True
        elif class_ == JobClass.Release:
            release_seen = True
    assert_true(default_seen and check_seen and release_seen)
    assert_equal(told.plain(), 0)


def main() raises:
    test_a_pass_tells_its_metrics_the_class_of_each_job_it_placed()
    print("test_jobs_seen_class: PASS")
