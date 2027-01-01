# js_sizing

The size estimator of jobscheduler, in Mojo (`docs/design/mojo-jobscheduler.md`, section 2.3): the port of the Rust
crate `js-sizing`. This part holds the keys and runs, the per-key `Summary` with its stored form, and `Summaries`,
the map of summaries that answers an estimate, and the learned `Profile` of a class of runs with its CPU `Curve`, its
`MemoryCurve` and the stored forms of a class, the series of a class's kept runs (`RunCurves`) with its `ClassCurve`
and the `JobCurve` of one job, and `HostSum`, the exact sum of a host's jobs that says whether a new job fits. It is
pure: it reads no clock and opens no socket, and a day is a
`Day` the caller passes in. The summaries sit in komira's `SortedMap` (through a map that grows), and the checksum
of a stored summary is komira's `fnv1a_64`.

The examples below are built and run as tests with the package.

## What a class books

`Summaries.observe` takes one finished run of a key and returns what it did with it. `Summaries.estimate` answers
with the memory and CPU to book for the next run, or raises the `Fallback` that says why it has no answer (a key
with fewer than two samples is `Fallback.Cold`).

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_sizing import (
    Basis, Bounds, Cfg, Day, Fallback, GIB, Hint, Instance, Key, Outcome, PlatformClass, Run, Shape, Summaries,
)

var key = Key(Instance("main"), PlatformClass("linux-x86_64"), Basis.Cgroup, Shape(7), Optional[Cfg]())
var bounds = Bounds.default()
var summaries = Summaries()
var cold = False
try:
    _ = summaries.estimate(key, Day(100), bounds, Hint())
except e:
    cold = e == Fallback.Missing
assert_true(cold)

for _ in range(6):
    var run = Run(
        Outcome.Success, 2000000, Optional[UInt64](GIB), 4 * GIB, Optional[UInt64](), 0, 0, 0,
        Optional[UInt32](), Optional[UInt16](), False,
    )
    _ = summaries.observe(key, run, Day(100), bounds)

var estimate = summaries.estimate(key, Day(100), bounds, Hint())
# Six runs of 1 GiB book 1 GiB plus a fifth and 128 MiB, in steps of 256 MiB.
assert_equal(estimate.memory_bytes, 1536 * UInt64(1 << 20))
```

A run that was killed at its own limit raises a floor under every later booking of the key:

<!-- mojo-hidden from std.testing import assert_true -->
```mojo
from js_sizing import Basis, Bounds, Cfg, Day, GIB, Instance, Key, Outcome, PlatformClass, Run, Shape, Summaries

var key = Key(Instance("main"), PlatformClass("linux-x86_64"), Basis.Cgroup, Shape(7), Optional[Cfg]())
var bounds = Bounds.default()
var summaries = Summaries()
var killed = Run(
    Outcome.OwnLimitKill, 2000000, Optional[UInt64](4 * GIB), 4 * GIB, Optional[UInt64](), 1, 0, 0,
    Optional[UInt32](), Optional[UInt16](), False,
)
_ = summaries.observe(key, killed, Day(100), bounds)
assert_true(summaries.key_floor(key, bounds) > 4 * GIB)
```

## A summary's stored form

`encode_summary` writes a summary as a fixed-length record ending in a checksum, and `decode_summary` reads one
back. It returns nothing for a record of the wrong length, version or checksum, and for one whose counters or days
no run could have produced.

A cancelled or lost run with a measured peak is no sample: it gives its key a lower bound, its peak plus its swap
peak kept below the host (`Summaries.memory_lower_bound`), which the caller charges at least. The bounds are a record
of their own, `encode_bounds` and `with_bounds` (`Summaries.insert_encoded_bounds` takes one back), so a summary's
record stays the version 3 record a build before them reads.

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from js_sizing import Basis, Day, SUMMARY_LEN, Summary, decode_summary, encode_summary

var summary = Summary(Basis.Cgroup, Day(100))
var bytes = encode_summary(summary)
assert_equal(len(bytes), SUMMARY_LEN)
var back = decode_summary(bytes)
assert_true(Bool(back))
assert_true(back.value() == summary)

bytes[3] ^= 1
assert_false(Bool(decode_summary(bytes)))
```

## A key's stored form

