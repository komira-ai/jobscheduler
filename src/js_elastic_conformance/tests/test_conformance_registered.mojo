# =============================================================================
# test_conformance_registered.mojo: the registered set of the conformance suite
# on a provider whose machines register themselves.
#
# The port of crates/js-elastic/tests/conformance_registered.rs. The stand-in
# that keeps every rule passes the whole set, and with one rule broken it fails
# exactly the case that pins that rule: the text a case raises starts with its
# name and the assertion's message, so each test also pins why the case failed.
# One flaw for each assertion a flaw can reach. The stand-in keeps its table
# behind an `ArcPointer`, so a copy of it is the same provider.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from js_types import Accelerator, ExecMode, IsaLevel, Model, ProviderId

from js_elastic import (
    AcquireId,
    AcquireRequest,
    Acquired,
    BlockTerms,
    BootStep,
    Capacity,
    CapacityProvider,
    Claim,
    Extra,
    Held,
    Hello,
    HostRef,
    HostStatus,
    NoEvents,
    Observed,
    Offer,
    PriceUnit,
    ProviderCaps,
    ProviderError,
    Purchase,
    Quota,
    ReadyCatalog,
    Reason,
    Refusal,
    RefusalCode,
    Released,
)

from js_elastic_conformance import (
    REGISTERED_CASE_COUNT,
    RegisteredRig,
    registered_acquire_is_refused_with_capacity,
    registered_capacity_counts_machines_and_adds_none,
    registered_catalog_is_empty_and_capabilities_follow_the_machines,
    registered_list_holds_every_machine_and_a_failure_is_an_error,
    registered_observe_is_absent_only_after_removal,
    registered_release_refuses_and_changes_nothing,
    registered_verify_instance_matches_only_a_bound_instance,
    run_all_registered,
)

comptime _NO_RAISE: StaticString = "<the case did not raise>"

# Which rule the stand-in breaks, if any.
comptime _NONE = 0
comptime _SAYS_CAN_LAUNCH = 1
comptime _LAUNCHES_ON_ACQUIRE = 2
comptime _REFUSES_AS_QUOTA = 3
comptime _ACQUIRE_BOOKS = 4
comptime _UNRESOLVED = 5
comptime _RELEASES_AS_GONE = 6
comptime _RELEASE_FORGETS = 7
comptime _RELEASE_SILENCES = 8
comptime _LISTS_ONLY_LIVE = 9
comptime _FAILED_LIST_EMPTY = 10
comptime _LIVE_UNKNOWN = 11
comptime _SILENCE_IS_ABSENT = 12
comptime _IS_GONE_SILENT = 13
comptime _REMOVED_PRESENT = 14
comptime _NEVER_UNKNOWN = 15
comptime _NO_MATCH = 16
comptime _MATCHES_BY_NAME = 17
comptime _MATCHES_NO_INSTANCE = 18
comptime _MATCHES_UNBOUND = 19
comptime _MATCHES_BY_INSTANCE = 20
comptime _OFFERS_A_LAUNCH = 21
comptime _CAN_ADD_AFTER_REGISTER = 22
comptime _UNDERCOUNTS = 23
comptime _SILENT_NOT_SUPPLIED = 24
comptime _REMOVED_STILL_SUPPLIED = 25
comptime _CAPS_WHEN_EMPTY = 26
comptime _CATALOG_FAILS = 27
comptime _CATALOG_FAILS_WITH_MACHINE = 28
comptime _WRONG_OS = 29
comptime _NO_ARCH = 30
comptime _ACQUIRE_GHOST = 31
comptime _ACQUIRE_RENAMES = 32
comptime _LISTS_REVERSED = 33

# The cases, by the number `_run` takes.
comptime _ACQUIRE = 0
comptime _RELEASE = 1
comptime _LIST = 2
comptime _OBSERVE = 3
comptime _VERIFY = 4
comptime _CAPACITY = 5
comptime _CATALOG = 6
comptime _ALL = 7


