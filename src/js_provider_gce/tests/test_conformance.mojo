# =============================================================================
# test_conformance.mojo: the provider conformance cases on fakes: the Compute
# Engine provider over the in-memory project against the provider contract's
# conformance suite (js_elastic_conformance), and its own answers to the calls
# the suite leaves to each provider: its name, what it offers, what it counts
# and that it sends no notices.
#
# The port of the ten tests of crates/js-provider-gce/tests/offline/
# conformance.rs, by name but one: the Rust case that a catalog call that
# panics is an error and the provider goes on has no Mojo form (a Mojo call
# does not unwind), and `test_a_catalog_future_is_taken_once` takes its place:
# a catalog future answers once and a second poll raises `the catalog was
# already taken` (js_elastic's `CatalogFuture` of the provider is a
# `GceCatalogFuture`, whose first poll makes the catalog calls).
# `_GceRig` is a `js_elastic_conformance.Rig` over the package's rig
# (js_provider_gce/testing.mojo, see test_acquire.mojo): a fresh project and
# provider for each case, with room for as many machines as the case asks for,
# whose catalog holds an x86_64 CPU type, an arm64 CPU type and an x86_64 GPU
# type.
#
# The API these tests assume, besides the rig of test_acquire.mojo:
#   rig_settings(account, settings, config) -> Rig[GoogleIdentityVerifier]; the
#   provider's `catalog()` returns a `GceCatalogFuture` (a
#   `js_elastic.CatalogFuture`), `host_prep(offer) -> List[BootStep]`,
#   `checks() -> List[CheckResult]` (empty), `events()` (none); `PROVIDER_ID`
#   and `PAYLOAD_LIMIT` of js_provider_gce.provider; machine(name, vcpus,
#   accelerators, arch); GceConfig.unknown_hold_ms(ms).
# The catalog error of a failed call is the text `<method> failed: <error>`
# (`machineTypes.aggregatedList failed: throttled (rateLimitExceeded)`).
#
# Catches: any rule of the contract the suite pins (each case names its own),
# capabilities kept as a second list beside the table the catalog reads, an
# offer left out of the capabilities (a job the provider could serve refused),
# a catalog that answers a partial list or stays broken after one failure, a
# note of the catalog dropped in silence, a catalog future that can be taken
# twice, a bound that leaves out what the launch guard counts, a count read from
# the cloud on every call, a count kept only from the launches of this run, and
# a provider that reads another clock.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from async_api.token import CancellationToken
from clock import ManualClock

from js_elastic import (
    AcquireId,
    AcquireRequest,
    Acquired,
    BootPayload,
    Capacity,
    CatalogFuture,
    HostName,
    HostRef,
    Offer,
    ProviderCaps,
    ProviderError,
    RefusalCode,
    SchedulerId,
    block_on,
)
from js_elastic_conformance import FOREIGN_ACQUIRE, OTHER_SCHEDULER, Rig, run_all
from js_types import Model, ProviderId

from js_provider_gce.api import Method
from js_provider_gce.catalog import GceCatalogSettings
from js_provider_gce.error import ApiError
from js_provider_gce.identity import GoogleIdentityVerifier
from js_provider_gce.launch import InstanceStatus, Label, parse_host_ref
from js_provider_gce.model import AcceleratorTypeName, AttachedAccelerator
from js_provider_gce.provider import PAYLOAD_LIMIT, PROVIDER_ID, GceProvider
from js_provider_gce.testing import (
    HOLD_MS,
    PROJECT,
    SCHEDULER,
    ZONE,
    Account,
    ask,
    candidate,
    host,
    label,
    live,
    machine,
    marks,
    name_of,
    rig,
    rig_over,
    rig_settings,
    row,
    stranger,
)
from js_provider_gce.testing import Rig as AccountRig

comptime _MS_NS: UInt64 = 1_000_000


def _fresh(machines: Int) raises -> AccountRig[GoogleIdentityVerifier]:
    """A fresh project and provider with room for `machines`."""
    return rig(live(machines))


def _refusal(code: RefusalCode) -> ApiError:
    """The error the cloud answers an insert with for `code`."""
    if code == RefusalCode.Capacity:
        return ApiError.answered("ZONE_RESOURCE_POOL_EXHAUSTED")
    if code == RefusalCode.Quota:
        return ApiError.answered("QUOTA_EXCEEDED")
    if code == RefusalCode.Shape:
        return ApiError.answered("INVALID_FIELD_VALUE")
    return ApiError.answered("forbidden")


