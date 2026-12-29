# =============================================================================
# test_capacity.mojo: the `static` machine provider over the registry's host
# table: that it never launches, what it says it supplies and lists, what a read
# of a host by its reference finds, and that it passes the registered set of the
# conformance suite.
#
# The port of the first tests of crates/js-registry/tests/capacity.rs:
# acquire_on_static_is_refused_with_capacity,
# static_provider_reports_hosts_supplied_and_nothing_to_launch,
# verify_instance_matches_only_a_bound_instance,
# the_static_provider_passes_the_provider_conformance_suite and
# releasing_lost_and_awaiting_hosts_list_as_terminating. The rest of the file is
# in test_capacity_observe and test_capacity_caps.
#
# Catches: an acquire that answers anything but the capacity code the caller
# falls through on, an acquire or a release that clears or changes a host or a
# binding, a catalog that errors, a capacity that counts a host the table does
# not hold or offers a launch, capabilities that drift from the hosts, a
# verification that matches by name alone or that admits or creates a host, a
# status that lets silence hide a releasing mark, and a conformance case broken.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from async_api.token import CancellationToken
from js_elastic import (
    Hello as ElasticHello,
    Acquired,
    Capacity,
    CapacityProvider,
    Claim,
    HostRef,
    HostStatus,
    Observed,
    ProviderCaps,
    Reason,
    Refusal as ElasticRefusal,
    RefusalCode,
    Released,
    block_on,
)
from js_elastic_conformance import REGISTERED_CASE_COUNT, RegisteredRig, run_all_registered
from js_registry import StaticCapacity
from js_registry.testing import Fixture, cred, fixture, hello, host, mark_text
from js_wire import DEFAULT_GRACE_MS
from js_registry.testing_capacity import (
    Provider,
    acquire_of,
    hello_of,
    macos_pool,
    offer_of,
    on_arch,
    on_instance,
    operator_removes,
    provider,
    reference,
    restore_awaiting,
    same_bindings,
    same_hosts,
    with_gpu,
)
from js_types import HostState


struct StaticRig(RegisteredRig, Movable):
    """The registry's host table as the conformance suite's rig: a pool of up
    to eight hosts on the manual clock, with the static provider over it."""

    comptime P = Provider

    var fx: Fixture
    var _provider: Provider
    # Each registered host that is not silenced or removed, with its epoch.
    var live_names: List[String]
    var live_epochs: List[UInt64]

    def __init__(out self):
        var table = macos_pool(8)
        var handle = provider(table)
        self.fx = table^
        self._provider = handle^
        self.live_names = List[String]()
        self.live_epochs = List[UInt64]()

    def provider(self) raises -> Provider:
        return self._provider.copy()

    def start_over(mut self) raises:
        self = Self()

    def register(mut self, name: String, instance: Optional[String]) raises -> HostRef:
        var claim = hello(name)
        if instance:
            claim = on_instance(name, instance.value())
        _ = claim.capabilities.insert("arch", "x86_64")
        var welcome = self.fx.hello(claim, cred("t"))
        self.live_names.append(name)
        self.live_epochs.append(welcome.epoch)
        return reference(name)

    def platform(self) raises -> Tuple[String, String]:
        return ("macos", "x86_64")

    def _forget(mut self, name: String):
        var names = List[String]()
        var epochs = List[UInt64]()
        for i in range(len(self.live_names)):
            if self.live_names[i] != name:
                names.append(self.live_names[i])
                epochs.append(self.live_epochs[i])
        self.live_names = names^
        self.live_epochs = epochs^

    def silence(mut self, id: HostRef) raises:
        """Moves the clock past the grace period and has every other live host
        beat, so only `id` (and hosts silenced before) is lost."""
        self._forget(id.as_str())
        self.fx.advance_ms(DEFAULT_GRACE_MS + 1)
        for i in range(len(self.live_names)):
            self.fx.beat(self.live_names[i], self.live_epochs[i])

    def remove(mut self, id: HostRef) raises:
        """The operator's path: retire, release, remove."""
        self._forget(id.as_str())
        operator_removes(self.fx, id.as_str())

    def fail_list(mut self) raises -> Bool:
        """The registry answers from memory: its list cannot fail."""
        return False


def refused_for_capacity() -> Acquired:
    return Acquired.Refused(ElasticRefusal(code=RefusalCode.Capacity, reason=Reason.NotAllowed()))