def _offer() -> Offer:
    return Offer(
        id="any",
        zone=Optional[String](),
        cpu_millis=1,
        memory_bytes=1,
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
    )


@fieldwise_init
struct _Machine(Copyable, Movable):
    """One registered machine of the stand-in."""

    var name: String
    var instance: Optional[String]
    var silent: Bool


struct _Table(Movable):
    """What the stand-in holds: its machines, the names the operator removed,
    and whether its next list fails."""

    var flaw: Int
    var machines: List[_Machine]
    var removed: List[String]
    var fail_next_list: Bool

    def __init__(out self, flaw: Int):
        self.flaw = flaw
        self.machines = List[_Machine]()
        self.removed = List[String]()
        self.fail_next_list = False

    def find(self, name: String) -> Int:
        for i in range(len(self.machines)):
            if self.machines[i].name == name:
                return i
        return -1

    def was_removed(self, name: String) -> Bool:
        for i in range(len(self.removed)):
            if self.removed[i] == name:
                return True
        return False

    def live(self) -> Int:
        var n = 0
        for i in range(len(self.machines)):
            if not self.machines[i].silent:
                n += 1
        return n


def _held(machine: _Machine) -> Held:
    return Held(
        id=HostRef(machine.name),
        acquire="",
        name=Optional[String](machine.name),
        offer="",
        zone=Optional[String](),
        status=HostStatus.Active(),
        ends_unix_seconds=Optional[UInt64](),
    )


