# js_usage

The measured usage of jobscheduler, in Mojo (`docs/design/mojo-jobscheduler.md`, section 2.3, step J12): the port of the
Rust crate `js-usage`, in steps; the x2 export of the Rust crate is not ported. This part holds the node series (`NodeSeries`
and `NodeBuffer`, one row per node per hour in a `js_state` store, with the rows of several server instances folded on
read, and `prune`), the plain input types of a reading and their conversions to the types admission reads, the profile
key, the ring of a key's last runs with its stored row, the fit of a curve from a ring, the curves in memory
(`ProfileCurves`, `MappedCurves`), the recorder that judges a node's readings (`Recorder`), the seam a server
calls (`UsageSink`, `KeySource`), the tail counters kept in a store (`StoreTailSink`) and the profile store
(`ProfileStore`), the history of ended allocations (`EndedHistory`, `EndedRow`, the `AllocationLog` seam) and the hub
(`UsageHub`) that joins them to the sink. A state machine of this package takes the wall
minute or the day as an argument and reads no clock.

The examples below are built and run as tests with the package.

## The node series

`NodeSeries.append` writes minutes for a node, all the hours it touches in one transaction; `read_range` reads them
back, oldest first, from one wall minute to another, both included. `NodeSeries.prune` deletes the hours that are entirely
older than 14 days.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_types import HostId
from js_usage import NODE_RETENTION_MINUTES, NodeMinute, NodeSeries, PruneStats
from js_usage.testkit import fresh_fake

var series = NodeSeries(fresh_fake())
var host = HostId.new("n1")
var rows = List[NodeMinute]()
rows.append(NodeMinute(minute=125, cpu_millis=1500, ws_max_bytes=1 << 30, leases=3))
rows.append(NodeMinute(minute=61, cpu_millis=900, ws_max_bytes=1 << 29, leases=2))
series.append(host, rows)

var got = series.read_range(host, 0, 200, 10)
assert_equal(len(got), 2)
assert_equal(got[0].minute, UInt64(61))
assert_equal(got[1].cpu_millis, UInt32(1500))

# A day past the retention later, both hours are entirely older than the cutoff.
var stats = series.prune(125 + NODE_RETENTION_MINUTES + 60)
assert_true(stats == PruneStats(scanned=2, deleted=2, rewritten=0, unrecognized=0))
assert_equal(len(series.read_range(host, 0, 200, 10)), 0)
```

A server instance that shares the store with others writes as an instance: a minute the hour's row already holds with
other figures goes into the instance's own row, and a read folds each figure to the higher of the parts.

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_types import HostId
from js_usage import InstanceTag, NodeMinute, NodeSeries
from js_usage.testkit import fresh_fake

var store = fresh_fake()
var host = HostId.new("n1")
var first = List[NodeMinute]()
first.append(NodeMinute(minute=61, cpu_millis=1000, ws_max_bytes=500, leases=2))
NodeSeries(store).with_instance(InstanceTag.started(1_700_000_000_000, 42, 0)).append(host, first)

var second = List[NodeMinute]()
second.append(NodeMinute(minute=61, cpu_millis=1400, ws_max_bytes=400, leases=3))
NodeSeries(store).with_instance(InstanceTag.started(1_700_000_000_000, 42, 1)).append(host, second)

var got = NodeSeries(store).read_range(host, 0, 200, 10)
assert_equal(len(got), 1)
assert_equal(got[0].cpu_millis, UInt32(1400))
assert_equal(got[0].ws_max_bytes, UInt64(500))
assert_equal(got[0].leases, UInt32(3))
```

## The fit of a key

A key's runs go into a `Ring`; from three runs, `fit` gives a curve of at most 64 points: the P90 of the cores of the
clean runs and the largest working set of all the runs at each point. `ProfileCurves` holds the curves by name, and a
`MappedCurves` serves them to admission under the staleness rule (a key idle more than 60 days has no curve).

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_usage import Admitted, ProfileCurves, ProfileKey, Ring, RunMinute, RunSeries, fit