struct _GceRig(Rig, Movable):
    """The provider under the suite: a fresh project and provider for each
    case."""

    comptime P = GceProvider[Account, ManualClock, GoogleIdentityVerifier]

    var inner: AccountRig[GoogleIdentityVerifier]

    def __init__(out self, var inner: AccountRig[GoogleIdentityVerifier]):
        self.inner = inner^

    def provider(self) raises -> Self.P:
        return self.inner.provider.copy()

    def scheduler(self) raises -> SchedulerId:
        return SchedulerId.new(SCHEDULER)

    def request(self, acquire: AcquireId) raises -> AcquireRequest:
        return AcquireRequest(
            acquire=acquire.copy(),
            pool="pool-a",
            name=HostName.derive(self.scheduler(), acquire),
            offer=candidate(),
            lifetime_ms=Optional[UInt64](),
            labels=List[Tuple[String, String]](),
            payload=BootPayload("user-data"),
        )

    def make_room(mut self, machines: UInt32) raises:
        self.inner = _fresh(Int(machines))

    def refuse_next(mut self, code: RefusalCode) raises:
        self.inner.fake.fail_next(Method.InsertInstance, _refusal(code))

    def lose_next_answer_that_landed(mut self) raises:
        self.inner.fake.lose_after_next(Method.InsertInstance, ApiError.Timeout())

    def lose_next_answer_that_did_not_land(mut self) raises:
        self.inner.fake.fail_next_call(ApiError.Timeout())

    def lose_next_launch_that_did_not_land(mut self) raises:
        self.inner.fake.fail_next(Method.InsertInstance, ApiError.Timeout())

    def fail_read_after_next_terminate(mut self) raises:
        self.inner.fake.fail_read_after_next_delete(ApiError.Timeout())

    def foreign_machine_exists(mut self) raises -> List[HostRef]:
        var theirs = stranger(1)
        var unmarked = stranger(2)
        var other = String(OTHER_SCHEDULER)
        var acquire = String(FOREIGN_ACQUIRE)
        self.inner.fake.add_instance(
            row(theirs, InstanceStatus.Running(), name_of(other, acquire), marks(other, acquire))
        )
        self.inner.fake.add_instance(row(unmarked, InstanceStatus.Running(), "plain-machine", List[Label]()))
        var refs = List[HostRef]()
        refs.append(host(theirs))
        refs.append(host(unmarked))
        return refs^

    def fail_list(mut self) raises:
        self.inner.fake.fail_next(Method.ListInstances, ApiError.Transport("the connection was reset"))

    def forget(mut self, id: HostRef) raises:
        var parsed = parse_host_ref(id)
        assert_true(Bool(parsed), "a reference of the cloud is expected: " + id.as_str())
        self.inner.fake.remove_instance(parsed.value()[1])

    def throttle_reads(mut self) raises:
        self.inner.fake.fail_next(Method.GetInstance, ApiError.answered("rateLimitExceeded"))

    def outwait_unresolved(mut self) raises:
        self.inner.clock.advance_ns((HOLD_MS + 1000) * _MS_NS)

    def launches(self) raises -> Int:
        return self.inner.fake.inserted()

    def terminates(self) raises -> Int:
        return self.inner.fake.deletes()


def _catalog(provider: GceProvider[Account, ManualClock, GoogleIdentityVerifier]) raises ProviderError -> List[Offer]:
    return block_on(provider.catalog(), CancellationToken.never())


def _catalog_error(provider: GceProvider[Account, ManualClock, GoogleIdentityVerifier]) -> Optional[String]:
    try:
        _ = _catalog(provider)
    except e:
        return Optional[String](e.message)
    return Optional[String]()


def _poll_error[F: CatalogFuture](mut future: F) -> Optional[String]:
    """The words of the error a poll raises, none when it answers."""
    try:
        _ = future.poll(CancellationToken.never())
    except e:
        return Optional[String](e.message)
    return Optional[String]()


def _has(texts: List[String], want: String) -> Bool:
    for text in texts:
        if text == want:
            return True
    return False


def _capacity(supplied: UInt32, can_add: UInt32) -> Capacity:
    return Capacity(supplied=supplied, can_add=Optional[UInt32](can_add))


def _scheduler_only() -> List[Label]:
    var out = List[Label]()
    out.append(label("js-scheduler", SCHEDULER))
    return out^


def test_the_gce_provider_passes_the_provider_conformance_suite() raises:
    """Runs every case of the suite against the provider over the in-memory
    project (the 14 cases of `js_elastic_conformance`); each case names the rule
    of the contract it pins."""
    var under_test = _GceRig(_fresh(1))
    run_all(under_test)