struct Registered(CapacityProvider, Copyable, Movable):
    """A provider of registered machines, over a table the rig writes."""

    comptime Catalog = ReadyCatalog
    comptime Events = NoEvents

    var table: ArcPointer[_Table]

    def __init__(out self, flaw: Int):
        self.table = ArcPointer[_Table](_Table(flaw))

    def id(self) -> ProviderId:
        return ProviderId(_checked="registered")

    def can_launch(self) -> Bool:
        return self.table[].flaw == _SAYS_CAN_LAUNCH

    def capabilities(self) -> ProviderCaps:
        var flaw = self.table[].flaw
        if len(self.table[].machines) == 0 and flaw != _CAPS_WHEN_EMPTY:
            return ProviderCaps()
        var os = List[String]()
        os.append("macos" if flaw == _WRONG_OS else "linux")
        var arch = List[String]()
        if flaw != _NO_ARCH:
            arch.append("x86_64")
        return ProviderCaps.new(os, arch, List[Model](), False, False)

    def catalog(self) -> ReadyCatalog:
        var flaw = self.table[].flaw
        var fails = flaw == _CATALOG_FAILS or (
            flaw == _CATALOG_FAILS_WITH_MACHINE
            and len(self.table[].machines) > 0
        )
        if fails:
            return ReadyCatalog.failed(ProviderError("no catalog"))
        return ReadyCatalog.offers(List[Offer]())

    def capacity(self) -> Capacity:
        var flaw = self.table[].flaw
        var n = len(self.table[].machines)
        var supplied = n
        if flaw == _UNDERCOUNTS and n > 0:
            supplied = n - 1
        if flaw == _SILENT_NOT_SUPPLIED:
            supplied = self.table[].live()
        if flaw == _REMOVED_STILL_SUPPLIED:
            supplied = n + len(self.table[].removed)
        if flaw == _ACQUIRE_GHOST and self.table[].find("ghost") >= 0:
            supplied = n - 1
        var can_add = 0
        if flaw == _OFFERS_A_LAUNCH or (flaw == _CAN_ADD_AFTER_REGISTER and n > 0):
            can_add = 1
        return Capacity(
            supplied=UInt32(supplied), can_add=Optional[UInt32](UInt32(can_add))
        )

    def host_prep(self, offer: Offer) -> List[BootStep]:
        return List[BootStep]()

    def payload_limit(self) -> Int:
        return 0

    def acquire(self, request: AcquireRequest) -> Acquired:
        var flaw = self.table[].flaw
        if flaw == _LAUNCHES_ON_ACQUIRE:
            return Acquired.Accepted(
                Held(
                    id=HostRef("launched"),
                    acquire=request.acquire.as_str(),
                    name=Optional[String](request.name.as_str()),
                    offer=request.offer.id,
                    zone=Optional[String](),
                    status=HostStatus.Booting(),
                    ends_unix_seconds=Optional[UInt64](),
                ),
                List[Extra](),
            )
        if flaw == _ACQUIRE_BOOKS:
            self.table[].machines.append(
                _Machine("booked", Optional[String](), False)
            )
        if flaw == _ACQUIRE_GHOST and self.table[].find("ghost") < 0:
            self.table[].machines.append(
                _Machine("ghost", Optional[String](), False)
            )
        if flaw == _ACQUIRE_RENAMES and len(self.table[].machines) > 0:
            self.table[].machines[0].name = "renamed"
        var code = RefusalCode.Capacity
        if flaw == _REFUSES_AS_QUOTA:
            code = RefusalCode.Quota
        return Acquired.Refused(Refusal(code=code, reason=Reason.NotAllowed()))

    def list(self) raises ProviderError -> List[Held]:
        var listed = List[Held]()
        if self.table[].fail_next_list:
            self.table[].fail_next_list = False
            if self.table[].flaw != _FAILED_LIST_EMPTY:
                raise ProviderError("the list failed")
            return listed^
        for k in range(len(self.table[].machines)):
            var i = k
            if self.table[].flaw == _LISTS_REVERSED:
                i = len(self.table[].machines) - 1 - k
            var machine = self.table[].machines[i].copy()
            if self.table[].flaw == _LISTS_ONLY_LIVE and machine.silent:
                continue
            listed.append(_held(machine))
        return listed^

    def release(self, id: HostRef) -> Released:
        var flaw = self.table[].flaw
        var at = self.table[].find(id.as_str())
        if flaw == _RELEASES_AS_GONE:
            return Released.Gone()
        if at >= 0 and flaw == _RELEASE_FORGETS:
            _ = self.table[].machines.pop(at)
        if at >= 0 and flaw == _RELEASE_SILENCES:
            self.table[].machines[at].silent = True
        return Released.Refused(Claim.Foreign)

    def unresolved(self) -> List[AcquireId]:
        var stuck = List[AcquireId]()
        if self.table[].flaw == _UNRESOLVED:
            stuck.append(AcquireId(_checked="stuck"))
        return stuck^

    def observe(self, id: HostRef) -> Observed:
        var flaw = self.table[].flaw
        var name = id.as_str()
        var at = self.table[].find(name)
        if at < 0:
            if flaw == _REMOVED_PRESENT and self.table[].was_removed(name):
                return Observed.Present(HostStatus.Active())
            if flaw == _NEVER_UNKNOWN and not self.table[].was_removed(name):
                return Observed.Unknown()
            return Observed.Absent()
        if not self.table[].machines[at].silent:
            if flaw == _LIVE_UNKNOWN:
                return Observed.Unknown()
            return Observed.Present(HostStatus.Active())
        if flaw == _SILENCE_IS_ABSENT:
            return Observed.Absent()
        return Observed.Unknown()

    def is_gone(self, id: HostRef) -> Bool:
        var at = self.table[].find(id.as_str())
        if self.table[].flaw == _IS_GONE_SILENT:
            if at >= 0 and self.table[].machines[at].silent:
                return True
        return self.observe(id).is_absent()

    def verify_instance(self, hello: Hello) -> Optional[HostRef]:
        var flaw = self.table[].flaw
        if flaw == _NO_MATCH:
            return Optional[HostRef]()
        var at = self.table[].find(hello.name)
        if flaw == _MATCHES_BY_INSTANCE and hello.instance_id:
            for i in range(len(self.table[].machines)):
                var bound = self.table[].machines[i].instance.copy()
                if bound and bound.value() == hello.instance_id.value():
                    return Optional[HostRef](
                        HostRef(self.table[].machines[i].name)
                    )
        if at < 0:
            return Optional[HostRef]()
        var machine = self.table[].machines[at].copy()
        var matched = False
        if machine.instance and hello.instance_id:
            matched = machine.instance.value() == hello.instance_id.value()
        if flaw == _MATCHES_BY_NAME:
            matched = True
        if flaw == _MATCHES_NO_INSTANCE and not hello.instance_id:
            matched = True
        if flaw == _MATCHES_UNBOUND and not machine.instance:
            matched = True
        if matched:
            return Optional[HostRef](HostRef(machine.name))
        return Optional[HostRef]()


