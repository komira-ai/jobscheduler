# =============================================================================
# test_conformance_flaws.mojo: the 14 cases and `run_all` of conformance.rs on `Sim`, an in-memory
# launching provider that keeps every rule, and on `Sim` with one flaw at a time: each flaw breaks
# the rule one assertion of a case pins, so the case raises its name and that assertion's message.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_true

from js_types import Accelerator, ExecMode, IsaLevel, Model, ProviderId

from js_elastic import (
    AcquireId,
    AcquireRequest,
    Acquired,
    BlockTerms,
    BootPayload,
    BootStep,
    Capacity,
    CapacityProvider,
    Claim,
    Extra,
    Held,
    Hello,
    HostName,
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
    SchedulerId,
)

from js_elastic_conformance import (
    FOREIGN_ACQUIRE,
    OTHER_SCHEDULER,
    Rig,
    a_failed_list_is_an_error_not_an_empty_list,
    accepted_means_launched_not_ready,
    acquire_is_idempotent_on_the_acquire_id,
    an_acquire_that_did_not_land_launches_once_when_retried,
    capabilities_cover_every_offer_the_catalog_returns,
    capacity_counts_what_it_supplied,
    list_returns_only_machines_tagged_by_this_scheduler,
    observe_says_absent_only_after_an_explicit_not_found,
    refused_codes_are_the_plain_constants,
    release_of_a_foreign_reference_sends_nothing,
    release_terminates_then_reads_back,
    run_all,
    unknown_never_launches_twice_and_never_frees,
    unknown_when_the_answer_did_not_land_does_not_free_a_booking,
    verify_instance_rejects_a_foreign_hello,
)

comptime _NO_RAISE: StaticString = "<the case did not raise>"
# The cases, by the number `_run` takes.
comptime _IDEMPOTENT = 0
comptime _NOT_READY = 1
comptime _REFUSED = 2
comptime _UNKNOWN_NEVER_TWICE = 3
comptime _UNKNOWN_READ = 4
comptime _DID_NOT_LAND = 5
comptime _RELEASE_READS_BACK = 6
comptime _FOREIGN_RELEASE = 7
comptime _LIST_TAGGED = 8
comptime _FAILED_LIST = 9
comptime _OBSERVE_ABSENT = 10
comptime _VERIFY_FOREIGN = 11
comptime _CAPACITY = 12
comptime _CAPABILITIES = 13
comptime _ALL = 14

comptime _NONE = 0
comptime _UNBOUNDED = 1
comptime _RETRY_ACCEPTS = 2
comptime _RELEASE_GONE = 3
comptime _RELEASE_TERMINATED = 4
comptime _NO_LAUNCH = 10
comptime _NEVER_ANSWERS = 11
comptime _LAUNCH_EVERY = 12
comptime _NAMELESS = 13
comptime _RELAUNCH_SAME = 14
comptime _ACTIVE_ON_ACCEPT = 15
comptime _OBSERVE_ACTIVE = 16
comptime _NO_VERIFY = 17
comptime _REJECTS_BOUND_INSTANCE = 18
comptime _IGNORES_REFUSAL = 19
comptime _QUOTA_AS_CAPACITY = 20
comptime _REFUSES_BUT_LAUNCHES = 21
comptime _REFUSES_BUT_BOOKS = 22
comptime _LOST_ANSWERS_ACCEPTED = 23
comptime _RETRY_UNKNOWN = 24
comptime _RETRY_RELAUNCHES = 25
comptime _LIST_EMPTY = 26
comptime _RETRY_WRONG_MACHINE = 27
comptime _RELEASE_LOSS_AS_GONE = 28
comptime _RELEASE_LOSS_FREES = 29
comptime _RELEASE_LOSS_UNBOOKS = 30
comptime _LOST_READ_ABSENT = 31
comptime _LOST_READ_FORGETS = 32
comptime _LOST_READ_UNBOOKS = 33
comptime _NOT_LANDED_AS_REFUSED = 34
comptime _NOT_LANDED_LAUNCHES = 35
comptime _NOT_LANDED_FREES_ROOM = 36
comptime _EARLY_RETRY_UNKNOWN = 37
comptime _DEFERS_BUT_LAUNCHES = 38
comptime _OUTWAIT_LAUNCHES_TWICE = 39
comptime _AGAIN_OTHER_ID = 40
comptime _RELEASE_FROM_TERMINATE = 41
comptime _RELEASE_DISAGREES = 42
comptime _RELEASE_NO_TERMINATE = 43
comptime _RELEASES_FOREIGN = 44
comptime _FOREIGN_SENDS_TERMINATE = 45
comptime _LISTS_ACCOUNT = 46
comptime _LIST_NAMELESS = 47
comptime _FAILED_LIST_EMPTY = 48
comptime _OBSERVE_NEVER_PRESENT = 49
comptime _FORGOTTEN_NOT_ABSENT = 50
comptime _IS_GONE_NEVER = 51
comptime _THROTTLE_AS_ABSENT = 52
comptime _IS_GONE_ALWAYS = 53
comptime _VERIFY_ANY_NAME = 54
comptime _VERIFY_PREFIX_ONLY = 55
comptime _VERIFY_IGNORES_INSTANCE = 56
comptime _CAPACITY_OFF_BY_ONE = 57
comptime _CAN_ADD_ROOM_PLUS = 58
comptime _NO_BOOKING_ON_ACQUIRE = 59
comptime _CAN_ADD_STATIC = 60
comptime _RELEASE_UNKNOWN = 61
comptime _RELEASE_KEEPS_BOOKING = 62
comptime _CAPACITY_READS_CLOUD = 63
comptime _EMPTY_CATALOG = 64
comptime _CATALOG_ERROR = 65
comptime _CAPS_WRONG_ARCH = 66
comptime _RELEASE_STILL_UP = 67
comptime _LIST_FAILS = 68


