# The exact curve sum: one representation and one host sum for CPU and memory

Status: built behind `--placement-curves on` (and recorded under `shadow`). This page says what a class's curve is, how a
host's CPU and memory are summed from the curves of its jobs, what corrects the sum, what limits it, how it is stored,
and the decision that fixed how an ended run counts. It supersedes the slot rows of
[cpu-over-time.md](cpu-over-time.md), [placement-profiles-live.md](placement-profiles-live.md) (sections 2 and 3) and
[memory-over-time.md](memory-over-time.md) (the 120 slots, the remaining rows and the report floors), and the rows `m_j(k)`
and `r_j(k)` of [memory-host-charge.md](memory-host-charge.md); those pages keep what they measured and say where they
are replaced.

Code: `crates/js-sizing` (`run_curves.rs`, `class_curve.rs`, `job_curve.rs`, `host_sum.rs`, `stored.rs`) is the pure part;
`crates/js-sched-placer` reads it (`sizes_profile_ahead.rs` for a job's term, `curve_table.rs` and `curve_room.rs` for CPU,
`memory_sum.rs` and `memory_room.rs` for memory, `curve_fill.rs` for the start of a waiting job, `recorder.rs` for the
record of what a sum predicted).

## 1. What a run records, and what a class keeps

The agent sends each run's series per resource ([agent-wire.md](agent-wire.md): `cpu_series`, `memory_series`): at most 128
points, each covering `granularity_secs` seconds, a power of two from 1. When a run outlasts its points, neighbouring points
are combined in pairs and the granularity doubles: a CPU pair by its mean (weighted by the time each point covers, the last
point covering only the part of it the run lived), a memory pair by its maximum. A CPU point is in sixteenths of a core,
a memory point in MiB.

A class keeps the series of each run its profile keeps (`RunCurves`, beside the profile of the same resource, learned with the
same end time and evicted with the same run, so at most 64 runs of 128 points).

## 2. A class's curve: 128 points and a period

A class's curve is 128 points and `period_secs`: the smallest power of two `p` of seconds with `128 * p` at least the longest
kept run's length (rounded up to a second), and never below the largest granularity among the kept runs. Each kept run is
brought to the period by combining its points in pairs, never by interpolation, and a point at the period is the largest of the
run's points it covers, for CPU as for memory. A CPU point the agent sent is already the mean over its own span; averaging it
again with its neighbours would halve a burst that a shorter run of the class recorded in one point finer than the period (a
longer run sets the period), and jobs of the class started together, such as the retries of jobs an agent's restart stopped,
would be summed without the bursts they then make together. A run reaches point `j` when `j * p` is less than its length. A run
has no figure at a point past its end, and the class's curve does not count it there.

So a class whose runs last twenty minutes has a period of 16 s (128 x 16 = 2,048 s), and a class of 3 s runs has a period of
1 s and three points above 0, which a 2 s layout would have smeared.

## 3. A job's term: what the runs still running at each point used

Each kept run counts by the recency weight of the profile (`2^(-age / 6 h)` from the run's end, newest 64 runs). If the weights
of the runs a mean is over sum to 0 they weigh alike. Point `j` of a class's CPU curve is the weighted mean, over the kept
runs that reached `j`, of the run's point `j` at the period. Point `j` of a class's memory curve is the largest, over the
lengths `L` the kept runs reach past `j`, of the weighted mean of point `j` over the runs at least `L` long (section 8). A run
that ended before `j` is left out of that point and never counts 0 there. A point no kept run reached is 0 and ends the term. A run that reached point `j` was at least `j` periods long,
so the figure at a point is the same whatever the age of the job it is read for (`ClassCurve::at`): a job's charge at a
moment of its age does not change as the job outlives the class's shorter runs. CPU leaves
in millicores (sixteenths x 1000 / 16), memory in bytes (MiB x 2^20), with one rounding to the nearest at the end. There is no floor, no margin, no 90th percentile, no cap at the flat booking and no cold figure
for a class that has a run.

A class's curve read for a job of another class, whose own class has kept no run (its target class's, its target kind class's
or its kind's), stands in for the job's and is read otherwise (`ClassCurve::stand_in_at`; [sizing.md](sizing.md), 7.8). Each
point is the larger of two figures: the unweighted nearest-rank 90th percentile (the `ceil(0.9 x n)`-th smallest) at that
point, and the point `ClassCurve::at` gives there, the class's own reading, so that the job is charged at least the 90th
percentile and never below the class's own figure. For CPU the percentile is over the kept runs still running at point `j`,
and the own reading is their recency-weighted mean. For memory the percentile is the largest, over the lengths `L` the kept
runs reach past `j`, of the percentile of point `j` over the runs at least `L` long, and the own reading is the largest
weighted mean over those cohorts. The weighted mean is the larger where the heavy runs are few (under a tenth) and recent,
which weigh the most. The survivor rule, the period and the rounding are as above, and the figure at a point is still the same
whatever the age of the job.

The job's **term** is a step function of the offset `s` (milliseconds from now): point `floor((t + s) / p)` of its curve, and 0
past the last point any kept run reached. Its steps fall at `s = k * p - t`, so two jobs of one class at different ages are
summed at their own ages, and a term ends where the class's runs end (for memory, where the last of its classes' runs end,
below). A new job is a job of age 0.