struct StandInRig(RegisteredRig, Movable):
    """The rig of the stand-in: it writes the stand-in's table directly. With
    `lists_can_fail` off it says its list cannot fail, as a provider that
    answers from memory."""

    comptime P = Registered

    var stand_in: Registered
    var lists_can_fail: Bool

    def __init__(out self, flaw: Int, lists_can_fail: Bool = True):
        self.stand_in = Registered(flaw)
        self.lists_can_fail = lists_can_fail

    def provider(self) raises -> Registered:
        return self.stand_in.copy()

    def start_over(mut self) raises:
        var flaw = self.stand_in.table[].flaw
        self.stand_in.table[] = _Table(flaw)

    def register(
        mut self, name: String, instance: Optional[String]
    ) raises -> HostRef:
        self.stand_in.table[].machines.append(
            _Machine(name, instance.copy(), False)
        )
        return HostRef(name)

    def platform(self) raises -> Tuple[String, String]:
        return ("linux", "x86_64")

    def silence(mut self, id: HostRef) raises:
        var at = self.stand_in.table[].find(id.as_str())
        if at >= 0:
            self.stand_in.table[].machines[at].silent = True

    def remove(mut self, id: HostRef) raises:
        var at = self.stand_in.table[].find(id.as_str())
        if at >= 0:
            _ = self.stand_in.table[].machines.pop(at)
            self.stand_in.table[].removed.append(id.as_str())

    def fail_list(mut self) raises -> Bool:
        self.stand_in.table[].fail_next_list = self.lists_can_fail
        return self.lists_can_fail


def _run[R: RegisteredRig](mut rig: R, which: Int) -> String:
    """The text a case raises on `rig` (`_ALL`: the whole set), or
    `_NO_RAISE`."""
    try:
        if which == _ACQUIRE:
            registered_acquire_is_refused_with_capacity(rig)
        elif which == _RELEASE:
            registered_release_refuses_and_changes_nothing(rig)
        elif which == _LIST:
            registered_list_holds_every_machine_and_a_failure_is_an_error(rig)
        elif which == _OBSERVE:
            registered_observe_is_absent_only_after_removal(rig)
        elif which == _VERIFY:
            registered_verify_instance_matches_only_a_bound_instance(rig)
        elif which == _CAPACITY:
            registered_capacity_counts_machines_and_adds_none(rig)
        elif which == _CATALOG:
            registered_catalog_is_empty_and_capabilities_follow_the_machines(
                rig
            )
        else:
            _ = run_all_registered(rig)
        return String(_NO_RAISE)
    except e:
        return String(e)


def _case_name(which: Int) -> String:
    var names = List[String]()
    names.append("registered_acquire_is_refused_with_capacity")
    names.append("registered_release_refuses_and_changes_nothing")
    names.append("registered_list_holds_every_machine_and_a_failure_is_an_error")
    names.append("registered_observe_is_absent_only_after_removal")
    names.append("registered_verify_instance_matches_only_a_bound_instance")
    names.append("registered_capacity_counts_machines_and_adds_none")
    names.append(
        "registered_catalog_is_empty_and_capabilities_follow_the_machines"
    )
    return names[which]


def _text_of(flaw: Int, which: Int) raises -> String:
    var rig = StandInRig(flaw)
    return _run(rig, which)


def _fails(flaw: Int, which: Int, message: String) raises:
    """The case `which` raises, on the stand-in with `flaw`, its own name and
    then `message`."""
    var expected = _case_name(which) + ": " + message
    var text = _text_of(flaw, which)
    assert_true(
        text.startswith(expected),
        "expected a failure starting `" + expected + "`, got `" + text + "`",
    )