A `Key` encodes as one record of its parts. A record that is not exactly one key, or that does not re-encode to the
same bytes, does not decode.

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from js_sizing import Basis, Cfg, Instance, Key, PlatformClass, Shape

var key = Key(Instance("main"), PlatformClass("linux-x86_64"), Basis.MacFootprint, Shape(7), Optional[Cfg](Cfg(9)))
var bytes = key.encode()
var back = Key.decode(bytes)
assert_true(Bool(back))
assert_true(back.value() == key)
bytes.append(0)
assert_false(Bool(Key.decode(bytes)))
```

## A class's profile

A `Profile` learns what the runs of one class used over their first two minutes (a slot is 2 s) and on average after
that. `check_and_learn` scores a run against the profile as it stands, then keeps it; every statistic (the level, a
slot's mean, the tail) is read with the time it is asked at, each run weighing half as much for every six hours of
age.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_sizing import CPU_UNIT, Profile, RunSeries

# Two runs of four one-second points, in sixteenths of a core.
var profile = Profile(CPU_UNIT)
var first: List[UInt32] = [4, 8, 6, 2]
var checked = profile.check_and_learn(RunSeries(1, first.copy(), 4000000), 1000, True)
assert_true(checked.learned)
assert_equal(checked.actual_mean, 5)
assert_equal(profile.runs(), 1)
# Slot 0 is the mean of the first two seconds, slot 1 of the next two.
assert_equal(profile.slot_mean(0, 1000).value(), 6)
assert_equal(profile.slot_mean(1, 1000).value(), 4)
assert_equal(profile.level(1000).value(), 5)
```

A `Curve` reads the profile into what a job of the class books at each slot of its age, in millicores:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_sizing import CPU_UNIT, Clamp, Curve, Profile, RunSeries

var profile = Profile(CPU_UNIT)
var points: List[UInt32] = [32, 32, 64, 64]
_ = profile.check_and_learn(RunSeries(1, points^, 4000000), 1000, True)
var curve = Curve.of(profile, 1500, Clamp(250, 64000), 1000)
# 32 sixteenths of a core are 2000 m, and 64 are 4000 m.
assert_equal(curve.booking(0), 2000)
assert_equal(curve.booking(1), 4000)
```

## A class's memory curve

A `MemoryCurve` charges a job of a class what the kept runs that reached its age still held, with the usual memory
margin (a fifth and 128 MiB) and never above the flat booking of the class. From its first kept run it answers
`remaining_max`, `charge` and `ahead`:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_sizing import GIB, MEMORY_UNIT, MIB, MemoryCurve, Profile, RunSeries, TailSpans

# A run that holds 1000 MiB for 10 s and then 3000 MiB until its 20th second.
var points = List[UInt32]()
for second in range(20):
    if second < 10:
        points.append(1000)
    else:
        points.append(3000)
var profile = Profile(MEMORY_UNIT)
_ = profile.check_and_learn(RunSeries(1, points^, 20000000), 1000, True)

var found = MemoryCurve.from_first_run(profile, TailSpans(), 4 * GIB, 1000)
assert_true(Bool(found))
var curve = found.take()
# 3000 MiB with its margin: 3000 + 600 + 128 MiB.
assert_equal(curve.remaining_max(0), 3728 * MIB)
# A job older than every kept run is charged the flat booking.
assert_equal(curve.remaining_max(30000), 4 * GIB)
# A job placed now is charged the 90th percentile of what the runs held at each
# slot of its age: 1000 MiB with the margin for the first ten seconds.
assert_equal(curve.ahead(0)[0], 1328 * MIB)
```

## A class's stored form

`StoredClass` writes a class's two profiles and its check windows as one record, and decodes only a record that
re-encodes to the same bytes.

<!-- mojo-hidden from std.testing import assert_false, assert_true -->
```mojo
from js_sizing import CPU_UNIT, HeldOut, MEMORY_UNIT, Profile, SeriesWindow, StoredClass

var stored = StoredClass(Profile(CPU_UNIT), SeriesWindow(), Profile(MEMORY_UNIT), HeldOut(), 0)
var bytes = stored.encode()
var back = StoredClass.decode(bytes)
assert_true(Bool(back) and back.value() == stored)
bytes.append(0)
assert_false(Bool(StoredClass.decode(bytes)))
```

