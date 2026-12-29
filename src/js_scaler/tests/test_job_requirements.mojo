# =============================================================================
# test_job_requirements.mojo: disk and execution mode on a job: the demand a
# lease request makes carries them, and offers, hosts and machines on their way
# are judged by them.
#
# The port of crates/js-scaler/tests/job_requirements.rs: all four tests. The
# table of cases of the third and fourth test, whose Rust rows hold a function
# that changes a host or a stored offer, is a numbered list of changes here.
#
# Catches: an offer with too little disk launched, the edge refused, a request
# that names no disk refused, a mode compared wrongly, a host or a machine on its
# way that covers a request its disk or mode does not fit.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Dimension, Offer
from js_scaler import StoredExec
from js_scaler.fixtures import GIB, SECOND, at, host, offer, request, settings
from js_scaler.input import HostFacts, Waiting
from js_scaler.testing import Rig, acquires, shape, with_shape
from js_types import (
    Capabilities,
    ClassId,
    ExecMode,
    HostId,
    Request,
    RequestId,
    Requirements,
    TextMap,
)


def _asking(id: String, pairs: List[String]) raises -> Waiting:
    """The waiting request `id` of a lease request that requires `pairs` (key,
    value, key, value, ...) of its host: the demand is read from the request, as
    the registry reads it."""
    var caps = Capabilities()
    var i = 0
    while i + 1 < len(pairs):
        _ = caps.insert(pairs[i], pairs[i + 1])
        i += 2
    var asked = Request(
        class_=ClassId.new("whole-node"),
        resources=request("r").demand.resources.copy(),
        capabilities=caps^,
        max_wall_ns=60000000000,
        labels=TextMap(),
        validation_run=Optional[String](),
        probe_host=Optional[HostId](),
    )
    return Waiting(
        id=RequestId.new(id),
        demand=Requirements.from_request(asked),
        reserved=Optional[HostId](),
    )


struct _Missed(Movable):
    """How many launches a step made for one request, and the dimension the
    closest offer missed it by."""

    var launched: Int
    var miss: Optional[Dimension]

    def __init__(out self, launched: Int, var miss: Optional[Dimension]):
        self.launched = launched
        self.miss = miss^


def _miss(var offers: List[Offer], var want: Waiting) raises -> _Missed:
    var rig = Rig(settings("gpu"))
    rig.input.pools[0].offers = offers^
    var key = want.id.copy()
    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(want^)
    var launched = len(acquires(rig.tick(at(0))))
    return _Missed(launched, rig.state.no_offer.get(key))


def _one(var made: Offer) -> List[Offer]:
    var out = List[Offer]()
    out.append(made^)
    return out^


def _is_none(found: _Missed) -> Bool:
    return not found.miss


def _is(found: _Missed, want: Dimension) -> Bool:
    return Bool(found.miss) and found.miss.value() == want


def _pairs(*text: String) -> List[String]:
    var out = List[String]()
    for each in text:
        out.append(each)
    return out^


# (ported)
def test_an_offer_with_too_little_disk_is_refused_and_the_edge_is_accepted() raises:
    var need = _pairs("disk-gib", "100")
    var small = offer("a10", 60)
    small.disk_bytes = 99 * GIB
    var short = _miss(_one(small^), _asking("r1", need))
    assert_equal(short.launched, 0)
    assert_true(_is(short, Dimension.DiskBytes))
    var exact = offer("a10", 60)
    exact.disk_bytes = 100 * GIB
    var edge = _miss(_one(exact^), _asking("r1", need))
    assert_equal(edge.launched, 1)
    assert_true(_is_none(edge))
    var tiny = offer("a10", 60)
    tiny.disk_bytes = GIB
    var none = _miss(_one(tiny^), _asking("r1", _pairs()))
    assert_equal(none.launched, 1)
    assert_true(_is_none(none))


