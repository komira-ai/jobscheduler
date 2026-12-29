# js_placer

The placer of jobscheduler, in Mojo (`docs/design/mojo-jobscheduler.md`, section 2.3, step J13): the port of the Rust
crate `js-sched-placer`, for the part of the crate that reads no scheduler. `js_sched` has no `Scheduler` yet, so the
engine that drives one (`engine.rs`, `place.rs`, the passes of `jobs*.rs` and `whole*.rs`, the memory and curve rooms
of `memory_room.rs` and `curve_room.rs`, `refusals.rs`, `recorder.rs`) and the tests that place through it wait for the
step that ports the scheduler. What is here, one module for each Rust file or part of one:

- the learned sizes of the jobs that book nothing: `sizes` (the struct `JobSizes`), `sizes_base` (the cold size, the
  key and name of a job's class, the run a finished job teaches, the bounds of the hosts), `sizes_target`,
  `sizes_mean`, `sizes_kind`, `sizes_retried` and `sizes_kill`, with the functions over a `JobSizes` in the modules
  whose names end in `_on` (`sizes_on`: `sized`, `sized_from`, `set_bounds`, `log_sized`; `sizes_observe_on`:
  `freed`, `placed`, `observe`, `learn_freed`; and one for each Rust file whose `impl JobSizes` they port);
- the profiles of the classes: `sizes_class` (`Curves`, `ClassProfile`), `sizes_profile` (`Profiles`),
  `sizes_profile_read`, `sizes_profile_part`, `sizes_profile_bound`, `sizes_profile_demand`, `sizes_profile_curves`
  and `sizes_profile_ahead` (the CPU and memory a class is read ahead, `Ahead`, `CurveCache`);
- the sizes kept in the store and the teaching of a start: `sizes_stored` (`LoadedSizes`, the row names) with
  `load_sizes` and `write_sizes`, and `sizes_teach` (`Teaching`) with `begin_teaching`, `teach` and `learn_ended`;
- the curve settings, views and records (`curves`), the figures of the fit and the checks (`telemetry`), a curve
  host's table (`curve_table`: `HostTable`) and the reading of a host's load (`curve_reading`);
- the conversions between the registry's vocabulary and the scheduler's (`map`), the room of the open hosts
  (`room`: `OpenHost`, `Room`, `Pictured`), the queue a retried job
  waits in (`jobs_retry`: `placeable`), the times of the store and the farm (`whole_jobs`: `farm_of`, `store_of`)
  and the open files learned per class (`open_files_learned`);
- `log` (`PlaceLog`): where the sizes say what they did, a sink a test reads back.

`js_placer.testing`, `testing_store`, `testing_sizes`, `testing_curves`, `testing_profile` and `testing_stored` are
test support: the job tables on the in-memory store, behind a wrapper that fails a read or a commit when told to, and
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