def _offer() -> Offer:
    return Offer(
        id="sim-type",
        zone=Optional[String](),
        cpu_millis=1000,
        memory_bytes=1 << 30,
        disk_bytes=1 << 30,
        accelerator=Optional[Accelerator](),
        os="linux",
        arch="x86_64",
        isa_level=Optional[IsaLevel](),
        exec=ExecMode.Container,
        price_cents_per_hour=Optional[UInt64](UInt64(1)),
        price_unit=PriceUnit.UsCents,
        available=True,
        purchase=Optional[Purchase](),
        quota=Optional[Quota](),
        block=Optional[BlockTerms](),
    )


@fieldwise_init
struct _Machine(Copyable, Movable):
    """One machine of the cloud: whether this scheduler launched it (`ours`),
    whether the provider counts it (`booked`), its `phase` (0 booting, 1
    terminating, 2 terminated) and whether the cloud says it does not exist
    (`forgotten`)."""

    var id: String
    var acquire: String
    var name: Optional[String]
    var ours: Bool
    var booked: Bool
    var phase: Int
    var forgotten: Bool


struct _Cloud(Movable):
    var flaw: Int
    var prefix: String
    var room: Int
    var machines: List[_Machine]
    var launches: Int
    var terminates: Int
    var phantom: Int
    var refusing: Optional[RefusalCode]
    var lose_landed: Bool
    var lose_blind: Bool
    var lose_launch: Bool
    var fail_read: Bool
    var fail_list: Bool
    var throttle: Bool
    var outwaited: Bool
    var pending: List[String]
    var serial: Int

    def __init__(out self, flaw: Int, prefix: String, room: Int):
        self.flaw = flaw
        self.prefix = prefix
        self.room = room
        self.machines = List[_Machine]()
        self.launches = 0
        self.terminates = 0
        self.phantom = 0
        self.refusing = Optional[RefusalCode]()
        self.lose_landed = False
        self.lose_blind = False
        self.lose_launch = False
        self.fail_read = False
        self.fail_list = False
        self.throttle = False
        self.outwaited = False
        self.pending = List[String]()
        self.serial = 0

    def find_acquire(self, key: String) -> Int:
        for i in range(len(self.machines)):
            if self.machines[i].ours and self.machines[i].acquire == key:
                return i
        return -1

    def find_id(self, id: String) -> Int:
        for i in range(len(self.machines)):
            if self.machines[i].id == id:
                return i
        return -1

    def pending_at(self, key: String) -> Int:
        for i in range(len(self.pending)):
            if self.pending[i] == key:
                return i
        return -1
    def booked(self) -> Int:
        var n = 0
        for i in range(len(self.machines)):
            if self.machines[i].ours and self.machines[i].booked:
                n += 1
        return n

    def unanswered(self) -> Int:
        var n = 0
        for i in range(len(self.pending)):
            if self.find_acquire(self.pending[i]) < 0:
                n += 1
        return n

    def held_of(self, at: Int, listing: Bool) -> Held:
        var status = HostStatus.Booting()
        if self.flaw == _ACTIVE_ON_ACCEPT and not listing:
            status = HostStatus.Active()
        var name = self.machines[at].name.copy()
        if (self.flaw == _NAMELESS and not listing) or (
            self.flaw == _LIST_NAMELESS and listing
        ):
            name = Optional[String]()
        return Held(
            id=HostRef(self.machines[at].id),
            acquire=self.machines[at].acquire,
            name=name^,
            offer="sim-type",
            zone=Optional[String](),
            status=status^,
            ends_unix_seconds=Optional[UInt64](),
        )

    def accepted(self, at: Int, id: String = "") -> Acquired:
        var held = self.held_of(at, False)
        if id != "":
            held.id = HostRef(id)
        return Acquired.Accepted(held^, List[Extra]())

    def launch(mut self, request: AcquireRequest) -> Int:
        self.launches += 1
        self.serial += 1
        self.machines.append(
            _Machine(
                id="sim-" + String(self.serial),
                acquire=request.acquire.as_str(),
                name=Optional[String](request.name.as_str()),
                ours=True,
                booked=True,
                phase=0,
                forgotten=False,
            )
        )
        return len(self.machines) - 1

    def acquire(mut self, request: AcquireRequest) -> Acquired:
        var f = self.flaw
        if f == _NEVER_ANSWERS:
            return Acquired.Unknown()
        var key = request.acquire.as_str()
        if self.refusing:
            var code = self.refusing.value()
            self.refusing = Optional[RefusalCode]()
            if f == _IGNORES_REFUSAL:
                return self.accepted(self.launch(request))
            if f == _REFUSES_BUT_LAUNCHES:
                _ = self.launch(request)
            if f == _REFUSES_BUT_BOOKS:
                self.phantom += 1
            if f == _QUOTA_AS_CAPACITY and code == RefusalCode.Quota:
                code = RefusalCode.Capacity
            return Acquired.Refused(
                Refusal(code=code, reason=Reason.Api("refused"))
            )
        var at = self.find_acquire(key)
        var waiting = self.pending_at(key)
        if waiting >= 0:
            if f == _RETRY_RELAUNCHES:
                return self.accepted(self.launch(request))
            if f == _RETRY_UNKNOWN:
                return Acquired.Unknown()
            if f == _RETRY_WRONG_MACHINE and at >= 0:
                return self.accepted(at, "ghost")
            if f == _RETRY_ACCEPTS and at >= 0:
                return self.accepted(at)
            if not self.outwaited:
                if f == _DEFERS_BUT_LAUNCHES:
                    _ = self.launch(request)
                if f == _EARLY_RETRY_UNKNOWN:
                    return Acquired.Unknown()
                return Acquired.Deferred(30_000)
            _ = self.pending.pop(waiting)
            self.outwaited = False
            if at >= 0:
                return self.accepted(at)
            var launched = self.launch(request)
            if f == _OUTWAIT_LAUNCHES_TWICE:
                self.launches += 1
            return self.accepted(launched)
        if at >= 0:
            if f == _RELAUNCH_SAME:
                self.launches += 1
            if f == _LAUNCH_EVERY:
                return self.accepted(self.launch(request))
            if f == _AGAIN_OTHER_ID:
                return self.accepted(at, "other-id")
            return self.accepted(at)
        if self.lose_launch:
            self.lose_launch = False
            if f == _NOT_LANDED_AS_REFUSED:
                return Acquired.Refused(
                    Refusal(
                        code=RefusalCode.Capacity, reason=Reason.Api("refused")
                    )
                )
            if f == _NOT_LANDED_LAUNCHES:
                _ = self.launch(request)
            self.pending.append(key)
            return Acquired.Unknown()
        var made = self.launch(request)
        if self.lose_landed:
            self.lose_landed = False
            if f == _LOST_ANSWERS_ACCEPTED:
                return self.accepted(made)
            self.pending.append(key)
            return Acquired.Unknown()
        return self.accepted(made)

    def capacity(self) -> Capacity:
        var f = self.flaw
        var booked = self.booked()
        var supplied = booked + self.phantom
        if f == _CAPACITY_OFF_BY_ONE:
            supplied += 1
        if f == _NO_BOOKING_ON_ACQUIRE:
            supplied = 0
        if f == _CAPACITY_READS_CLOUD and self.fail_list:
            supplied = 0
        var room = self.room - booked
        if f != _NOT_LANDED_FREES_ROOM:
            room -= self.unanswered()
        if room < 0:
            room = 0
        var can_add = Optional[UInt32](UInt32(room))
        if f == _UNBOUNDED:
            can_add = Optional[UInt32]()
        if f == _CAN_ADD_ROOM_PLUS:
            can_add = Optional[UInt32](UInt32(self.room + 3))
        if f == _CAN_ADD_STATIC:
            can_add = Optional[UInt32](UInt32(self.room))
        return Capacity(supplied=UInt32(supplied), can_add=can_add^)

    def observe(mut self, id: HostRef) -> Observed:
        var f = self.flaw
        var at = self.find_id(id.as_str())
        if self.lose_blind:
            self.lose_blind = False
            if f == _LOST_READ_ABSENT:
                return Observed.Absent()
            if at >= 0 and f == _LOST_READ_FORGETS:
                self.machines[at].forgotten = True
            if at >= 0 and f == _LOST_READ_UNBOOKS:
                self.machines[at].booked = False
            return Observed.Unknown()
        if self.throttle:
            self.throttle = False
            if f == _THROTTLE_AS_ABSENT:
                return Observed.Absent()
            return Observed.Unknown()
        if at < 0:
            return Observed.Absent()
        if self.machines[at].forgotten:
            if f == _FORGOTTEN_NOT_ABSENT:
                return Observed.Present(HostStatus.Booting())
            return Observed.Absent()
        if f == _OBSERVE_NEVER_PRESENT:
            return Observed.Unknown()
        if self.machines[at].phase == 1:
            return Observed.Present(HostStatus.Terminating())
        if self.machines[at].phase == 2:
            return Observed.Present(HostStatus.Terminated())
        if f == _OBSERVE_ACTIVE:
            return Observed.Present(HostStatus.Active())
        return Observed.Present(HostStatus.Booting())

    def release(mut self, id: HostRef) -> Released:
        var f = self.flaw
        var at = self.find_id(id.as_str())
        if self.lose_blind:
            self.lose_blind = False
            if f == _RELEASE_LOSS_AS_GONE:
                return Released.Gone()
            if at >= 0 and f == _RELEASE_LOSS_FREES:
                self.machines[at].forgotten = True
            if at >= 0 and f == _RELEASE_LOSS_UNBOOKS:
                self.machines[at].booked = False
            return Released.Unknown()
        if at < 0 or not self.machines[at].ours:
            if f == _RELEASES_FOREIGN:
                self.terminates += 1
                return Released.Gone()
            if f == _FOREIGN_SENDS_TERMINATE:
                self.terminates += 1
            return Released.Refused(Claim.Foreign)
        if f == _RELEASE_UNKNOWN:
            return Released.Unknown()
        if f != _RELEASE_NO_TERMINATE:
            self.terminates += 1
        self.machines[at].phase = 2 if f == _RELEASE_TERMINATED else 1
        if f != _RELEASE_KEEPS_BOOKING:
            self.machines[at].booked = False
        if self.fail_read:
            self.fail_read = False
            if f == _RELEASE_FROM_TERMINATE:
                return Released.Terminating(HostStatus.Terminating())
            return Released.Unknown()
        if f == _RELEASE_DISAGREES:
            return Released.Gone()
        if f == _RELEASE_GONE:
            self.machines[at].forgotten = True
            return Released.Gone()
        if f == _RELEASE_TERMINATED:
            return Released.Terminating(HostStatus.Terminated())
        if f == _RELEASE_STILL_UP:
            return Released.Terminating(HostStatus.Active())
        return Released.Terminating(HostStatus.Terminating())

    def list(mut self) raises ProviderError -> List[Held]:
        var listed = List[Held]()
        if self.fail_list or self.flaw == _LIST_FAILS:
            self.fail_list = False
            if self.flaw != _FAILED_LIST_EMPTY:
                raise ProviderError("the list failed")
            return listed^
        if self.flaw == _LIST_EMPTY:
            return listed^
        for i in range(len(self.machines)):
            if self.machines[i].forgotten:
                continue
            if not self.machines[i].ours and self.flaw != _LISTS_ACCOUNT:
                continue
            listed.append(self.held_of(i, True))
        return listed^

    def verify_instance(self, hello: Hello) -> Optional[HostRef]:
        var f = self.flaw
        if f == _NO_VERIFY:
            return Optional[HostRef]()
        for i in range(len(self.machines)):
            var m = self.machines[i].copy()
            if not m.name or m.name.value() != hello.name:
                continue
            if not m.ours and f != _VERIFY_ANY_NAME:
                continue
            if hello.instance_id:
                if f == _REJECTS_BOUND_INSTANCE:
                    continue
                if hello.instance_id.value() != m.id:
                    if f != _VERIFY_IGNORES_INSTANCE:
                        continue
            return Optional[HostRef](HostRef(m.id))
        if f == _VERIFY_PREFIX_ONLY and hello.name.startswith(self.prefix):
            return Optional[HostRef](HostRef(hello.name))
        return Optional[HostRef]()


