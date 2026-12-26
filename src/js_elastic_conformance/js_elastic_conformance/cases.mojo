# =============================================================================
# cases.mojo: the cases every `CapacityProvider` passes, one per rule of the
# contract, generic over a `Rig` that the provider's package writes: the rig
# puts the provider's cloud (a fake of it) in a named state and hands over the
# provider under test.
#
# The port of `crates/js-elastic/src/conformance.rs`. A case raises an `Error`
# when the provider breaks the rule; its text starts with the case's name.
# =============================================================================

from async_api.token import CancellationToken

from js_elastic import (
    AcquireId,
    AcquireRequest,
    Acquired,
    CapacityProvider,
    Claim,
    Held,
    Hello,
    HostName,
    HostRef,
    HostStatus,
    Observed,
    Offer,
    RefusalCode,
    Released,
    SchedulerId,
    SignedIdentity,
    block_on,
)

comptime OTHER_SCHEDULER: StaticString = "another-scheduler"
"""The scheduler whose machine `Rig.foreign_machine_exists` makes."""

comptime FOREIGN_ACQUIRE: StaticString = "foreign-acquire"
"""The acquire id the other scheduler's machine was launched for."""


trait Rig(Movable, Deinitable):
    """A provider under test and the fake cloud under it, which a case puts in
    a named state.

    "The cloud" is what the provider calls: an in-memory API for a provider
    over one, the provider itself for a fake that is its own cloud."""

    comptime P: CapacityProvider

    def provider(self) raises -> Self.P:
        """The provider under test, as the rig holds it now."""
        ...

    def scheduler(self) raises -> SchedulerId:
        """The scheduler the provider launches for."""
        ...

    def request(self, acquire: AcquireId) raises -> AcquireRequest:
        """An acquire of `acquire` for an offer of the provider's catalog,
        named as `HostName.derive` names it for `Rig.scheduler`, that the
        provider launches when its cloud has room."""
        ...

    def make_room(mut self, machines: UInt32) raises:
        """Starts over: an empty cloud with room for `machines` launches and
        nothing scripted, and a provider that remembers nothing and, if it
        bounds the machines it holds (a `max_machines` or a quota), bounds
        them to `machines`. Every case begins here."""
        ...

    def refuse_next(mut self, code: RefusalCode) raises:
        """The cloud refuses the next launch with the error that means `code`
        in its own terms (no capacity, a quota, a request that does not fit, a
        request it denies), and launches nothing."""
        ...

    def lose_next_answer_that_landed(mut self) raises:
        """The next launch takes effect, and its answer is lost (a timeout or
        a reset)."""
        ...

    def lose_next_answer_that_did_not_land(mut self) raises:
        """The next call the provider sends to the cloud, of any kind, gets no
        answer (a timeout) and takes no effect."""
        ...

    def lose_next_launch_that_did_not_land(mut self) raises:
        """The next launch request itself gets no answer (a timeout) and takes
        no effect; the calls the provider makes before it work."""
        ...

    def fail_read_after_next_terminate(mut self) raises:
        """The next terminate takes effect, and the read of the machine the
        provider makes after it gets no answer (a timeout)."""
        ...

    def foreign_machine_exists(mut self) raises -> List[HostRef]:
        """Two machines appear in the same account that this scheduler did not
        launch: one that `OTHER_SCHEDULER` launched for `FOREIGN_ACQUIRE`
        (named and marked as that scheduler marks its own), and one with no
        marks and no name. Returns their references, the other scheduler's
        first."""
        ...

    def fail_list(mut self) raises:
        """The cloud fails the next list."""
        ...

    def forget(mut self, id: HostRef) raises:
        """The cloud drops the machine `id`: a read of it by id answers that
        it does not exist."""
        ...

    def throttle_reads(mut self) raises:
        """The cloud throttles the next read of one machine by id (a 429)."""
        ...

    def outwait_unresolved(mut self) raises:
        """Time passes beyond the provider's hold on calls that got no answer,
        so that an acquire held back for one is asked of the cloud again."""
        ...

    def launches(self) raises -> Int:
        """How many machines the cloud has launched since `Rig.make_room`."""
        ...

    def terminates(self) raises -> Int:
        """How many terminate calls have reached the cloud since
        `Rig.make_room`."""
        ...


