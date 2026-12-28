# =============================================================================
# said.mojo: the dedupe. Each alert is said once while it holds, said again
# when it has held for `repeat_after`, and never lost to a refusal.
#
# The port of crates/js-alert/src/said.rs. Rust's `pass` is `consider` (`pass`
# is a keyword of Mojo); time is a `UInt64` of nanoseconds. The entries are a
# `List` kept in ascending key order (no hashed collection), which is the order
# the Rust `BTreeMap` walks, so due alerts come out in ascending key order.
# =============================================================================

from js_types import TextMap

from .sink import Alert

comptime RETRY_BASE_NS: UInt64 = 5_000_000_000
"""The first wait after a refusal: 5 s. Each further refusal doubles it."""

comptime RETRY_CAP_NS: UInt64 = 600_000_000_000
"""The longest wait after refusals: 600 s."""

comptime _MAX_DOUBLINGS: Int = 16
comptime _MAX_REFUSALS: Int = 4_294_967_295

comptime _UNSENT: Int = 0
comptime _IN_FLIGHT: Int = 1
comptime _DELIVERED: Int = 2


struct _Entry(Copyable, Movable):
    """What is known of one alert: its latest text, whether it still holds,
    how often it was refused in a row, and where it stands."""

    var key: String
    var text: String
    var holding: Bool
    var refusals: Int
    var standing: Int
    var at: UInt64

    def __init__(out self, key: String, now: UInt64):
        self.key = key.copy()
        self.text = String("")
        self.holding = True
        self.refusals = 0
        self.standing = _UNSENT
        self.at = now


def _lower_bound(entries: List[_Entry], key: String) -> Int:
    """The index of the first entry whose key is not below `key`."""
    var lo = 0
    var hi = len(entries)
    while lo < hi:
        var mid = (lo + hi) // 2
        if entries[mid].key < key:
            lo = mid + 1
        else:
            hi = mid
    return lo


struct Said(Copyable, Movable):
    """The memory of what was said. `consider` is told what holds now and
    returns the alerts to send; `delivered` and `refused` say how each send
    went."""

    var _repeat_after: UInt64
    var _entries: List[_Entry]

    def __init__(out self, repeat_after_ns: UInt64):
        """A memory that says a held alert again after `repeat_after_ns`."""
        self._repeat_after = repeat_after_ns
        self._entries = List[_Entry]()

    def consider(mut self, now: UInt64, found: TextMap) -> List[Alert]:
        """Takes what holds at `now` (key to text) and returns the alerts due
        to be sent, in ascending key order. An alert that is new, or was
        refused and whose wait is over, or was delivered `repeat_after` ago
        and still holds, is due; it is then in flight and is not returned
        again until its answer is given. An alert that has cleared is
        forgotten once delivered, and kept while it is unsent or in flight.
        The text sent is the latest one."""
        for i in range(len(self._entries)):
            self._entries[i].holding = False
        var keys = found.keys()
        var texts = found.values()
        for i in range(len(keys)):
            var at = _lower_bound(self._entries, keys[i])
            if at >= len(self._entries) or self._entries[at].key != keys[i]:
                self._entries.insert(at, _Entry(keys[i], now))
            self._entries[at].holding = True
            self._entries[at].text = texts[i].copy()
        var kept = List[_Entry]()
        for ref entry in self._entries:
            if entry.holding or entry.standing != _DELIVERED:
                kept.append(entry.copy())
        self._entries = kept^
        var out = List[Alert]()
        for i in range(len(self._entries)):
            var due = False
            if self._entries[i].standing == _UNSENT:
                due = self._entries[i].at <= now
            elif self._entries[i].standing == _DELIVERED:
                # Only a holding alert is left in the state `Delivered` above.
                var since = UInt64(0)
                if now > self._entries[i].at:
                    since = now - self._entries[i].at
                due = since >= self._repeat_after
            if due:
                self._entries[i].standing = _IN_FLIGHT
                out.append(Alert(self._entries[i].key, self._entries[i].text))
        return out^

    def delivered(mut self, key: String, now: UInt64):
        """Says `key` was delivered at `now`: its refusals are forgotten and
        it is next due `repeat_after` later. A key that is not known is
        ignored."""
        var at = _lower_bound(self._entries, key)
        if at >= len(self._entries) or self._entries[at].key != key:
            return
        self._entries[at].refusals = 0
        self._entries[at].standing = _DELIVERED
        self._entries[at].at = now

    def refused(mut self, key: String, now: UInt64):
        """Says `key` was refused at `now`: it is due again after
        `RETRY_BASE_NS` doubled once for each refusal in a row before this
        one, at most `RETRY_CAP_NS`. A key that is not known is ignored."""
        var at = _lower_bound(self._entries, key)
        if at >= len(self._entries) or self._entries[at].key != key:
            return
        if self._entries[at].refusals < _MAX_REFUSALS:
            self._entries[at].refusals += 1
        var doublings = self._entries[at].refusals - 1
        if doublings > _MAX_DOUBLINGS:
            doublings = _MAX_DOUBLINGS
        var wait = RETRY_BASE_NS << UInt64(doublings)
        if wait > RETRY_CAP_NS:
            wait = RETRY_CAP_NS
        self._entries[at].standing = _UNSENT
        self._entries[at].at = now + wait