struct Sim(CapacityProvider, Copyable, Movable):
    """A provider over an in-memory cloud with at most one flaw; a copy of it
    is the same provider."""

    comptime Catalog = ReadyCatalog
    comptime Events = NoEvents

    var c: ArcPointer[_Cloud]

    def __init__(out self, flaw: Int, prefix: String):
        self.c = ArcPointer[_Cloud](_Cloud(flaw, prefix, 0))

    def id(self) -> ProviderId:
        return ProviderId(_checked="sim")

    def can_launch(self) -> Bool:
        return self.c[].flaw != _NO_LAUNCH

    def capabilities(self) -> ProviderCaps:
        var os = List[String]()
        os.append("linux")
        var arch = List[String]()
        arch.append("x86_64")
        if self.c[].flaw == _CAPS_WRONG_ARCH:
            arch[0] = "arm64"
        return ProviderCaps.new(os, arch, List[Model](), False, False)

    def catalog(self) -> ReadyCatalog:
        if self.c[].flaw == _CATALOG_ERROR:
            return ReadyCatalog.failed(ProviderError("no catalog"))
        var offers = List[Offer]()
        if self.c[].flaw != _EMPTY_CATALOG:
            offers.append(_offer())
        return ReadyCatalog.offers(offers^)

    def capacity(self) -> Capacity:
        return self.c[].capacity()

    def host_prep(self, offer: Offer) -> List[BootStep]:
        return List[BootStep]()

    def payload_limit(self) -> Int:
        return 0

    def acquire(self, request: AcquireRequest) -> Acquired:
        return self.c[].acquire(request)

    def list(self) raises ProviderError -> List[Held]:
        return self.c[].list()

    def release(self, id: HostRef) -> Released:
        return self.c[].release(id)

    def observe(self, id: HostRef) -> Observed:
        return self.c[].observe(id)

    def is_gone(self, id: HostRef) -> Bool:
        if self.c[].flaw == _IS_GONE_NEVER:
            return False
        if self.c[].flaw == _IS_GONE_ALWAYS:
            return True
        return self.observe(id).is_absent()

    def verify_instance(self, hello: Hello) -> Optional[HostRef]:
        return self.c[].verify_instance(hello)