def run_all[R: Rig](mut rig: R) raises:
    """Runs every case against `rig`, in the order of the contract."""
    acquire_is_idempotent_on_the_acquire_id(rig)
    accepted_means_launched_not_ready(rig)
    refused_codes_are_the_plain_constants(rig)
    unknown_never_launches_twice_and_never_frees(rig)
    unknown_when_the_answer_did_not_land_does_not_free_a_booking(rig)
    an_acquire_that_did_not_land_launches_once_when_retried(rig)
    release_terminates_then_reads_back(rig)
    release_of_a_foreign_reference_sends_nothing(rig)
    list_returns_only_machines_tagged_by_this_scheduler(rig)
    a_failed_list_is_an_error_not_an_empty_list(rig)
    observe_says_absent_only_after_an_explicit_not_found(rig)
    verify_instance_rejects_a_foreign_hello(rig)
    capacity_counts_what_it_supplied(rig)
    capabilities_cover_every_offer_the_catalog_returns(rig)


def _acquire_id(text: String) raises -> AcquireId:
    return AcquireId.new(text)


def _fail(cname: StaticString, text: String) raises:
    raise Error(String(cname, ": ", text))


def _accepted(cname: StaticString, answer: Acquired) raises -> Held:
    """The machine of an answer that must be `Acquired.Accepted`."""
    if not answer.is_accepted():
        raise Error(
            String(
                cname,
                ": an acquire the cloud has room for answers ",
                answer,
                ", not Accepted",
            )
        )
    return answer.held.value().copy()


def _machine_of(answer: Acquired) -> Optional[HostRef]:
    """The machine an answer names, when it is `Acquired.Accepted`."""
    if not answer.is_accepted():
        return Optional[HostRef]()
    return Optional[HostRef](answer.held.value().id.copy())


def _refusal_of(answer: Acquired) -> Optional[RefusalCode]:
    """The constant of an answer, when it is `Acquired.Refused`."""
    if not answer.is_refused():
        return Optional[RefusalCode]()
    return Optional[RefusalCode](answer.refusal.value().code)


def _launch[
    R: Rig
](cname: StaticString, rig: R, acquire: String) raises -> Held:
    """Launches the machine of `acquire`, which must be accepted."""
    var answer = rig.provider().acquire(rig.request(_acquire_id(acquire)))
    return _accepted(cname, answer)


def _hello(name: String) -> Hello:
    """A hello with the name `name` and no instance id."""
    return Hello(
        name=name,
        instance_id=Optional[String](),
        identity=Optional[SignedIdentity](),
    )


def _list_or_empty[P: CapacityProvider](provider: P) -> List[Held]:
    """The machines of a list, or none when the list fails."""
    try:
        return provider.list()
    except e:
        return List[Held]()


def _list_count[P: CapacityProvider](provider: P) -> Int:
    """How many machines a list holds, -1 when the list fails."""
    try:
        return len(provider.list())
    except e:
        return -1


struct _CatalogAnswer(Copyable, Movable):
    """What awaiting a catalog gave: its offers, or the error."""

    var ok: Bool
    var offers: List[Offer]
    var error: String

    def __init__(out self, ok: Bool, var offers: List[Offer], error: String):
        self.ok = ok
        self.offers = offers^
        self.error = error


def _catalog_answer[P: CapacityProvider](provider: P) -> _CatalogAnswer:
    try:
        var offers = block_on(provider.catalog(), CancellationToken.never())
        return _CatalogAnswer(True, offers^, String())
    except e:
        return _CatalogAnswer(False, List[Offer](), String(e))


def _or_zero(value: Optional[UInt32]) -> UInt32:
    if value:
        return value.value()
    return 0


def _debug_u32(value: Optional[UInt32]) -> String:
    """The text of a `Some` bound; it is only asked for after `_can_add_is`
    found the bound to be `Some`."""
    return String("Some(", value.value(), ")")


def _can_add_is(value: Optional[UInt32], bound: UInt32) -> Bool:
    """Whether `value` is `Some(bound)` or `None`."""
    if not value:
        return True
    return value.value() == bound


def acquire_is_idempotent_on_the_acquire_id[R: Rig](mut rig: R) raises:
    """Two acquires with one id answer `Accepted` with the same machine and
    the cloud launches once. Fails on a provider that launches on the retry,
    or derives a new name for it."""
    comptime CASE: StaticString = "acquire_is_idempotent_on_the_acquire_id"
    rig.make_room(2)
    if not rig.provider().can_launch():
        _fail(CASE, "a provider that launches says it can")
    var request = rig.request(_acquire_id("idempotent"))
    var first = _accepted(CASE, rig.provider().acquire(request))
    var second = _accepted(CASE, rig.provider().acquire(request))
    if first.id != second.id:
        _fail(CASE, "a retry answers the machine of the first acquire")
    var name = Optional[String](request.name.as_str())
    if not (first.name == name and second.name == name):
        _fail(CASE, "both answers carry the name the request gave")
    if rig.launches() != 1:
        _fail(CASE, "the cloud launched once")


