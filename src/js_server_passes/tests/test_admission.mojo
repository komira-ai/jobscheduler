# =============================================================================
# test_admission.mojo: admission over the `node/` rows of the job store: a host
# only a row knows is capable, as a host the registry holds is, and a refusal is
# never taken on less than the rows. The views of the hosts and of the launching
# providers admission decides over.
#
# The port of crates/js-lease-server/src/admit_rows_tests.rs:
# a_host_known_by_its_row_is_viewed_by_its_hearing_and_its_mark,
# a_job_is_admitted_over_the_hosts_the_rows_hold and
# a_job_is_admitted_unjudged_when_the_rows_cannot_be_read. The tests
# a_registered_host_is_viewed_by_its_session_its_cordon_and_its_mark,
# a_job_on_the_host_itself_is_offered_only_the_hosts_that_report_host_jobs,
# a_provider_is_viewed_with_its_share_its_limits_and_its_catalog_as_the_cache_holds_it,
# the_catalogs_are_fetched_when_due_and_read_without_a_call,
# the_first_failure_of_an_outage_is_warned_once_and_the_fetch_is_tried_again and
# a_launching_provider_admits_a_job_no_host_could_serve are not in Rust (they
# read the parts of `admit.rs` and `catalogs.rs` its tests reach through other
# rigs).
#
# Differences from the Rust tests: the rig is a registry over the job tables
# (`testing_rows`) and the second server of `peer_of` is a second job store over
# the first one's store; the log is a `LogSink` that keeps its lines; the clock
# is moved in nanoseconds; `can_ever_serve` is synchronous.
#
# Catches: a submit refused `no-capable-host` before the hosts said hello there;
# a row counted that the registry would not count; a drained host taken for a
# released one; a store failure that refuses jobs, and one that is not said; a
# job on the host itself offered a host that does not report `host-jobs`, or a
# provider; a provider offered a job its catalog cannot fit.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_elastic import Instant, Offer, ProviderCaps, ProviderError
from js_jobs import Isolation, ScaleMark
from js_jobs._log import LogSink
from js_jobs.ids import RandomIds
from js_registry import SequentialSessions
from js_registry.testing import TestPlacer
from js_sched.admission_ever import HostState, PoolLimits
from js_server_passes.admission import (
    JobAdmission,
    Launching,
    PoolAdmit,
    UNREAD_ROWS,
    provider_view,
    registered,
    row_host,
)
from js_server_passes.catalogs import Cached, Catalogs
from js_server_passes.node_rows import read
from js_server_passes.testing import Tables
from js_server_passes.testing_rows import (
    Admitting,
    Jobs,
    Launch,
    Pool,
    Row,
    StandIn,
    clocked_tables,
    host_id,
    join,
    offer_of,
    peer_of,
    pool_registry,
    row,
    write_row,
)
from js_state import StoreTime
from js_types import (
    JobNetwork,
    Requirements,
    Resources,
)
from js_wire import Phase


def _wanted() raises -> Requirements:
    """What a job of a core and a half and a GiB, on a container, needs."""
    return Requirements(
        resources=Resources.new(1500, UInt64(1) << 30, 0, Optional[String]()),
        disk_bytes=None,
        os=None,
        arch=None,
        isa_level=None,
        os_version=None,
        exec=None,
        accelerator=None,
        network=JobNetwork.None_,
        host_ports=List[UInt16](),
        layered_rootfs=False,
        vm_mounts=False,
        mount_providers=List[String](),
    )


def _admission(registry: Pool, jobs: ArcPointer[Jobs], log: LogSink = LogSink()) -> Admitting:
    """Admission over `registry` and `jobs`, and no launching provider."""
    return Admitting(Launch(), registry.copy(), jobs.copy(), log)


def _after_grace(rig: Tables, registry: Pool):
    """Moves the clock one millisecond past the registry's longest grace."""
    rig.clock.advance_ns(registry.longest_grace() + 1_000_000)