# (ported)
def test_an_offer_of_the_other_mode_is_refused_and_the_miss_is_named() raises:
    var sandbox = offer("mac", 60)
    sandbox.exec = ExecMode.SandboxExec
    var container = _miss(_one(sandbox.copy()), _asking("r1", _pairs("exec", "container")))
    assert_equal(container.launched, 0)
    assert_true(_is(container, Dimension.Exec))
    var wants = _miss(_one(sandbox.copy()), _asking("r1", _pairs("exec", "sandbox-exec")))
    assert_equal(wants.launched, 1)
    assert_true(_is_none(wants))
    var any = _miss(_one(sandbox^), _asking("r1", _pairs()))
    assert_equal(any.launched, 1)
    assert_true(_is_none(any))


def _change_host(which: Int, mut changed: HostFacts):
    """The change of case `case` to a host: 0 and 1 set its disk to 99 and 100
    GiB, 2, 3 and 4 set its mode to the other one."""
    var made = shape(changed)
    if which == 0:
        made.disk_bytes = 99 * GIB
    elif which == 1:
        made.disk_bytes = 100 * GIB
    else:
        made.exec = ExecMode.SandboxExec
    with_shape(changed, made^)


# (ported)
def test_a_host_covers_a_request_only_if_disk_and_mode_fit() raises:
    # The change to the host, what the request requires, and how many launches
    # are left to make.
    var wants = List[List[String]]()
    wants.append(_pairs("disk-gib", "100"))
    wants.append(_pairs("disk-gib", "100"))
    wants.append(_pairs("exec", "container"))
    wants.append(_pairs("exec", "sandbox-exec"))
    wants.append(_pairs())
    var launches = List[Int]()
    launches.append(1)
    launches.append(0)
    launches.append(1)
    launches.append(0)
    launches.append(0)
    for n in range(5):
        var rig = Rig(settings("gpu"))
        var made = host("h1", "gpu")
        _change_host(n, made)
        rig.input.hosts = List[HostFacts]()
        rig.input.hosts.append(made^)
        rig.input.waiting = List[Waiting]()
        rig.input.waiting.append(_asking("r1", wants[n]))
        assert_equal(len(acquires(rig.tick(at(0)))), launches[n], String("case ", n))


# (ported)
def test_a_machine_on_its_way_covers_a_request_only_if_disk_and_mode_fit() raises:
    var wants = List[List[String]]()
    wants.append(_pairs("disk-gib", "100"))
    wants.append(_pairs("disk-gib", "100"))
    wants.append(_pairs("exec", "container"))
    wants.append(_pairs("exec", "sandbox-exec"))
    var launches = List[Int]()
    launches.append(1)
    launches.append(0)
    launches.append(1)
    launches.append(0)
    for n in range(4):
        var rig = Rig(settings("gpu"))
        rig.input.waiting = List[Waiting]()
        rig.input.waiting.append(request("r0"))
        assert_equal(len(acquires(rig.tick(at(0)))), 1)
        if n == 0:
            rig.state.records.instances[0].offer.disk_bytes = 99 * GIB
        elif n == 1:
            rig.state.records.instances[0].offer.disk_bytes = 100 * GIB
        else:
            rig.state.records.instances[0].offer.exec = StoredExec.SandboxExec
        rig.input.waiting = List[Waiting]()
        rig.input.waiting.append(_asking("r1", wants[n]))
        assert_equal(
            len(acquires(rig.tick(at(5 * SECOND)))), launches[n], String("case ", n)
        )


def main() raises:
    test_an_offer_with_too_little_disk_is_refused_and_the_edge_is_accepted()
    test_an_offer_of_the_other_mode_is_refused_and_the_miss_is_named()
    test_a_host_covers_a_request_only_if_disk_and_mode_fit()
    test_a_machine_on_its_way_covers_a_request_only_if_disk_and_mode_fit()
    print("test_job_requirements: PASS")
