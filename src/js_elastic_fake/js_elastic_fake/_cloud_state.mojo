# =============================================================================
# _cloud_state.mojo: the state of the fake cloud and what each call does to
# it: the limits and delays (`Knobs`), the machine record, and the one struct
# (`_State`) that `ElasticFake` keeps behind an `ArcPointer`.
#
# The port of `Knobs`, `Machine` and `Inner` of
# `crates/js-elastic-fake/src/cloud.rs`. What differs from Rust:
#
#   - Rust's `Duration`s are milliseconds (`UInt64`).
#   - Rust's `BTreeMap<AcquireId, ..>` of the lost acquires and of the
#     machines they made, and its `BTreeMap<Call, Script>`, are `List`s: the
#     two acquire maps sorted by the acquire's text, the scripts indexed by
#     the call.
#   - Rust's one `Sender` for each event stream is one shared queue for each
#     stream (an `ArcPointer`): a queue that no stream holds any more (its
#     count is 1) is dropped at the next preemption.
# =============================================================================

from std.memory import ArcPointer

from js_elastic import (
    AcquireId,
    AcquireRequest,
    Acquired,
    Capacity,
    Claim,
    Extra,
    Held,
    Hello,
    HostRef,
    HostStatus,
    Observed,
    Offer,
    ProviderCaps,
    ProviderError,
    ProviderEvent,
    Reason,
    Refusal,
    RefusalCode,
    Released,
)
from js_types import Model, ProviderId

from .bill import Billing
from .clock import FakeClock
from .script import Call, Step, THROTTLE_WAIT_MS, _Script

# The most payload the fake carries, in bytes.
comptime PAYLOAD_LIMIT: Int = 1 << 20

# The fake's name as a provider.
comptime PROVIDER_NAME: StaticString = "fake"

# How many kinds of call there are: `Call` is numbered below it.
comptime _CALL_KINDS: Int = 15