def test_a_host_known_by_its_row_is_viewed_by_its_hearing_and_its_mark() raises:
    var rig = clocked_tables()
    var registry = pool_registry(rig.clock)
    for name in ["host-a", "host-b", "host-c"]:
        join(registry, rig.jobs, String(name))
    assert_true(rig.jobs.mark_host(host_id("host-a"), ScaleMark.Draining, None))
    assert_true(rig.jobs.mark_host(host_id("host-b"), ScaleMark.Releasing, None))
    var seen = read(registry, rig.jobs)
    var views = List[Tuple[String, HostState, Bool]]()
    for one in seen:
        var view = row_host(one)
        views.append((String(view.id.as_str()), view.state, view.draining))
    assert_equal(len(views), 3)
    assert_equal(views[0][0], "host-a")
    assert_true(views[0][1] == HostState.Serving)
    assert_false(views[0][2])
    assert_equal(views[1][0], "host-b")
    assert_true(views[1][1] == HostState.Serving)
    assert_true(views[1][2])
    assert_equal(views[2][0], "host-c")
    assert_true(views[2][1] == HostState.Serving)
    assert_false(views[2][2])
    var first = row_host(seen[0])
    assert_equal(first.total.cpu_millis(), 8000)
    assert_equal(first.facts.get("arch").value(), "x86_64")
    _after_grace(rig, registry)
    for one in read(registry, rig.jobs):
        assert_true(row_host(one).state == HostState.Lost)


def test_a_job_is_admitted_over_the_hosts_the_rows_hold() raises:
    var first = clocked_tables()
    var held = pool_registry(first.clock)
    var second = peer_of(first)
    var empty = pool_registry(first.clock)
    var at = _admission(empty, second)
    var want = _wanted()
    assert_false(at.can_ever_serve(want.copy(), Isolation.Contained))

    write_row(second[], row("host-u", "elsewhere", Optional[Bool]()), Phase.Serving)
    assert_false(at.can_ever_serve(want.copy(), Isolation.Contained))

    write_row(second[], row("host-r", "burst", Optional[Bool](True)), Phase.Serving)
    assert_true(second[].mark_host(host_id("host-r"), ScaleMark.Releasing, None))
    assert_false(at.can_ever_serve(want.copy(), Isolation.Contained))

    write_row(second[], row("host-d", "burst", Optional[Bool](False)), Phase.Serving)
    assert_true(second[].mark_host(host_id("host-d"), ScaleMark.Draining, None))
    assert_true(at.can_ever_serve(want.copy(), Isolation.Contained))
    assert_false(at.can_ever_serve(want.copy(), Isolation.Host))

    write_row(second[], row("host-h", "burst", Optional[Bool](True)), Phase.Serving)
    assert_true(at.can_ever_serve(want.copy(), Isolation.Host))

    _after_grace(first, empty)
    assert_true(at.can_ever_serve(want.copy(), Isolation.Contained))
    assert_true(at.can_ever_serve(want.copy(), Isolation.Host))

    join(held, first.jobs, "host-a")
    var in_registry = _admission(held, peer_of(first))
    assert_true(in_registry.can_ever_serve(_wanted(), Isolation.Contained))


def test_a_job_is_admitted_unjudged_when_the_rows_cannot_be_read() raises:
    var log = LogSink.capturing()
    var rig = clocked_tables()
    var registry = pool_registry(rig.clock)
    var at = _admission(registry, peer_of(rig), log)
    rig.store[].fail_clock(True)
    assert_true(at.can_ever_serve(_wanted(), Isolation.Contained))
    var text = log.lines()
    assert_equal(len(text), 1)
    assert_true(text[0].startswith("WARN " + String(UNREAD_ROWS)), text[0])
    assert_true(String(UNREAD_ROWS) == "the hosts' rows could not be read: the job is admitted unjudged")
    rig.store[].fail_clock(False)
    assert_false(at.can_ever_serve(_wanted(), Isolation.Contained))
    assert_equal(len(log.lines()), 1)


