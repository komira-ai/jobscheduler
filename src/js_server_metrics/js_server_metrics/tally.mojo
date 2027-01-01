# =============================================================================
# tally.mojo: counts by a key of one or two texts, kept sorted and held to a
# fixed number of keys.
#
# The port of the `Mutex<BTreeMap<String, u64>>` and
# `Mutex<BTreeMap<(String, String), u64>>` of the recorder
# (crates/js-lease-server/src/metrics.rs, streak.rs and requests.rs): the text
# lists a map's keys in the order of the map, which is the byte order of the
# key (the first text, then the second).
#
# Differences from the Rust code:
# - A `Tally` holds at most `TALLY_KEYS` keys. The keys are a server's hosts, a
#   pool's names and the routes of the server, each a known set, so the bound
#   is never reached by a server that runs as configured; a key that would be
#   the next is not counted, so a long-running server's text cannot grow
#   without bound (Rust's maps do).
# =============================================================================

comptime TALLY_KEYS = 1024
"""The most keys a `Tally` holds."""


def compare_bytes(a: String, b: String) -> Int:
    """-1, 0 or 1 as `a` sorts before, with or after `b` by bytes."""
    var x = a.as_bytes()
    var y = b.as_bytes()
    var n = len(x)
    if len(y) < n:
        n = len(y)
    for i in range(n):
        if x[i] != y[i]:
            if x[i] < y[i]:
                return -1
            return 1
    if len(x) < len(y):
        return -1
    if len(x) > len(y):
        return 1
    return 0


def lower_bound(keys: List[String], key: String) -> Tuple[Int, Bool]:
    """Where `key` is in the sorted `keys`, or would be put, and whether it is
    there."""
    var low = 0
    var high = len(keys)
    while low < high:
        var mid = (low + high) // 2
        var order = compare_bytes(keys[mid], key)
        if order == 0:
            return (mid, True)
        if order < 0:
            low = mid + 1
        else:
            high = mid
    return (low, False)


struct Tally(Copyable, Movable, Sized):
    """Counts by key, sorted by the key's bytes: the first text, then the
    second (empty for a tally of one text)."""

    var firsts: List[String]
    """The first text of each key, in order."""
    var seconds: List[String]
    """The second text of each key."""
    var counts: List[UInt64]
    """The count of each key."""

    def __init__(out self):
        """A tally with no key."""
        self.firsts = List[String]()
        self.seconds = List[String]()
        self.counts = List[UInt64]()

    def _place(self, first: String, second: String) -> Tuple[Int, Bool]:
        """Where the key is or would go, and whether it is there."""
        var low = 0
        var high = len(self.firsts)
        while low < high:
            var mid = (low + high) // 2
            var order = compare_bytes(self.firsts[mid], first)
            if order == 0:
                order = compare_bytes(self.seconds[mid], second)
            if order == 0:
                return (mid, True)
            if order < 0:
                low = mid + 1
            else:
                high = mid
        return (low, False)

    def add(mut self, first: String, second: String, by: UInt64):
        """Adds `by` to the count of the key (`first`, `second`), stopping at
        `UInt64.MAX`; a key not held is added unless the tally holds
        `TALLY_KEYS` keys, and then is not counted."""
        var at = self._place(first, second)
        if at[1]:
            var room = UInt64.MAX - self.counts[at[0]]
            if by > room:
                self.counts[at[0]] = UInt64.MAX
            else:
                self.counts[at[0]] += by
            return
        if len(self.firsts) >= TALLY_KEYS:
            return
        self.firsts.insert(at[0], first)
        self.seconds.insert(at[0], second)
        self.counts.insert(at[0], by)

    def get(self, first: String, second: String) -> UInt64:
        """The count of the key; 0 for one not held."""
        var at = self._place(first, second)
        if at[1]:
            return self.counts[at[0]]
        return 0

    def __len__(self) -> Int:
        return len(self.firsts)