def states_text(fx: Fixture) -> String:
    """The listing as `id:state` words, in order."""
    var out = String()
    var hosts = fx.registry.hosts()
    for view in hosts:
        out += view.id.as_str() + ":"
        if view.state == HostState.Live:
            out += "live "
        elif view.state == HostState.Lost:
            out += "lost "
        else:
            out += "awaiting "
    return out


def listed_text(static_hosts: Provider) raises -> String:
    """The provider's list as `id:status` words, in order."""
    var out = String()
    for held in static_hosts.list():
        out += held.id.as_str() + ":" + String(held.status) + " "
    return out


# (ported)
def test_acquire_on_static_is_refused_with_capacity() raises:
    var fx = macos_pool(8)
    var a = fx.hello(on_arch("a", "x86_64"), cred("t")).epoch
    _ = fx.hello(on_arch("l", "x86_64"), cred("t"))
    fx.pass_grace()
    fx.beat("a", a)
    _ = fx.join("b", "t")
    restore_awaiting(fx, "w")
    var static_hosts = provider(fx)
    assert_equal(states_text(fx), "a:live b:live l:lost w:awaiting ")

    var servable = acquire_of("servable", offer_of("macos", 0, Optional[String]()))
    var impossible = acquire_of("impossible", offer_of("linux", 8, Optional[String]("nvidia-h100")))
    var caps = static_hosts.capabilities()
    assert_true(caps.covers(servable.offer), String(caps))
    assert_false(caps.covers(impossible.offer), String(caps))

    var hosts_before = fx.registry.hosts()
    var bindings_before = fx.registry.bindings()
    var list_before = static_hosts.list()
    var capacity_before = static_hosts.capacity()
    assert_true(static_hosts.acquire(servable) == refused_for_capacity())
    assert_true(static_hosts.acquire(impossible) == refused_for_capacity())
    assert_true(static_hosts.acquire(servable) == refused_for_capacity())
    for id in ["a", "l", "w", "b"]:
        assert_true(static_hosts.release(reference(id)) == Released.Refused(Claim.Foreign), id)
    assert_true(same_hosts(fx.registry.hosts(), hosts_before))
    assert_true(same_bindings(fx.registry.bindings(), bindings_before))
    var list_after = static_hosts.list()
    assert_equal(len(list_after), len(list_before))
    for i in range(len(list_after)):
        assert_true(list_after[i] == list_before[i])
    assert_true(static_hosts.capacity() == capacity_before)
    assert_equal(len(static_hosts.unresolved()), 0)


# (ported)
def test_static_provider_reports_hosts_supplied_and_nothing_to_launch() raises:
    var fx = macos_pool(8)
    var static_hosts = provider(fx)
    assert_equal(static_hosts.id().as_str(), "builders")
    assert_false(static_hosts.can_launch())
    assert_equal(len(block_on(static_hosts.catalog(), CancellationToken.never())), 0)
    assert_equal(len(static_hosts.list()), 0)
    assert_true(static_hosts.capabilities() == ProviderCaps())
    var none = Capacity(supplied=0, can_add=Optional[UInt32](0))
    assert_true(static_hosts.capacity() == none)
    assert_false(Bool(static_hosts.events()))
    assert_equal(len(static_hosts.checks()), 0)
    assert_equal(len(static_hosts.host_prep(offer_of("macos", 0, Optional[String]()))), 0)
    assert_equal(static_hosts.payload_limit(), 0)

    _ = fx.hello(on_arch("a", "aarch64"), cred("t"))
    _ = fx.hello(with_gpu("b", "nvidia-a10"), cred("t"))
    _ = fx.hello(with_gpu("odd", "Not_A_Class"), cred("t"))
    restore_awaiting(fx, "w")
    var caps = static_hosts.capabilities()
    assert_equal(len(caps.os()), 1)
    assert_equal(caps.os()[0], "macos")
    assert_equal(len(caps.arch()), 2)
    assert_equal(caps.arch()[0], "arm64")
    assert_equal(caps.arch()[1], "x86_64")
    assert_equal(len(caps.accelerators()), 1)
    assert_equal(caps.accelerators()[0].as_str(), "nvidia-a10")
    assert_true(caps.whole_host and caps.host_ports)
    var four = Capacity(supplied=4, can_add=Optional[UInt32](0))
    assert_true(static_hosts.capacity() == four)

    _ = fx.join("d", "t")
    var host_d = host("d")
    fx.registry.drain(host_d)
    assert_equal(static_hosts.capacity().supplied, UInt32(5))
    fx.registry.release_host(host_d)
    assert_true(static_hosts.capacity() == four)
    assert_true(static_hosts.observe(reference("d")) == Observed.Present(HostStatus.Terminating()))

    var table = fx.registry.hosts()
    for id in ["a", "d", "zz"]:
        assert_true(static_hosts.release(reference(id)) == Released.Refused(Claim.Foreign), id)
    assert_true(same_hosts(fx.registry.hosts(), table))

    var listed = static_hosts.list()
    assert_equal(len(listed), 5)
    var ids = List[String]()
    ids.append("a")
    ids.append("b")
    ids.append("d")
    ids.append("odd")
    ids.append("w")
    for i in range(len(ids)):
        assert_equal(listed[i].id.as_str(), ids[i])
    ref d = listed[2]
    assert_equal(d.name.value(), "d")
    assert_true(d.status == HostStatus.Terminating())
    assert_equal(d.acquire, "")
    assert_equal(d.offer, "")
    assert_false(Bool(d.zone))
    assert_true(listed[0].status == HostStatus.Active())

    fx.pass_grace()
    assert_true(static_hosts.capacity() == four)