def test_a_registered_host_is_viewed_by_its_session_its_cordon_and_its_mark() raises:
    var rig = clocked_tables()
    var registry = pool_registry(rig.clock)
    for name in ["host-a", "host-b", "host-c"]:
        join(registry, rig.jobs, String(name))
    registry.drain(host_id("host-a"))
    registry.drain(host_id("host-b"))
    registry.release_host(host_id("host-b"))
    var views = List[Tuple[String, HostState, Bool]]()
    for one in registry.hosts():
        var view = registered(one)
        views.append((String(view.id.as_str()), view.state, view.draining))
    assert_equal(len(views), 3)
    assert_true(views[0][1] == HostState.Serving)
    assert_false(views[0][2])
    assert_true(views[1][2])
    assert_true(views[2][1] == HostState.Serving)
    assert_false(views[2][2])
    var one = registered(registry.hosts()[2])
    assert_equal(one.total.cpu_millis(), 8000)
    assert_equal(one.facts.get("arch").value(), "x86_64")
    _after_grace(rig, registry)
    for lost in registry.hosts():
        assert_true(registered(lost).state == HostState.Lost)


def test_a_job_on_the_host_itself_is_offered_only_the_hosts_that_report_host_jobs() raises:
    var rig = clocked_tables()
    var registry = pool_registry(rig.clock)
    var jobs = peer_of(rig)
    join(registry, rig.jobs, "host-a")
    var at = _admission(registry, jobs)
    assert_true(at.can_ever_serve(_wanted(), Isolation.Contained))
    assert_false(at.can_ever_serve(_wanted(), Isolation.Host))
    join(registry, rig.jobs, "host-b", host_jobs=True)
    assert_true(at.can_ever_serve(_wanted(), Isolation.Host))


def _cloud(offers: List[Offer]) -> StandIn:
    """A launching provider named `cloud` whose catalog answers `offers`."""
    return StandIn("cloud", True, ProviderCaps(), offers.copy(), Optional[ProviderError]())


def _one_offer(cpu_millis: UInt64, price: Optional[UInt64]) raises -> List[Offer]:
    var offers = List[Offer]()
    offers.append(offer_of("small", cpu_millis, UInt64(4) << 30, price))
    return offers^


def test_a_provider_is_viewed_with_its_share_its_limits_and_its_catalog_as_the_cache_holds_it() raises:
    var provider = _cloud(_one_offer(2000, Optional[UInt64](50)))
    var catalogs = Catalogs[StandIn]().with_provider(provider.copy(), 60_000)
    var one = Launching[StandIn](provider.copy(), 3, PoolLimits(max_price_cents_per_hour=Optional[UInt64](40)))
    var now = Instant.from_millis(1000)
    var before = provider_view(one, catalogs, now)
    assert_false(before.kind_is_static)
    assert_true(before.enabled)
    assert_equal(before.share, 3)
    assert_false(before.catalog.is_read)
    assert_equal(provider.asked(), 0)
    assert_true(before.may_offer(_wanted()))
    catalogs.refresh_due(now)
    var after = provider_view(one, catalogs, now)
    assert_true(after.catalog.is_read)
    assert_equal(len(after.catalog.offers), 1)
    assert_equal(provider.asked(), 1)
    assert_false(after.may_offer(_wanted()))
    var unlimited = Launching[StandIn](provider.copy(), 3, PoolLimits())
    assert_true(provider_view(unlimited, catalogs, now).may_offer(_wanted()))
    var static = StandIn("static", False, ProviderCaps(), List[Offer](), Optional[ProviderError]())
    var plain = provider_view(Launching[StandIn](static.copy(), 1, PoolLimits()), catalogs, now)
    assert_true(plain.kind_is_static)
    assert_true(plain.catalog.is_read)
    assert_equal(len(plain.catalog.offers), 0)
    assert_equal(static.asked(), 0)


