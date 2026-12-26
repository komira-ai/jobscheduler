# =============================================================================
# cloud.mojo: the fake cloud: a `CapacityProvider` over memory that keeps its
# own bill, and the event stream it hands out (`ElasticFake`, `FakeEvents`).
#
# The port of `crates/js-elastic-fake/src/cloud.rs`. The state and what each
# call does to it are in `_cloud_state.mojo`; `ElasticFake` holds that state
# behind an `ArcPointer`, so every copy of it is the same cloud, and every
# method takes `self`.
# =============================================================================

from std.memory import ArcPointer

from js_elastic import (
    AcquireId,
    AcquireRequest,
    Acquired,
    BootStep,
    Capacity,
    CapacityProvider,
    CheckResult,
    EventStream,
    Held,
    Hello,
    HostRef,
    Observed,
    Offer,
    ProviderCaps,
    ProviderError,
    ProviderEvent,
    ReadHandle,
    ReadyCatalog,
    Released,
)
from js_types import ProviderId

from ._cloud_state import (
    Knobs,
    PAYLOAD_LIMIT,
    _Lost,
    _Notices,
    _State,
    _provider_id,
)
from .bill import Bill, Billing
from .clock import FakeClock
from .script import Call, Step


struct FakeEvents(EventStream, Movable):
    """The notices of one stream `ElasticFake.events` handed out: the
    reclaims `ElasticFake.preempt` made after it was taken, in the order of
    the preemptions. It holds its own queue, which the cloud fills."""

    var _notices: _Notices

    def __init__(out self, var notices: _Notices):
        self._notices = notices^

    def next(mut self) -> Optional[ProviderEvent]:
        """The oldest notice not read yet; `None` when none is waiting."""
        return self._notices.pop()