For CPU, a job whose host reported its end (it exited, or was stopped at its wall limit, for its own or its host's memory, or for a failed input) is no
term from then on. Its allocation is still held, and its flat booking with it, until the host's next listing leaves the
container out, but it runs no more and uses no CPU. A job that ended any other way (cancelled, lost, its host silent), one asked to be
cancelled and one queued again after its attempt was stopped may still have a container that runs, and stay a term until
their allocation is freed. For memory every job stays a term until then.

A class with no kept run of its own is read as its kin where there is one: for CPU, as its target class's runs, else its
kind's (`--placement-kind-curves`, on by default); for memory, as its target class's, else its kind's (under the same flag). For memory, a job whose own class has kept a run is read by its own class's curve alone: the curve ends where its class's runs end and is 0 past that, and a job that has outlived every one of them (or is exactly as old as the longest) has no curve, so it is charged its class's flat figure for as long as it runs. The target class's and the kind's curves past that point are the target's longest compiles, not this action's: read by them, every small action of a large target was booked at the target's biggest peak at its latest time, and the placer refused nearly every job (`crates/js-sched-placer/src/memory_own_class_tests.rs`). For CPU, a job is read by the first of its classes that has kept a CPU run alone, to the end of that curve and 0 past it, and never by a later one: past an action's own runs its target class's and its kind's curves are their longest runs, which most of the action's jobs never reach, and read by them every young compile would be charged its kin's longest compiles from the walk that places it (`crates/js-sched-placer/src/curve_own_short_tests.rs`). For memory, a job whose own class has kept no run is read by its target class's curve, else its kind's, and past the end of the one it is read by by the next of them that lasts longer, from where the one before it ends: that is the curve it is read by once it is that old,
so it is tested and charged by it from the walk that places it (a class's runs to finish first are its shortest). The joined curve has the longer of the two periods, each point
the largest figure in it. A job is 0 only past the end of the curve it is read by, or of the last of the curves that follow it. A job that **has no curve** has, for
CPU, its flat figure for the first 62 s and nothing after; for memory, its flat figure for as long as it runs. For CPU that is
a job none of whose class, target class and kind has a kept run, or a job older than every kept run of the one it is read by (`ClassCurve::at` gives
`None`; this is unchanged by the survivor reading); a job exactly as old as the longest kept run, at a whole number of
periods, is not `None`: `at` gives it an empty curve, so it is charged 0 and not the flat figure. For memory it is a job whose own class has kept a run and that is older than every one of them, or exactly as old as the longest; or a job whose own class has kept no run and none of whose target class and kind has a curve with a point at its age; or a job whose chain ends, before any curve, at a class whose runs measured a memory figure (below). The flat figure is the flat figure of the history with no margin: for CPU, the median of the class's last 32
runs' mean CPU, unrounded (`Summary::curve_cpu_millis`), else, of its target class's, its kind's and its client's, the larger of the median and the 90th percentile (nearest rank) of those means (`stand_in_curve_cpu_millis`), and the cold CPU (22 cores by default,
never above the largest host's cores) when none has a sample; for memory, the mean of the class's last 32 peaks, else, of its
target class's, target kind class's, kind's and client's, the larger of the 90th percentile (nearest rank) of its last 32 peaks and their mean, and the cold memory (4 GiB by default) only when none has one. A job that named its
CPU or its memory, or whose record is not read, is its booking for its life, held to the host's cores for CPU. A job placed and not started is a term at age 0.

Wherever this section reads a job's target class, for CPU and for memory, for its curve and for its flat figure, it reads its
target kind class next, before its kind: every action of its target that its kind's program ran, named by the target and
program words of its history key, before its output path (`target_kind_key_of`, `crates/js-sched-placer/src/sizes_target.rs`).
A build farm's target class of a coverage compile holds only the target's coverage compiles; its target kind class also holds
the target's compiles of the same test files without coverage, which the same program compiles. Every run is taught to it.
MEASURED (the job service's log, a build host thrashing with its swap full and seven compiles killed): the coverage compiles of
one engine-sized target had kept no run, since every one of the 78 that ended in the seven hours before ended without success,
and they were charged their kind's curve, 3.3 to 4.3 GB to their third minute, whose last 64 runs were short compiles; the
target's 64 last compiles of the same test files had held 9,460 to 11,840 MiB for 539 to 1,130 s
(`crates/js-sched-placer/src/memory_target_kind_tests.rs`).

For memory, a class of the chain (its own, its target class, its target kind class, its kind) that has kept no run but whose
runs measured a memory figure (its fresh summary holds a mean, `JobSizes::measured_memory`) ends the chain: no class after it
is read, and a job none of whose classes before it has a curve has no curve, so it is charged, for as long as it runs, the most
that class's last 32 runs measured (`Summaries::max_memory`, the largest of its summary's memory samples), with no margin. Such a class is one the profiles' bound dropped (they hold at most 256 MiB, `PROFILE_BYTES`, and drop the
classes whose last run ended earliest, while the summaries keep them), or one none of whose runs recorded a whole memory
series. A job whose own class measured is therefore never charged as a new action: it is charged the most its own runs held,
and a new action whose target class measured is charged the most its target class's runs held, not its target kind class's
curve
([memory-host-charge.md](memory-host-charge.md), section 6, step G, "When the profiles' bound drops a class";
`crates/js-sched-placer/src/memory_own_dropped_tests.rs`).

## 4. The host sum

For a host, at offset `s`:

```text
term_n(s) = curve_n(s)                                   CPU: a job's curve
term_n(s) = max(curve_n(s), r_n)  for s before curve_n's end, else curve_n(s)
                                                         memory: a job's curve and its own report r_n
total(s)  = max(0, sum_n term_n(s) + L + N + fade(s) * h)   the host's sum
```

- **`L`** is what the scheduler holds on the host beyond its jobs (action leases and VMs, at the flat figure the scheduler
  charges them), constant in `s`.
- **`N`** exists for memory only: what the host holds outside its jobs (the storage service, the agent, the system's services
  and the kernel), its last non-job reading (`NodeLoad.nonjob_memory_bytes`, [agent-wire.md](agent-wire.md)), held flat at every
  offset and never faded, standing until a newer reading. It is charged only when the last reading carried it with
  `jobs_memory_bytes`, and not on a host whose agent reports a memory cap (`memory-cap-bytes`) at or below its memory, whose
  memory is then the jobs' slice, which `N` is outside of. CPU has no `N`.
- **`r_n`**, a job's own report, exists for memory only: what a job with a fresh report of its own (at most 15 s old, from
  its host) holds now, else 0. Its term at each offset up to its predicted end (its curve's end; for life when it is
  charged a flat figure) is the larger of its curve there and the report: what it measurably holds it is charged for as
  long as it is predicted to run, and the curve's later rise above the report is charged as the curve, never added to the
  report. A report below the curve leaves the curve, and the next fresh report replaces the last. Past the curve's end the
  term is 0, as without a report. CPU has no per-job report: its term is its curve.
- **`h`**, the host term, is signed and one per host: the newest reading less `L` and less what each job the reading saw is
  predicted to hold now (its report when it has a fresh one, else its curve at 0). A job's report is taken off the reading at
  the report, so what the job holds is counted once, in its own term, however far the report raises that term. The reading for CPU is the **newest window's**
  mean demand (busy cores plus busy cores times the share of the window some task waited for a CPU), not the larger of the last
  two, so a fall lowers the sum at once; for memory it is what the actions group held (`NodeLoad.jobs_memory_bytes`, swap and
  zswap counted once, [agent-wire.md](agent-wire.md)), or, from an agent that does not send it, the host's non-file memory with
  its swap in use (which holds the non-job memory, so that host has no `N`). The actions group holds nothing outside the jobs,
  so `h` never holds `N`: each is counted once. A job in the reading is subtracted once, not also left in `h`. A job placed and not started, or started
  after the reading, is not in it and is not subtracted; for CPU a job that started inside the window is subtracted by its
  share (`closed - started` over `closed - opened`), and a job whose host reported its end, which is no term, is subtracted by
  the mean CPU its run was measured at (its CPU time over its run) for the share of the window it ran before its end, so
  that its past use is not left in `h` (nothing is subtracted for a run that reported no usage). With no usable reading `h` is 0.
- **A reading no job is in** (the host holds no job, or only jobs placed and not started, started after the reading, or whose
  start is not known) is the host's own use, its system and services, and no job's: the sum is over jobs, so `h` is then at
  most 0. It still lowers the sum where the reading is below `L`, and adds nothing above it, so a job whose curve is held to
  the host's cores fits a host with no job running. For CPU, a job that ended is in the reading of a window it ran in. Once a job is in the reading, `h` is what the jobs (and leases) hold beyond
  their predictions; the host's own use is `N`, for memory.
- **`fade(s)`** is the share of a correction still there `s` ahead: `FADE_PERMILLE[floor(s / 2 s)]` (1000, 760, 590, 480, ... 20
  per mille at 60 s), 0 from 62 s on, a faded figure rounded up for both signs. It was measured, before the curves, as the regression of what
  a host's jobs used beyond what they were booked on itself, second by second.
- A job placed in the same walk joins the sum as a term at age 0 with no correction.

Two terms of different periods each change at their own offsets, so the sum is a list of steps, and the largest total over any
interval, a fit and a search for a start are exact to the millisecond (`js_sizing::HostSum`).

## 5. The limit, the fit, and the refusal

- **The limit.** CPU: the host's cores on a curve host, with no slack; each point of a term is held to the host's cores, the
  most a job can use there. (`--cpu-slack` still sets the cap of a host the scheduler's own CPU test judges.) Memory:
  `memory_schedulable_percent` of the host's memory, the one memory setting (default 100; a value below 100 is a margin). Swap is not booked: it is the
  emergency fallback when the jobs hold more than they were charged, never planned on. The package sets no memory limit on
  the jobs' group ([memory-host-charge.md](memory-host-charge.md), section 3.5). For memory the test is, for every `s`, the
  jobs' terms at `s`, the new job's curve at `s`, `L`, `fade(s) * h` and `N` together within the limit.
- **The fit.** A new job with points `v_i` of period `p` fits when, for each of its points with `v_i > 0`, the largest total over
  `[i * p, (i + 1) * p)` plus `v_i` is within the limit. A point of 0 is not tested, whatever the sum is there.
- **The pack share and the rank.** A host's fullest figure is the largest total over the new job's span plus the job; the walk
  offers a job first the curve host where that is lowest.
- **The refusal.** `cpu-curve` and `memory-curve` log, at info once a minute per host and kind, the sum at the first point that
  does not fit (for memory, `N` included), the job's figure there, the limit, the offset at which the sum is largest over the binding point and the corrections there (the host term and
  the jobs', each faded to that offset), CPU in millicores and memory in MiB:

  ```text
  counted 87250m + new 1000m > limit 88000m s=40.250s correction=-6000m
  ```
- **The start of a job that waits.** The earliest start `T` (milliseconds from now, searched over the whole horizon of the
  sums, with no 128 s cap) at which the job fits both sums is what a reservation holds ([queue-backfill.md](queue-backfill.md)).
  It reads the same curves as the fit. The job's end is the end of the last point above 0 of its CPU curve and of its memory
  curve, whichever is later, and none for a class without both.

## 6. Storage

A class's series are stored in a row of their own, kind `r` (`StoredRunCurves`, version 1, with each kept run's granularity,
length and points, decoded exactly: more than 128 points, a granularity that is not a power of two or trailing bytes refuse
the row), written and deleted with the class's `c` row. The rows `s`, `c`, `m` and `t` are written as before, so the build
before reads what this one writes and only loses the series; that build deletes an `r` row as one of no kind it writes. A class
with no `r` row, or a kept run with no series, is **converted when read**, once, from the profile's record of the run: its 2 s
start slots become points of 2 s; what follows 128 s is, for memory, the run's tail spans of 32 s (else its peak after 128 s)
and for CPU its mean after 128 s, each held over the points it covers; the run lasts the seconds the profile kept; and points are
combined in pairs until at most 128 remain. The conversion is stored on the next write and replaced as the class learns runs.
The stored `Prediction` of a placement keeps its 65 slots (B8): in the host's projection, slot `k < 64` is the largest total of
the sum over `[2k, 2k + 2)` s, less `L`, which the projection keeps as its residual, and, for memory, less `N`, which it leaves out (its held slots are the total less `L` and `N`), and slot 64 the same from 128 s on; a job's own CPU is its largest figure in each slot, and its
memory is the 90th-percentile curve of its profile, which no host is charged by.

## 7. What is recorded, and what `/metrics` says

- The booked gauges (`js_host_cpu_booked_millicores`, `js_host_memory_booked_bytes`) are the sum at `s = 0` on a host booked by
  curve; the flat bookings stay as `..._flat_...`, and `..._max_...` and `..._max_offset_seconds` give the largest total and
  where it is first reached ([configuration.md](configuration.md), "The metrics port").
- The line that logs a placement the history sized (`a job the history sized was placed`) says, when the walk that placed the
  job held its host's memory sum, what the placement did to it: the most the job's memory curve reaches from age 0 and the
  first offset it does (`memory_peak_bytes`, `memory_peak_offset_ms`), the sum's largest total before and after the job was
  added (`booked_max_before_bytes`, `booked_max_after_bytes`), the memory the host books (`memory_capacity_bytes`), and whether
  the walk judged the host's memory by the sum (`memory_judged`). A host whose sum stands over its memory can then be told
  from the log: a placement whose `booked_max_before_bytes` was already over, or whose jobs are charged more later than when
  they were placed, is the placer's; one that was within it and whose jobs then held more than their curves is the
  prediction's.
- The recorder (`js_host_sum_prediction_*`) keeps, as a walk begins, what each host's CPU and memory sums predict now and 60,
  300 and 900 s ahead, by the sum placement reads (`survivor`: each point read over only the runs that reached it,
  `ClassCurve::at`) and by the earlier reading (`ended0`: a run that ended counts 0, conditioned on the job's own age,
  `ClassCurve::at_ended0`), kept only so the recorder can measure the cost of the change, and compares them with the
  host's first reading at or after the moment (within 15 s). A memory prediction leaves `N` out (held = total less `N`): the jobs' readings do not hold it. `/metrics`' booked, max and sum views include `N`. It places and refuses nothing; the numbers it gathers are the evidence for the gates of [memory-over-time.md](memory-over-time.md), section 6.

## 8. The decisions: how an ended run counts, and no margin is added

Memory charge steps E and F (komira-ai/jobscheduler#1486 and komira-ai/jobscheduler#1490) charged a job, at each age ahead,
the mean of only the runs still running there (the remaining row, a survivor mean), and the CPU curve's slot mean read only the
runs that reached the slot. For a class of many short runs and a few long, large ones that is the long runs from the age the
short ones end on, for every young job of the class at once. A case measured under the same survivor charge of
komira-ai/jobscheduler#1377, which steps E and F restored: 19 running compiles that held 82,962 MiB were charged 208,101 MiB
at 320 s ahead ([memory-over-time.md](memory-over-time.md), section 2, "Why ended runs count as 0").

The page then reversed it. A run that has ended counts **0** at every point past its end, so the curve is the class's expected use
at each age, and a job is **conditioned on its own age** by dropping the runs shorter than it. A young job is the mean with the
short runs counted 0; a job older than the short runs is what the long ones held, since a job still running then is one of
them. The recorder computed the survivor mean beside the sum (`survivor`) to measure it.
No margin is added anywhere: no 90th percentile, no 1.2x and 128 MiB, no floor, no cold figure for a class with a run, no
250 m step. A prediction that is too low is corrected by the reading, which lowers and raises the sum and fades over 62 s, and,
for memory, by the job's own report, which raises its term to what it holds until its predicted end. Swap is the emergency
fallback for what no reading has seen yet, never planned on.

**The reading placement has now.** The ended-0 reading was reversed in turn. A class whose kept runs mixed short runs (cache
hits) with long, large compiles charged a new job the diluted mean. Once the jobs outlived the short runs, each was charged the
long runs alone, and a host's sum rose about threefold with no new placement: about 31 compiles per host had been admitted, the
sum of the same jobs a minute later stood about 240 GiB above the reading it was checked against, and swap was full. The owner
decided that placement reads each class's curve as the recency-weighted mean of the runs still running at each point, for CPU
and memory (for memory, read since by the runs that go on: below), and that a run that ended never counts 0 after its end. The placement rule is kept literal:

```text
a job fits iff for every s >= 0:  sum_n curve_n(t_n + s) + curve_new(s) <= capacity
```

for CPU and for memory, with no margin, where a running job's memory curve is raised to its own fresh report up to its
predicted end; swap and zswap are the emergency fallback, never planned on, the target is no swap in use under full load,
and nothing kills a job for memory. Because a point's
figure no longer depends on the job's age, the sum a placement is checked against is what the same jobs are counted at later,
unless a reading or a new job raises it, or a job read by its own class's curve outlives its class's runs: it is 0 past their
end in the sum it was admitted against, and its class's flat figure, the mean of its runs' peaks, once it is older than all of
them, which can be above every point of the curve, as when the runs peak at different times
(`crates/js-sched-placer/src/memory_aging_tests.rs`). The placement replay measures how often and how far a host's later
charged sum so exceeds the sum it admitted against ([placement-replay.md](placement-replay.md), section 3), and what
charging such a job its flat figure past its curve's end from its admission on would cost. The charge is kept as it is,
with no margin: on the farm's recorded evening and night, both other charges lose at night
on both the time above capacity and the waiting with room, and leave most of the admissions exceeded.

| Charge of an own-class job past its curve's end | Admissions later exceeded (evening, night) | Host-s over capacity (evening, night) | Run-s waited with room (evening, night) |
|---|---|---|---|
| As it is: 0 past the curve, the flat figure past every run | 434 of 1,182; 731 of 2,824 | 1,210; 785 | 60,450; 3,753,210 |
| X: the curve, then the flat figure past its end | 387 of 1,172; 550 of 2,799 | 1,155; 910 | 57,630; 4,601,430 |
| Y: the larger of the curve and the flat figure, then the flat figure | 361 of 1,157; 577 of 2,770 | 1,030; 1,395 | 59,580; 4,918,260 |

The figures were measured at the placer before komira-ai/jobscheduler#1593. The time above capacity that remains is not
this case: in the evening it was the young mixed-class case, a young job of a class whose runs mix sizes, whose memory is
read since by the runs that go on (section 8); what remains at night is on jobs whose own class has no run
([placement-replay.md](placement-replay.md), section 5).

A run that ended for an outside reason (cancelled, lost, host memory, wall limit) is not learned by the profile at all: it adds
nothing to the class's curve, CPU figure or duration. A cancelled or lost run whose memory was measured is a lower bound of its
class's memory, its peak plus its swap peak below the host, the largest of the class's last 32 runs' ([sizing.md](sizing.md), 7.7,
"A run cancelled or lost"), and never a mean or a curve. It joins the most a class's runs measured: a class that kept no curve
but whose runs measured its memory, by samples or by such a bound alone, ends the chain as above, and a job with no curve before it
is charged, flat, the larger of that class's largest sample and its bound. A job whose memory term is lower at its largest than
its own class's bound is charged the bound, flat, for as long as it runs, and any other job's term is as above. A run killed by an in-job deadline
that reaches the server as exit 0 is learned as a success, and that is fixed where the run is killed, not here.

The cost is known and is measured by the recorder: the case above (19 compiles that held 82,962 MiB, charged 208,101 MiB at 320 s
ahead) is again charged as the survivor mean charges it, and the `ended0` definition of `js_host_sum_prediction_*` measures
the difference. A job older than every kept run is read by its kin's curve at its age where one has a point there; else it
has no curve and is charged its flat figure, for 62 s for CPU and for as long as it runs for memory.

**A young job's memory: the runs that go on.** For memory, the survivor mean is replaced at a curve's early points by the
reading below. The survivor mean charged a young job, at its first points, the mean of every run of its class, and the runs
that end first pulled it down there. In the black-box placer test's young class (nine runs of 2 s at 1 GiB and one of 40 s
at 46.5 GiB) a new job was booked 5,683.2 MiB for its first 2 s and 46.5 GiB after, so a host whose five young jobs would end
in a second took a sixth: the six were admitted against 238 GiB on a 256 GiB host and counted at 279 GiB once they outlived
the short runs, against the goal above that a placement is checked against what the same jobs are counted at later. A job
cannot be both: if it goes on past 2 s it is the long run from its start, and if it does not it ends before the long run's
figure is charged. A memory point is therefore read, of the lengths the runs reach past it, by the weighted mean over the
runs at least that long that asks the most (`ClassCurve::at`): the young job is charged 46.5 GiB from its first second. It is
still no margin, no percentile and no floor for the job's own class's curve (a class that stands in for another's is read at
the larger of the 90th percentile and this figure, see the paragraph on `ClassCurve::stand_in_at` above): the figure is a recency-weighted mean of what recent runs used, never above the
largest run and never below the survivor mean, equal to the survivor mean for a class whose runs end together, and it does
not depend on the job's age, so the rule above holds as it is. When the runs that go on hold less than the ones that end (a
10 s run at 300 MiB and a 30 s run at 100 MiB) the point is the survivor mean, 200 MiB (`crates/js-sizing/src/tests/class_curve_young.rs`,
`crates/js-sched-placer/src/memory_sum_tests.rs`). CPU keeps the survivor mean: read the same way on the placement replay
([placement-replay.md](placement-replay.md), section 5), CPU cut the time hosts stood above their memory to 10 host-seconds and
over their cores by a third or more, by placing fewer runs at once, but left runs waiting with room 5 to 9 times as long,
while the memory reading leaves that waiting as it was in the evening.

