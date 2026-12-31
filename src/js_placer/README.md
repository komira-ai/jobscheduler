# js_placer

The placer of jobscheduler, in Mojo (`docs/design/mojo-jobscheduler.md`, section 2.3, steps J13 and J29): the port of
the Rust crate `js-sched-placer` as main has it, the learned sizes and the engine that drives a `js_sched` `Scheduler`.
What is here, one module for each Rust file or part of one:

- the learned sizes of the jobs that book nothing: `sizes` (the struct `JobSizes`), `sizes_base` (the cold size, the
  key and name of a job's class, the run a finished job teaches, the bounds of the hosts), `sizes_target` (a job's
  target class, its sibling actions', and its target kind class, its target's actions of its kind, named by its
  history key's first two words), `sizes_mean`, `sizes_kind`, `sizes_retried` and `sizes_kill`, with the functions
  over a `JobSizes` in the modules whose names end in `_on` (`sizes_on`: `sized`, `sized_from`, `set_bounds`,
  `log_sized`; `sizes_observe_on`: `freed`, `placed`, `observe`, `learn_freed`; and one for each Rust file whose
  `impl JobSizes` they port);
- the profiles of the classes: `sizes_class` (`Curves`, `ClassProfile`), `sizes_profile` (`Profiles`),
  `sizes_profile_read`, `sizes_profile_part`, `sizes_profile_bound` (the budget a server sets on the bytes they hold,
  `ProfileBudget`, and the classes a job names, which are never let go), `sizes_budget_on` (the budget, the release and
  the naming of the classes in use over a `JobSizes`: `set_profile_budget`, `release_profiles`, `name_in_use`,
  `retain_in_use`, `profile_memory`), `sizes_profile_demand`, `sizes_profile_curves` and `sizes_profile_ahead` (the CPU
  and memory a class is read ahead, `Ahead`, `CurveCache`);
- the sizes kept in the store and the teaching of a start: `sizes_stored` (`LoadedSizes`, the row names) with
  `load_sizes` and `write_sizes`, and `sizes_teach` (`Teaching`) with `begin_teaching`, `teach` and `learn_ended`;
- the curve settings, views and records (`curves`), the figures of the fit and the checks (`telemetry`), a curve
  host's table (`curve_table`: `HostTable`) and the reading of a host's load (`curve_reading`);
- the conversions between the registry's vocabulary and the scheduler's (`map`), the room of the open hosts
  (`room`: `OpenHost`, `Room`, `Pictured`), the queue a retried job
  waits in (`jobs_retry`: `placeable`), the times of the store and the farm (`whole_jobs`: `farm_of`, `store_of`)
  and the open files learned per class (`open_files_learned`);
- the engine (`engine`: `Engine`, `Settings`, the books it keeps beside the scheduler) with the functions over it, one
  module for each part of Rust's `impl Engine`: `engine_hosts` (hosts, heartbeats, placing one operation),
  `engine_whole` and `engine_whole_jobs` (the whole-host jobs), `engine_jobs` (the job table's holds),
  `engine_open_files`, `engine_memory_shadow`, `engine_memory` and `memory_charge` (the memory room and the shadow
  of it), `engine_curve`, `engine_curve_walk` and `curve_room_book` (the CPU-curve booking of a walk),
  `engine_predict` and `engine_record` (the predictions and their record), `engine_try`, `engine_walk` and
  `job_walk` (a placement round and a walk over the queue), `walker`, `walk_end` and `walk_notes`, `oldest`,
  `refusal_book` and `record_book`;
- the placer (`placer`: `SchedPlacer`, with the passes of `placer_passes`, the feed of `placer_seen`, `seen` and the
  sizes' wrappers of `placer_sizes`) and the sinks a pass tells (`pass_sinks`);
- `log` (`PlaceLog`): where the sizes say what they did, a sink a test reads back.

`js_placer.testing`, `testing_store`, `testing_sizes`, `testing_curves`, `testing_profile`, `testing_stored`,
`testing_engine`, `testing_jobs`, `testing_memory`, `testing_curve_room`, `testing_curve_pass`, `testing_curve_scene`,
`testing_recorder`, `testing_seen` and `testing_placer` are test support: the job tables on the in-memory store, behind a wrapper that fails a read or a commit when told to, and
the helpers of the Rust tests.

What the port does differently from Rust, in every module:

- A struct is defined in one module and Mojo cannot add methods to it from another, so each `impl JobSizes` block of
  a Rust file is a set of free functions that take the `JobSizes` first, and the `impl SchedPlacer` methods that reach
  only the sizes (`load_sizes`, `write_sizes`, `begin_teaching`, `teach`, `learn_ended`, `learn_freed`,
  `log_sized`) take the job store, the `JobSizes` and the time as arguments.
- A Rust `Duration` is `UInt64` nanoseconds, a `BTreeMap` is an `OrderedMap`, an `Option` is an `Optional`, and a
  `Result` is a typed raise (`JobStoreError`, `MapError`). Nothing reads a clock: every time is an argument.
- No public signature takes or returns a raw pointer. `PlaceLog` and the test store are shared handles over an
  `ArcPointer`: a copy of one is the same sink or store.

The examples below are built and run as tests with the package.

## A class with no runs books the cold size until its runs teach it

A job that leaves its CPU and memory at zero books the cold size while neither its class nor its client has a run.
Runs of its class teach the class: runs that peaked at 2 GiB and used 30 s of CPU in 10 s book the next job of the
class 1.2 times the peak plus 128 MiB, rounded up to 256 MiB (2.75 GiB), and three cores.

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_sizing import Bounds, GIB, MIB
from js_placer import JobSizes, set_bounds
from js_placer.testing import Tables
from js_placer.testing_sizes import (
    MODULE_COLD, booked, bounds, exited, needs, of_class, queued, runs, size, taught,
)

var cold = JobSizes.with_cold(MODULE_COLD)
set_bounds(cold, Optional[Bounds](bounds()))
var next = queued("next", of_class("build", needs(0, 0)))
assert_equal(size(cold, next)[1], 4 * GIB)

var tables = Tables()
var jobs = runs(tables, "build", 5, "build", booked(2000, 4 * GIB), exited(0, 2 * GIB, 30_000_000_000))
var learned = taught(jobs, booked(2000, 4 * GIB))
assert_equal(size(learned, next)[0], UInt64(3000))
assert_equal(size(learned, next)[1], 11 * 256 * MIB)
```

## The class profiles keep every class a job names, whatever their budget

Sizes that keep profiles bound them by nothing until they are given a budget, a quarter of a memory limit. A budget of
one byte evicts every class no job names (`idle`) at once, and keeps the class two queued jobs name (`kept`), over the
budget, once. When the pass holds no queued and no live job, the jobs are let go and `kept` goes too. The background
release lets nothing go while the profiles hold nothing.

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from js_jobs import AllocationRecord, JobRecord
from js_placer import (
    Curves, ProfileBudget, name_all_in_use, name_in_use, profile_memory, release_profiles, retain_in_use,
    set_profile_budget,
)
from js_placer.testing import Tables, at
from js_placer.testing_curves import burst_at, queued_of, teach
from js_placer.testing_stored import sizes_in

var tables = Tables()
var sizes = sizes_in(Curves.On)
assert_false(Bool(profile_memory(sizes).value().budget_bytes))
teach(sizes, tables, "kept", 24, burst_at(20, 352, 140))
teach(sizes, tables, "idle", 24, burst_at(20, 352, 140))
name_in_use(sizes, queued_of(tables, "first", "kept"))
var more = List[JobRecord]()
more.append(queued_of(tables, "second", "kept"))
name_all_in_use(sizes, more)

set_profile_budget(sizes, ProfileBudget.of_memory_limit(4, 90))
var memory = profile_memory(sizes).value().copy()
assert_equal(memory.budget_bytes.value(), UInt64(1))
assert_equal(memory.evicted, UInt64(1))
assert_true(memory.over_budget)
assert_equal(memory.over_budget_total, UInt64(1))

retain_in_use(sizes, List[JobRecord](), List[AllocationRecord]())
memory = profile_memory(sizes).value().copy()
assert_equal(memory.evicted, UInt64(2))
assert_equal(memory.held_bytes, UInt64(0))
assert_false(memory.over_budget)
release_profiles(sizes, at(0))
assert_equal(profile_memory(sizes).value().released, UInt64(0))
```

## A host and a worker, and a lease's text

The scheduler names a host by a worker id of the same text, and a lease prints as its term and sequence.

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_types import HostId
from js_types.sched import LeaseId
from js_placer import host_id, lease_text, worker

var host = HostId.new("builder-1")
assert_equal(host_id(worker(host)).as_str(), "builder-1")
assert_equal(lease_text(LeaseId.new(3, 7)), "3-7")
```

## A host's room takes what its capacity leaves, and a share books its quota disk

A host offered with a capacity of 8 cores, 16 GiB of memory and 16 GiB of disk, with 7 cores booked on it, has room
for one more core and not for a millicore above it; a host that offers a quota disk books it for a share that names no
disk, and a host with no open-file table takes a job whatever its open files.

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from js_jobs import AllocationRecord, Booked, Capacity
from js_placer import OpenHost, Room, booked_on
from js_sched.ordered import OrderedMap
from js_sizing import GIB
from js_types import HostId

var a = HostId.new("a")
var offered = OpenHost()
offered.capacity = Optional[Capacity](
    Capacity(cpu_millis=8_000, memory_bytes=16 * GIB, disk_bytes=16 * GIB, accelerators=0, open_files=None)
)
offered.quota_disk_bytes = Optional[UInt64](5 * GIB)
assert_true(offered.takes_open_files(Booked.shape(1_000, GIB, 0, 0, UInt64.MAX)))
var open = OrderedMap[HostId, OpenHost]()
open.insert(a.copy(), offered^)

var room = Room.of(open, List[AllocationRecord]())
room.add(a, Booked.shape(7_000, GIB, 0, 0, 0))
assert_true(room.fits(a, Booked.shape(1_000, GIB, 0, 0, 0)))
assert_false(room.fits(a, Booked.shape(1_001, GIB, 0, 0, 0)))

assert_equal(booked_on(open, a, Booked.shape(1_000, GIB, 0, 0, 0)).disk_bytes, 5 * GIB)
assert_equal(booked_on(open, HostId.new("b"), Booked.shape(1_000, GIB, 0, 0, 0)).disk_bytes, UInt64(0))
```

## A host's curve table refuses a job where the sum with it passes the cores

A host of 88 cores with 2 cores leased and a job that holds 80 cores from the first second on: a new job that wants
10 cores from the first second is refused there, with 82 cores counted, and one that wants 6 cores fits.

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from js_placer import HostTable
from js_sched import RefusalKind
from js_sizing import HostSum, JobCurve, JobTerm

var table = HostTable.new(HostSum(List[JobTerm](), 2_000, 0), 88_000)
var held: List[UInt64] = [0, 80_000, 80_000]
table.add(JobCurve(1_000, 0, held^))

var big: List[UInt64] = [0, 10_000]
var refusal = table.first_over(JobCurve(1_000, 0, big.copy()))
assert_true(Bool(refusal))
assert_true(refusal.value().kind == RefusalKind.CpuCurve)
assert_equal(refusal.value().counted, UInt64(82_000))
assert_equal(refusal.value().limit, UInt64(88_000))
assert_false(table.fits(JobCurve(1_000, 0, big^)))

var small: List[UInt64] = [0, 6_000]
assert_true(table.fits(JobCurve(1_000, 0, small^)))
```

## The retry filter offers a job that holds no allocation

`placeable` offers the queue as it is when no job is held back; a job whose allocation is still live is left out.

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from js_jobs import AllocationRecord, Booked, JobRecord, Needs
from js_placer import OpenHost, placeable
from js_placer.testing import Tables, at, spec_of
from js_sched.ordered import OrderedMap
from js_types import HostId, JobId, Resources

var tables = Tables()
var needs = Needs.shape(Resources.new(1_000, UInt64(1) << 30, 0, Optional[String]()))
var job = tables.submit_with("j", spec_of(needs^, 600))
var open = OrderedMap[HostId, OpenHost]()
open.insert(HostId.new("b"), OpenHost())
var queued = List[JobRecord]()
queued.append(job.copy())

var none = List[AllocationRecord]()
var offered = placeable(queued, none, open, at(0))
assert_false(offered.changed)
assert_equal(len(offered.jobs), 1)

var placed = tables.jobs.place(JobId.parse("j"), HostId.new("a"), Booked.shape(1_000, UInt64(1) << 30, 0, 0, 0))
var live = List[AllocationRecord]()
live.append(placed[1].copy())
var held_back = placeable(queued, live, open, at(0))
assert_true(held_back.changed)
assert_equal(len(held_back.jobs), 0)
```
