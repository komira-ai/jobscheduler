# =============================================================================
# registered.mojo: the cases a provider that cannot launch passes: one whose
# machines register themselves (the `static` provider), so that
# `CapacityProvider.can_launch` is false and `CapacityProvider.acquire` is
# refused. The cases of `run_all` do not apply to such a provider: they assume
# a `Rig` that scripts a cloud which launches, and a catalog with offers to
# launch. These pin what it answers instead, in the order of the contract:
# acquire, release, list, observe, verify, then capacity and capabilities.
#
# The port of `crates/js-elastic/src/conformance/registered.rs`. A provider's
# package implements `RegisteredRig` over the host table its provider reads
# and calls `run_all_registered`, which returns how many cases it ran, so that
# a test can assert that none was skipped (`REGISTERED_CASE_COUNT`). Each case
# begins from `RegisteredRig.start_over`, raises an `Error` when the provider
# breaks the rule, and starts its text with its own name. No case reads a clock
# or waits: the rig moves its own clock to silence a machine.
# =============================================================================

from js_types import Accelerator, ExecMode, IsaLevel

from js_elastic import (
    AcquireRequest,
    BlockTerms,
    BootPayload,
    CapacityProvider,
    Capacity,
    Held,
    Hello,
    HostName,
    HostRef,
    Observed,
    Offer,
    PriceUnit,
    ProviderCaps,
    Purchase,
    Quota,
    RefusalCode,
    SchedulerId,
    SignedIdentity,
)

from .cases import (
    _CatalogAnswer,
    _acquire_id,
    _catalog_answer,
    _fail,
    _refusal_of,
)

comptime REGISTERED_CASE_COUNT: Int = 7
"""How many cases `run_all_registered` runs."""


trait RegisteredRig(Movable, Deinitable):
    """A provider that cannot launch, and the table of registered machines it
    reads, which a case puts in a named state."""

    comptime P: CapacityProvider

    def provider(self) raises -> Self.P:
        """The provider under test, as the rig holds it now."""
        ...

    def start_over(mut self) raises:
        """Starts over: no machine is registered. Every case begins here."""
        ...

    def register(
        mut self, name: String, instance: Optional[String]
    ) raises -> HostRef:
        """A machine named `name` registers itself and is live, reporting the
        operating system and architecture of `RegisteredRig.platform`; when
        `instance` is set, its first hello names that instance id and the
        machine is bound to it. Returns the provider's reference for it."""
        ...

    def platform(self) raises -> Tuple[String, String]:
        """The operating system and the architecture every machine of
        `RegisteredRig.register` reports, spelled as `Offer.os` and
        `Offer.arch` spell them."""
        ...

    def silence(mut self, id: HostRef) raises:
        """The machine `id` goes silent: it has not been heard for longer than
        the provider's grace period, and not for so long that the provider
        forgets it. The other machines stay live."""
        ...

    def remove(mut self, id: HostRef) raises:
        """The operator removes the machine `id` from the table, by the
        provider's own way of giving a machine back."""
        ...

    def fail_list(mut self) raises -> Bool:
        """The next list fails, if the provider's list can fail at all.
        `False` for a provider whose list answers from memory and cannot."""
        ...


def run_all_registered[R: RegisteredRig](mut rig: R) raises -> Int:
    """Runs every registered case against `rig`, in order, and returns how
    many ran."""
    var ran = 0
    registered_acquire_is_refused_with_capacity(rig)
    ran += 1
    registered_release_refuses_and_changes_nothing(rig)
    ran += 1
    registered_list_holds_every_machine_and_a_failure_is_an_error(rig)
    ran += 1
    registered_observe_is_absent_only_after_removal(rig)
    ran += 1
    registered_verify_instance_matches_only_a_bound_instance(rig)
    ran += 1
    registered_capacity_counts_machines_and_adds_none(rig)
    ran += 1
    registered_catalog_is_empty_and_capabilities_follow_the_machines(rig)
    ran += 1
    return ran


