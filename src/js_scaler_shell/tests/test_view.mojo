# =============================================================================
# test_view.mojo: the registry's words turned into the scaler's.
#
# The port of the five unit tests of crates/js-lease-server/src/scaler/view.rs
# (the offer of a host: its disk, its `disk-gib` capability, its architecture
# and its ISA level), and the cases of `host_facts` and `open_to_jobs` that the
# Rust tests reach through a whole tick: a host is busy for a live allocation or
# a run to finish, a host that is not live and holds no allocation has given up
# its lease, and a host is open to jobs only when all six conditions hold.
#
# Catches: an offer that stays unbounded (a host counted for a request the
# scheduler refuses), an offer that ignores the `disk-gib` capability, an
# architecture spelling that never fits a request, an ISA level read from the
# host's own claim, a host counted busy or free by the wrong rule, and a host
# opened to jobs while it is tainted, marked, releasing or cordoned.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Demand, Dimension, Offer
from js_registry import HostView, LoadSeconds
from js_registry.testing import taint_of
from js_scaler_shell.view import host_facts, offer_of, open_to_jobs
from js_types import (
    ClassId,
    CordonHolder,
    ExecMode,
    HostId,
    HostMark,
    HostState,
    IsaLevel,
    LeaseId,
    MemoryHeadroom,
    Request,
    Requirements,
    RequestId,
    Resources,
    Shape,
    TextMap,
    Timestamp,
    X86Level,
)
from js_types.sched.usage import NodeLoad
from js_wire import Phase, Taint

comptime GIB: UInt64 = 1 << 30


def _shape(disk_bytes: UInt64, caps: List[Tuple[String, String]]) raises -> Shape:
    var resources = Resources.new(8000, UInt64(1) << 34, 0, Optional[String]())
    resources = resources^.with_disk_bytes(disk_bytes)
    var map = TextMap()
    for pair in caps:
        _ = map.insert(pair[0].copy(), pair[1].copy())
    return Shape.new(resources^, map^)


def _caps(*pairs: String) -> List[Tuple[String, String]]:
    var out = List[Tuple[String, String]]()
    var i = 0
    while i + 1 < len(pairs):
        out.append((pairs[i].copy(), pairs[i + 1].copy()))
        i += 2
    return out^


def _disk(claim: Shape, booked: Shape) -> UInt64:
    return offer_of(claim, booked, ExecMode.Container).disk_bytes


def _wants(disk_bytes: UInt64) raises -> Demand:
    var resources = Resources.new(1000, GIB, 0, Optional[String]())
    resources = resources^.with_disk_bytes(disk_bytes)
    var request = Request(
        class_=ClassId.new("whole-node"),
        resources=resources^,
        capabilities=TextMap(),
        max_wall_ns=60_000_000_000,
        labels=TextMap(),
        validation_run=Optional[String](),
        probe_host=Optional[HostId](),
    )
    return Requirements.from_request(request)


def _demand_of(caps: List[Tuple[String, String]]) raises -> Demand:
    var map = TextMap()
    for pair in caps:
        _ = map.insert(pair[0].copy(), pair[1].copy())
    var request = Request(
        class_=ClassId.new("whole-node"),
        resources=Resources.new(1000, GIB, 0, Optional[String]()),
        capabilities=map^,
        max_wall_ns=60_000_000_000,
        labels=TextMap(),
        validation_run=Optional[String](),
        probe_host=Optional[HostId](),
    )
    return Requirements.from_request(request)


def _fails(offer: Offer, demand: Demand) -> Optional[Dimension]:
    """The dimension `offer` fails for `demand`, none when it fits."""
    try:
        offer.fit(demand)
    except failed:
        return Optional[Dimension](failed)
    return Optional[Dimension]()


def test_a_hosts_offer_is_the_disk_the_pool_books() raises:
    """(ported) A host's offer carries the scratch disk the pool books for it,
    not the disk the hello's shape claims, and a host with none booked and none
    advertised offers zero."""
    var booked = _shape(100 * GIB, _caps())
    assert_equal(_disk(_shape(500 * GIB, _caps()), booked), 100 * GIB)
    assert_equal(_disk(_shape(0, _caps()), _shape(0, _caps())), 0)