def accepted_means_launched_not_ready[R: Rig](mut rig: R) raises:
    """Right after `Accepted` the machine is booting, not up, and the first
    hello of its agent is matched to it by name alone and by name and instance
    id. Fails on a provider whose `Accepted` waits for readiness, or whose
    match needs a registered host."""
    comptime CASE: StaticString = "accepted_means_launched_not_ready"
    rig.make_room(1)
    var request = rig.request(_acquire_id("not-ready"))
    var held = _accepted(CASE, rig.provider().acquire(request))
    if held.status != HostStatus.Booting():
        _fail(CASE, "an accepted machine is booting")
    if rig.provider().observe(held.id) != Observed.Present(
        HostStatus.Booting()
    ):
        _fail(CASE, "a read of it by id finds it booting")
    var name = request.name.as_str()
    var by_name = rig.provider().verify_instance(_hello(name))
    if not (by_name and by_name.value() == held.id):
        _fail(CASE, "the first hello by its name is matched to it")
    var with_id = _hello(name)
    with_id.instance_id = Optional[String](held.id.as_str())
    var by_id = rig.provider().verify_instance(with_id)
    if not (by_id and by_id.value() == held.id):
        _fail(
            CASE,
            "the first hello by its name and instance id is matched to it",
        )


def refused_codes_are_the_plain_constants[R: Rig](mut rig: R) raises:
    """Each refusal of the cloud is answered `Refused` with exactly its
    constant, and nothing is launched. Fails on a provider that reports one
    constant as another, such as a quota as capacity (the caller falls through
    to another option on capacity, and passes over the instance type on
    quota)."""
    comptime CASE: StaticString = "refused_codes_are_the_plain_constants"
    var codes: List[RefusalCode] = [
        RefusalCode.Capacity,
        RefusalCode.Quota,
        RefusalCode.Shape,
        RefusalCode.Denied,
    ]
    for i in range(len(codes)):
        var code = codes[i]
        rig.make_room(1)
        rig.refuse_next(code)
        var answer = rig.provider().acquire(
            rig.request(_acquire_id("refused"))
        )
        var got = _refusal_of(answer)
        if not (got and got.value() == code):
            raise Error(
                String(
                    CASE,
                    ": a refusal for ",
                    code,
                    " answers ",
                    answer,
                )
            )
        if rig.launches() != 0:
            raise Error(String(CASE, ": a ", code, " refusal launches nothing"))
        if rig.provider().capacity().supplied != 0:
            raise Error(
                String(CASE, ": a ", code, " refusal supplies nothing")
            )


def unknown_never_launches_twice_and_never_frees[R: Rig](mut rig: R) raises:
    """An acquire whose launch landed and whose answer was lost answers
    `Unknown`; a retry with the same id answers `Deferred` or `Accepted` with
    the machine that exists, and the cloud launched once. A release that gets
    no answer is `Unknown` and leaves the machine present and counted. Fails
    on a provider that retries an `Unknown` as a fresh launch, or reads it as
    gone."""
    comptime CASE: StaticString = "unknown_never_launches_twice_and_never_frees"
    rig.make_room(2)
    var request = rig.request(_acquire_id("lost-landed"))
    rig.lose_next_answer_that_landed()
    var lost = rig.provider().acquire(request)
    if lost != Acquired.Unknown():
        _fail(CASE, "a lost answer is Unknown")
    var retry = rig.provider().acquire(request)
    if not (retry.is_deferred() or retry.is_accepted()):
        raise Error(
            String(CASE, ": the retry of an Unknown answers ", retry)
        )
    if rig.launches() != 1:
        _fail(CASE, "the retry launched nothing")
    var listed = _list_or_empty(rig.provider())
    var name = Optional[String](request.name.as_str())
    var landed = List[Held]()
    for i in range(len(listed)):
        if listed[i].name == name:
            landed.append(listed[i].copy())
    if len(landed) != 1:
        _fail(CASE, "the landed machine is listed once")
    var existing = landed[0].id.copy()
    var answered = _machine_of(retry)
    if answered and answered.value() != existing:
        raise Error(
            String(
                CASE,
                ": an accepted retry answers the machine that exists, not ",
                retry,
            )
        )

    rig.lose_next_answer_that_did_not_land()
    if rig.provider().release(existing) != Released.Unknown():
        _fail(CASE, "a release that gets no answer is Unknown")
    if not rig.provider().observe(existing).is_present():
        _fail(CASE, "after an Unknown release the machine is present")
    if rig.provider().capacity().supplied != 1:
        _fail(CASE, "after an Unknown release the machine is still supplied")