def test_the_registered_set_passes_a_provider_that_keeps_its_rules() raises:
    """Every case of the registered set passes a provider of registered
    machines that keeps every rule, whether or not its list can fail, alone and
    through `run_all_registered`, which reports each case as run; catches a
    case that fails a provider keeping the rules, and an entry point that
    skips a case."""
    var can_fail = List[Bool]()
    can_fail.append(True)
    can_fail.append(False)
    for k in range(len(can_fail)):
        for which in range(_ALL):
            var alone = StandInRig(_NONE, can_fail[k])
            assert_equal(_run(alone, which), String(_NO_RAISE))
        var rig = StandInRig(_NONE, can_fail[k])
        assert_equal(run_all_registered(rig), REGISTERED_CASE_COUNT)
        assert_equal(REGISTERED_CASE_COUNT, 7)
        assert_false(rig.provider().can_launch())
        assert_equal(rig.provider().id().as_str(), "registered")
        assert_equal(len(rig.provider().host_prep(_offer())), 0)
        assert_equal(rig.provider().payload_limit(), 0)
        assert_equal(len(rig.provider().unresolved()), 0)
        assert_equal(len(rig.provider().checks()), 0)


def test_the_acquire_case_fails_on_a_provider_that_launches() raises:
    """The acquire case fails, naming the answer, on a provider of registered
    machines that launches on acquire."""
    _fails(
        _LAUNCHES_ON_ACQUIRE,
        _ACQUIRE,
        "an acquire of a provider that cannot launch answers Accepted",
    )


def test_the_release_case_fails_on_a_provider_that_releases_a_registered_machine() raises:
    """The release case fails on a provider that answers a release of a
    registered machine as gone."""
    _fails(
        _RELEASES_AS_GONE,
        _RELEASE,
        "the release of reg-a answers Gone, not a refusal",
    )


def test_the_list_case_fails_on_a_provider_that_lists_only_live_machines() raises:
    """The list case fails on a provider that leaves silent machines out of
    its list."""
    _fails(
        _LISTS_ONLY_LIVE,
        _LIST,
        "the list holds every registered machine, silent ones included",
    )


def test_the_observe_case_fails_on_a_provider_that_reads_silence_as_absence() raises:
    """The observe case fails on a provider that reads a silent machine as
    absent, which would free what is booked on it."""
    _fails(_SILENCE_IS_ABSENT, _OBSERVE, "a silent machine is Unknown")


def test_the_verify_case_fails_on_a_provider_that_matches_by_name() raises:
    """The verify case fails on a provider that matches a hello by its name
    alone."""
    _fails(
        _MATCHES_BY_NAME,
        _VERIFY,
        'a hello of reg-a with instance Some("i-2") is not matched',
    )


def test_the_capacity_case_fails_on_a_provider_that_offers_a_launch() raises:
    """The capacity case fails on a provider that says it could add a
    machine."""
    _fails(
        _OFFERS_A_LAUNCH,
        _CAPACITY,
        "an empty provider supplies nothing and can add none",
    )


def test_the_catalog_case_fails_on_a_provider_whose_catalog_errors() raises:
    """The catalog case fails on a provider whose catalog is an error."""
    _fails(
        _CATALOG_FAILS, _CATALOG, "the catalog is an empty answer, not an error"
    )


def test_the_capability_case_fails_on_a_provider_that_reports_another_os() raises:
    """The capability case fails on a provider whose capabilities name an
    operating system the machine did not report."""
    _fails(
        _WRONG_OS,
        _CATALOG,
        "the operating systems are the one the machine reported",
    )


def test_the_capability_case_fails_on_a_provider_that_drops_the_arch() raises:
    """The capability case fails on a provider whose capabilities leave out
    the architecture the machine reported."""
    _fails(
        _NO_ARCH, _CATALOG, "the architectures are the one the machine reported"
    )