def test_a_request_for_booked_disk_fits_only_a_host_that_books_it() raises:
    """(ported) A request that books scratch disk does not fit a host that books
    none, fits one that books enough, and does not fit one byte more than it
    books, through the `fit` rule the catalog's offers are judged by."""
    var none = offer_of(_shape(0, _caps()), _shape(0, _caps()), ExecMode.Container)
    var some = offer_of(
        _shape(0, _caps()), _shape(10 * GIB, _caps()), ExecMode.Container
    )
    assert_true(Bool(_fails(none, _wants(10 * GIB))))
    assert_false(Bool(_fails(some, _wants(10 * GIB))))
    assert_true(Bool(_fails(some, _wants(10 * GIB + 1))))


def test_the_disk_gib_capability_counts_and_a_bad_one_reads_as_none() raises:
    """(ported) The `disk-gib` capability a host reports is the disk a `disk-gib`
    requirement is judged against (the larger of it and the booked disk); text
    that is not a whole number of GiB, or too large to count, reads as no disk,
    and the offer never overflows."""
    var none = _shape(0, _caps())
    assert_equal(_disk(_shape(0, _caps("disk-gib", "200")), none), 200 * GIB)
    assert_equal(
        _disk(_shape(0, _caps("disk-gib", "200")), _shape(300 * GIB, _caps())),
        300 * GIB,
    )
    var bad = List[String]()
    bad.append("lots")
    bad.append("-1")
    bad.append("")
    bad.append("18446744073709551615")
    for text in bad:
        assert_equal(_disk(_shape(0, _caps("disk-gib", text)), none), 0)


def test_an_arm64_request_fits_an_aarch64_offer() raises:
    """(ported) The offer of a host whose `arch` capability is `aarch64` states
    `arm64` and fits a request for `arm64` and for `aarch64`, but not for
    `x86_64`, which fails on the architecture; an architecture of no other
    spelling is kept as the host said it."""
    var host = _shape(0, _caps("arch", "aarch64", "os", "linux"))
    var offer = offer_of(host, _shape(0, _caps()), ExecMode.Container)
    assert_equal(offer.arch, "arm64")
    assert_false(Bool(_fails(offer, _demand_of(_caps("arch", "arm64")))))
    assert_false(Bool(_fails(offer, _demand_of(_caps("arch", "aarch64")))))
    var failed = _fails(offer, _demand_of(_caps("arch", "x86_64")))
    assert_true(Bool(failed))
    assert_true(failed.value() == Dimension.Arch)
    var other = offer_of(_shape(0, _caps("arch", "sparc")), host, ExecMode.Container)
    assert_equal(other.arch, "sparc")


def _level(claim: List[Tuple[String, String]], booked: List[Tuple[String, String]]) raises -> Optional[IsaLevel]:
    return offer_of(_shape(0, claim), _shape(0, booked), ExecMode.Container).isa_level.copy()