def _request(acquire: String) raises -> AcquireRequest:
    """An acquire of `acquire` for a plain Linux offer, named as this suite's
    scheduler names it."""
    var scheduler = SchedulerId.new("registered-suite")
    var id = _acquire_id(acquire)
    return AcquireRequest(
        acquire=id.copy(),
        pool="pool",
        name=HostName.derive(scheduler, id),
        offer=Offer(
            id="any",
            zone=Optional[String](),
            cpu_millis=1000,
            memory_bytes=1073741824,
            disk_bytes=0,
            accelerator=Optional[Accelerator](),
            os="linux",
            arch="x86_64",
            isa_level=Optional[IsaLevel](),
            exec=ExecMode.Container,
            price_cents_per_hour=Optional[UInt64](),
            price_unit=PriceUnit.UsCents,
            available=True,
            purchase=Optional[Purchase](),
            quota=Optional[Quota](),
            block=Optional[BlockTerms](),
        ),
        lifetime_ms=Optional[UInt64](),
        labels=List[Tuple[String, String]](),
        payload=BootPayload(String()),
    )


def _hello(name: String, instance: Optional[String]) -> Hello:
    """A hello by `name`, naming `instance` when set."""
    return Hello(
        name=name,
        instance_id=instance.copy(),
        identity=Optional[SignedIdentity](),
    )


def _debug_text(value: Optional[String]) -> String:
    if value:
        return String('Some("', value.value(), '")')
    return String("None")


struct _Snapshot(Copyable, Movable):
    """A list and a capacity, as read at one moment: the list's machines, or
    its error."""

    var ok: Bool
    var held: List[Held]
    var error: String
    var capacity: Capacity

    def __init__(
        out self,
        ok: Bool,
        var held: List[Held],
        error: String,
        capacity: Capacity,
    ):
        self.ok = ok
        self.held = held^
        self.error = error
        self.capacity = capacity.copy()


def _snapshot[P: CapacityProvider](provider: P) -> _Snapshot:
    var capacity = provider.capacity()
    try:
        return _Snapshot(True, provider.list(), String(), capacity^)
    except e:
        return _Snapshot(False, List[Held](), String(e), capacity^)


def _same(a: _Snapshot, b: _Snapshot) -> Bool:
    if a.ok != b.ok or a.error != b.error or a.capacity != b.capacity:
        return False
    if len(a.held) != len(b.held):
        return False
    for i in range(len(a.held)):
        if a.held[i] != b.held[i]:
            return False
    return True


def _sorted(refs: List[HostRef]) -> List[HostRef]:
    """The references in order."""
    var out = List[HostRef]()
    for i in range(len(refs)):
        var at = len(out)
        while at > 0 and refs[i] < out[at - 1]:
            at -= 1
        out.insert(at, refs[i].copy())
    return out^


def _supplying(supplied: UInt32) -> Capacity:
    return Capacity(supplied=supplied, can_add=Optional[UInt32](UInt32(0)))


def _just(values: List[String], text: String) -> Bool:
    return len(values) == 1 and values[0] == text


def registered_acquire_is_refused_with_capacity[
    R: RegisteredRig
](mut rig: R) raises:
    """The provider says it cannot launch; an acquire, and its repeat with the
    same acquire id, answer `Refused(Capacity)`, and the list, the capacity
    and the unresolved calls are the same after as before. Fails on a provider
    that launches, books a registered machine for the acquire, or answers
    another code (the caller falls through to its next provider on capacity
    only)."""
    comptime CASE: StaticString = "registered_acquire_is_refused_with_capacity"
    rig.start_over()
    if rig.provider().can_launch():
        _fail(
            CASE, "a provider of registered machines says it cannot launch"
        )
    _ = rig.register("reg-a", Optional[String]())
    var before = _snapshot(rig.provider())
    var request = _request("registered")
    for _ in range(2):
        var answer = rig.provider().acquire(request)
        var got = _refusal_of(answer)
        if not (got and got.value() == RefusalCode.Capacity):
            raise Error(
                String(
                    CASE,
                    ": an acquire of a provider that cannot launch answers ",
                    answer,
                )
            )
    var after = _snapshot(rig.provider())
    if not _same(after, before):
        _fail(CASE, "an acquire changes nothing")
    if len(rig.provider().unresolved()) != 0:
        _fail(CASE, "a refused acquire leaves no unresolved call")