def test_the_provider_is_named_gce_launches_and_sends_no_notices() raises:
    """The provider's name, that it launches, that it sends no notices (a
    reclaimed Spot instance is deleted and a list stops showing it), that it
    asks the boot payload for no step beyond what the image carries, that it has
    no checks of its own, and that the payload limit is the 256 KiB the cloud
    takes as one metadata value."""
    var lab = _fresh(1)
    assert_true(lab.provider.id() == materialize[PROVIDER_ID]())
    assert_equal(lab.provider.id().as_str(), "gce")
    assert_true(ProviderId.new("gce") == materialize[PROVIDER_ID]())
    assert_true(lab.provider.can_launch())
    assert_false(Bool(lab.provider.events()))
    assert_equal(len(lab.provider.host_prep(candidate())), 0)
    assert_equal(lab.provider.payload_limit(), 262_144)
    assert_equal(PAYLOAD_LIMIT, 262_144)
    assert_equal(len(lab.provider.checks()), 0)


def test_the_capabilities_are_linux_both_architectures_and_the_tables_models() raises:
    """The capabilities before any catalog is read: Linux, both architectures an
    offer states, the canonical models of the accelerators the translation table
    names (the A100, the H100 and the B200), a whole machine and host ports. It
    catches capabilities kept as a second list beside the table the catalog
    reads."""
    var lab = _fresh(1)
    var caps = lab.provider.capabilities()
    assert_equal(len(caps.os()), 1)
    assert_true(_has(caps.os(), "linux"))
    assert_equal(len(caps.arch()), 2)
    assert_true(_has(caps.arch(), "arm64"))
    assert_true(_has(caps.arch(), "x86_64"))
    var models = caps.accelerators()
    var wanted: List[String] = ["nvidia-a100", "nvidia-h100", "nvidia-b200"]
    for name in wanted:
        var found = False
        for model in models:
            if model == Model.parse(name):
                found = True
        assert_true(found, name)
    assert_true(caps.whole_host)
    assert_true(caps.host_ports)


def test_capabilities_cover_an_accelerator_the_catalog_has_carried() raises:
    """Every offer of the catalog is inside the capabilities, and an accelerator
    the translation table does not name, which reaches the catalog as its own
    spelling, is inside them once a catalog has carried it and not before. It
    catches capabilities that leave an offer out, which would refuse a job the
    provider could serve."""
    var account = Account()
    var attached = List[AttachedAccelerator]()
    attached.append(AttachedAccelerator(type_name=AcceleratorTypeName("nvidia-l4"), count=1))
    account.fake.add_machine_type(machine("q9-l4-1", 8, attached^, "X86_64"))
    var zones: List[String] = [ZONE]
    var purchase: List[String] = ["on-demand"]
    var allowed: List[String] = ["q9-l4-1"]
    var narrow = GceCatalogSettings.new(PROJECT, zones, purchase, Optional[List[String]](allowed^))
    var lab = rig_settings(account, narrow, live(1))
    var before = lab.provider.capabilities()
    var offers = _catalog(lab.provider)
    var l4 = Optional[Offer]()
    for listed in offers:
        if listed.id == "q9-l4-1/on-demand":
            l4 = Optional[Offer](listed.copy())
    assert_true(Bool(l4))
    assert_false(before.covers(l4.value()), "the offer is outside the capabilities before the catalog")
    var after = lab.provider.capabilities()
    for listed in offers:
        assert_true(after.covers(listed), listed.id)
    assert_equal(len(after.accelerators()), len(before.accelerators()) + 1)
    assert_equal(len(after.arch()), len(before.arch()))
    for arch in before.arch():
        assert_true(_has(after.arch(), arch))

    var whole = _fresh(1)
    var all = _catalog(whole.provider)
    var caps = whole.provider.capabilities()
    for listed in all:
        assert_true(caps.covers(listed), listed.id)


def test_the_catalog_is_the_settings_types_in_their_zones() raises:
    """The catalog the provider returns: one offer for each purchase option of
    the types its settings list that the project's zone has, the architecture of
    each, in the order the catalog reads, and a call that fails answers an error
    and the next call answers again."""
    var lab = _fresh(1)
    var offers = _catalog(lab.provider)
    var ids: List[String] = [
        "a2-highgpu-2g/on-demand",
        "a2-highgpu-2g/spot",
        "q9-standard-2/on-demand",
        "q9-standard-2/spot",
        "q9a-standard-2/on-demand",
        "q9a-standard-2/spot",
    ]
    var arches: List[String] = ["x86_64", "x86_64", "x86_64", "x86_64", "arm64", "arm64"]
    assert_equal(len(offers), len(ids))
    for i in range(len(ids)):
        assert_equal(offers[i].id, ids[i])
        assert_equal(offers[i].arch, arches[i], ids[i])
        assert_true(Bool(offers[i].zone) and offers[i].zone.value() == ZONE, ids[i])
    lab.fake.fail_next(Method.MachineTypes, ApiError.answered("rateLimitExceeded"))
    assert_equal(
        _catalog_error(lab.provider).value(),
        "machineTypes.aggregatedList failed: throttled (rateLimitExceeded)",
    )
    assert_equal(len(_catalog(lab.provider)), 6)