def unknown_when_the_answer_did_not_land_does_not_free_a_booking[
    R: Rig
](mut rig: R) raises:
    """A read by id of a booked machine that times out is `Unknown`, never
    `Absent`, the next read finds the machine again, and it is still supplied.
    Fails on a provider that reads a timeout as not-found."""
    comptime CASE: StaticString = "unknown_when_the_answer_did_not_land_does_not_free_a_booking"
    rig.make_room(2)
    var booked = _launch(CASE, rig, "booked")
    rig.lose_next_answer_that_did_not_land()
    if rig.provider().observe(booked.id) != Observed.Unknown():
        _fail(CASE, "a read that times out is Unknown")
    if not rig.provider().observe(booked.id).is_present():
        _fail(CASE, "the next read finds the machine")
    if rig.provider().capacity().supplied != 1:
        _fail(CASE, "the booked machine is still supplied")


def an_acquire_that_did_not_land_launches_once_when_retried[
    R: Rig
](mut rig: R) raises:
    """An acquire whose call timed out without effect answers `Unknown` (or
    `Deferred`, for a provider whose timed-out call came before the launch) and
    launches nothing; once the provider's hold on it has passed, an acquire
    with the same id launches exactly once, and a further one answers that
    machine. Fails on a provider that reads a timed-out acquire as launched,
    or launches twice once it is retried."""
    comptime CASE: StaticString = "an_acquire_that_did_not_land_launches_once_when_retried"
    rig.make_room(1)
    var request = rig.request(_acquire_id("did-not-land"))
    rig.lose_next_launch_that_did_not_land()
    var answer = rig.provider().acquire(request)
    if answer != Acquired.Unknown():
        _fail(CASE, "a launch that timed out is Unknown")
    if rig.launches() != 0:
        _fail(CASE, "the timed-out launch made nothing")
    var held_back = rig.provider().capacity()
    if held_back.supplied != 0 or _or_zero(held_back.can_add) != 0:
        raise Error(
            String(
                CASE,
                ": the unanswered launch keeps its room, ",
                held_back,
            )
        )
    var early = rig.provider().acquire(request)
    if not early.is_deferred():
        raise Error(
            String(CASE, ": a retry within the hold is deferred, not ", early)
        )
    if rig.launches() != 0:
        _fail(CASE, "the early retry launched nothing")
    rig.outwait_unresolved()
    var launched = _accepted(CASE, rig.provider().acquire(request))
    if rig.launches() != 1:
        _fail(CASE, "the retry after the hold launched once")
    var again = _accepted(CASE, rig.provider().acquire(request))
    if again.id != launched.id:
        _fail(CASE, "a further acquire answers that machine")
    if rig.launches() != 1:
        _fail(CASE, "and launches nothing")


def _read_back_agrees(released: Released, observed: Observed) -> Bool:
    """Whether a release and the read after it agree: terminating,
    terminated or gone."""
    if released.is_terminating() and observed.is_present():
        if released.status == HostStatus.Terminating():
            return observed.status == HostStatus.Terminating()
        if released.status == HostStatus.Terminated():
            return observed.status == HostStatus.Terminated()
        return False
    return released.is_gone() and observed.is_absent()