struct SimRig(Rig, Movable):
    comptime P = Sim

    var sim: Sim
    var sched: SchedulerId

    def __init__(out self, flaw: Int) raises:
        var scheduler = SchedulerId.new("sim-scheduler")
        self.sim = Sim(flaw, HostName.prefix(scheduler))
        self.sched = scheduler^

    def provider(self) raises -> Sim:
        return self.sim.copy()

    def scheduler(self) raises -> SchedulerId:
        return self.sched.copy()

    def request(self, acquire: AcquireId) raises -> AcquireRequest:
        return AcquireRequest(
            acquire=acquire.copy(),
            pool="pool",
            name=HostName.derive(self.sched, acquire),
            offer=_offer(),
            lifetime_ms=Optional[UInt64](),
            labels=List[Tuple[String, String]](),
            payload=BootPayload(""),
        )

    def make_room(mut self, machines: UInt32) raises:
        var flaw = self.sim.c[].flaw
        var prefix = self.sim.c[].prefix
        self.sim.c[] = _Cloud(flaw, prefix, Int(machines))

    def refuse_next(mut self, code: RefusalCode) raises:
        self.sim.c[].refusing = Optional[RefusalCode](code)

    def lose_next_answer_that_landed(mut self) raises:
        self.sim.c[].lose_landed = True

    def lose_next_answer_that_did_not_land(mut self) raises:
        self.sim.c[].lose_blind = True

    def lose_next_launch_that_did_not_land(mut self) raises:
        self.sim.c[].lose_launch = True

    def fail_read_after_next_terminate(mut self) raises:
        self.sim.c[].fail_read = True

    def foreign_machine_exists(mut self) raises -> List[HostRef]:
        var other = SchedulerId.new(String(OTHER_SCHEDULER))
        var theirs = HostName.derive(
            other, AcquireId.new(String(FOREIGN_ACQUIRE))
        )
        var ids = List[HostRef]()
        for n in range(2):
            self.sim.c[].serial += 1
            var id = "foreign-" + String(self.sim.c[].serial)
            var name = Optional[String]()
            if n == 0:
                name = Optional[String](theirs.as_str())
            self.sim.c[].machines.append(
                _Machine(
                    id=id,
                    acquire="",
                    name=name^,
                    ours=False,
                    booked=False,
                    phase=0,
                    forgotten=False,
                )
            )
            ids.append(HostRef(id))
        return ids^

    def fail_list(mut self) raises:
        self.sim.c[].fail_list = True

    def forget(mut self, id: HostRef) raises:
        var at = self.sim.c[].find_id(id.as_str())
        if at >= 0:
            self.sim.c[].machines[at].forgotten = True

    def throttle_reads(mut self) raises:
        self.sim.c[].throttle = True

    def outwait_unresolved(mut self) raises:
        self.sim.c[].outwaited = True

    def launches(self) raises -> Int:
        return self.sim.c[].launches

    def terminates(self) raises -> Int:
        return self.sim.c[].terminates