def test_the_registered_set_stops_at_the_first_case_that_fails() raises:
    """`run_all_registered` raises the text of the first case a provider
    fails; catches an entry point that swallows a failure or counts a failed
    case as run."""
    var first = _text_of(_LAUNCHES_ON_ACQUIRE, _ALL)
    assert_true(first.startswith(_case_name(_ACQUIRE) + ": "), first)
    var last = _text_of(_NO_ARCH, _ALL)
    assert_true(last.startswith(_case_name(_CATALOG) + ": "), last)


def test_the_acquire_case_fails_on_each_way_an_acquire_is_not_refused() raises:
    """The acquire case fails on a provider that says it can launch, launches
    on acquire, answers a quota, books a machine for the acquire, or leaves an
    unresolved call; catches a provider that launches, or answers another code
    (the caller falls through to its next provider on capacity only)."""
    var c = _ACQUIRE
    _fails(_SAYS_CAN_LAUNCH, c, "a provider of registered machines says it cannot launch")
    _fails(
        _LAUNCHES_ON_ACQUIRE,
        c,
        "an acquire of a provider that cannot launch answers Accepted",
    )
    _fails(
        _REFUSES_AS_QUOTA,
        c,
        "an acquire of a provider that cannot launch answers Refused",
    )
    _fails(_ACQUIRE_BOOKS, c, "an acquire changes nothing")
    _fails(_UNRESOLVED, c, "a refused acquire leaves no unresolved call")


def test_the_acquire_and_list_cases_compare_whole_snapshots_and_sort_the_list() raises:
    """An acquire that adds a machine the count does not show, or renames one,
    fails the acquire case with `an acquire changes nothing`, and a list that
    answers in reverse order still passes the list case; catches a comparison
    that checks the count alone, and a list case that depends on order."""
    _fails(_ACQUIRE_GHOST, _ACQUIRE, "an acquire changes nothing")
    _fails(_ACQUIRE_RENAMES, _ACQUIRE, "an acquire changes nothing")
    assert_equal(_text_of(_LISTS_REVERSED, _LIST), String(_NO_RAISE))


def test_the_release_case_fails_on_each_way_a_release_changes_a_machine() raises:
    """The release case fails on a provider that answers a release of a
    registered machine as gone, forgets the machine on it, or silences it;
    catches a provider that gives a machine back on a release, which only the
    operator does."""
    var c = _RELEASE
    _fails(
        _RELEASES_AS_GONE,
        c,
        "the release of reg-a answers Gone, not a refusal",
    )
    _fails(_RELEASE_FORGETS, c, "a release changes nothing")
    _fails(_RELEASE_SILENCES, c, "the machine is still present")


def test_the_list_case_fails_on_each_way_a_list_loses_a_machine() raises:
    """The list case fails on a provider that leaves silent machines out of
    its list, and on one whose failed list is an empty list; catches a silent
    machine read as gone and a failure read as an empty account."""
    var c = _LIST
    _fails(
        _LISTS_ONLY_LIVE,
        c,
        "the list holds every registered machine, silent ones included",
    )
    _fails(_FAILED_LIST_EMPTY, c, "a failed list answers")


def test_the_observe_case_fails_on_each_way_silence_or_removal_is_misread() raises:
    """The observe case fails on a provider that reads a live machine as
    unknown, a silent one as absent or gone, a removed one as present, or a
    machine never registered as unknown; catches a provider that frees a
    machine for being silent."""
    var c = _OBSERVE
    _fails(_LIVE_UNKNOWN, c, "a live machine is present")
    _fails(_SILENCE_IS_ABSENT, c, "a silent machine is Unknown")
    _fails(_IS_GONE_SILENT, c, "a silent machine is not gone")
    _fails(_REMOVED_PRESENT, c, "a removed machine is absent")
    _fails(_NEVER_UNKNOWN, c, "a machine never registered is absent")


