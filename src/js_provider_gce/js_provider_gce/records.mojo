# =============================================================================
# records.mojo: what the provider remembers of the instances it holds, for the
# calls that answer with no request to the cloud: how many it supplies and could
# add, which of them a first hello comes from, and the architectures and
# accelerator models its catalog has carried.
#
# The port of `provider/records.rs` of the Rust crate js-provider-gce. It is
# kept from what the provider last listed, launched, released and read, so it
# can lag the project; it never decides a launch (the launch guard reads a
# fresh list of the acquire for that).
#
# Every instance is kept by its reference, so one instance is counted once
# whichever source named it. A list is the project's word: it replaces what it
# shows, and keeps the instances this provider launched that it does not show
# yet (a read after a write can lag it). A read that shows only some instances,
# such as the lookup of one acquire, only adds and updates.
#
# What differs from the Rust crate: the maps and sets are lists kept sorted by
# key (a linear scan finds a key; each holds at most the instances of the
# project the provider counts).
# =============================================================================

from js_elastic import Capacity, Claim, Held, HostName, HostRef, HostStatus, Observed, Offer, Released
from js_types import Model


@fieldwise_init
struct _Suspect(Copyable, Movable):
    var id: HostRef
    var status: HostStatus


def _held_at(rows: List[Held], id: HostRef) -> Int:
    for i in range(len(rows)):
        if rows[i].id == id:
            return i
    return -1


def _put_held(mut rows: List[Held], var row: Held):
    """Inserts `row` by its reference, replacing the one of that reference."""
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


def _drop_ref(mut ids: List[HostRef], id: HostRef):
    for i in range(len(ids)):
        if ids[i] == id:
            _ = ids.pop(i)
            return


def _suspect_at(rows: List[_Suspect], id: HostRef) -> Int:
    for i in range(len(rows)):
        if rows[i].id == id:
            return i
    return -1


def _put_suspect(mut rows: List[_Suspect], id: HostRef, status: HostStatus):
    var at = 0
    while at < len(rows) and rows[at].id < id:
        at += 1
    if at < len(rows) and rows[at].id == id:
        rows[at].status = status.copy()
    else:
        rows.insert(at, _Suspect(id.copy(), status.copy()))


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


def _id_part(reference: String) -> String:
    """The text after the last `/` of `reference`, or all of it."""
    return String(reference[byte = reference.rfind("/").or_else(-1) + 1 :])


