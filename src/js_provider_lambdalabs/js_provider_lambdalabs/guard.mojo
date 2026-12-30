# =============================================================================
# guard.mojo: what the launch lock protects: the guard's memory of the launches
# it sent, and the settling of that memory against a fresh list.
#
# The port of `Launching`, `Answered`, `settle` and `still_held` of
# `provider.rs` of the Rust crate js-provider-lambdalabs. Times are the
# nanoseconds of a `clock.Clock`. The lists are keyed and kept sorted by
# acquire id (as the Rust maps are ordered). As in Rust, `attempts` gains an entry
# for every distinct acquire id and is never trimmed, so it grows with the acquires
# of a run, and each operation on it is a linear scan or insert.
# =============================================================================

import log
from log import ArgStr

from js_elastic import Claim, Held, HostRef, HostStatus, Observed

from .account import trust_absent
from .api import LambdaApi
from .model import Instance, InstanceId
from .own import Owner


def warn(text: String):
    """Writes `text` as a warning of this package."""
    log.warn["{}", "js_provider_lambdalabs"](ArgStr(text))


def error(text: String):
    """Writes `text` as an error of this package."""
    log.error["{}", "js_provider_lambdalabs"](ArgStr(text))


def info(text: String):
    """Writes `text` as information of this package."""
    log.info["{}", "js_provider_lambdalabs"](ArgStr(text))


def debug(text: String):
    """Writes `text` as a debug line of this package."""
    log.debug["{}", "js_provider_lambdalabs"](ArgStr(text))


@fieldwise_init
struct Sent(Copyable, Movable):
    """A launch sent that got no answer: its acquire id and when it was sent."""

    var acquire: String
    var at_ns: UInt64


@fieldwise_init
struct Attempt(Copyable, Movable):
    """The number of the last launch sent for an acquire id."""

    var acquire: String
    var number: UInt64


@fieldwise_init
struct Probe(Copyable, Movable):
    """What the read by id of an unlisted instance found."""

    var id: HostRef
    var observed: Observed


@fieldwise_init
struct Answered(Copyable, Movable):
    """An instance a launch answered with that no list has shown as ours yet."""

    # What the answer named.
    var held: Held
    # The same instance's id, in the form the API takes.
    var id: InstanceId
    # Whether this is the instance the launch is answered with on a retry. A
    # launch asks for one instance; any other id it returns is an extra,
    # counted all the same.
    var primary: Bool
    # When the instance is read by id next: the launch time plus the hold, then
    # the time of each probe plus the hold.
    var due_ns: UInt64


struct Launching(Movable):
    """What the launch lock protects: the guard's memory. Holding the lock
    across the list and the launch is what lets one launch run at a time."""

    # When the last launch was sent.
    var last_launch: Optional[UInt64]
    # Launches sent that got no answer, by acquire id, with the time they were
    # sent. An entry ends when a list shows the instance, when the launch is
    # answered, or when the hold runs out.
    var unknown: List[Sent]
    # How many launches have been sent.
    var sent: UInt64
    # The number of the last launch sent for each acquire id: a launch sent
    # again under the same acquire id is another attempt, which the records
    # must not take for the one before.
    var attempts: List[Attempt]
    # Instances a launch answered with, until a list shows them as ours. A list
    # can lag a write, so for a while an instance exists only in the API's
    # list-to-be: it counts toward `max_machines` and a retry of the same
    # acquire gets the earlier answer. An entry never ends on the clock alone,
    # because an instance we may own must not leave the count while it might
    # exist. It ends when a list shows a row of that id that is ours, or when
    # the probe made once the hold has run out finds the instance terminated
    # or (a trusted 404) gone. A probe that finds it, or fails, holds the entry
    # for another period.
    var answered: List[Answered]
    # What the probes of unlisted instances read, since an acquire last copied
    # the guard into the records.
    var probed: List[Probe]

    def __init__(out self):
        self.last_launch = None
        self.unknown = List[Sent]()
        self.sent = 0
        self.attempts = List[Attempt]()
        self.answered = List[Answered]()
        self.probed = List[Probe]()

    def unknown_at(self, acquire: String) -> Optional[UInt64]:
        """When the launch of `acquire` that got no answer was sent."""
        for entry in self.unknown:
            if entry.acquire == acquire:
                return Optional[UInt64](entry.at_ns)
        return None

    def mark_unknown(mut self, acquire: String, at_ns: UInt64):
        """Notes a launch of `acquire` sent at `at_ns`."""
        var at = 0
        while at < len(self.unknown) and self.unknown[at].acquire < acquire:
            at += 1
        if at < len(self.unknown) and self.unknown[at].acquire == acquire:
            self.unknown[at].at_ns = at_ns
        else:
            self.unknown.insert(at, Sent(acquire, at_ns))

    def clear_unknown(mut self, acquire: String):
        """Forgets the launch of `acquire` that got no answer."""
        for i in range(len(self.unknown)):
            if self.unknown[i].acquire == acquire:
                _ = self.unknown.pop(i)
                return

    def note_attempt(mut self, acquire: String, number: UInt64):
        """Notes `number` as the last launch sent for `acquire`."""
        for i in range(len(self.attempts)):
            if self.attempts[i].acquire == acquire:
                self.attempts[i].number = number
                return
        self.attempts.append(Attempt(acquire, number))

    def attempt_of(self, acquire: String) -> UInt64:
        """The number of the last launch sent for `acquire`, 0 when none."""
        for entry in self.attempts:
            if entry.acquire == acquire:
                return entry.number
        return 0


