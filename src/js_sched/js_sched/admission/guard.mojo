# =============================================================================
# admission/guard.mojo: the shape guard: a key whose curve keeps being wrong is charged
# flat for a while.
#
# The port of crates/js-sched/src/admission/guard.rs. Per key and per resource
# (CPU, memory) the guard keeps whether each of the last ten runs charged by
# curve misfit. A resource's curve is demoted to the flat charge for the next
# `DEMOTED_RUNS` runs when 2 of the last 3 runs, or 3 of the last 10, misfit.
# The second trigger catches a misfit every third run, which 2 of 3 never
# does; misfits five or more runs apart trip neither and are left to the
# memory ladder.
#
# This is pure state in the scheduler, fed by what the scheduler already sees:
# the per-minute records of the heartbeats (a lease-minute that misfit marks
# its run) and the way a run ends. It is not in `js-sizing`: the curve is
# fitted elsewhere, and the guard decides only whether the scheduler believes
# it.
#
# Departures from Rust: the `BTreeMap<u64, Keyed>` is a `List` of entries kept
# sorted by key and found by binary search; `runs_left` returns the named
# struct `RunsLeft` for the Rust pair; `len` stands for the Rust test's read
# of the key table. `DEMOTED_RUNS`, `MAX_KEYS`, `Resource` and `ShapeGuard`,
# crate-private in Rust, are public here: Mojo has no crate privacy.
# =============================================================================

# How many runs a demoted resource is charged flat.
comptime DEMOTED_RUNS: UInt32 = 8

# The most keys the guard remembers; past it the half touched longest ago are
# forgotten (a forgotten key starts with a clean history).
comptime MAX_KEYS: Int = 1 << 16


def _count_ones(value: UInt16) -> UInt32:
    var n: UInt32 = 0
    var rest = value
    while rest != 0:
        n += UInt32(rest & 1)
        rest = rest >> 1
    return n


@fieldwise_init
struct _Track(ImplicitlyCopyable, Copyable, Movable):
    """One resource of one key."""

    # Bit `i` is set when the run `i` runs ago misfit; ten bits.
    var recent: UInt16
    # Runs left that are charged flat.
    var demoted_left: UInt32

    def __init__(out self):
        self.recent = 0
        self.demoted_left = 0

    def record(mut self, misfit: Bool) -> Bool:
        """Records a run charged by curve; whether it demoted the resource. A
        run that ends while the resource is demoted (it was charged by curve
        before) says nothing."""
        if self.demoted_left > 0:
            return False
        var bit: UInt16 = 0
        if misfit:
            bit = 1
        self.recent = ((self.recent & 0x01FF) << 1) | bit
        var last_three = _count_ones(self.recent & 0b111)
        if last_three >= 2 or _count_ones(self.recent) >= 3:
            self.recent = 0
            self.demoted_left = DEMOTED_RUNS
            return True
        return False

    def flat_run(mut self):
        """One flat run less to go, saturating at zero."""
        if self.demoted_left > 0:
            self.demoted_left -= 1


@fieldwise_init
struct _Keyed(ImplicitlyCopyable, Copyable, Movable):
    """The two tracks of a key and when it was last touched."""

    var key: UInt64
    var cpu: _Track
    var mem: _Track
    var touched: UInt64


@fieldwise_init
struct Resource(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """Which resource of a key."""

    var _v: UInt8

    comptime Cpu = Resource(_v=0)
    comptime Memory = Resource(_v=1)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v


@fieldwise_init
struct RunsLeft(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """The runs left that a key's CPU and memory are charged flat."""

    var cpu: UInt32
    var mem: UInt32

    def __eq__(self, other: Self) -> Bool:
        return self.cpu == other.cpu and self.mem == other.mem

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _sorted(values: List[UInt64]) -> List[UInt64]:
    """The values in ascending order (bottom-up merge sort)."""
    var src = values.copy()
    var n = len(src)
    var width = 1
    while width < n:
        var dst = List[UInt64]()
        var start = 0
        while start < n:
            var mid = min(start + width, n)
            var end = min(start + 2 * width, n)
            var i = start
            var j = mid
            while i < mid and j < end:
                if src[j] < src[i]:
                    dst.append(src[j])
                    j += 1
                else:
                    dst.append(src[i])
                    i += 1
            while i < mid:
                dst.append(src[i])
                i += 1
            while j < end:
                dst.append(src[j])
                j += 1
            start += 2 * width
        src = dst^
        width *= 2
    return src^


struct ShapeGuard(Copyable, Movable):
    """The shape guard of a scheduler, by key hash."""

    # Entries sorted ascending by key.
    var _keys: List[_Keyed]
    var _clock: UInt64

    def __init__(out self):
        self._keys = List[_Keyed]()
        self._clock = 0

    def _lower_bound(self, key: UInt64) -> Int:
        """The index of the first entry whose key is not below `key`."""
        var lo = 0
        var hi = len(self._keys)
        while lo < hi:
            var mid = (lo + hi) // 2
            if self._keys[mid].key < key:
                lo = mid + 1
            else:
                hi = mid
        return lo

    def _find(self, key: UInt64) -> Optional[Int]:
        var at = self._lower_bound(key)
        if at < len(self._keys) and self._keys[at].key == key:
            return Optional[Int](at)
        return Optional[Int]()

    def len(self) -> Int:
        """The number of keys remembered."""
        return len(self._keys)

    def runs_left(self, key: UInt64) -> RunsLeft:
        """The runs left that `key`'s CPU and memory are charged flat."""
        var found = self._find(key)
        if not found:
            return RunsLeft(cpu=0, mem=0)
        var k = self._keys[found.value()]
        return RunsLeft(cpu=k.cpu.demoted_left, mem=k.mem.demoted_left)

    def _entry(mut self, key: UInt64) -> Int:
        """The index of `key`'s entry, made if missing, touched now. Past
        `MAX_KEYS` a new key first makes room by forgetting the half touched
        longest ago."""
        self._clock += 1
        var at = self._lower_bound(key)
        var present = at < len(self._keys) and self._keys[at].key == key
        if not present and len(self._keys) >= MAX_KEYS:
            var seen = List[UInt64]()
            for i in range(len(self._keys)):
                seen.append(self._keys[i].touched)
            var ordered = _sorted(seen)
            var cutoff = ordered[len(ordered) // 2]
            var kept = List[_Keyed]()
            for i in range(len(self._keys)):
                if self._keys[i].touched > cutoff:
                    kept.append(self._keys[i])
            self._keys = kept^
            at = self._lower_bound(key)
        if not present:
            self._keys.insert(
                at, _Keyed(key=key, cpu=_Track(), mem=_Track(), touched=0)
            )
        self._keys[at].touched = self._clock
        return at

    def record(mut self, key: UInt64, what: Resource, misfit: Bool) -> Bool:
        """A run of `key` charged by curve in `what` ended: it misfit or not.
        Returns whether that demoted the resource."""
        var at = self._entry(key)
        if what == Resource.Cpu:
            return self._keys[at].cpu.record(misfit)
        return self._keys[at].mem.record(misfit)

    def flat_run(mut self, key: UInt64, what: Resource):
        """A run of `key` charged flat because `what` was demoted ended: one
        run less to go."""
        var at = self._entry(key)
        if what == Resource.Cpu:
            self._keys[at].cpu.flat_run()
        else:
            self._keys[at].mem.flat_run()