# (ported)
def test_verify_instance_matches_only_a_bound_instance() raises:
    var fx = fixture(4)
    _ = fx.hello(on_instance("a", "i-1"), cred("t"))
    _ = fx.join("b", "t")
    var static_hosts = provider(fx)
    var table = fx.registry.hosts()
    var bindings = fx.registry.bindings()

    var matched = static_hosts.verify_instance(hello_of("a", Optional[String]("i-1")))
    assert_equal(matched.value().as_str(), "a")
    var refused = List[ElasticHello]()
    refused.append(hello_of("a", Optional[String]("i-2")))
    refused.append(hello_of("a", Optional[String]()))
    refused.append(hello_of("b", Optional[String]("i-1")))
    refused.append(hello_of("b", Optional[String]()))
    refused.append(hello_of("zz", Optional[String]("i-1")))
    refused.append(hello_of("not a host id: at all", Optional[String]("i-1")))
    for i in range(len(refused)):
        assert_false(Bool(static_hosts.verify_instance(refused[i])), String(i))

    assert_true(same_hosts(fx.registry.hosts(), table))
    assert_true(same_bindings(fx.registry.bindings(), bindings))


# (ported)
def test_the_static_provider_passes_the_provider_conformance_suite() raises:
    var rig = StaticRig()
    assert_false(rig.provider().can_launch())
    assert_equal(run_all_registered(rig), REGISTERED_CASE_COUNT)


# (ported)
def test_releasing_lost_and_awaiting_hosts_list_as_terminating() raises:
    var fx = fixture(4)
    _ = fx.join("l", "t")
    fx.pass_grace()
    restore_awaiting(fx, "w")
    var static_hosts = provider(fx)
    assert_equal(static_hosts.capacity().supplied, UInt32(2))
    for id in ["l", "w"]:
        fx.registry.mark_ending(host(id))
    assert_equal(listed_text(static_hosts), "l:Terminating w:Terminating ")
    for id in ["l", "w"]:
        assert_true(static_hosts.observe(reference(id)) == Observed.Unknown(), id)
    assert_equal(static_hosts.capacity().supplied, UInt32(0))


def test_a_lost_and_an_awaiting_host_list_their_own_status() raises:
    """Mojo-only: a silent host not marked releasing lists the status `lost`
    or `awaiting`, and a live one `Active`; catches a status read from the
    mark alone."""
    var fx = fixture(4)
    _ = fx.join("a", "t")
    _ = fx.join("l", "t")
    fx.pass_grace()
    fx.beat("a", 1)
    restore_awaiting(fx, "w")
    var static_hosts = provider(fx)
    assert_equal(listed_text(static_hosts), 'a:Active l:Unknown("lost") w:Unknown("awaiting") ')
    assert_equal(mark_text(fx, "a"), "none")


def main() raises:
    test_acquire_on_static_is_refused_with_capacity()
    test_static_provider_reports_hosts_supplied_and_nothing_to_launch()
    test_verify_instance_matches_only_a_bound_instance()
    test_the_static_provider_passes_the_provider_conformance_suite()
    test_releasing_lost_and_awaiting_hosts_list_as_terminating()
    test_a_lost_and_an_awaiting_host_list_their_own_status()
    print("test_capacity: PASS")