def test_a_quota_read_that_failed_is_logged_and_the_offers_stand() raises:
    """A quota the catalog cannot read is logged and the offers are still
    returned: a note of the catalog is a warning of the provider, naming the
    region and the error. It catches a note that is dropped in silence."""
    var lab = _fresh(1)
    lab.fake.fail_always(Method.RegionQuotas, ApiError.answered("rateLimitExceeded"))
    var offers = _catalog(lab.provider)
    assert_equal(len(offers), 6)
    assert_true(
        _has(lab.log.lines(), "WARN a quota read failed region=region-one error=throttled (rateLimitExceeded)"),
        String(len(lab.log.lines())) + " lines",
    )


def test_a_catalog_future_is_taken_once() raises:
    """A catalog future answers its offers on the first poll and raises
    `the catalog was already taken` on a poll after that, and the next catalog
    call on the same provider returns the offers. It catches a future that can
    be taken twice, or a provider that is left unusable by one."""
    var lab = _fresh(1)
    var future = lab.provider.catalog()
    var first = future.poll(CancellationToken.never())
    assert_true(Bool(first))
    assert_equal(len(first.value()), 6)
    var again = _poll_error(future)
    assert_true(Bool(again))
    assert_equal(again.value(), "the catalog was already taken")
    assert_equal(len(_catalog(lab.provider)), 6)


def test_capacity_counts_what_the_launch_guard_counts() raises:
    """What `capacity` counts against `max_machines`: a launched instance is
    supplied and counted, from the launch's answer and with no call of its own;
    an instance with some of our marks, not all, counts and is not supplied (a
    terminated one neither); an instance a list shows terminated is neither
    supplied nor counted. It catches a bound that leaves out what the launch
    guard counts, which would promise launches the guard refuses, and a count
    read from the cloud on every call."""
    var lab = _fresh(4)
    assert_true(lab.provider.acquire(ask("a1")).is_accepted())
    var calls = len(lab.fake.methods())
    assert_equal(lab.provider.capacity(), _capacity(1, 3))
    assert_equal(len(lab.fake.methods()), calls, "capacity makes no call")
    lab.fake.add_instance(row(stranger(10), InstanceStatus.Running(), "renamed", _scheduler_only()))
    lab.fake.add_instance(row(stranger(11), InstanceStatus.Terminated(), "renamed", _scheduler_only()))
    _ = lab.provider.list()
    assert_equal(lab.provider.capacity(), _capacity(1, 2))
    var launched = lab.fake.instances()[0].copy()
    lab.fake.set_status(launched.id, InstanceStatus.Terminated())
    _ = lab.provider.list()
    assert_equal(lab.provider.capacity(), _capacity(0, 3))


def test_a_restarted_provider_counts_what_a_list_shows() raises:
    """A provider over the same project that restarted, and so remembers
    nothing, has the same capacity once a list has run. It catches a count that
    is only kept from the launches of this run."""
    var first = rig(live(3))
    var acquires: List[String] = ["a1", "a2"]
    for acquire in acquires:
        assert_true(first.provider.acquire(ask(acquire)).is_accepted(), acquire)
    var restarted = rig_over(first.account.copy(), live(3))
    assert_equal(restarted.provider.capacity().supplied, UInt32(0))
    assert_equal(len(restarted.provider.list()), 2)
    assert_equal(restarted.provider.capacity(), _capacity(2, 1))


def test_the_provider_reads_the_clock_it_was_given() raises:
    """The manual clock the rig reads is the one the provider reads: a hold set
    short runs out when the clock moves past it and not before. It catches a
    provider that reads another clock."""
    var lab = rig(live(1).unknown_hold_ms(UInt64(5000)))
    lab.fake.fail_next(Method.InsertInstance, ApiError.Timeout())
    assert_equal(lab.provider.acquire(ask("a1")), Acquired.Unknown())
    assert_equal(lab.provider.acquire(ask("a1")), Acquired.Deferred(UInt64(5000)))
    lab.clock.advance_ns(6 * 1000 * _MS_NS)
    assert_true(lab.provider.acquire(ask("a1")).is_accepted())


def main() raises:
    test_the_gce_provider_passes_the_provider_conformance_suite()
    test_the_provider_is_named_gce_launches_and_sends_no_notices()
    test_the_capabilities_are_linux_both_architectures_and_the_tables_models()
    test_capabilities_cover_an_accelerator_the_catalog_has_carried()
    test_the_catalog_is_the_settings_types_in_their_zones()
    test_a_quota_read_that_failed_is_logged_and_the_offers_stand()
    test_a_catalog_future_is_taken_once()
    test_capacity_counts_what_the_launch_guard_counts()
    test_a_restarted_provider_counts_what_a_list_shows()
    test_the_provider_reads_the_clock_it_was_given()
    print("test_conformance: PASS")