var ring = Ring()
for _ in range(3):
    var minutes = List[RunMinute]()
    minutes.append(RunMinute(minute=0, cores_milli=800, ws_bytes=1 << 20))
    minutes.append(RunMinute(minute=1, cores_milli=800, ws_bytes=2 << 20))
    var admitted = ring.push(RunSeries(minutes=minutes^, flags=0))
    assert_true(admitted == Admitted.Yes)

var fitted = fit(ring).value().copy()
assert_equal(fitted.runs, UInt16(3))
assert_equal(len(fitted.points), 2)

var curves = ProfileCurves()
var name = ProfileKey.parse("build")
curves.put(name, 100, Optional(fitted^))
curves.set_today(160)
assert_equal(curves.curve_of_name(name).value().points()[1].working_set_bytes, UInt64(2 << 20))
curves.set_today(161)
assert_true(not Bool(curves.curve_of_name(name)))
```

A `MappedCurves` names a profile for each scheduler work key with a `KeyMap` of the caller's, and serves the curve held
under that name; a key the map gives no name has none.

```mojo module
from std.testing import assert_equal, assert_true

from js_types.sched import WorkKey
from js_types.sched.usage import CurveSource, MinutePoint
from js_usage import Fit, KeyMap, MappedCurves, ProfileCurves, ProfileKey


struct ByDedup(KeyMap):
    """Only the class "build" has a profile, named by the key's dedup text."""

    def __init__(out self):
        pass

    def map(self, key: WorkKey) -> Optional[ProfileKey]:
        if key.class_ != "build":
            return Optional[ProfileKey]()
        try:
            return Optional[ProfileKey](ProfileKey.parse(key.dedup))
        except:
            return Optional[ProfileKey]()


def main() raises:
    var points = List[MinutePoint]()
    points.append(MinutePoint(cores_milli=700, working_set_bytes=5))
    var curves = ProfileCurves()
    curves.put(
        ProfileKey.parse("app"),
        10,
        Optional[Fit](Fit(points=points^, cores_learned=True, runs=4, wall_minutes_p90=3)),
    )
    var source = MappedCurves(curves, ByDedup())
    assert_equal(source.curve(WorkKey.new("build", "app")).value().points()[0].cores_milli, UInt32(700))
    assert_equal(source.wall_minutes_p90(WorkKey.new("build", "app")).value(), UInt32(3))
    assert_true(not Bool(source.curve(WorkKey.new("test", "app"))))
    assert_true(not Bool(source.curve(WorkKey.new("build", "other"))))
```

## The stored rows

A profile row and an hour row of the node series are stored as bytes that never change under a release; the files of
`crates/js-usage/tests/fixtures` hold one of each, and the Rust and Mojo tests read the same files.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_usage import CodecError, NodeMinute
from js_usage.minute import decode_hour, encode_hour

var rows = List[NodeMinute]()
rows.append(NodeMinute(minute=7 * 60 + 5, cpu_millis=1500, ws_max_bytes=0x0102030405060708, leases=3))
var bytes = encode_hour(rows)
# The version, the count, then the 17 bytes of the one minute.
assert_equal(len(bytes), 19)
assert_equal(bytes[0], UInt8(1))
assert_equal(decode_hour(7, bytes)[0].minute, UInt64(7 * 60 + 5))
bytes[0] = 2
var refused = False
try:
    _ = decode_hour(7, bytes)
except e:
    refused = e == CodecError.version(2)
assert_true(refused)
```

## Converting a reading

`load_in_of` turns the scheduler's `NodeLoad` into the `LoadIn` this package reads, and `node_load_of` goes back. A
lease minute whose index does not fit the 16 bits of a reading's minute is refused with `MinuteTooLarge`, never cut.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_types import LeaseId
from js_usage import ClockIn, LoadIn, MinuteIn, MinuteTooLarge, load_in_of, node_load_of