def test_the_catalogs_are_fetched_when_due_and_read_without_a_call() raises:
    var provider = _cloud(_one_offer(2000, Optional[UInt64]()))
    var catalogs = Catalogs[StandIn]().with_provider(provider.copy(), 60_000)
    var id = provider.id()
    assert_false(catalogs.view(id, Instant.from_millis(0)).is_read)
    assert_equal(catalogs.fetches(id), 0)
    catalogs.refresh_due(Instant.from_millis(0))
    catalogs.refresh_due(Instant.from_millis(1000))
    assert_equal(provider.asked(), 1)
    assert_equal(catalogs.fetches(id), 1)
    assert_true(catalogs.view(id, Instant.from_millis(1000)).is_read)
    catalogs.refresh_due(Instant.from_millis(60_000))
    assert_equal(provider.asked(), 2)
    assert_equal(catalogs.fetches(id), 2)
    var other = StandIn("other", True, ProviderCaps(), List[Offer](), Optional[ProviderError]())
    assert_false(catalogs.view(other.id(), Instant.from_millis(0)).is_read)
    assert_equal(catalogs.fetches(other.id()), 0)
    var replaced = catalogs.copy().with_provider(
        StandIn("cloud", True, ProviderCaps(), List[Offer](), Optional[ProviderError]()), 1000
    )
    assert_false(replaced.view(id, Instant.from_millis(0)).is_read)


def test_the_first_failure_of_an_outage_is_warned_once_and_the_fetch_is_tried_again() raises:
    var log = LogSink.capturing()
    var broken = StandIn("cloud", True, ProviderCaps(), List[Offer](), Optional[ProviderError](ProviderError("no route")))
    var catalogs = Catalogs[StandIn](log).with_provider(broken.copy(), 60_000)
    catalogs.refresh_due(Instant.from_millis(0))
    catalogs.refresh_due(Instant.from_millis(1))
    assert_equal(broken.asked(), 2)
    assert_equal(catalogs.fetches(broken.id()), 0)
    assert_false(catalogs.view(broken.id(), Instant.from_millis(1)).is_read)
    var lines = log.lines()
    assert_equal(len(lines), 1)
    assert_equal(
        lines[0],
        "WARN cannot read the provider's catalog; the last one read stays in use and the read is tried again at each"
        " tick provider=cloud error=no route",
    )


def test_a_launching_provider_admits_a_job_no_host_could_serve() raises:
    var rig = clocked_tables()
    var registry = pool_registry(rig.clock)
    var jobs = peer_of(rig)
    var unread = _cloud(_one_offer(1000, Optional[UInt64]()))
    var cached = Cached[StandIn, ManualClock](Catalogs[StandIn]().with_provider(unread.copy(), 60_000), rig.clock.copy())
    var launching = List[Launching[StandIn]]()
    launching.append(Launching[StandIn](unread.copy(), 2, PoolLimits()))
    var admit = Admitting(
        PoolAdmit[StandIn, ManualClock](launching^, cached.copy()), registry.copy(), jobs.copy(), LogSink()
    )
    assert_true(admit.can_ever_serve(_wanted(), Isolation.Contained))
    assert_false(admit.can_ever_serve(_wanted(), Isolation.Host))
    assert_equal(unread.asked(), 0)
    cached.refresh()
    assert_equal(unread.asked(), 1)
    assert_false(admit.can_ever_serve(_wanted(), Isolation.Contained))
    assert_equal(unread.asked(), 1)


def main() raises:
    test_a_host_known_by_its_row_is_viewed_by_its_hearing_and_its_mark()
    test_a_job_is_admitted_over_the_hosts_the_rows_hold()
    test_a_job_is_admitted_unjudged_when_the_rows_cannot_be_read()
    test_a_registered_host_is_viewed_by_its_session_its_cordon_and_its_mark()
    test_a_job_on_the_host_itself_is_offered_only_the_hosts_that_report_host_jobs()
    test_a_provider_is_viewed_with_its_share_its_limits_and_its_catalog_as_the_cache_holds_it()
    test_the_catalogs_are_fetched_when_due_and_read_without_a_call()
    test_the_first_failure_of_an_outage_is_warned_once_and_the_fetch_is_tried_again()
    test_a_launching_provider_admits_a_job_no_host_could_serve()
    print("test_admission: PASS")