def _run[R: Rig](mut rig: R, which: Int) -> String:
    """The text a case raises on `rig` (`_ALL`: the suite), or `_NO_RAISE`."""
    try:
        if which == _IDEMPOTENT:
            acquire_is_idempotent_on_the_acquire_id(rig)
        elif which == _NOT_READY:
            accepted_means_launched_not_ready(rig)
        elif which == _REFUSED:
            refused_codes_are_the_plain_constants(rig)
        elif which == _UNKNOWN_NEVER_TWICE:
            unknown_never_launches_twice_and_never_frees(rig)
        elif which == _UNKNOWN_READ:
            unknown_when_the_answer_did_not_land_does_not_free_a_booking(rig)
        elif which == _DID_NOT_LAND:
            an_acquire_that_did_not_land_launches_once_when_retried(rig)
        elif which == _RELEASE_READS_BACK:
            release_terminates_then_reads_back(rig)
        elif which == _FOREIGN_RELEASE:
            release_of_a_foreign_reference_sends_nothing(rig)
        elif which == _LIST_TAGGED:
            list_returns_only_machines_tagged_by_this_scheduler(rig)
        elif which == _FAILED_LIST:
            a_failed_list_is_an_error_not_an_empty_list(rig)
        elif which == _OBSERVE_ABSENT:
            observe_says_absent_only_after_an_explicit_not_found(rig)
        elif which == _VERIFY_FOREIGN:
            verify_instance_rejects_a_foreign_hello(rig)
        elif which == _CAPACITY:
            capacity_counts_what_it_supplied(rig)
        elif which == _CAPABILITIES:
            capabilities_cover_every_offer_the_catalog_returns(rig)
        else:
            run_all(rig)
        return String(_NO_RAISE)
    except e:
        return String(e)