def test_the_verify_case_fails_on_each_way_a_hello_is_matched_too_loosely() raises:
    """The verify case fails on a provider that matches nothing, matches a
    hello by its name alone, matches one without an instance id, matches a
    machine bound to no instance, or matches by instance id alone; catches a
    provider that matches a hello it should refuse."""
    var c = _VERIFY
    _fails(_NO_MATCH, c, "the hello of the bound instance is matched")
    _fails(_MATCHES_BY_NAME, c, 'a hello of reg-a with instance Some("i-2") is not matched')
    _fails(_MATCHES_NO_INSTANCE, c, "a hello of reg-a with instance None is not matched")
    _fails(_MATCHES_UNBOUND, c, 'a hello of reg-b with instance Some("i-1") is not matched')
    _fails(_MATCHES_BY_INSTANCE, c, 'a hello of reg-b with instance Some("i-1") is not matched')


def test_the_capacity_case_fails_on_each_way_the_count_drifts() raises:
    """The capacity case fails on a provider that says it could add a machine,
    undercounts, stops counting a silent machine, or keeps counting a removed
    one; catches a provider that offers a launch or counts the wrong
    machines."""
    var c = _CAPACITY
    _fails(
        _OFFERS_A_LAUNCH,
        c,
        "an empty provider supplies nothing and can add none",
    )
    _fails(
        _CAN_ADD_AFTER_REGISTER, c, "two registered machines are supplied"
    )
    _fails(_UNDERCOUNTS, c, "two registered machines are supplied")
    _fails(_SILENT_NOT_SUPPLIED, c, "a silent machine is still supplied")
    _fails(
        _REMOVED_STILL_SUPPLIED, c, "a removed machine is no longer supplied"
    )


def test_the_catalog_case_fails_on_each_way_the_catalog_or_capabilities_drift() raises:
    """The catalog case fails on a provider whose catalog is an error (with a
    machine or without), whose capabilities are not empty with no machine,
    name another operating system, or leave out the architecture; catches a
    capability table that does not follow the machines."""
    var c = _CATALOG
    _fails(_CAPS_WHEN_EMPTY, c, "with no machine there is no capability")
    _fails(
        _CATALOG_FAILS, c, "the catalog is an empty answer, not an error"
    )
    _fails(
        _WRONG_OS,
        c,
        "the operating systems are the one the machine reported",
    )
    _fails(_NO_ARCH, c, "the architectures are the one the machine reported")
    _fails(
        _CATALOG_FAILS_WITH_MACHINE,
        c,
        "with a machine the catalog is still empty",
    )


def main() raises:
    test_the_registered_set_passes_a_provider_that_keeps_its_rules()
    test_the_acquire_case_fails_on_a_provider_that_launches()
    test_the_release_case_fails_on_a_provider_that_releases_a_registered_machine()
    test_the_list_case_fails_on_a_provider_that_lists_only_live_machines()
    test_the_observe_case_fails_on_a_provider_that_reads_silence_as_absence()
    test_the_verify_case_fails_on_a_provider_that_matches_by_name()
    test_the_capacity_case_fails_on_a_provider_that_offers_a_launch()
    test_the_catalog_case_fails_on_a_provider_whose_catalog_errors()
    test_the_capability_case_fails_on_a_provider_that_reports_another_os()
    test_the_capability_case_fails_on_a_provider_that_drops_the_arch()
    test_the_registered_set_stops_at_the_first_case_that_fails()
    test_the_acquire_case_fails_on_each_way_an_acquire_is_not_refused()
    test_the_acquire_and_list_cases_compare_whole_snapshots_and_sort_the_list()
    test_the_release_case_fails_on_each_way_a_release_changes_a_machine()
    test_the_list_case_fails_on_each_way_a_list_loses_a_machine()
    test_the_observe_case_fails_on_each_way_silence_or_removal_is_misread()
    test_the_verify_case_fails_on_each_way_a_hello_is_matched_too_loosely()
    test_the_capacity_case_fails_on_each_way_the_count_drifts()
    test_the_catalog_case_fails_on_each_way_the_catalog_or_capabilities_drift()
    print("test_conformance_registered: PASS")