def registered_release_refuses_and_changes_nothing[
    R: RegisteredRig
](mut rig: R) raises:
    """A release of a registered machine, and of text that is no reference of
    it, is refused, and the list and the capacity are the same after; the
    machine is still present. Fails on a provider that terminates or forgets a
    registered machine on release: a machine that registers itself is given
    back by the operator, not by a release."""
    comptime CASE: StaticString = "registered_release_refuses_and_changes_nothing"
    rig.start_over()
    var id = rig.register("reg-a", Optional[String]())
    var before = _snapshot(rig.provider())
    var releases = List[HostRef]()
    releases.append(id.copy())
    releases.append(HostRef("not an id: of any machine"))
    for i in range(len(releases)):
        var answer = rig.provider().release(releases[i])
        if not answer.is_refused():
            raise Error(
                String(
                    CASE,
                    ": the release of ",
                    releases[i],
                    " answers ",
                    answer,
                    ", not a refusal",
                )
            )
    var after = _snapshot(rig.provider())
    if not _same(after, before):
        _fail(CASE, "a release changes nothing")
    if not rig.provider().observe(id).is_present():
        _fail(CASE, "the machine is still present")


def registered_list_holds_every_machine_and_a_failure_is_an_error[
    R: RegisteredRig
](mut rig: R) raises:
    """A list holds every registered machine, a silent one included, and a
    list that fails (for a provider whose list can) is an error, never an empty
    list. Fails on a provider that lists only live machines, which would read a
    silent one as gone."""
    comptime CASE: StaticString = "registered_list_holds_every_machine_and_a_failure_is_an_error"
    rig.start_over()
    var live = rig.register("reg-a", Optional[String]())
    var silent = rig.register("reg-b", Optional[String]())
    rig.silence(silent)
    var listed = _snapshot(rig.provider())
    var found = List[HostRef]()
    for i in range(len(listed.held)):
        found.append(listed.held[i].id.copy())
    var ids = _sorted(found)
    var both = List[HostRef]()
    both.append(live^)
    both.append(silent^)
    var registered = _sorted(both)
    var same = len(ids) == len(registered)
    if same:
        for i in range(len(ids)):
            if ids[i] != registered[i]:
                same = False
    if not same:
        _fail(
            CASE,
            "the list holds every registered machine, silent ones included",
        )
    if rig.fail_list():
        var failed = _snapshot(rig.provider())
        if failed.ok:
            raise Error(
                String(
                    CASE,
                    ": a failed list answers Ok with ",
                    len(failed.held),
                    " machines",
                )
            )


def registered_observe_is_absent_only_after_removal[
    R: RegisteredRig
](mut rig: R) raises:
    """A read by id answers `Present` for a live machine, `Unknown` (never
    `Absent`) once it is silent, and `Absent` only once the operator has
    removed it; a machine never registered is `Absent`. Fails on a provider
    that frees a machine for being silent: silence is not proof that the work
    on it is gone."""
    comptime CASE: StaticString = "registered_observe_is_absent_only_after_removal"
    rig.start_over()
    var id = rig.register("reg-a", Optional[String]())
    if not rig.provider().observe(id).is_present():
        _fail(CASE, "a live machine is present")
    rig.silence(id)
    if rig.provider().observe(id) != Observed.Unknown():
        _fail(CASE, "a silent machine is Unknown")
    if rig.provider().is_gone(id):
        _fail(CASE, "a silent machine is not gone")
    rig.remove(id)
    if rig.provider().observe(id) != Observed.Absent():
        _fail(CASE, "a removed machine is absent")
    var never = HostRef("reg-never")
    if rig.provider().observe(never) != Observed.Absent():
        _fail(CASE, "a machine never registered is absent")