struct ElasticFake(CapacityProvider, Copyable, Movable):
    """An elastic cloud in memory.

    It implements `CapacityProvider`, so a scaler, a registry and a server can
    run against it, and it scripts what real clouds do: capacity refusal,
    quota, denial, a request that does not fit, preemption (with a notice on
    its event stream), a call that gets no answer (and may have landed), a 429
    storm, a list that fails, a release that is refused, a list that lags the
    truth, a machine of the account it did not launch, and a machine the cloud
    drops.

    It keeps its own bill: from the times the cloud launched and ended each
    machine, at the `Billing` granularity of the provider it stands for, at
    the price in its own catalog. The scaler's arithmetic is not consulted, so
    a test that compares the two can catch an accounting bug. Time is a
    `FakeClock`; the cloud never reads the system clock and never touches a
    network. A copy of it is the same cloud."""

    comptime Catalog = ReadyCatalog
    comptime Events = FakeEvents

    var _c: ArcPointer[_State]

    def __init__(
        out self,
        clock: FakeClock,
        billing: Billing,
        var offers: List[Offer],
    ) raises:
        """A cloud that bills as `billing` and lists `offers`, on `clock`,
        with no limits and every call working."""
        self._c = ArcPointer[_State](
            _State(clock, billing, _provider_id(), offers^)
        )

    def clock(self) -> FakeClock:
        """The cloud's clock (the same time as every copy of it)."""
        return self._c[].clock.copy()

    def read_handle(self) -> ReadHandle[Self]:
        """The cloud seen through its reads only: what a pool in plan mode is
        given."""
        return ReadHandle[Self](self.copy())

    def knobs(self) -> Knobs:
        """The limits and delays now."""
        return self._c[].knobs.copy()

    def set_knobs(self, knobs: Knobs):
        """Replaces the limits and delays."""
        self._c[].knobs = knobs.copy()

    def script(self, call: Call, steps: List[Step]):
        """Queues `steps` for `call`, after the ones already queued. Each call
        of that kind takes the oldest step; with none queued it takes the step
        set by `script_forever` (by default `Step.Pass`)."""
        self._c[].script(call, steps)

    def script_forever(self, call: Call, step: Step):
        """Makes every call of kind `call` that has no queued step take
        `step`, for good, or until this is called again.
        `script_forever(call, Step.Pass())` ends a storm."""
        self._c[].script_forever(call, step)

    def script_next(self, step: Step):
        """Makes the next scripted call, of whatever kind, take `step` before
        any step queued for its kind. An acquire takes it only when it reaches
        the cloud: not when it is deferred or answered with a machine it
        launched before."""
        self._c[].next = Optional[Step](step)

    def calls(self) -> List[Call]:
        """Every call made so far, in order, whether it worked or not."""
        return self._c[].calls.copy()

    def count(self, call: Call) -> Int:
        """How many times `call` was made."""
        return self._c[].count(call)

    def preempt(self, id: HostRef):
        """The cloud reclaims the machine `id`: it stops running and billing
        now and reads `preempted` until it is released, and every event stream
        open now gets `ProviderEvent.Reclaimed` for it, in the order of the
        preemptions. An id the cloud does not hold, or a machine that has
        already ended, changes nothing and sends no notice. A machine the
        caller did not launch (`add_foreign`) is reclaimed all the same, with
        no notice: the notices are about the caller's machines."""
        self._c[].preempt(id)

    def add_foreign(self, name: Optional[String], var offer: Offer) -> HostRef:
        """Adds a machine to the account that no acquire of the caller
        launched (another scheduler's, named `name`, or an unmarked one with no
        name), running from now on `offer`, and returns its id. A list does
        not show it, a release refuses it as foreign and a hello is never
        matched to it; a read by id finds it, and it counts toward the quota
        and the room as every running machine of the account does."""
        return self._c[].add_foreign(name, offer^)

    def drop_machine(self, id: HostRef):
        """The cloud drops the machine `id` at once, as a delete made outside
        the scheduler does: it stops running and billing, and a read of it by
        id answers that it does not exist. An id the cloud does not hold
        changes nothing."""
        self._c[].drop_machine(id)

    def released(self) -> List[HostRef]:
        """The machines a release has ended, in the order they were
        launched."""
        var ids = List[HostRef]()
        for i in range(len(self._c[].machines)):
            if self._c[].machines[i].released:
                ids.append(self._c[].machines[i].id.copy())
        return ids^

    def forget_calls_in_flight(self):
        """The program that calls the cloud restarts: it forgets the acquires
        whose answer it never got. The machines are the cloud's and stay."""
        self._c[].lost = List[_Lost]()

    def truth(self) -> List[Held]:
        """The caller's machines as the cloud holds them now, with no lag and
        no scripted failure: what is true, for a test to check what the
        scheduler believes against."""
        return self._c[].view(0)

    def running(self) -> List[HostRef]:
        """The machines that have not ended: running and billing."""
        var ids = List[HostRef]()
        for i in range(len(self._c[].machines)):
            if not self._c[].machines[i].ended:
                ids.append(self._c[].machines[i].id.copy())
        return ids^

    def launched(self) -> Int:
        """How many machines the cloud has made so far, the ones `add_foreign`
        added included."""
        return len(self._c[].machines)

    def user_data(self, n: Int) raises -> String:
        """The user data the `n`th machine launched (from zero) was given.
        Raises when fewer than `n + 1` machines were launched."""
        if n < 0 or n >= len(self._c[].machines):
            raise Error(
                "user_data: fewer than "
                + String(n + 1)
                + " machines were launched"
            )
        return self._c[].machines[n].user_data

    def bill(self) -> Bill:
        """The whole bill: every machine billed for the time it ran, rounded
        as the provider rounds, a running one as if it ended now."""
        return self.bill_between(0, UInt64.MAX)

    def bill_between(self, from_ms: UInt64, to_ms: UInt64) -> Bill:
        """The part of the bill whose billed time falls between `from_ms` and
        `to_ms` (milliseconds on the cloud's clock). A machine is billed from
        its launch for the provider's rounding of the time it ran (a running
        one, as if it ended now), at the price its offer had in this cloud's
        catalog."""
        return Bill(self._c[].bill_between(from_ms, to_ms))

    def bill_of(self, id: HostRef) -> Bill:
        """The whole bill of the machine `id`; nothing for an id the cloud
        does not hold."""
        return Bill(self._c[].bill_of(id))

    # --- CapacityProvider ----------------------------------------------------

    def id(self) -> ProviderId:
        """The fake's name as a provider: `fake`."""
        return self._c[].id()

    def can_launch(self) -> Bool:
        """Always `True`."""
        return self._c[].can_launch()

    def capabilities(self) -> ProviderCaps:
        """The operating systems, architectures and accelerator models
        (canonical families) of the offers it lists, and a whole machine with
        host ports, as every machine that runs the agent has."""
        return self._c[].capabilities()

    def catalog(self) -> ReadyCatalog:
        """The call is recorded and the offers are read when `catalog` is
        called, not when the future is polled; the future is already
        complete."""
        return ReadyCatalog.offers(self._c[].catalog())

    def capacity(self) -> Capacity:
        """The caller's machines that have not ended, and what the quota
        leaves of it once every running machine of the account and every lost
        acquire that made no machine (it may still land) are counted (`None`
        with no quota)."""
        return self._c[].capacity()

    def checks(self) -> List[CheckResult]:
        """No checks."""
        self._c[].calls.append(Call.Checks)
        return List[CheckResult]()

    def host_prep(self, offer: Offer) -> List[BootStep]:
        """No host preparation."""
        self._c[].calls.append(Call.HostPrep)
        return List[BootStep]()

    def payload_limit(self) -> Int:
        """`PAYLOAD_LIMIT`."""
        self._c[].calls.append(Call.PayloadLimit)
        return PAYLOAD_LIMIT

    def acquire(self, request: AcquireRequest) -> Acquired:
        """Launches a machine for `request`, or answers the one an earlier
        acquire of its id launched, or answers as the script says."""
        return self._c[].acquire(request)

    def list(self) raises ProviderError -> List[Held]:
        """The caller's machines as the cloud showed them `list_lag_ms` ago,
        or the failure the script gives."""
        return self._c[].list()

    def release(self, id: HostRef) -> Released:
        """Ends the machine `id`, if the caller launched it, as the script
        says."""
        return self._c[].release(id)

    def unresolved(self) -> List[AcquireId]:
        """The acquires whose answer was lost and whose hold has not run out,
        sorted by their text."""
        return self._c[].unresolved()

    def observe(self, id: HostRef) -> Observed:
        """A machine of the account in the status it has now; `Absent` for an
        id the cloud never issued, a machine whose removal has passed and a
        dropped one. The read is scripted as `Call.IsGone`: any step but
        `Step.Pass` is a read with no answer."""
        return self._c[].observe(id)

    def verify_instance(self, hello: Hello) -> Optional[HostRef]:
        """The caller's machine that was launched with the hello's name: with
        the hello's instance id when it carries one, else the one such machine
        that still runs (none when several do, as after a release and a new
        launch of the same acquire)."""
        return self._c[].verify_instance(hello)

    def events(self) -> Optional[FakeEvents]:
        """A stream of the reclaims `preempt` makes from now on."""
        return Optional[FakeEvents](FakeEvents(self._c[].new_stream()))