def _case_name(which: Int) -> String:
    var names = List[String]()
    names.append("acquire_is_idempotent_on_the_acquire_id")
    names.append("accepted_means_launched_not_ready")
    names.append("refused_codes_are_the_plain_constants")
    names.append("unknown_never_launches_twice_and_never_frees")
    names.append("unknown_when_the_answer_did_not_land_does_not_free_a_booking")
    names.append("an_acquire_that_did_not_land_launches_once_when_retried")
    names.append("release_terminates_then_reads_back")
    names.append("release_of_a_foreign_reference_sends_nothing")
    names.append("list_returns_only_machines_tagged_by_this_scheduler")
    names.append("a_failed_list_is_an_error_not_an_empty_list")
    names.append("observe_says_absent_only_after_an_explicit_not_found")
    names.append("verify_instance_rejects_a_foreign_hello")
    names.append("capacity_counts_what_it_supplied")
    names.append("capabilities_cover_every_offer_the_catalog_returns")
    return names[which]


def _text_of(flaw: Int, which: Int) raises -> String:
    var rig = SimRig(flaw)
    return _run(rig, which)


def _fails(flaw: Int, which: Int, message: String) raises:
    """The case `which` raises, on `Sim` with `flaw`, its own name and then
    `message`."""
    var expected = _case_name(which) + ": " + message
    var text = _text_of(flaw, which)
    assert_true(
        text.startswith(expected),
        "expected a failure starting `" + expected + "`, got `" + text + "`",
    )


def test_the_whole_suite_passes_a_provider_that_keeps_its_rules() raises:
    """Every case passes, alone and through `run_all`, on a launching provider
    that keeps the rules and on each answer the contract allows besides (a
    release answered gone or terminated, an unbounded room, a retry that is
    accepted at once); catches a case that fails a provider keeping the rules
    and a `run_all` that skips a case."""
    var allowed = List[Int]()
    allowed.append(_NONE)
    allowed.append(_UNBOUNDED)
    allowed.append(_RETRY_ACCEPTS)
    allowed.append(_RELEASE_GONE)
    allowed.append(_RELEASE_TERMINATED)
    for k in range(len(allowed)):
        for which in range(_ALL + 1):
            var text = _text_of(allowed[k], which)
            assert_equal(
                text,
                String(_NO_RAISE),
                "answers " + String(allowed[k]) + " case " + String(which),
            )
    var rig = SimRig(_NONE)
    assert_true(rig.provider().can_launch())
    assert_equal(rig.provider().id().as_str(), "sim")
    assert_equal(len(rig.provider().host_prep(_offer())), 0)
    assert_equal(rig.provider().payload_limit(), 0)


def test_the_suite_stops_at_the_first_case_that_fails() raises:
    """`run_all` raises the text of the first case a provider fails, whichever
    case it is; catches a runner that swallows a failure or skips the rest."""
    var first = _text_of(_LAUNCH_EVERY, _ALL)
    assert_true(first.startswith(_case_name(_IDEMPOTENT) + ": a retry"), first)
    var last = _text_of(_CAPS_WRONG_ARCH, _ALL)
    assert_true(last.startswith(_case_name(_CAPABILITIES) + ": Offer {"), last)


def test_the_idempotency_case_fails_on_each_way_a_retry_goes_wrong() raises:
    """The idempotency case fails on a provider that cannot launch, never
    answers, launches a new machine on a retry, drops the name, or launches a
    second time behind the same machine; catches a case with an assertion no
    provider can reach."""
    var c = _IDEMPOTENT
    _fails(_NO_LAUNCH, c, "a provider that launches says it can")
    _fails(
        _NEVER_ANSWERS,
        c,
        "an acquire the cloud has room for answers Unknown, not Accepted",
    )
    _fails(_LAUNCH_EVERY, c, "a retry answers the machine of the first acquire")
    _fails(_NAMELESS, c, "both answers carry the name the request gave")
    _fails(_RELAUNCH_SAME, c, "the cloud launched once")


def test_the_not_ready_case_fails_on_each_way_an_accepted_machine_is_ready() raises:
    """The not-ready case fails on a provider whose accepted machine is up,
    whose read finds it up, or whose first hello is not matched to it by name
    or by name and instance id; catches a provider whose `Accepted` waits for
    readiness."""
    var c = _NOT_READY
    _fails(_ACTIVE_ON_ACCEPT, c, "an accepted machine is booting")
    _fails(_OBSERVE_ACTIVE, c, "a read of it by id finds it booting")
    _fails(_NO_VERIFY, c, "the first hello by its name is matched to it")
    _fails(
        _REJECTS_BOUND_INSTANCE,
        c,
        "the first hello by its name and instance id is matched to it",
    )