struct Records(Movable):
    """The instances the provider knows of."""

    # Ours, by reference, as the latest list, launch answer, release or read
    # left them.
    var _held: List[Held]
    # The instances a launch answered with that no read has shown yet: a list
    # that does not show them keeps them.
    var _pending: List[HostRef]
    # The instances with some of our marks, not all, by reference, with their
    # status. They count toward `max_machines` until they are terminated or
    # gone.
    var _suspects: List[_Suspect]
    # The names of the instances of the acquires whose insert got no answer.
    var _unresolved: List[String]
    # The architectures the catalog has carried, sorted.
    var _arches: List[String]
    # The accelerator models the catalog has carried, sorted by name.
    var _models: List[Model]

    def __init__(out self):
        self._held = List[Held]()
        self._pending = List[HostRef]()
        self._suspects = List[_Suspect]()
        self._unresolved = List[String]()
        self._arches = List[String]()
        self._models = List[Model]()

    def seen(mut self, var rows: List[Tuple[Claim, Held]]):
        """A read showed `rows`, each with the claim its marks make; it may
        show only some of the project's instances, so nothing it does not show
        is dropped."""
        for row in rows:
            var held = row[1].copy()
            _drop_ref(self._pending, held.id)
            if row[0] == Claim.Ours:
                var at = _suspect_at(self._suspects, held.id)
                if at >= 0:
                    _ = self._suspects.pop(at)
                _put_held(self._held, held^)
            elif row[0] == Claim.Suspect:
                var at = _held_at(self._held, held.id)
                if at >= 0:
                    _ = self._held.pop(at)
                _put_suspect(self._suspects, held.id, held.status)

    def listed(mut self, var rows: List[Tuple[Claim, Held]]):
        """A list worked and showed `rows`: they replace what is held, except
        the instances a launch answered with that the list does not show yet."""
        var kept = List[Held]()
        for id in self._pending:
            var at = _held_at(self._held, id)
            if at >= 0:
                kept.append(self._held[at].copy())
        self._held = List[Held]()
        self._suspects = List[_Suspect]()
        self.seen(rows^)
        for row in kept:
            if _has_ref(self._pending, row.id) and _held_at(self._held, row.id) < 0:
                _put_held(self._held, row.copy())

    def launched(mut self, held: Held):
        """A launch answered with the instance `held`."""
        _put_ref(self._pending, held.id)
        _put_held(self._held, held.copy())

    def unresolved(mut self, var names: List[String]):
        """The inserts sent with no answer are those of the instances named
        `names`."""
        self._unresolved = names^

    def released(mut self, id: HostRef, released: Released):
        """A release of `id` read back `released`."""
        if released.is_terminating():
            self._set_status(id, released.status)
        elif released.is_gone():
            self._forget(id)

    def observed(mut self, id: HostRef, observed: Observed):
        """A read of `id` found `observed`."""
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
            if at >= len(self._arches) or self._arches[at] != offer.arch:
                self._arches.insert(at, offer.arch.copy())
            if not offer.accelerator:
                continue
            var model = offer.accelerator.value().model.copy()
            var place = 0
            while place < len(self._models) and self._models[place].as_str() < model.as_str():
                place += 1
            if place >= len(self._models) or self._models[place] != model:
                self._models.insert(place, model^)

    def arches(self) -> List[String]:
        """The architectures the catalog has carried."""
        return self._arches.copy()

    def models(self) -> List[Model]:
        """The accelerator models the catalog has carried."""
        return self._models.copy()

    def _set_status(mut self, id: HostRef, status: HostStatus):
        var at = _held_at(self._held, id)
        if at >= 0:
            self._held[at].status = status.copy()
        var suspect = _suspect_at(self._suspects, id)
        if suspect >= 0:
            self._suspects[suspect].status = status.copy()

    def _forget(mut self, id: HostRef):
        var at = _held_at(self._held, id)
        if at >= 0:
            _ = self._held.pop(at)
        _drop_ref(self._pending, id)
        var suspect = _suspect_at(self._suspects, id)
        if suspect >= 0:
            _ = self._suspects.pop(suspect)

    def counted(self) -> Int:
        """How many instances count toward `max_machines`, each once: ours and
        not terminated, the suspects that are not terminated, and the inserts
        with no answer that no held instance of their name accounts for."""
        var live = 0
        for row in self._held:
            if row.status != HostStatus.Terminated():
                live += 1
        var suspects = 0
        for suspect in self._suspects:
            if suspect.status != HostStatus.Terminated():
                suspects += 1
        var unanswered = 0
        for name in self._unresolved:
            var named = False
            for row in self._held:
                if row.name and row.name.value() == name:
                    named = True
                    break
            if not named:
                unanswered += 1
        return live + suspects + unanswered

    def capacity(self, max_machines: Int) -> Capacity:
        """The instances supplied (held and not ending) and how many more
        `max_machines` allows once every instance it counts is counted once."""
        var supplied = 0
        for row in self._held:
            if not _ending(row.status):
                supplied += 1
        var room = max_machines - self.counted()
        if room < 0:
            room = 0
        return Capacity(supplied=_count(supplied), can_add=Optional[UInt32](_count(room)))

    def verify(self, name: HostName, instance: Optional[String]) -> Optional[HostRef]:
        """The instance a hello named `name` comes from. With `instance`, the
        held instance of that name whose reference is `instance`, or whose id
        (the reference after its `/`) is. Without it, the one held instance of
        that name that is not ending; none when there is none, or more than
        one (a hello by name alone cannot tell them apart)."""
        var wanted = name.as_str()
        var live = List[HostRef]()
        for row in self._held:
            if not row.name or row.name.value() != wanted:
                continue
            if instance:
                var text = row.id.as_str()
                if text == instance.value() or _id_part(text) == instance.value():
                    return Optional[HostRef](row.id.copy())
            elif not _ending(row.status):
                live.append(row.id.copy())
        if not instance and len(live) == 1:
            return Optional[HostRef](live[0].copy())
        return None