`StoredMemoryChecks` and `StoredTailSpans` are records of their own beside it, in the same form: a version byte, then
varints, one-byte flags and lists. Every record has a fixture file under `crates/js-sizing/tests/fixtures/` that the
Rust crate and this package both read in their tests (`tests/test_stored_fixtures.mojo`), so a byte that moves in
either encoder fails a build.

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from js_sizing import StoredMemoryChecks, StoredTailSpans

var checks = StoredMemoryChecks()
checks.series.push(True)
checks.scored.push(True, False)
var written = checks.encode()
# The version, one series flag, then one scored run of two flags.
assert_equal(len(written), 6)
var read = StoredMemoryChecks.decode(written)
assert_true(Bool(read) and read.value() == checks)
written.append(0)
assert_false(Bool(StoredMemoryChecks.decode(written)))

var spans = StoredTailSpans()
assert_equal(len(spans.encode()), 2)
assert_true(Bool(StoredTailSpans.decode(spans.encode())))
```

## A class's curve

`RunCurves` keeps the series the agent sent for each kept run beside the class's `Profile`, and `ClassCurve.of` reads
them at one period. `at` answers a `JobCurve`: what a job of a given age is expected to use at each point ahead, the
mean of the kept runs still running there for CPU, and for memory the largest such mean over the runs at least as long as one of them. A CPU figure is in millicores and a memory figure in bytes.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_sizing import CPU_UNIT, ClassCurve, Profile, RunCurves, RunSeries, TailSpans

# A run of three seconds at 2, 1 and 3 cores (the agent counts sixteenths of a core).
var points = List[UInt32]()
points.append(32)
points.append(16)
points.append(48)
var run = RunSeries(1, points^, 3000000)

var profile = Profile(CPU_UNIT)
var curves = RunCurves()
_ = profile.check_and_learn(run, 1000, True)
assert_true(curves.learn(run, 1000))

var found = ClassCurve.of(profile, curves, TailSpans(), 1000)
assert_true(Bool(found))
var curve = found.take()
assert_equal(curve.period_secs(), 1)
var found_job = curve.at(0)
assert_true(Bool(found_job))
var job = found_job.take()
assert_equal(job.value_at(0), 2000)
assert_equal(job.value_at(1000), 1000)
assert_equal(job.value_at(2000), 3000)
assert_equal(job.end_ms(), 3000)
# A job older than every kept run has no curve.
assert_true(not Bool(curve.at(3001)))
```

`StoredRunCurves` writes the series of both resources as one record, and decodes only a record that re-encodes to the
same bytes.

<!-- mojo-hidden from std.testing import assert_false, assert_true -->
```mojo
from js_sizing import RunCurves, RunSeries, StoredRunCurves

var points = List[UInt32]()
points.append(5)
points.append(6)
var cpu = RunCurves()
assert_true(cpu.learn(RunSeries(1, points^, 2000000), 77))
var stored = StoredRunCurves(cpu^, RunCurves())
var bytes = stored.encode()
var back = StoredRunCurves.decode(bytes)
assert_true(Bool(back) and back.value() == stored)
bytes.append(0)
assert_false(Bool(StoredRunCurves.decode(bytes)))
```

## A host's sum

`HostSum` holds a host's jobs as step functions of the offset from now, with what the scheduler books beside them. It
answers the total at any offset, whether a new job fits under a limit (`fit` raises the `Binding` that says where it
does not), and the earliest start at which it does.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_sizing import HostSum, JobCurve, JobTerm

# One job that uses 2000 for five minutes.
var terms = List[JobTerm]()
terms.append(JobTerm(JobCurve.held(2000, 300000)))
var host = HostSum(terms^, 0, 0)
assert_equal(host.total_at(0), 2000)
assert_equal(host.total_at(300000), 0)

# A job of 800 for a second does not fit under 2500 now, and does from minute five.
var new = JobCurve.held(800, 1000)
var refused_total = UInt64(0)
try:
    host.fit(new, 0, 2500)
except refused:
    refused_total = refused.total
assert_equal(refused_total, 2000)
var start = host.earliest_start_from(new, 2500, 0)
assert_true(Bool(start) and start.value() == 300000)
```
