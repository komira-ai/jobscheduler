# =============================================================================
# in_flight.mojo: the launches whose provider call is out: each acquire the shell
# has handed to the provider and whose answer has not come back yet.
#
# The port of crates/js-lease-server/src/scaler/in_flight.rs. A tick works on a copy
# of the shell's memory and swaps it in only when the tick is done, so the record of
# a launch being made is not readable until its answer is in. This is what a reader
# (the operator's listing of the providers) sees of the call meanwhile. An entry is
# put in just before the provider is called, with the time of the server's clock
# then, and taken out as soon as the call returns or raises (`Landing.end`, which the
# caller runs in a `finally`), so it holds only calls in progress. Nothing here is
# written to disk: after a restart no call is out.
# =============================================================================

from std.memory import ArcPointer
from sync import SpinMutex

from js_scaler import AcquirePlan, Millis, OrderedMap


@fieldwise_init
struct InFlight(Copyable, Movable):
    """One launch whose provider call is out."""

    # The pool the machine is for.
    var pool: String
    # The name the machine is given, which it registers under.
    var host: String
    # The offer asked for: the provider's instance type.
    var offer: String
    # The offer's zone, when it names one.
    var zone: Optional[String]
    # When the provider was called, by the server's clock.
    var since: Millis

    @staticmethod
    def of(plan: AcquirePlan, since: Millis) -> Self:
        """The launch `plan` describes, called at `since`."""
        return Self(
            pool=plan.pool.copy(),
            host=plan.name.copy(),
            offer=plan.offer.id.copy(),
            zone=plan.offer.zone.copy(),
            since=since,
        )


struct _Entries(Movable):
    """The launches out, by acquire id, under `mutex`. The lock is taken only to put
    an entry in, take it out or copy the entries, never across the provider's
    call."""

    var mutex: SpinMutex
    var launches: OrderedMap[String, InFlight]

    def __init__(out self):
        self.mutex = SpinMutex()
        self.launches = OrderedMap[String, InFlight]()


struct Out(Copyable, Movable):
    """The launches out now. A copy is a handle on the same launches."""

    var _entries: ArcPointer[_Entries]

    def __init__(out self):
        """No launch is out."""
        self._entries = ArcPointer[_Entries](_Entries())

    def __init__(out self, *, copy: Self):
        """A handle on the same launches."""
        self._entries = copy._entries

    def begin(self, plan: AcquirePlan, since: Millis) -> Landing:
        """Notes that the provider is called now, at `since`, for `plan`; the entry
        lasts until `end` of the `Landing` returned."""
        var key = plan.acquire.as_str()
        ref entries = self._entries[]
        entries.mutex.lock()
        entries.launches.insert(key.copy(), InFlight.of(plan, since))
        entries.mutex.unlock()
        return Landing(self.copy(), key^)

    def now(self) -> List[InFlight]:
        """The launches out now, by acquire id."""
        ref entries = self._entries[]
        entries.mutex.lock()
        var out = List[InFlight]()
        for i in range(len(entries.launches)):
            out.append(entries.launches.value_at(i))
        entries.mutex.unlock()
        return out^


struct Landing(Movable):
    """The entry of one launch whose call is out; `end` takes it out."""

    var _out: Out
    var _key: String

    def __init__(out self, var out: Out, var key: String):
        self._out = out^
        self._key = key^

    def end(self):
        """Takes the entry out: the call returned or raised."""
        ref entries = self._out._entries[]
        entries.mutex.lock()
        _ = entries.launches.remove(self._key)
        entries.mutex.unlock()