def _not_matched[
    R: RegisteredRig
](
    cname: StaticString,
    rig: R,
    name: String,
    instance: Optional[String],
) raises:
    if rig.provider().verify_instance(_hello(name, instance)):
        raise Error(
            String(
                cname,
                ": a hello of ",
                name,
                " with instance ",
                _debug_text(instance),
                " is not matched",
            )
        )


def registered_verify_instance_matches_only_a_bound_instance[
    R: RegisteredRig
](mut rig: R) raises:
    """A first hello is matched to a registered machine only by the instance
    id that machine is bound to: another instance id, none, a machine bound to
    no instance and a name never registered are all `None`. Fails on a provider
    that matches a hello by name alone."""
    comptime CASE: StaticString = "registered_verify_instance_matches_only_a_bound_instance"
    rig.start_over()
    var bound = rig.register("reg-a", Optional[String]("i-1"))
    _ = rig.register("reg-b", Optional[String]())
    var matched = rig.provider().verify_instance(
        _hello("reg-a", Optional[String]("i-1"))
    )
    if not (matched and matched.value() == bound):
        _fail(CASE, "the hello of the bound instance is matched")
    _not_matched(CASE, rig, "reg-a", Optional[String]("i-2"))
    _not_matched(CASE, rig, "reg-a", Optional[String]())
    _not_matched(CASE, rig, "reg-b", Optional[String]("i-1"))
    _not_matched(CASE, rig, "reg-never", Optional[String]("i-1"))


def registered_capacity_counts_machines_and_adds_none[
    R: RegisteredRig
](mut rig: R) raises:
    """With no machine the provider supplies none and can add none; it
    supplies each machine that registers, a silent one included, until the
    operator removes it, and never says it can add one. Fails on a provider
    that offers a launch, or stops counting a machine that is only silent."""
    comptime CASE: StaticString = "registered_capacity_counts_machines_and_adds_none"
    rig.start_over()
    if rig.provider().capacity() != _supplying(0):
        _fail(CASE, "an empty provider supplies nothing and can add none")
    var first = rig.register("reg-a", Optional[String]())
    var second = rig.register("reg-b", Optional[String]())
    if rig.provider().capacity() != _supplying(2):
        _fail(CASE, "two registered machines are supplied")
    rig.silence(second)
    if rig.provider().capacity() != _supplying(2):
        _fail(CASE, "a silent machine is still supplied")
    rig.remove(first)
    if rig.provider().capacity() != _supplying(1):
        _fail(CASE, "a removed machine is no longer supplied")


def _empty_catalog(answer: _CatalogAnswer) -> Bool:
    return answer.ok and len(answer.offers) == 0


def registered_catalog_is_empty_and_capabilities_follow_the_machines[
    R: RegisteredRig
](mut rig: R) raises:
    """The catalog is an empty answer, not an error, with machines or
    without; the capabilities are empty with no machine, and once one has
    registered they are exactly the operating system and architecture it
    reported. Fails on a provider whose catalog errors (an error means "not
    known", and a static provider knows it has nothing to launch), or whose
    capabilities do not follow what the machines reported: another operating
    system, or no architecture."""
    comptime CASE: StaticString = "registered_catalog_is_empty_and_capabilities_follow_the_machines"
    rig.start_over()
    if rig.provider().capabilities() != ProviderCaps():
        _fail(CASE, "with no machine there is no capability")
    if not _empty_catalog(_catalog_answer(rig.provider())):
        _fail(CASE, "the catalog is an empty answer, not an error")
    _ = rig.register("reg-a", Optional[String]())
    var platform = rig.platform()
    var caps = rig.provider().capabilities()
    if not _just(caps.os(), platform[0]):
        _fail(
            CASE, "the operating systems are the one the machine reported"
        )
    if not _just(caps.arch(), platform[1]):
        _fail(CASE, "the architectures are the one the machine reported")
    if not _empty_catalog(_catalog_answer(rig.provider())):
        _fail(CASE, "with a machine the catalog is still empty")