def test_the_refusal_case_fails_on_each_way_a_refusal_is_misreported() raises:
    """The refusal case fails on a provider that launches where its cloud
    refused, reports a quota as capacity, launches behind a refusal, or books
    a machine for it; catches a refusal reported as another constant."""
    var c = _REFUSED
    _fails(_IGNORES_REFUSAL, c, "a refusal for Capacity answers Accepted")
    _fails(_QUOTA_AS_CAPACITY, c, "a refusal for Quota answers Refused")
    _fails(_REFUSES_BUT_LAUNCHES, c, "a Capacity refusal launches nothing")
    _fails(_REFUSES_BUT_BOOKS, c, "a Capacity refusal supplies nothing")


def test_the_unknown_case_fails_on_each_way_an_unknown_answer_is_mishandled() raises:
    """The unknown case fails on a provider that answers a lost launch as
    accepted, retries an Unknown as a fresh launch, answers a retry Unknown or
    with a machine that does not exist, lists nothing, reads a lost release as
    gone, or frees a machine on it; catches an Unknown read as launched or
    freed."""
    var c = _UNKNOWN_NEVER_TWICE
    _fails(_LOST_ANSWERS_ACCEPTED, c, "a lost answer is Unknown")
    _fails(_RETRY_UNKNOWN, c, "the retry of an Unknown answers")
    _fails(_RETRY_RELAUNCHES, c, "the retry launched nothing")
    _fails(_LIST_EMPTY, c, "the landed machine is listed once")
    _fails(
        _RETRY_WRONG_MACHINE,
        c,
        "an accepted retry answers the machine that exists",
    )
    _fails(
        _RELEASE_LOSS_AS_GONE, c, "a release that gets no answer is Unknown"
    )
    _fails(
        _RELEASE_LOSS_FREES,
        c,
        "after an Unknown release the machine is present",
    )
    _fails(
        _RELEASE_LOSS_UNBOOKS,
        c,
        "after an Unknown release the machine is still supplied",
    )


def test_the_unknown_read_case_fails_on_each_way_a_timeout_frees_a_booking() raises:
    """The unknown-read case fails on a provider that reads a timed-out read
    as absent, forgets the machine on it, or stops counting it; catches a
    timeout read as not-found."""
    var c = _UNKNOWN_READ
    _fails(_LOST_READ_ABSENT, c, "a read that times out is Unknown")
    _fails(_LOST_READ_FORGETS, c, "the next read finds the machine")
    _fails(_LOST_READ_UNBOOKS, c, "the booked machine is still supplied")


def test_the_did_not_land_case_fails_on_each_way_a_timed_out_launch_is_misread() raises:
    """The did-not-land case fails on a provider that refuses a timed-out
    launch, launches behind it, frees its room, answers the early retry
    Unknown or launches on it, launches twice after the hold, or answers the
    next acquire with another machine or another launch; catches a timed-out
    acquire read as launched."""
    var c = _DID_NOT_LAND
    _fails(_NOT_LANDED_AS_REFUSED, c, "a launch that timed out is Unknown")
    _fails(_NOT_LANDED_LAUNCHES, c, "the timed-out launch made nothing")
    _fails(_NOT_LANDED_FREES_ROOM, c, "the unanswered launch keeps its room")
    _fails(_EARLY_RETRY_UNKNOWN, c, "a retry within the hold is deferred, not")
    _fails(_DEFERS_BUT_LAUNCHES, c, "the early retry launched nothing")
    _fails(
        _OUTWAIT_LAUNCHES_TWICE, c, "the retry after the hold launched once"
    )
    _fails(_AGAIN_OTHER_ID, c, "a further acquire answers that machine")
    _fails(_RELAUNCH_SAME, c, "and launches nothing")


def test_the_release_case_fails_on_each_way_a_release_is_not_read_back() raises:
    """The release case fails on a provider that answers from the terminate,
    answers gone for a machine that is still terminating, or sends no
    terminate; catches a release that does not agree with the read after it."""
    var c = _RELEASE_READS_BACK
    _fails(
        _RELEASE_FROM_TERMINATE,
        c,
        "a release whose read after the terminate got no answer is Unknown",
    )
    _fails(_RELEASE_DISAGREES, c, "a release that answers")
    _fails(_RELEASE_STILL_UP, c, "a release that answers")
    _fails(_RELEASE_NO_TERMINATE, c, "each release sent one terminate")


def test_the_foreign_release_case_fails_on_a_provider_that_sends_a_foreign_id() raises:
    """The foreign-release case fails on a provider that releases a foreign
    reference and on one that refuses it but still sends a terminate; catches
    a provider that sends a foreign id to the cloud."""
    _fails(_RELEASES_FOREIGN, _FOREIGN_RELEASE, "the release of ")
    _fails(
        _FOREIGN_SENDS_TERMINATE,
        _FOREIGN_RELEASE,
        "no terminate reached the cloud",
    )


def test_the_list_case_fails_on_a_provider_that_lists_by_account() raises:
    """The list case fails on a provider that lists the whole account, lists
    nothing, or lists a machine without its name; catches a provider that lists
    by account, not by its marks."""
    var c = _LIST_TAGGED
    _fails(_LISTS_ACCOUNT, c, "the list holds only our machine")
    _fails(_LIST_EMPTY, c, "the list holds only our machine")
    _fails(_LIST_FAILS, c, "the list holds only our machine")
    _fails(_LIST_NAMELESS, c, "every listed machine carries the prefix")