def test_a_hosts_offer_states_the_level_the_pool_books() raises:
    """(ported) A host's offer states the highest ISA level the pool books for
    it, one level or a list of it and those below, never a higher one the host
    reports, and none when the pool books none, an unknown name or a mixed
    list; a request for a level fits only the host whose pool books one at least
    as high."""
    var v4 = _caps("isa_level", "x86-64-v4")
    var three = _level(v4, _caps("isa_level", "x86-64-v3"))
    assert_true(Bool(three))
    assert_true(three.value() == IsaLevel.X86_64(X86Level.V3))
    var listed = _level(v4, _caps("isa_level", "x86-64-v1,x86-64-v2,x86-64-v3"))
    assert_true(Bool(listed))
    assert_true(listed.value() == IsaLevel.X86_64(X86Level.V3))
    assert_false(Bool(_level(v4, _caps())))
    var nones = List[String]()
    nones.append("")
    nones.append("x86-64-v9")
    nones.append("x86-64-v3,armv8.4-a")
    for none in nones:
        assert_false(Bool(_level(v4, _caps("isa_level", none))))
    var wants_v3 = _demand_of(_caps("isa_level", "x86-64-v3"))
    var same = offer_of(_shape(0, v4), _shape(0, v4), ExecMode.Container)
    assert_false(Bool(_fails(same, wants_v3)))
    var low = offer_of(
        _shape(0, v4), _shape(0, _caps("isa_level", "x86-64-v2")), ExecMode.Container
    )
    var low_fails = _fails(low, wants_v3)
    assert_true(Bool(low_fails))
    assert_true(low_fails.value() == Dimension.IsaLevel)
    var unstated = offer_of(_shape(0, v4), _shape(0, _caps()), ExecMode.Container)
    var unstated_fails = _fails(unstated, wants_v3)
    assert_true(Bool(unstated_fails))
    assert_true(unstated_fails.value() == Dimension.IsaLevel)


def _view(name: String, state: HostState, claim: Optional[Shape]) raises -> HostView:
    """A serving host of the registry's listing with nothing set aside, no run
    to finish, no taint and no cordon."""
    return HostView(
        id=HostId.new(name),
        state=state,
        phase=Phase.Serving,
        lease=Optional[LeaseId](),
        leases=List[LeaseId](),
        shape=_shape(0, _caps()),
        memory=MemoryHeadroom.full(0),
        claim=claim.copy(),
        by_hello=False,
        labels=TextMap(),
        agent_version=Optional[String](),
        epoch=1,
        heard_since_hello=True,
        releasing=False,
        taint=Optional[Taint](),
        mark=Optional[HostMark](),
        reserved_for=Optional[RequestId](),
        drain_deadline=Optional[Timestamp](),
        cordon_until=Optional[Timestamp](),
        cordon_holder=Optional[CordonHolder](),
        load=Optional[NodeLoad](),
        load_seconds=LoadSeconds(),
        actions_oom_events=Optional[UInt64](),
        host_swap_used_bytes=Optional[UInt64](),
        swap_bytes=Optional[UInt64](),
        agent_rss_bytes=Optional[UInt64](),
        agent_start_secs=Optional[UInt64](),
    )


def test_host_facts_marks_a_released_or_allocated_host_busy() raises:
    """(new, from the rules in view.rs) A host is busy when a live allocation is
    on it or the registry still has runs of it to finish, and not otherwise; the
    facts carry the pool, the id, the state, the mark and the heard flag as the
    view has them."""
    var idle = host_facts(_view("js-a", HostState.Live, Optional[Shape]()), "gpu", ExecMode.Container, False)
    assert_false(idle.busy)
    assert_equal(idle.pool, "gpu")
    assert_equal(idle.id.as_str(), "js-a")
    assert_true(idle.state == HostState.Live)
    assert_true(idle.heard_since_hello)
    assert_false(Bool(idle.mark))
    var allocated = host_facts(_view("js-a", HostState.Live, Optional[Shape]()), "gpu", ExecMode.Container, True)
    assert_true(allocated.busy)
    var releasing = _view("js-a", HostState.Live, Optional[Shape]())
    releasing.releasing = True
    releasing.mark = Optional[HostMark](HostMark.Draining)
    releasing.heard_since_hello = False
    var finishing = host_facts(releasing, "gpu", ExecMode.Container, False)
    assert_true(finishing.busy)
    assert_true(finishing.mark.value() == HostMark.Draining)
    assert_false(finishing.heard_since_hello)