struct Knobs(Copyable, Movable, Equatable, Writable):
    """The limits and delays of the cloud, which a test sets as a whole."""

    # The most machines that may run at once before an acquire is refused as
    # `RefusalCode.Quota`. `None`: no limit. It is the bound
    # `CapacityProvider.capacity` reports.
    var quota: Optional[Int]
    # The most machines the cloud has room for before an acquire is refused as
    # `RefusalCode.Capacity`. `None`: no limit.
    var capacity: Optional[Int]
    # How long a machine is `booting` before it reads `active`, in
    # milliseconds.
    var boot_ms: UInt64
    # How long a list lags the truth: it shows the cloud as it was this long
    # ago, in milliseconds. A machine launched less than this ago is not in it
    # yet, and a release shows in it this late.
    var list_lag_ms: UInt64
    # How long a released machine reads `terminating` before a read by id says
    # it is gone, in milliseconds.
    var remove_lag_ms: UInt64
    # How long an acquire whose answer was lost stays unresolved, unless a
    # list shows its machine first, in milliseconds. The default (30 minutes)
    # equals js-scaler's `Settings` default.
    var unknown_hold_ms: UInt64

    def __init__(
        out self,
        quota: Optional[Int],
        capacity: Optional[Int],
        boot_ms: UInt64,
        list_lag_ms: UInt64,
        remove_lag_ms: UInt64,
        unknown_hold_ms: UInt64,
    ):
        """Knobs with every field given."""
        self.quota = quota.copy()
        self.capacity = capacity.copy()
        self.boot_ms = boot_ms
        self.list_lag_ms = list_lag_ms
        self.remove_lag_ms = remove_lag_ms
        self.unknown_hold_ms = unknown_hold_ms

    def __init__(out self):
        """The defaults: no quota, no room limit, a boot of 120 s, no list
        lag, a removal of 20 s and a hold of 30 minutes."""
        self.quota = Optional[Int]()
        self.capacity = Optional[Int]()
        self.boot_ms = 120_000
        self.list_lag_ms = 0
        self.remove_lag_ms = 20_000
        self.unknown_hold_ms = 1_800_000

    def __eq__(self, other: Self) -> Bool:
        return (
            _same_count(self.quota, other.quota)
            and _same_count(self.capacity, other.capacity)
            and self.boot_ms == other.boot_ms
            and self.list_lag_ms == other.list_lag_ms
            and self.remove_lag_ms == other.remove_lag_ms
            and self.unknown_hold_ms == other.unknown_hold_ms
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the fields, as Rust's `Debug` does."""
        writer.write("Knobs { quota: ")
        _write_count(writer, self.quota)
        writer.write(", capacity: ")
        _write_count(writer, self.capacity)
        writer.write(
            ", boot_ms: ",
            self.boot_ms,
            ", list_lag_ms: ",
            self.list_lag_ms,
            ", remove_lag_ms: ",
            self.remove_lag_ms,
            ", unknown_hold_ms: ",
            self.unknown_hold_ms,
            " }",
        )


def _same_count(a: Optional[Int], b: Optional[Int]) -> Bool:
    if not a and not b:
        return True
    if not a or not b:
        return False
    return a.value() == b.value()


def _write_count(mut writer: Some[Writer], value: Optional[Int]):
    if value:
        writer.write("Some(", value.value(), ")")
    else:
        writer.write("None")


def _provider_id() raises -> ProviderId:
    """The fake's id, `PROVIDER_NAME`. `ProviderId.known` raises for text that
    is not an id, which `PROVIDER_NAME` is not."""
    return ProviderId.known(String(PROVIDER_NAME))


def _add(a: UInt64, b: UInt64) -> UInt64:
    """`a + b`, stopping at the largest value."""
    if b > UInt64.MAX - a:
        return UInt64.MAX
    return a + b


def _sub(a: UInt64, b: UInt64) -> UInt64:
    """`a - b`, stopping at zero."""
    if b > a:
        return 0
    return a - b


def _count(n: Int) -> UInt32:
    """`n` as a `UInt32` count, stopping at the largest value (zero below)."""
    if n <= 0:
        return 0
    if n > 4294967295:
        return UInt32.MAX
    return UInt32(n)


def _refusal(code: RefusalCode, var reason: Reason) -> Refusal:
    return Refusal(code=code, reason=reason^)


def _same_zone(a: Optional[String], b: Optional[String]) -> Bool:
    if not a and not b:
        return True
    if not a or not b:
        return False
    return a.value() == b.value()


@fieldwise_init
struct _Machine(Copyable, Movable):
    """One machine the cloud made."""

    var id: HostRef
    var acquire: String
    var name: Optional[String]
    # Whether it carries the caller's mark: launched by an acquire, not added
    # as another scheduler's or as an unmarked machine of the account.
    var marked: Bool
    # Whether the cloud dropped it: a read by id answers that it does not
    # exist.
    var dropped: Bool
    var offer: Offer
    # The price per hour in the cloud's own catalog when it was launched, not
    # what the caller believed.
    var price: UInt64
    var launched: UInt64
    # When it stopped running and billing: released, or preempted.
    var ended: Optional[UInt64]
    # When a release took effect.
    var released: Optional[UInt64]
    var user_data: String

    def end(mut self, now: UInt64):
        """A release took effect at `now`. Billing stops then, unless the
        machine had already been preempted."""
        if not self.ended:
            self.ended = Optional[UInt64](now)
        if not self.released:
            self.released = Optional[UInt64](now)


@fieldwise_init
struct _Lost(Copyable, Movable):
    """An acquire whose answer was lost, and when."""

    var acquire: AcquireId
    var since: UInt64


@fieldwise_init
struct _Landed(Copyable, Movable):
    """The machine a lost acquire made."""

    var acquire: AcquireId
    var host: HostRef


def _held(machine: _Machine, status: HostStatus) -> Held:
    return Held(
        id=machine.id.copy(),
        acquire=machine.acquire,
        name=machine.name.copy(),
        offer=machine.offer.id,
        zone=machine.offer.zone.copy(),
        status=status.copy(),
        ends_unix_seconds=Optional[UInt64](),
    )


struct _Notices(Copyable, Movable):
    """The queue of one event stream: the cloud appends to it, the stream
    reads from it. A copy is the same queue, so the cloud and the stream
    share it; the cloud keeps a queue only while a stream holds it too."""

    var _queue: ArcPointer[List[ProviderEvent]]

    def __init__(out self):
        self._queue = ArcPointer[List[ProviderEvent]](List[ProviderEvent]())

    def __init__(out self, *, copy: Self):
        self._queue = copy._queue.copy()

    def is_held_elsewhere(self) -> Bool:
        """Whether another copy of the queue exists (its stream is open)."""
        return Int(self._queue.count()) > 1

    def push(self, notice: ProviderEvent):
        """Appends `notice` after the ones not read yet."""
        self._queue[].append(notice.copy())

    def pop(self) -> Optional[ProviderEvent]:
        """The oldest notice not read yet; `None` when none is waiting."""
        if len(self._queue[]) == 0:
            return Optional[ProviderEvent]()
        return Optional[ProviderEvent](self._queue[].pop(0))


struct _State(Movable):
    """The whole cloud: `ElasticFake` holds one behind an `ArcPointer`, so
    every copy of it is the same cloud."""

    var clock: FakeClock
    var billing: Billing
    var provider: ProviderId
    var offers: List[Offer]
    var knobs: Knobs
    var machines: List[_Machine]
    # The script of each kind of call, indexed by the call.
    var scripts: List[_Script]
    var calls: List[Call]
    # The step the next scripted call of any kind takes, before its own
    # script.
    var next: Optional[Step]
    # The acquires whose answer was lost, sorted by the acquire's text.
    var lost: List[_Lost]
    # The machine a lost acquire made when it landed, sorted by the acquire's
    # text: the last lost acquire of an id sets or clears it.
    var landed: List[_Landed]
    # Where the notices go: one queue for each event stream handed out.
    var watchers: List[_Notices]

    def __init__(
        out self,
        clock: FakeClock,
        billing: Billing,
        var provider: ProviderId,
        var offers: List[Offer],
    ):
        self.clock = clock.copy()
        self.billing = billing
        self.provider = provider^
        self.offers = offers^
        self.knobs = Knobs()
        self.machines = List[_Machine]()
        self.scripts = List[_Script]()
        for _ in range(_CALL_KINDS):
            self.scripts.append(_Script())
        self.calls = List[Call]()
        self.next = Optional[Step]()
        self.lost = List[_Lost]()
        self.landed = List[_Landed]()
        self.watchers = List[_Notices]()

    # --- the scripts ---------------------------------------------------------

    def enter(mut self, call: Call) -> Step:
        """Records `call` and returns what its script says it does."""
        self.calls.append(call)
        return self.step(call)

    def step(mut self, call: Call) -> Step:
        """The step a scripted call of kind `call` takes: the one set for the
        next call of any kind, else its own script's."""
        if self.next:
            var step = self.next.value()
            self.next = Optional[Step]()
            return step
        return self.scripts[Int(call._v)].take()

    def script(mut self, call: Call, steps: List[Step]):
        """Queues `steps` for `call`."""
        self.scripts[Int(call._v)].enqueue(steps)

    def script_forever(mut self, call: Call, step: Step):
        """Sets the step `call` repeats once its queue is empty."""
        self.scripts[Int(call._v)].repeat(step)

    def count(self, call: Call) -> Int:
        """How many times `call` was made."""
        var n = 0
        for i in range(len(self.calls)):
            if self.calls[i] == call:
                n += 1
        return n

    # --- what the cloud held -------------------------------------------------

    def status_at(self, machine: _Machine, t: UInt64) -> Optional[HostStatus]:
        """What the cloud held of `machine` at time `t`, or `None` when it did
        not show yet or has been removed."""
        var has_released = False
        var released_at: UInt64 = 0
        if machine.released and machine.released.value() <= t:
            has_released = True
            released_at = machine.released.value()
        var has_ended = False
        if machine.ended and machine.ended.value() <= t:
            has_ended = True
        var removed = machine.dropped
        if has_released and _add(released_at, self.knobs.remove_lag_ms) <= t:
            removed = True
        var booted = _add(machine.launched, self.knobs.boot_ms) <= t
        var status = HostStatus.Active()
        if has_released:
            status = HostStatus.Terminating()
        elif has_ended:
            status = HostStatus.Preempted()
        elif not booted:
            status = HostStatus.Booting()
        if machine.launched <= t and not removed:
            return Optional[HostStatus](status^)
        return Optional[HostStatus]()

    def owed(self, machine: _Machine, from_ms: UInt64, to_ms: UInt64) -> UInt128:
        """What `machine` is billed for between `from_ms` and `to_ms`
        milliseconds, in cent-milliseconds: from its launch for the provider's
        rounding of the time it ran (a running machine as if it ended now), at
        the price its offer has in this cloud's catalog."""
        var now = self.clock.now_ms()
        var until = now
        if machine.ended:
            until = machine.ended.value()
        var billed = self.billing.billed_ms(_sub(until, machine.launched))
        var start = max(machine.launched, from_ms)
        var stop = min(_add(machine.launched, billed), to_ms)
        return UInt128(machine.price) * UInt128(_sub(stop, start))

    def bill_between(self, from_ms: UInt64, to_ms: UInt64) -> UInt128:
        """The sum of what every machine is billed for between `from_ms` and
        `to_ms` milliseconds."""
        var total: UInt128 = 0
        for i in range(len(self.machines)):
            total += self.owed(self.machines[i], from_ms, to_ms)
        return total

    def bill_of(self, id: HostRef) -> UInt128:
        """What the machine `id` is billed for; nothing for an id the cloud
        does not hold."""
        for i in range(len(self.machines)):
            if self.machines[i].id == id:
                return self.owed(self.machines[i], 0, UInt64.MAX)
        return 0

    def view(self, lag_ms: UInt64) -> List[Held]:
        """The caller's machines as the cloud showed them `lag_ms` ago."""
        var seen = _sub(self.clock.now_ms(), lag_ms)
        var shown = List[Held]()
        for i in range(len(self.machines)):
            if not self.machines[i].marked:
                continue
            var status = self.status_at(self.machines[i], seen)
            if status:
                shown.append(_held(self.machines[i], status.value()))
        return shown^

    # --- the lost acquires ---------------------------------------------------

    def _lost_at(self, text: String) -> Int:
        var at = 0
        while at < len(self.lost) and self.lost[at].acquire.as_str() < text:
            at += 1
        return at

    def _lost_find(self, text: String) -> Int:
        """The place of the lost acquire `text`, or -1."""
        var at = self._lost_at(text)
        if at < len(self.lost) and self.lost[at].acquire.as_str() == text:
            return at
        return -1

    def _landed_at(self, text: String) -> Int:
        var at = 0
        while at < len(self.landed) and self.landed[at].acquire.as_str() < text:
            at += 1
        return at

    def _landed_find(self, text: String) -> Int:
        """The place of the machine acquire `text` made when it was lost, or
        -1."""
        var at = self._landed_at(text)
        if at < len(self.landed) and self.landed[at].acquire.as_str() == text:
            return at
        return -1

    def expire(mut self):
        """Forgets the acquires whose hold has run out."""
        var now = self.clock.now_ms()
        var hold = self.knobs.unknown_hold_ms
        var kept = List[_Lost]()
        for i in range(len(self.lost)):
            if _add(self.lost[i].since, hold) > now:
                kept.append(self.lost[i].copy())
        self.lost = kept^

    def unanswered(self) -> Int:
        """The acquires whose answer was lost and whose call made no machine:
        they may still land. One whose call did make a machine is that
        machine, whatever became of it."""
        var n = 0
        for i in range(len(self.lost)):
            if self._landed_find(self.lost[i].acquire.as_str()) < 0:
                n += 1
        return n

    # --- making machines -----------------------------------------------------

    def next_id(self) -> HostRef:
        """The id of the next machine the cloud makes."""
        var digits = String(len(self.machines) + 1)
        while digits.byte_length() < 4:
            var joined = "0" + digits
            digits = joined^
        return HostRef("fake-" + digits)

    def running_counts(self) -> Tuple[Int, Int]:
        """The marked machines that have not ended (running and billing), and
        every machine that has not ended, the account's others included."""
        var ours = 0
        var live = 0
        for i in range(len(self.machines)):
            if not self.machines[i].ended:
                live += 1
                if self.machines[i].marked:
                    ours += 1
        return (ours, live)

    def launch(mut self, request: AcquireRequest) -> Acquired:
        """Makes a machine for `request`, if the catalog, the quota and the
        room allow: `Accepted`, or the `Refused` that says why not."""
        var found = -1
        for i in range(len(self.offers)):
            if self.offers[i].id == request.offer.id and _same_zone(
                self.offers[i].zone, request.offer.zone
            ):
                found = i
                break
        if found < 0:
            return Acquired.Refused(
                _refusal(RefusalCode.Shape, Reason.NotAllowed())
            )
        if not self.offers[found].price_cents_per_hour:
            return Acquired.Refused(
                _refusal(RefusalCode.Shape, Reason.Api("unpriced offer"))
            )
        var price = self.offers[found].price_cents_per_hour.value()
        var counts = self.running_counts()
        var running = counts[1]
        var over_quota = False
        if self.knobs.quota:
            over_quota = running >= self.knobs.quota.value()
        var full = False
        if self.knobs.capacity:
            full = running >= self.knobs.capacity.value()
        if over_quota:
            return Acquired.Refused(
                _refusal(RefusalCode.Quota, Reason.Api("quota"))
            )
        if full:
            return Acquired.Refused(
                _refusal(RefusalCode.Capacity, Reason.Api("capacity"))
            )
        var machine = _Machine(
            id=self.next_id(),
            acquire=request.acquire.as_str(),
            name=Optional[String](request.name.as_str()),
            marked=True,
            dropped=False,
            offer=self.offers[found].copy(),
            price=price,
            launched=self.clock.now_ms(),
            ended=Optional[UInt64](),
            released=Optional[UInt64](),
            user_data=request.payload.expose(),
        )
        var held = _held(machine, HostStatus.Booting())
        self.machines.append(machine^)
        return Acquired.Accepted(held^, List[Extra]())

    # --- the calls -----------------------------------------------------------

    def id(mut self) -> ProviderId:
        self.calls.append(Call.Id)
        return self.provider.copy()

    def can_launch(mut self) -> Bool:
        self.calls.append(Call.CanLaunch)
        return True

    def capabilities(mut self) -> ProviderCaps:
        """The operating systems, architectures and accelerator models
        (canonical families) of the offers it lists, and a whole machine with
        host ports, as every machine that runs the agent has."""
        self.calls.append(Call.Capabilities)
        var os = List[String]()
        var arch = List[String]()
        var models = List[Model]()
        for i in range(len(self.offers)):
            os.append(self.offers[i].os)
            arch.append(self.offers[i].arch)
            if self.offers[i].accelerator:
                models.append(self.offers[i].accelerator.value().model.copy())
        return ProviderCaps.new(os, arch, models, True, True)

    def catalog(mut self) -> List[Offer]:
        """The call is recorded and the offers are read here, when `catalog`
        is called, not when the future is polled."""
        self.calls.append(Call.Catalog)
        return self.offers.copy()

    def capacity(mut self) -> Capacity:
        """The caller's machines that have not ended, and what the quota
        leaves of it once every running machine of the account and every lost
        acquire that made no machine (it may still land) are counted (`None`
        with no quota)."""
        self.calls.append(Call.Capacity)
        self.expire()
        var counts = self.running_counts()
        var running = counts[1] + self.unanswered()
        var can_add = Optional[UInt32]()
        if self.knobs.quota:
            can_add = Optional[UInt32](
                _count(self.knobs.quota.value() - running)
            )
        return Capacity(supplied=_count(counts[0]), can_add=can_add^)

    def acquire(mut self, request: AcquireRequest) -> Acquired:
        self.calls.append(Call.Acquire)
        self.expire()
        var now = self.clock.now_ms()
        var text = request.acquire.as_str()
        var lost_at = self._lost_find(text)
        if lost_at >= 0:
            var until = _add(self.lost[lost_at].since, self.knobs.unknown_hold_ms)
            return Acquired.Deferred(_sub(until, now))
        for i in range(len(self.machines)):
            var m = self.machines[i].copy()
            if (
                m.acquire == text
                and not m.released
                and m.marked
                and not m.dropped
            ):
                var status = self.status_at(m, now)
                var shown = HostStatus.Booting()
                if status:
                    shown = status.value().copy()
                return Acquired.Accepted(_held(m, shown), List[Extra]())
        var step = self.step(Call.Acquire)
        if step.is_pass():
            return self.launch(request)
        if step.is_refuse():
            return Acquired.Refused(
                _refusal(step.code, Reason.Api("scripted"))
            )
        if step.is_lost():
            var made = Optional[HostRef]()
            if step.landed:
                var answer = self.launch(request)
                if answer.is_accepted():
                    made = Optional[HostRef](answer.held.value().id.copy())
            var at = self._landed_find(text)
            if made:
                if at >= 0:
                    self.landed[at].host = made.value().copy()
                else:
                    self.landed.insert(
                        self._landed_at(text),
                        _Landed(request.acquire.copy(), made.value().copy()),
                    )
            elif at >= 0:
                _ = self.landed.pop(at)
            self.lost.insert(
                self._lost_at(text), _Lost(request.acquire.copy(), now)
            )
            return Acquired.Unknown()
        return Acquired.Deferred(THROTTLE_WAIT_MS)

    def list(mut self) raises ProviderError -> List[Held]:
        var step = self.enter(Call.List)
        if step.is_pass():
            var shown = self.view(self.knobs.list_lag_ms)
            var kept = List[_Lost]()
            for i in range(len(self.lost)):
                var seen = False
                for j in range(len(shown)):
                    if shown[j].acquire == self.lost[i].acquire.as_str():
                        seen = True
                if not seen:
                    kept.append(self.lost[i].copy())
            self.lost = kept^
            return shown^
        if step.is_refuse():
            raise ProviderError("the list was refused")
        if step.is_lost():
            raise ProviderError("the list timed out")
        raise ProviderError("the list was throttled (429)")

    def release(mut self, id: HostRef) -> Released:
        var step = self.enter(Call.Release)
        var now = self.clock.now_ms()
        var at = -1
        for i in range(len(self.machines)):
            if self.machines[i].id == id and self.machines[i].marked:
                at = i
                break
        if at < 0:
            return Released.Refused(Claim.Foreign)
        var lands = False
        if step.is_pass():
            lands = True
        elif step.is_lost():
            lands = step.landed
        if lands:
            self.machines[at].end(now)
        if step.is_pass():
            var status = self.status_at(self.machines[at], now)
            if status:
                return Released.Terminating(status.value().copy())
            return Released.Gone()
        if step.is_refuse():
            return Released.Refused(Claim.Suspect)
        return Released.Unknown()

    def unresolved(mut self) -> List[AcquireId]:
        self.calls.append(Call.Unresolved)
        self.expire()
        var ids = List[AcquireId]()
        for i in range(len(self.lost)):
            ids.append(self.lost[i].acquire.copy())
        return ids^

    def observe(mut self, id: HostRef) -> Observed:
        """A machine of the account in the status it has now; `Absent` for an
        id the cloud never issued, a machine whose removal has passed and a
        dropped one. The read is scripted as `Call.IsGone`: any step but
        `Step.Pass` is a read with no answer."""
        var step = self.enter(Call.IsGone)
        var now = self.clock.now_ms()
        var status = Optional[HostStatus]()
        for i in range(len(self.machines)):
            if self.machines[i].id == id:
                status = self.status_at(self.machines[i], now)
                break
        if not step.is_pass():
            return Observed.Unknown()
        if status:
            return Observed.Present(status.value().copy())
        return Observed.Absent()

    def verify_instance(mut self, hello: Hello) -> Optional[HostRef]:
        """The caller's machine that was launched with the hello's name: with
        the hello's instance id when it carries one, else the one such machine
        that still runs (none when several do, as after a release and a new
        launch of the same acquire)."""
        self.calls.append(Call.VerifyInstance)
        var live = List[Int]()
        for i in range(len(self.machines)):
            var m = self.machines[i].copy()
            if not (m.marked and not m.dropped and m.name):
                continue
            if m.name.value() != hello.name:
                continue
            if hello.instance_id:
                if m.id.as_str() == hello.instance_id.value():
                    return Optional[HostRef](m.id.copy())
            elif not m.ended:
                live.append(i)
        if not hello.instance_id and len(live) == 1:
            return Optional[HostRef](self.machines[live[0]].id.copy())
        return Optional[HostRef]()

    def new_stream(mut self) -> _Notices:
        """A queue for a new event stream: it gets the reclaims made from now
        on."""
        self.calls.append(Call.Events)
        var queue = _Notices()
        self.watchers.append(queue.copy())
        return queue^

    # --- what a test does to the cloud ---------------------------------------

    def preempt(mut self, id: HostRef):
        """The cloud reclaims the machine `id`, if it holds it and it has not
        ended, and tells every stream still open if the machine is the
        caller's."""
        var now = self.clock.now_ms()
        var at = -1
        for i in range(len(self.machines)):
            if self.machines[i].id == id:
                at = i
                break
        if at < 0 or self.machines[at].ended:
            return
        self.machines[at].ended = Optional[UInt64](now)
        if not self.machines[at].marked:
            return
        var notice = ProviderEvent.Reclaimed(id)
        var open = List[_Notices]()
        for i in range(len(self.watchers)):
            if self.watchers[i].is_held_elsewhere():
                self.watchers[i].push(notice)
                open.append(self.watchers[i].copy())
        self.watchers = open^

    def add_foreign(mut self, name: Optional[String], var offer: Offer) -> HostRef:
        """Adds a machine to the account that no acquire of the caller
        launched, running from now on `offer`."""
        var id = self.next_id()
        var price: UInt64 = 0
        if offer.price_cents_per_hour:
            price = offer.price_cents_per_hour.value()
        self.machines.append(
            _Machine(
                id=id.copy(),
                acquire=String(""),
                name=name.copy(),
                marked=False,
                dropped=False,
                offer=offer^,
                price=price,
                launched=self.clock.now_ms(),
                ended=Optional[UInt64](),
                released=Optional[UInt64](),
                user_data=String(""),
            )
        )
        return id^

    def drop_machine(mut self, id: HostRef):
        """The cloud drops the machine `id` at once: it stops running and
        billing, and a read of it by id answers that it does not exist."""
        var now = self.clock.now_ms()
        for i in range(len(self.machines)):
            if self.machines[i].id == id:
                if not self.machines[i].ended:
                    self.machines[i].ended = Optional[UInt64](now)
                self.machines[i].dropped = True
                return