def release_terminates_then_reads_back[R: Rig](mut rig: R) raises:
    """A release terminates the machine and reports what a read after the
    terminate found: when that read gets no answer the release is `Unknown`,
    whatever the terminate said; when it works, a read by id afterwards agrees
    with what the release reported, and the machine is terminating, terminated
    or absent, never still up. Fails on a provider that reports from the
    terminate call alone."""
    comptime CASE: StaticString = "release_terminates_then_reads_back"
    rig.make_room(2)
    var unread = _launch(CASE, rig, "unread")
    rig.fail_read_after_next_terminate()
    var answer = rig.provider().release(unread.id)
    if answer != Released.Unknown():
        _fail(
            CASE,
            (
                "a release whose read after the terminate got no answer is"
                " Unknown"
            ),
        )
    var held = _launch(CASE, rig, "released")
    var released = rig.provider().release(held.id)
    var observed = rig.provider().observe(held.id)
    if not _read_back_agrees(released, observed):
        raise Error(
            String(
                CASE,
                ": a release that answers ",
                released,
                " is followed by a read of ",
                observed,
                "; it must be terminating, terminated or gone, and the read"
                " must agree",
            )
        )
    if rig.terminates() != 2:
        _fail(CASE, "each release sent one terminate")


def release_of_a_foreign_reference_sends_nothing[R: Rig](mut rig: R) raises:
    """A release of a reference that is not one of this provider's machines
    (text that is no id of it, another scheduler's machine, a machine with no
    marks) answers `Refused(Foreign)`, and no terminate reaches the cloud.
    Fails on a provider that sends a foreign id to the cloud."""
    comptime CASE: StaticString = "release_of_a_foreign_reference_sends_nothing"
    rig.make_room(1)
    _ = _launch(CASE, rig, "ours")
    var foreign = rig.foreign_machine_exists()
    foreign.append(HostRef("not an id: of any machine"))
    for i in range(len(foreign)):
        if rig.provider().release(foreign[i]) != Released.Refused(
            Claim.Foreign
        ):
            raise Error(String(CASE, ": the release of ", foreign[i]))
    if rig.terminates() != 0:
        _fail(CASE, "no terminate reached the cloud")


def list_returns_only_machines_tagged_by_this_scheduler[
    R: Rig
](mut rig: R) raises:
    """With another scheduler's machine and a machine with no marks in the
    account, a list returns only the machines this scheduler launched, each
    carrying its prefix. Fails on a provider that lists by account, not by its
    marks."""
    comptime CASE: StaticString = "list_returns_only_machines_tagged_by_this_scheduler"
    rig.make_room(2)
    var ours = _launch(CASE, rig, "listed")
    _ = rig.foreign_machine_exists()
    var listed = _list_or_empty(rig.provider())
    if not (len(listed) == 1 and listed[0].id == ours.id):
        _fail(CASE, "the list holds only our machine")
    var prefix = HostName.prefix(rig.scheduler())
    var marked = True
    for i in range(len(listed)):
        var name = listed[i].name.copy()
        if not (name and name.value().startswith(prefix)):
            marked = False
    if not marked:
        raise Error(
            String(CASE, ": every listed machine carries the prefix ", prefix)
        )


def a_failed_list_is_an_error_not_an_empty_list[R: Rig](mut rig: R) raises:
    """A list that fails is an error while a machine exists, never an empty
    list. Fails on a provider that turns a failure into an empty list."""
    comptime CASE: StaticString = "a_failed_list_is_an_error_not_an_empty_list"
    rig.make_room(1)
    _ = _launch(CASE, rig, "listed")
    rig.fail_list()
    var count = _list_count(rig.provider())
    if count >= 0:
        raise Error(
            String(
                CASE,
                ": a failed list answers Ok with ",
                count,
                " machines",
            )
        )


def observe_says_absent_only_after_an_explicit_not_found[
    R: Rig
](mut rig: R) raises:
    """A read by id answers `Absent` only after the cloud said the machine
    does not exist: a throttled read is `Unknown`, an existing machine is
    `Present`, and only the absent one is gone. Fails on a provider that maps
    any non-answer to `Absent`."""
    comptime CASE: StaticString = "observe_says_absent_only_after_an_explicit_not_found"
    rig.make_room(2)
    var kept = _launch(CASE, rig, "kept")
    var dropped = _launch(CASE, rig, "dropped")
    if not rig.provider().observe(kept.id).is_present():
        _fail(CASE, "an existing machine is present")
    rig.forget(dropped.id)
    if rig.provider().observe(dropped.id) != Observed.Absent():
        _fail(CASE, "a machine the cloud says does not exist is absent")
    if not rig.provider().is_gone(dropped.id):
        _fail(CASE, "an absent machine is gone")
    rig.throttle_reads()
    if rig.provider().observe(kept.id) != Observed.Unknown():
        _fail(CASE, "a throttled read is Unknown")
    if rig.provider().is_gone(kept.id):
        _fail(CASE, "a present machine is not gone")