def test_a_non_live_host_with_no_allocation_has_given_up_its_lease() raises:
    """(new, from the rules in view.rs) A host that is not live and holds no live
    allocation has given up its lease (a silent host that never held one
    included); a live host has not, and a silent host that holds an allocation
    stays busy and has not. The shape is the claim as an offer, and none when the
    host announced none (the booked shape is never stood in)."""
    var claim = Optional[Shape](_shape(0, _caps("arch", "aarch64", "os", "linux")))
    var lost = host_facts(_view("js-a", HostState.Lost, claim), "gpu", ExecMode.Container, False)
    assert_true(lost.lease_given_up)
    assert_false(lost.busy)
    assert_true(Bool(lost.shape))
    assert_equal(lost.shape.value().arch, "arm64")
    assert_equal(lost.shape.value().os, "linux")
    var waiting = host_facts(_view("js-a", HostState.Awaiting, Optional[Shape]()), "gpu", ExecMode.Container, False)
    assert_true(waiting.lease_given_up)
    assert_false(Bool(waiting.shape))
    var live = host_facts(_view("js-a", HostState.Live, claim), "gpu", ExecMode.Container, False)
    assert_false(live.lease_given_up)
    var held = host_facts(_view("js-a", HostState.Lost, claim), "gpu", ExecMode.Container, True)
    assert_false(held.lease_given_up)
    assert_true(held.busy)


def test_open_to_jobs_needs_live_serving_untainted_unmarked_unreleasing_and_uncordoned() raises:
    """(new, from crates/js-sched-placer/src/jobs.rs open_to_jobs) A host takes a
    job when it is live, serving, untainted, unmarked, not releasing and not
    cordoned past now; each condition alone closes it, and a cordon that ends at
    now is over."""
    var now = Timestamp.from_millis(1_000_000)
    var open = _view("js-a", HostState.Live, Optional[Shape]())
    assert_true(open_to_jobs(open, now))

    var not_live = _view("js-a", HostState.Lost, Optional[Shape]())
    assert_false(open_to_jobs(not_live, now))

    var preparing = _view("js-a", HostState.Live, Optional[Shape]())
    preparing.phase = Phase.Preparing
    assert_false(open_to_jobs(preparing, now))

    var tainted = _view("js-a", HostState.Live, Optional[Shape]())
    tainted.taint = Optional[Taint](taint_of("a run broke it"))
    assert_false(open_to_jobs(tainted, now))

    var marked = _view("js-a", HostState.Live, Optional[Shape]())
    marked.mark = Optional[HostMark](HostMark.Reserved)
    assert_false(open_to_jobs(marked, now))

    var releasing = _view("js-a", HostState.Live, Optional[Shape]())
    releasing.releasing = True
    assert_false(open_to_jobs(releasing, now))

    var cordoned = _view("js-a", HostState.Live, Optional[Shape]())
    cordoned.cordon_until = Optional[Timestamp](Timestamp.from_millis(1_000_001))
    assert_false(open_to_jobs(cordoned, now))
    cordoned.cordon_until = Optional[Timestamp](now)
    assert_true(open_to_jobs(cordoned, now))


def main() raises:
    test_a_hosts_offer_is_the_disk_the_pool_books()
    print("test_a_hosts_offer_is_the_disk_the_pool_books: PASS")
    test_a_request_for_booked_disk_fits_only_a_host_that_books_it()
    print("test_a_request_for_booked_disk_fits_only_a_host_that_books_it: PASS")
    test_the_disk_gib_capability_counts_and_a_bad_one_reads_as_none()
    print("test_the_disk_gib_capability_counts_and_a_bad_one_reads_as_none: PASS")
    test_an_arm64_request_fits_an_aarch64_offer()
    print("test_an_arm64_request_fits_an_aarch64_offer: PASS")
    test_a_hosts_offer_states_the_level_the_pool_books()
    print("test_a_hosts_offer_states_the_level_the_pool_books: PASS")
    test_host_facts_marks_a_released_or_allocated_host_busy()
    print("test_host_facts_marks_a_released_or_allocated_host_busy: PASS")
    test_a_non_live_host_with_no_allocation_has_given_up_its_lease()
    print("test_a_non_live_host_with_no_allocation_has_given_up_its_lease: PASS")
    test_open_to_jobs_needs_live_serving_untainted_unmarked_unreleasing_and_uncordoned()
    print("test_open_to_jobs_needs_live_serving_untainted_unmarked_unreleasing_and_uncordoned: PASS")