## 9. Known limits

- **The correction is signed and spans 62 s.** A compile that enters its burst between two readings is read low, the correction
  lowers the sum, and a one-core job is placed beside the burst; a host can run over its cores by the amount of that lag (up to
  1.25 cores in the test that models a wave). The owner decides whether the correction of a rising curve should be limited.
- **A pass with no reading holds back nothing of its own.** A class taught as its host recorded it (squeezed by a host over its
  cores, with no reading of that host heard when the runs were learned) is booked below what its jobs then ask: in the
  placer's test each of its jobs is booked 5 cores and asks 8, so one pass places 17 of them (85,000 m) on an 88-core host,
  they ask 136,000 m, and the first reading after the placement shows it and stops further placement there until it falls. The
  unread-work bound that once held a host back for this was removed with the slot rows, and the test records the overbooking
  (`a_burst_of_a_class_learned_without_a_reading_overbooks_a_host_until_a_reading_shows_it`). The owner decides whether a pass
  with no reading should limit what it places.
- **A job whose own class has no run is read by its kin.** A burst of a new target's compiles, none of whose classes has
  kept a run, is charged its kind's curve, and the kind's recent runs are its shortest: on the farm's recorded evening
  fifteen such compiles arrived within a second, each charged a few GiB for the 102 s its kind's runs lasted, and one pass
  placed them on one host, where each held about 23 GiB for ten minutes (the black-box test `recorded`, held out of
  `//:blackbox`). No curve read from recent runs foresees it, and the first reading comes after the pass. The owner
  decides whether such jobs are spread across hosts, limited per pass before a reading, or charged otherwise.
- **A CPU point is a mean over its span.** The agent combines a long run's CPU points in pairs by their mean, so a run of
  twenty minutes reports means over 16 s, and a burst of a few seconds is held at that span's mean, not its height; the class
  curve keeps each such point whole (section 2) but cannot recover the burst inside it. And a point of the class's curve is the
  mean over the runs still running there, so bursts that its runs made at different ages are spread over those ages. Both
  hold for jobs started together as for any other. A curve that holds a burst at its height needs the agent to send each span's
  largest second beside its mean, an addition to `cpu_series` ([agent-wire.md](agent-wire.md)).
- **The sum is as old as the walk.** The table is rebuilt for each host at every walk, and a job is as old as the server's
  record of its start, which trails the container's by the time the server takes to hear `running`. In the same way a job is
  a term until the first walk whose tables hold the store's record of its end: one that ends while a pass is under way is
  charged until the next pass.