def saturating_add(a: UInt64, b: UInt64) -> UInt64:
    """`a + b`, at most `UInt64.MAX`."""
    if a > UInt64.MAX - b:
        return UInt64.MAX
    return a + b


def saturating_sub(a: UInt64, b: UInt64) -> UInt64:
    """`a - b`, at least 0."""
    if a < b:
        return 0
    return a - b


def settle[
    A: LambdaApi
](
    api: A,
    owner: Owner,
    mut gate: Launching,
    rows: List[Instance],
    now_ns: UInt64,
    hold_ns: UInt64,
    mut trusted: Bool,
):
    """Forgets the unknown launches a list shows or the hold has outlasted
    (after the hold a list is trusted), and the answered instances that
    `still_held` no longer holds. `trusted` is the provider's flag that a list
    has worked."""
    var unknown = List[Sent]()
    for entry in gate.unknown:
        var seen = False
        for row in rows:
            var acquire = Owner.acquire_of(row)
            if acquire and acquire.value() == entry.acquire:
                seen = True
        if not seen and saturating_sub(now_ns, entry.at_ns) < hold_ns:
            unknown.append(entry.copy())
    gate.unknown = unknown^
    var answered = List[Answered]()
    for i in range(len(gate.answered)):
        var launched = gate.answered[i].copy()
        if still_held(api, owner, launched, rows, now_ns, hold_ns, gate.probed, trusted):
            answered.append(launched^)
    gate.answered = answered^


def still_held[
    A: LambdaApi
](
    api: A,
    owner: Owner,
    mut launched: Answered,
    rows: List[Instance],
    now_ns: UInt64,
    hold_ns: UInt64,
    mut probed: List[Probe],
    mut trusted: Bool,
) -> Bool:
    """Whether the answered instance still counts. A list row of its id that is
    ours ends it; a row with fewer marks does not (it is not read as ours, and a
    row with none is filtered out of the live set). When the hold has run out
    the instance is read by id: found and not terminated, or any error, keeps it
    for another hold; only a terminated reading or a 404 that `trust_absent`
    accepts ends it. What a probe reads is added to `probed`, for the records."""
    for row in rows:
        if row.id == launched.id and owner.claim(row) == Claim.Ours:
            return False
    if now_ns < launched.due_ns:
        return True
    var observed = Observed.Unknown()
    try:
        var found = api.get_instance(launched.id)
        observed = Observed.Present(found.status.copy())
    except failure:
        if trust_absent(api, failure, trusted):
            observed = Observed.Absent()
        else:
            warn(String(failure) + ": the probe of an unlisted instance failed; still counting it: " + String(launched.id))
    var ended = observed.is_absent() or (observed.is_present() and observed.status == HostStatus.Terminated())
    probed.append(Probe(launched.held.id.copy(), observed^))
    var keep = not ended
    if keep:
        warn("an answered instance is still not listed as ours; still counting it: " + String(launched.id))
        launched.due_ns = saturating_add(now_ns, hold_ns)
    return keep