def verify_instance_rejects_a_foreign_hello[R: Rig](mut rig: R) raises:
    """A hello is matched only to a machine this provider launched: a name
    another scheduler derives, a name this scheduler derives for an acquire
    never launched, the other scheduler's machine that exists, and our
    machine's name with another instance id are all `None`. Fails on a
    provider that matches by prefix alone."""
    comptime CASE: StaticString = "verify_instance_rejects_a_foreign_hello"
    rig.make_room(1)
    var request = rig.request(_acquire_id("verified"))
    var ours = _accepted(CASE, rig.provider().acquire(request))
    var foreign = rig.foreign_machine_exists()
    var other = SchedulerId.new(String(OTHER_SCHEDULER))
    var theirs = HostName.derive(
        other, _acquire_id(String(FOREIGN_ACQUIRE))
    ).as_str()
    var elsewhere = HostName.derive(other, _acquire_id("verified")).as_str()
    var never = HostName.derive(
        rig.scheduler(), _acquire_id("never-launched")
    ).as_str()
    var foreign_instance = Optional[String]()
    if len(foreign) > 0:
        foreign_instance = Optional[String](foreign[0].as_str())
    var wrong_id = _hello(request.name.as_str())
    wrong_id.instance_id = foreign_instance.copy()
    var their_own = _hello(theirs)
    their_own.instance_id = foreign_instance.copy()
    var refused = List[Hello]()
    refused.append(_hello(theirs))
    refused.append(_hello(elsewhere))
    refused.append(_hello(never))
    refused.append(wrong_id^)
    refused.append(their_own^)
    for i in range(len(refused)):
        if rig.provider().verify_instance(refused[i]):
            raise Error(
                String(
                    CASE,
                    ": ",
                    refused[i],
                    " is not a machine of this provider",
                )
            )
    var matched = rig.provider().verify_instance(
        _hello(request.name.as_str())
    )
    if not (matched and matched.value() == ours.id):
        _fail(CASE, "our machine's hello is matched")


def capacity_counts_what_it_supplied[R: Rig](mut rig: R) raises:
    """After two accepted acquires the provider supplies two, and with its
    room used up it can add none (or knows no bound); a release takes one off,
    and the count is the provider's own: a list that would fail does not change
    it. Fails on a provider that reads the count from the cloud on every call,
    or does not update it on acquire and release."""
    comptime CASE: StaticString = "capacity_counts_what_it_supplied"
    rig.make_room(2)
    var empty = rig.provider().capacity()
    if empty.supplied != 0:
        _fail(CASE, "an empty provider supplies nothing")
    if not _can_add_is(empty.can_add, 2):
        raise Error(
            String(
                CASE,
                ": with room for two it can add ",
                _debug_u32(empty.can_add),
            )
        )
    var first = _launch(CASE, rig, "first")
    _ = _launch(CASE, rig, "second")
    var full = rig.provider().capacity()
    if full.supplied != 2:
        _fail(CASE, "two accepted acquires supply two")
    if not _can_add_is(full.can_add, 0):
        raise Error(
            String(
                CASE,
                ": with its room used up it can add ",
                _debug_u32(full.can_add),
            )
        )
    var released = rig.provider().release(first.id)
    if not (released.is_terminating() or released.is_gone()):
        _fail(CASE, "the first machine is released")
    if rig.provider().capacity().supplied != 1:
        _fail(CASE, "a released machine is no longer supplied")
    rig.fail_list()
    if rig.provider().capacity().supplied != 1:
        _fail(
            CASE,
            "the count is the provider's own, whatever the cloud would answer",
        )


def capabilities_cover_every_offer_the_catalog_returns[
    R: Rig
](mut rig: R) raises:
    """Every offer of the catalog is inside the capabilities: its operating
    system, architecture and GPU class. It holds for a catalog whose
    architectures are ones the provider's cloud documents; a rig's catalog
    holds more than one architecture. Fails on a provider whose capability
    table and catalog are two lists that drift."""
    comptime CASE: StaticString = "capabilities_cover_every_offer_the_catalog_returns"
    rig.make_room(1)
    var caps = rig.provider().capabilities()
    var answer = _catalog_answer(rig.provider())
    if len(answer.offers) == 0:
        _fail(CASE, "the rig's catalog has offers")
    for i in range(len(answer.offers)):
        if not caps.covers(answer.offers[i]):
            raise Error(
                String(
                    CASE,
                    ": ",
                    answer.offers[i],
                    " is outside ",
                    caps,
                )
            )