def test_the_failed_list_case_fails_on_a_provider_that_turns_a_failure_into_nothing() raises:
    """The failed-list case fails on a provider whose failed list answers an
    empty list; catches a failure read as an empty account."""
    _fails(_FAILED_LIST_EMPTY, _FAILED_LIST, "a failed list answers")


def test_the_observe_case_fails_on_each_way_a_non_answer_reads_as_absent() raises:
    """The observe case fails on a provider that never finds a machine, finds
    a forgotten one, reads a throttled read as absent, or gets `is_gone` wrong
    either way; catches a provider that maps any non-answer to absent."""
    var c = _OBSERVE_ABSENT
    _fails(_OBSERVE_NEVER_PRESENT, c, "an existing machine is present")
    _fails(
        _FORGOTTEN_NOT_ABSENT,
        c,
        "a machine the cloud says does not exist is absent",
    )
    _fails(_IS_GONE_NEVER, c, "an absent machine is gone")
    _fails(_THROTTLE_AS_ABSENT, c, "a throttled read is Unknown")
    _fails(_IS_GONE_ALWAYS, c, "a present machine is not gone")


def test_the_verify_case_fails_on_each_way_a_foreign_hello_is_matched() raises:
    """The verify case fails on a provider that matches any machine by name,
    matches by prefix alone, ignores the instance id, or does not match its own
    machine; catches a provider that matches a hello it did not launch for."""
    var c = _VERIFY_FOREIGN
    _fails(_VERIFY_ANY_NAME, c, "Hello {")
    _fails(_VERIFY_PREFIX_ONLY, c, "Hello {")
    _fails(_VERIFY_IGNORES_INSTANCE, c, "Hello {")
    _fails(_NO_VERIFY, c, "our machine's hello is matched")


def test_the_capacity_case_fails_on_each_way_the_count_drifts() raises:
    """The capacity case fails on a provider that counts one too many, offers
    more room than it has, stops counting an acquire, keeps a fixed room,
    answers a release Unknown, keeps a released machine counted, or reads its
    count from a cloud whose list fails; catches a count that drifts from the
    provider's own."""
    var c = _CAPACITY
    _fails(_CAPACITY_OFF_BY_ONE, c, "an empty provider supplies nothing")
    _fails(_CAN_ADD_ROOM_PLUS, c, "with room for two it can add")
    _fails(_NO_BOOKING_ON_ACQUIRE, c, "two accepted acquires supply two")
    _fails(_CAN_ADD_STATIC, c, "with its room used up it can add")
    _fails(_RELEASE_UNKNOWN, c, "the first machine is released")
    _fails(
        _RELEASE_KEEPS_BOOKING, c, "a released machine is no longer supplied"
    )
    _fails(_CAPACITY_READS_CLOUD, c, "the count is the provider's own")


def test_the_capabilities_case_fails_on_a_catalog_outside_the_capabilities() raises:
    """The capabilities case fails on a provider whose catalog is empty or an
    error and on one whose capabilities leave out the architecture of an offer;
    catches a capability table and a catalog that drift apart."""
    var c = _CAPABILITIES
    _fails(_EMPTY_CATALOG, c, "the rig's catalog has offers")
    _fails(_CATALOG_ERROR, c, "the rig's catalog has offers")
    _fails(_CAPS_WRONG_ARCH, c, "Offer {")


def main() raises:
    test_the_whole_suite_passes_a_provider_that_keeps_its_rules()
    test_the_suite_stops_at_the_first_case_that_fails()
    test_the_idempotency_case_fails_on_each_way_a_retry_goes_wrong()
    test_the_not_ready_case_fails_on_each_way_an_accepted_machine_is_ready()
    test_the_refusal_case_fails_on_each_way_a_refusal_is_misreported()
    test_the_unknown_case_fails_on_each_way_an_unknown_answer_is_mishandled()
    test_the_unknown_read_case_fails_on_each_way_a_timeout_frees_a_booking()
    test_the_did_not_land_case_fails_on_each_way_a_timed_out_launch_is_misread()
    test_the_release_case_fails_on_each_way_a_release_is_not_read_back()
    test_the_foreign_release_case_fails_on_a_provider_that_sends_a_foreign_id()
    test_the_list_case_fails_on_a_provider_that_lists_by_account()
    test_the_failed_list_case_fails_on_a_provider_that_turns_a_failure_into_nothing()
    test_the_observe_case_fails_on_each_way_a_non_answer_reads_as_absent()
    test_the_verify_case_fails_on_each_way_a_foreign_hello_is_matched()
    test_the_capacity_case_fails_on_each_way_the_count_drifts()
    test_the_capabilities_case_fails_on_a_catalog_outside_the_capabilities()
    print("test_conformance_flaws: PASS")
