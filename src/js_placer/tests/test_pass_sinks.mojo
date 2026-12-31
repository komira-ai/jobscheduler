# =============================================================================
# test_pass_sinks.mojo: the sinks a pass tells: metrics, starts, the hosts it
# places on, and where it took the job tables from.
#
# Covers js_placer/pass_sinks.mojo, the data of crates/js-sched-placer/src/jobs_pass_metrics.rs,
# of `JobStarts`, `NoStarts` and `JobHosts` of jobs.rs and of `TablesFrom` of jobs_seen.rs.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from js_jobs import JobClass
from js_placer import OpenHost
from js_placer.oldest import OldestQueued
from js_placer.pass_sinks import (
    JobHosts,
    JobStarts,
    NoStarts,
    PassMetrics,
    TablesFrom,
    open_host_eq,
    open_hosts_eq,
)
from js_placer.testing import host
from js_sched.ordered import OrderedMap
from js_types import HostId, JobId
from js_whole import WholeNodeConfig


struct _Told(Movable):
    var plain: Int
    var classes: List[JobClass]
    var failed: Int

    def __init__(out self):
        self.plain = 0
        self.classes = List[JobClass]()
        self.failed = 0


# A metrics sink that tells only what a pass must tell: the two required methods, over a shared
# cell; every other method keeps its default.
struct _Bare(PassMetrics, Copyable, Movable):
    var told: ArcPointer[_Told]

    def __init__(out self):
        self.told = ArcPointer[_Told](_Told())

    def job_placed(self, waited_ns: UInt64):
        self.told[].plain += 1

    def store_write_failed(self):
        self.told[].failed += 1


# A metrics sink that also takes the class of each placement.
struct _Classed(PassMetrics, Copyable, Movable):
    var told: ArcPointer[_Told]

    def __init__(out self):
        self.told = ArcPointer[_Told](_Told())

    def job_placed(self, waited_ns: UInt64):
        self.told[].plain += 1

    def job_placed_as(self, waited_ns: UInt64, class_: JobClass):
        self.told[].classes.append(class_)

    def store_write_failed(self):
        self.told[].failed += 1


def _tell[M: PassMetrics](metrics: M, host: HostId) raises:
    metrics.job_placed_as(5, JobClass.PrCheck)
    metrics.job_placed(6)
    metrics.store_write_failed()
    metrics.jobs_examined(3)
    metrics.job_tables(TablesFrom.Kept)
    metrics.refused(host, "cpu")
    metrics.queue_status_written()
    metrics.oldest_queued(OldestQueued(1, True))


# Behaviour: a sink that takes only the two required methods gets the class-less placement for a
# placement with a class, and every optional method is a no-op. Catches a default that drops the
# placement, and one that does not call the plain one.
def test_a_bare_sink_takes_a_classed_placement_as_a_plain_one() raises:
    var sink = _Bare()
    _tell(sink, host("a"))
    assert_equal(sink.told[].plain, 2)
    assert_equal(sink.told[].failed, 1)


# Behaviour: a sink that takes the class gets each classed placement with its class and each plain
# one without. Catches a class dropped or turned into a plain placement.
def test_a_classed_sink_gets_the_class_of_each_placement() raises:
    var sink = _Classed()
    _tell(sink, host("a"))
    assert_equal(sink.told[].plain, 1)
    assert_equal(len(sink.told[].classes), 1)
    assert_true(sink.told[].classes[0] == JobClass.PrCheck)


# Behaviour: the sink that hands nothing on takes a placement and a taint and does nothing.
def test_no_starts_hands_nothing_on() raises:
    var starts = NoStarts()
    starts.placed(JobId.parse("j"), host("a"))
    starts.tainted(host("a"), JobId.parse("j"))


def _generic[T: JobStarts](starts: T) raises:
    starts.placed(JobId.parse("j"), host("a"))
    starts.tainted(host("a"), JobId.parse("j"))


# Behaviour: a pass takes any `JobStarts` as a generic parameter.
def test_a_pass_takes_the_starts_as_a_parameter() raises:
    _generic(NoStarts())


# Behaviour: the four places a pass took the tables from are different, and each writes its name.
# Catches two places that compare equal.
def test_the_places_the_tables_come_from_are_told_apart() raises:
    assert_true(TablesFrom.Store == TablesFrom.Store)
    assert_true(TablesFrom.Store != TablesFrom.Changed)
    assert_true(TablesFrom.Kept != TablesFrom.Submitted)
    assert_true(TablesFrom.Changed != TablesFrom.Kept)
    assert_equal(String(TablesFrom.Store), "Store")
    assert_equal(String(TablesFrom.Changed), "Changed")
    assert_equal(String(TablesFrom.Kept), "Kept")
    assert_equal(String(TablesFrom.Submitted), "Submitted")


# Behaviour: two offers are the same only when every field is: the ceiling, the flags, the rank, the
# capacity, the disk quota, the start limit, the providers down and the open files. Catches a field
# left out of the comparison.
def test_two_offers_are_the_same_only_when_every_field_is() raises:
    var a = OpenHost()
    var b = OpenHost()
    assert_true(open_host_eq(a, b))
    b.host_jobs = True
    assert_false(open_host_eq(a, b))
    b = OpenHost()
    b.load_admission = True
    assert_false(open_host_eq(a, b))
    b = OpenHost()
    b.start_fence = True
    assert_false(open_host_eq(a, b))
    b = OpenHost()
    b.providers_down.append("cache")
    assert_false(open_host_eq(a, b))
    b = OpenHost()
    b.quota_disk_bytes = Optional[UInt64](5)
    assert_false(open_host_eq(a, b))
    b = OpenHost()
    b.start_limit = Optional[UInt32](2)
    assert_false(open_host_eq(a, b))
    var one = OrderedMap[HostId, OpenHost]()
    var two = OrderedMap[HostId, OpenHost]()
    assert_true(open_hosts_eq(one, two))
    one.insert(host("a"), OpenHost())
    assert_false(open_hosts_eq(one, two))
    two.insert(host("b"), OpenHost())
    assert_false(open_hosts_eq(one, two))
    var three = OrderedMap[HostId, OpenHost]()
    three.insert(host("a"), OpenHost())
    assert_true(open_hosts_eq(one, three))
    three.value_mut(0).host_jobs = True
    assert_false(open_hosts_eq(one, three))


# Behaviour: the hosts of a pass carry what they were made with.
def test_the_hosts_of_a_pass_carry_what_they_were_made_with() raises:
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("a"), OpenHost())
    var hello = List[HostId]()
    hello.append(host("a"))
    var hosts = JobHosts(open^, hello^, List[HostId](), Optional[WholeNodeConfig]())
    assert_equal(len(hosts.open), 1)
    assert_equal(len(hosts.hello), 1)
    assert_equal(len(hosts.tainted), 0)
    assert_false(Bool(hosts.whole))


def main() raises:
    test_a_bare_sink_takes_a_classed_placement_as_a_plain_one()
    test_a_classed_sink_gets_the_class_of_each_placement()
    test_no_starts_hands_nothing_on()
    test_a_pass_takes_the_starts_as_a_parameter()
    test_the_places_the_tables_come_from_are_told_apart()
    test_two_offers_are_the_same_only_when_every_field_is()
    test_the_hosts_of_a_pass_carry_what_they_were_made_with()
    print("test_pass_sinks: PASS")
