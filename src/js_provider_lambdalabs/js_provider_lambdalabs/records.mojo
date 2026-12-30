# =============================================================================
# records.mojo: what the provider remembers of the instances it holds, for the
# calls that answer with no request to the API: how many it supplies and could
# add, which of them a first hello comes from, and the architectures its
# catalog has carried.
#
# The port of `provider/records.rs` of the Rust crate js-provider-lambdalabs.
# It is kept from what the provider last listed, launched, released and read by
# id, so it can lag the account; it never decides a launch (the launch guard
# reads a fresh list for that).
#
# Every instance is kept by its id, so one instance is counted once whichever
# source named it. A launch answer only adds an instance the records do not
# know: it never brings back an older status over a later release or read, and
# never brings back an instance a read or a release found gone. A list is the
# account's word: it replaces what it shows (and clears a gone mark for an
# instance it shows), and keeps the instances the launch guard holds that it
# does not show yet.
#
# What differs from the Rust crate: the maps and sets are lists kept sorted by
# key (a linear scan finds a key). As in Rust, `_gone` gains an entry for
# every instance ever found gone and is never trimmed, so it grows with a run.
# =============================================================================

from js_elastic import (
    Capacity,
    Claim,
    Extra,
    Held,
    HostName,
    HostRef,
    HostStatus,
    Observed,
    Offer,
    Released,
)


@fieldwise_init
struct Listing(Copyable, Movable):
    """One row a list showed: the claim its marks make and the machine."""

    var claim: Claim
    var held: Held


@fieldwise_init
struct Pending(Copyable, Movable):
    """A launch sent with no answer yet: its acquire id and the number of its
    attempt."""

    var acquire: String
    var attempt: UInt64


@fieldwise_init
struct _Suspect(Copyable, Movable):
    var id: HostRef
    var status: HostStatus


@fieldwise_init
struct _Link(Copyable, Movable):
    var acquire: String
    var attempt: UInt64
    var id: HostRef


def _held_at(rows: List[Held], id: HostRef) -> Int:
    for i in range(len(rows)):
        if rows[i].id == id:
            return i
    return -1


def _put_held(mut rows: List[Held], var row: Held):
    """Inserts `row` by its id, replacing the one of that id."""
    var at = 0
    while at < len(rows) and rows[at].id < row.id:
        at += 1
    if at < len(rows) and rows[at].id == row.id:
        rows[at] = row^
    else:
        rows.insert(at, row^)


def _put_ref(mut ids: List[HostRef], id: HostRef):
    var at = 0
    while at < len(ids) and ids[at] < id:
        at += 1
    if at < len(ids) and ids[at] == id:
        return
    ids.insert(at, id.copy())


def _has_ref(ids: List[HostRef], id: HostRef) -> Bool:
    for i in range(len(ids)):
        if ids[i] == id:
            return True
    return False


def _put_suspect(mut rows: List[_Suspect], id: HostRef, status: HostStatus):
    var at = 0
    while at < len(rows) and rows[at].id < id:
        at += 1
    if at < len(rows) and rows[at].id == id:
        rows[at].status = status.copy()
    else:
        rows.insert(at, _Suspect(id.copy(), status.copy()))


def _put_pending(mut rows: List[Pending], acquire: String, attempt: UInt64):
    var at = 0
    while at < len(rows) and rows[at].acquire < acquire:
        at += 1
    if at < len(rows) and rows[at].acquire == acquire:
        rows[at].attempt = attempt
    else:
        rows.insert(at, Pending(acquire, attempt))


def _attempt_of(rows: List[Pending], acquire: String) -> Optional[UInt64]:
    for i in range(len(rows)):
        if rows[i].acquire == acquire:
            return Optional[UInt64](rows[i].attempt)
    return None


def _linked(links: List[_Link], acquire: String) -> Bool:
    for i in range(len(links)):
        if links[i].acquire == acquire:
            return True
    return False


def _ending(status: HostStatus) -> Bool:
    """Whether a machine in `status` is on its way out, so no longer supplied
    and not one a first hello comes from."""
    return (
        status == HostStatus.Terminating()
        or status == HostStatus.Terminated()
        or status == HostStatus.Preempted()
    )


def _count(n: Int) -> UInt32:
    if n > 4294967295:
        return 4294967295
    return UInt32(n)