var minutes = List[MinuteIn]()
minutes.append(
    MinuteIn(
        lease=LeaseId.new(1, 2),
        minute=7,
        mean_cores_milli=100,
        peak_window_milli=200,
        working_set_max_bytes=300,
    )
)
var reading = LoadIn(
    seq=1,
    mono_usec=2,
    cpu_usage_usec=3,
    working_set_bytes=4,
    actions_cpu_limited=False,
    covered=List[LeaseId](),
    minutes=minutes^,
    clocks=List[ClockIn](),
)
var node = node_load_of(reading)
assert_equal(node.minutes[0].minute, UInt32(7))
assert_true(load_in_of(node) == reading)

node.minutes[0].minute = UInt32(UInt16.MAX) + 1
var refused = False
try:
    _ = load_in_of(node)
except e:
    refused = e == MinuteTooLarge(minute=UInt32(UInt16.MAX) + 1)
assert_true(refused)
```

## The recorder

`Recorder.observe` judges one reading of a node against the last it accepted: the first reading of a node only sets a
baseline, a sequence that does not rise, a clock or counter that goes back, or a rate that implies more than four times
the node's threads or memory is refused (and counted), and an accepted reading goes into the wall minute the caller
names. The lease minutes it carries come back deduplicated. `node_minutes_due` hands out the minutes that are over.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_types import HostId
from js_usage import DropReason, Limits, Observed, Recorder
from js_usage.recorder_kit import load, secs

var recorder = Recorder()
var host = HostId.new("n1")
var limits = Limits(threads=8, memory_bytes=64 << 30)

var first = recorder.observe(host, 1, load(1, secs(100), 0, 5), limits, 500)
assert_true(first.observed == Observed.dropped(DropReason.NoBaseline))
# Five seconds of CPU over ten: half a core.
var second = recorder.observe(host, 1, load(2, secs(110), secs(5), 9), limits, 500)
assert_true(second.observed == Observed.Accepted)

var due = recorder.node_minutes_due(501)
assert_equal(len(due), 1)
assert_equal(due[0].minute.cpu_millis, UInt32(500))
assert_equal(due[0].minute.ws_max_bytes, UInt64(9))
```

## The tail counters

`StoreTailSink` keeps the registry's tail counters in a store, one row per counter and one row of the bucket edges. `add`
only merges a delta into the counts waiting; `flush` writes them in one transaction conditional on every row it read, and
reads again when another writer got in first.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_usage import StoreTailSink, TailDelta, TailFlush
from js_usage.testkit import fresh_fake

var edges = List[Int64]()
for i in range(7):
    edges.append(Int64(i) * 1000)
var sink = StoreTailSink(fresh_fake(), edges)
var delta = TailDelta()
delta.started_on_marked = 2
delta.error_sum_ms = -15
sink.add(delta)
assert_true(sink.pending() == delta)
assert_true(sink.flush() == TailFlush.Written)
# Nothing waits any more, so the next flush asks nothing of the store.
assert_true(sink.flush() == TailFlush.Idle)
var stored = sink.load()
assert_equal(stored.started_on_marked, UInt64(2))
assert_equal(stored.error_sum_ms, Int64(-15))
```

## The profile store

`ProfileStore` keeps one row per action key, holding its ring of runs, within a budget of bytes: the row of the key a run
ended for is written in the same transaction that deletes the least recently used other keys while the budget is
exceeded. Its `curves` are what admission reads.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_state import Fake
from js_usage import Admitted, ProfileCurves, ProfileKey, ProfileStore, RunMinute, RunSeries
from js_usage.testkit import fresh_fake

var store = fresh_fake()
var profiles = ProfileStore[Fake].open(store, ProfileCurves(), 1 << 20, 100)
var key = ProfileKey.parse("build")
for _ in range(3):
    var minutes = List[RunMinute]()
    minutes.append(RunMinute(minute=0, cores_milli=800, ws_bytes=1 << 20))
    assert_true(profiles.run_ended(key, RunSeries(minutes=minutes^, flags=0), 100) == Admitted.Yes)

var held = profiles.profile(key).value().copy()
assert_equal(held.runs, UInt16(3))
assert_equal(held.last_used_day, UInt64(100))
# Three runs make a curve.
assert_true(Bool(profiles.curves().curve_of_name(key)))
```