struct Records(Movable):
    """The instances the provider knows of."""

    # Ours, by id, as the latest list, launch answer, release or read by id
    # left them.
    var _held: List[Held]
    # The ids a read by id or a release found gone.
    var _gone: List[HostRef]
    # The instances the launch guard holds that no list had shown as ours when
    # it last settled: a list that does not show them yet keeps them.
    var _answered: List[HostRef]
    # The instances with some of our marks, not all, by id, with their status.
    # They count toward `max_machines` until they are terminated or gone.
    var _suspects: List[_Suspect]
    # The acquire ids of launches sent with no answer yet, each with the number
    # of its attempt.
    var _unresolved: List[Pending]
    # For a launch with no answer, by acquire id, the attempt and the instance
    # found to be the one it made: one of its acquire id that the records held,
    # not ending, while that attempt was unanswered. The link stays when that
    # instance ends, so the launch is not counted again, and goes when another
    # attempt of the acquire id is unanswered, so a later attempt never
    # inherits it; an instance already ending when an attempt was sent is an
    # earlier one and is never linked.
    var _resolved: List[_Link]
    # The architectures the catalog has carried, sorted.
    var _arches: List[String]

    def __init__(out self):
        self._held = List[Held]()
        self._gone = List[HostRef]()
        self._answered = List[HostRef]()
        self._suspects = List[_Suspect]()
        self._unresolved = List[Pending]()
        self._resolved = List[_Link]()
        self._arches = List[String]()

    def listed(mut self, rows: List[Listing]):
        """A list worked and showed `rows`, each with the claim its marks
        make."""
        var held = List[Held]()
        var suspects = List[_Suspect]()
        for row in rows:
            if row.claim == Claim.Ours:
                var at = 0
                while at < len(self._gone):
                    if self._gone[at] == row.held.id:
                        _ = self._gone.pop(at)
                    else:
                        at += 1
                _put_held(held, row.held.copy())
            elif row.claim == Claim.Suspect:
                _put_suspect(suspects, row.held.id, row.held.status)
        for id in self._answered:
            var at = _held_at(self._held, id)
            if at >= 0 and _held_at(held, id) < 0:
                _put_held(held, self._held[at].copy())
        self._held = held^
        self._suspects = suspects^
        self._resolve()

    def guarded(mut self, answered: List[Held], unresolved: List[Pending], extras: List[Extra]):
        """After an acquire the launch guard holds `answered` (every instance a
        launch answered with that no list has shown as ours) and `unresolved`
        (the acquire ids of launches with no answer, each with its attempt);
        `extras` are the instances the acquire's own answer released."""
        self._answered.clear()
        for row in answered:
            _put_ref(self._answered, row.id)
            if not _has_ref(self._gone, row.id) and _held_at(self._held, row.id) < 0:
                _put_held(self._held, row.copy())
        self._unresolved = List[Pending]()
        for pending in unresolved:
            _put_pending(self._unresolved, pending.acquire, pending.attempt)
        var kept = List[_Link]()
        for link in self._resolved:
            var open = _attempt_of(self._unresolved, link.acquire)
            if open and open.value() == link.attempt:
                kept.append(link.copy())
        self._resolved = kept^
        self._resolve()
        for extra in extras:
            self.released(extra.id, extra.released)

    def released(mut self, id: HostRef, released: Released):
        """A release of `id` read back `released`."""
        if released.is_terminating():
            self._set_status(id, released.status)
        elif released.is_gone():
            self._forget(id)

    def observed(mut self, id: HostRef, observed: Observed):
        """A read of `id` by id found `observed`."""
        if observed.is_present():
            self._set_status(id, observed.status)
        elif observed.is_absent():
            self._forget(id)

    def offered(mut self, offers: List[Offer]):
        """The catalog carried `offers`."""
        for offer in offers:
            var at = 0
            while at < len(self._arches) and self._arches[at] < offer.arch:
                at += 1
            if at < len(self._arches) and self._arches[at] == offer.arch:
                continue
            self._arches.insert(at, offer.arch.copy())

    def arches(self) -> List[String]:
        """The architectures the catalog has carried."""
        return self._arches.copy()

    def _resolve(mut self):
        """Links each launch with no answer, not linked yet, to a held instance
        of its acquire id that is not ending."""
        for row in self._held:
            if _ending(row.status):
                continue
            var open = _attempt_of(self._unresolved, row.acquire)
            if open and not _linked(self._resolved, row.acquire):
                self._resolved.append(_Link(row.acquire.copy(), open.value(), row.id.copy()))

    def _set_status(mut self, id: HostRef, status: HostStatus):
        var at = _held_at(self._held, id)
        if at >= 0:
            self._held[at].status = status.copy()
        for i in range(len(self._suspects)):
            if self._suspects[i].id == id:
                self._suspects[i].status = status.copy()

    def _forget(mut self, id: HostRef):
        var at = _held_at(self._held, id)
        if at >= 0:
            _ = self._held.pop(at)
        var s = 0
        while s < len(self._suspects):
            if self._suspects[s].id == id:
                _ = self._suspects.pop(s)
            else:
                s += 1
        _put_ref(self._gone, id)

    def capacity(self, max_machines: Int) -> Capacity:
        """The instances supplied (held and not ending) and how many more
        `max_machines` allows once every instance it counts is counted once:
        ours and not terminated, the suspects that are not terminated, and the
        launches with no answer not linked to the instance they made."""
        var supplied = 0
        var live = 0
        for row in self._held:
            if not _ending(row.status):
                supplied += 1
            if row.status != HostStatus.Terminated():
                live += 1
        var suspects = 0
        for suspect in self._suspects:
            if suspect.status != HostStatus.Terminated():
                suspects += 1
        var unanswered = 0
        for pending in self._unresolved:
            if not _linked(self._resolved, pending.acquire):
                unanswered += 1
        var counted = live + suspects + unanswered
        var room = max_machines - counted
        if room < 0:
            room = 0
        return Capacity(supplied=_count(supplied), can_add=Optional[UInt32](_count(room)))

    def verify(self, name: HostName, instance: Optional[String]) -> Optional[HostRef]:
        """The instance a hello named `name` comes from. With `instance`, the
        held instance of that name and id. Without it, the one held instance of
        that name that is not ending; `None` when there is none, or more than
        one (a hello by name alone cannot tell them apart)."""
        var wanted = name.as_str()
        var live = List[HostRef]()
        for row in self._held:
            if not row.name or row.name.value() != wanted:
                continue
            if instance:
                if row.id.as_str() == instance.value():
                    return Optional[HostRef](row.id.copy())
            elif not _ending(row.status):
                live.append(row.id.copy())
        if not instance and len(live) == 1:
            return Optional[HostRef](live[0].copy())
        return None