## The history of ended allocations

`EndedHistory` keeps one row per allocation that ended, under a key of its end and its id, with an index entry from the id to
that key: the allocation is recorded once, whatever end a later write gives it. `page` reads the rows after a cursor, oldest
end first, and answers the cursor of the next page when there is more; `prune` deletes the rows older than a retention. A
row is stored as version 1 and only grows by slots at its end, so a build reads the rows an earlier build wrote.

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from js_usage import EndedHistory, EndedKey
from js_usage.history_kit import bare, query
from js_usage.testkit import fresh_fake

var history = EndedHistory(fresh_fake())
assert_true(history.put(bare(100, "7-1")))
assert_true(history.put(bare(200, "7-2")))
# A second write of an allocation is refused, whatever end it gives.
assert_false(history.put(bare(300, "7-1")))

var first = history.page(query(Optional[EndedKey](), 1))
assert_equal(first.rows[0].actual_end, UInt64(100))
var rest = history.page(query(first.next, 1))
assert_equal(rest.rows[0].actual_end, UInt64(200))
assert_false(Bool(rest.next))
```

`range` reads the rows that ended between two times, both included, and `prune_page` deletes one page of the rows older
than a retention, oldest first, each with its index entry; `more` says the page was full.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_usage import EndedHistory, Pruned
from js_usage.history_kit import bare
from js_usage.testkit import fresh_fake

var history = EndedHistory(fresh_fake())
for n in range(3):
    assert_true(history.put(bare(UInt64(100 + n), "9-" + String(n))))
assert_true(history.put(bare(10_000, "9-late")))

var read = history.range(101, 10_000, 10)
assert_equal(len(read.rows), 3)
assert_equal(read.rows[0].actual_end, UInt64(101))
assert_equal(read.skipped, UInt64(0))

# The cutoff is 10_000 less 1_000: the three early rows are older, two to a page.
assert_true(history.prune_page(10_000, 1_000, 2) == Pruned(deleted=2, more=True))
assert_true(history.prune_page(10_000, 1_000, 2) == Pruned(deleted=1, more=False))
assert_equal(len(history.range(0, UInt64.MAX, 10).rows), 1)
```

## The hub

`UsageHub` is what a server calls: `on_beat` with each heartbeat, `tick` once a minute, `finish` at shutdown. It gives
the loads to the sink, keeps each lease's minutes until its result is accepted and then for a grace of two beats of its host,
hands a clean run to the sink under its key, counts what it drops, and queues the rows of ended allocations (`ended`, the
`AllocationLog` of a registry) for the next tick to write in order. Its first tick prunes, and a flush follows every five
minutes.

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from std.memory import ArcPointer
from js_usage import Limits, NoKeys, NoUsage, UsageHub

var hub = UsageHub(
    ArcPointer[NoUsage](NoUsage()),
    ArcPointer[NoKeys](NoKeys()),
    Limits(threads=8, memory_bytes=1 << 34),
    16,
)
var first = hub.tick(16)
assert_true(Bool(first.prune))
assert_false(Bool(first.flush))
assert_true(Bool(hub.tick(21).flush))
assert_equal(hub.counters().faults, UInt64(0))
```

## Differences from Rust

- Mojo has no panic. The Rust hub tests `a_panic_in_the_sink_leaves_the_hub_usable` and
  `a_panic_in_the_key_source_leaves_the_hub_usable` are not ported: `UsageSink.observe` and `KeySource.key_of` do not raise,
  so these calls cannot fail and the failure those tests guard against does not exist. The failure of a sink that can
  fail, a store behind it, is covered where the run is handed over.
- The flush gate of `StoreTailSink` is a spin lock with no count of waiters, so a test cannot see a flush wait; the test
  of the gate asserts what the gate decides (see `tests/test_tail_gate.mojo`).
