# Booking from the learned profiles: the live mode after `--placement-curves shadow`

Status: built behind `--placement-curves on`, off by default. A class books its curve from its first run, and a curve host's
CPU and memory are the exact sum of its jobs' curves, each at its own age ([curve-sum.md](curve-sum.md) says the
representation, the sum, its corrections and limits, and replaces the slot tables this page first designed). Built: the
four checks as measurements, the packing rule on the curve hosts, the pack limit's fullest point, a job placed only where
its curve fits however long it waits (the wait bound and its settings were removed), `server.curve_hosts` with its flag
`--curve-hosts`, the metrics of section 5, a run's CPU learned as it would have run on a host with room for it (section 2,
"What a run demanded"), the `shadow` table's three columns, a curve arm of the replay that learns from the series the trace
carries, the replay on held-out days (`js-cpu-replay run --learn-days`), the record of what each placement predicted and its
report under `shadow` and `on` (`js-cpu-replay predicted`, section 5), the kind's curve of section 4 for a class with none
(`--placement-kind-curves`, `on` by default), and the decide-in-shadow line of section 4 for CPU under
`--placement-curves shadow` (`crates/js-sched-placer/src/curve_shadow.rs`). Memory by curve is [memory-over-time.md](memory-over-time.md).
Not yet run: the replay on the farm's recorded days.
The measurements below were taken at the commits they name, and the rules they led to are now those of curve-sum.md. It
follows [cpu-over-time.md](cpu-over-time.md), whose steps 1
(record) and 2 (learn in shadow, komira-ai/jobscheduler#1057) are built, and fixes what its steps 3 (decide in
shadow) and 4 (enforce) book, gate and roll out. Companions: [sizing.md](sizing.md) (how a class is booked today)
and [placement-by-load.md](placement-by-load.md) (the load predicate and the pack limit).

Every code reference is `path:line` on main at komira-ai/jobscheduler#1083 (`a4378c842`). Labels: **READ**, read
in the code at that commit. **MEASURED**, a figure measured on the farm or in an earlier pull request, named where
it is used and not pinned by a test. **REPLAY**, printed by `js-cpu-replay`. **ASSUMED**, a choice not yet tested.
**INFERRED**, reasoned from the code, not run.

## 1. First page

### What is asked
The owner's direction: the scheduler predicts each job's CPU from current and historical use and books that
prediction. A class whose use has a shape over time books that curve, and placement packs the curves so that the
bursts of the jobs on one host do not fall in the same seconds. A class with no reliable shape books a flat number
near its sustained level, not its peaks. Of the curve hosts a job fits, placement offers it first the one where its
curve added to the host's predicted sum has the lowest peak (best fit), within the host's cores; a host the
settings do not book by curve is still packed to half of its bookings and then the least full host takes the job
(komira-ai/jobscheduler#1076). This document says what the live mode
books, how it combines with the host's readings, what each class must show in shadow before it books its curve,
what it books until then, and how the mode is turned on and back off.

### Why: the farm is full by booking, not by use (MEASURED)
- **The hosts are booked full.** In a read-only measurement on the farm's real traffic, Linux hosts held 85 to 89
  booked cores of 96.8 (88 cores x 1.1), while 10 to 22 cores were busy.
- **Jobs wait.** Submitted to placed took 555 s at the median and 1,008 s at the 90th percentile.
- **One compile class shows why.** Over 64 runs, read from the job service's log:
  - mean CPU 4,250m, profile level 4,312m;
  - five-second peak 55,312m, and the shadow profile's predicted peak 78,125m;
  - booked 22,000m: the heavy-tail rule (komira-ai/jobscheduler#1074, `crates/js-sizing/src/summary.rs:517-535`)
    books its peaks' 90th percentile, held to a quarter of an 88-core host (`HOST_CPU_SHARE`,
    `crates/js-sched-placer/src/sizes.rs:185`).
  - So it books five times what it uses on average, because its compiler bursts to about 55 cores for seconds.
- **CPU is a share, not a limit.** A job's CPU booking becomes its `cpu.weight`, 100 per core
  (`crates/js-contain/src/cgroup.rs:73`), and no `cpu.max` is written unless the operator sets `--cpu-ceiling`. A
  burst that meets another burst runs slower. It is not throttled at its booking, and nothing is killed. Booking
  the peak buys nothing a level plus the slack does not, except where bursts coincide. Keeping bursts apart is what
  the curve is for.

### Two steps
1. **Flat at the sustained level, now.** A separate change, out of this pull request, stops booking CPU from
   five-second peaks. Every class books the median of its last 32 runs' mean CPU, rounded up to a quarter core.
   That is the flat number this design builds on. Section 2 says what follows if that change lands with another
   rule.
2. **Curves, this design.** A class books its curve over time from its first kept run. A class with no kept run
   books the flat number. One booking function serves both, with two outcomes per class: flat or curve.

### The design, in eleven lines
1. **Every class books its curve from its first clean run.** The curve is 128 points and a period (a power of two
   of seconds, the smallest that makes 128 periods cover the class's longest kept run); a point is the weighted mean,
   over the class's recent runs that reached it, of what each used in that stretch of its life; a run that had ended is
   left out of the points past its end, never counted 0. A point reads the same whatever the age of the job, so a job's
   charge at a moment of its age does not change as it outlives shorter runs. Each point is held to the
   cores of the host it is judged on, never more (section 2, "Why held to the host's cores, not a quarter of it").
2. **A class with no kept run is its flat number**, its sustained level, for the first 62 s of a job and nothing after. This
   covers classes whose runs carry no usable series, evicted classes, and new classes. Memory is the exception: a job whose
   class, target class and kind have no memory curve with a point at its age is its flat memory figure for as long as it
   runs (item 8). There is no margin per job, and on a
   curve host no slack either: the reading corrects what is wrong (section 2, question 1).
3. **A cold class** books `--cold-cpu-millis` and `--cold-memory-bytes` (and the `-on <os>` tables), as today
   (section 2).
4. **The packing rule.** A job fits a host when, at each point of its curve that is above 0, the largest value the
   host's sum takes over that point's span plus the point stays within the host's cores (no slack). On a host where
   curves are booked, this replaces the check of summed flat CPU numbers, so a curve can place more jobs than flat as
   well as fewer (section 3).
5. **Current use.** The host's sum at an offset is the curve or flat number of each job on it, read at that job's
   own age, plus what the scheduler books beyond the jobs. On top of that goes whatever the newest reading shows
   beyond or below it (komira-ai/jobscheduler#1055), signed, in full now and faded to nothing over the next 62 s
   (section 3).
6. **Best fit.** A job goes first to the curve host where the host's predicted curve with it added has the lowest
   peak (section 3).
7. **The pack limit** reads the host's largest predicted total over the horizon, with the job added. With every class
   flat and no profile kept, and no reading, this is today's sum of bookings (section 3).
8. **Memory is booked flat on a host that is not judged by memory curve,** from the high end of its recent peaks (`sizing.md`,
   7.7); on a host that is, it is the sum of the jobs' memory curves ([memory-over-time.md](memory-over-time.md)). A job whose
   memory demand is not known keeps a memory term for as long as it runs, from the nearest known curve: its class's, its
   target class's, its kind's (under `--placement-kind-curves on`), else its flat memory figure, for its life
   (`crates/js-sched-placer/src/memory_room.rs`). A compile that grows its memory over minutes is in the sum at the moment
   it grows, not covered only by readings that have not yet seen it. A wrong
   memory figure can kill a job on a busy host, and that kill teaches no class (section 2).
9. **Per class, curve booking is automatic.** A class books its curve from its first run. Four checks measure how
   well it fits, and gate nothing: they are logged per class, counted on `/metrics`, and printed by
   `js-cpu-replay shadow` (section 4).
10. **Farm-wide, the switch is an operator's.** `server.placement_curves = "on"` turns it on, first on the hosts named
   in `server.curve_hosts`. It goes on after a day of check lines, two days deciding in shadow, and a replay that
   shows no loss against the flat step. `shadow` plus a restart undoes it (section 5).
11. **When a curve is wrong**, nothing running is throttled, killed or moved. The next reading charges the host what
    it uses, and the class's next runs refine its curve. A job whose curve does not fit waits until it does,
    in queue order, and is never tested with its flat number instead (section 4).

### What this buys, and what it does not (INFERRED)
- **Against today's peak booking,** both steps place far more jobs per host. The compile class above books about
  4.5 cores flat instead of 22.
- **Against the flat step,** the curve mode packs by the moment, not by the average: "1.0x to 1.1x of the cores
  at every moment, not only on average" (`cpu-over-time.md` section 1). It cuts two ways:
  - **Fewer** jobs fit where shaped jobs' bursts would meet. The flat step lets them meet, and they run slower.
  - **More** jobs fit where the jobs on a host are past their bursts, or near their class's usual end. The flat
    step counts every job at its full level until it ends.
  - Which way wins on the farm is not known. The replay gate (section 4) measures it before `on`.
- **How large that is, is not known yet.** In the one window measured so far, 28 of 330 classes (8.4%) were shaped
  by CPU (MEASURED, komira-ai/jobscheduler#1077). The replay gate in section 4 measures the effect before `on`.

### What changes where (for the build pull requests)
| Part | Change |
|---|---|
| `js-sizing` | The profile answers `slot_p90`, `slot_runs`, `tail`, `level`, and gains, beside its window of 16 scores, a ring of the last 16 scored runs' peak-overrun flags (check 3) and a ring of the last 16 runs' CPU series status (check 4), and pure functions reading them. The class's curve, the host sum and the stored series are `RunCurves`, `ClassCurve`, `JobCurve`, `HostSum` and `StoredRunCurves` ([curve-sum.md](curve-sum.md)). |
| `js-sched-placer` | `Curves` gains `On`. `JobSizes::ahead_of` answers, per job and resource, its term: a curve or its flat figure. A per-host sum of its jobs' step functions over time (`js_sizing::HostSum`). The packing test in `try_job`, in place of the CPU axis of `Room::fits` on a curve host. |
| `js-sched` | The pack limit's CPU share can read a per-host figure the placer gives (the largest total of the sum) in place of the summed bookings. The newest window's mean demand as a read-only accessor of the ledger. The minute horizon used for leases is unchanged. |
| `js-lease-server` | The `on` value, `server.curve_hosts` and its flag `--curve-hosts`, metrics (section 5). |
| `js-cpu-replay` | `shadow` prints the four checks per class. The trace carries series, so the replay can run the curve mode and its held-out-day gate (section 4). |
| Agent, wire, store | The agent sends each run's series and, in the heartbeat's load, `jobs_memory_bytes` and `nonjob_memory_bytes` ([agent-wire.md](agent-wire.md)); the store keeps a class's series in a row of its own, `r` ([curve-sum.md](curve-sum.md), section 6). A job's stored booking and its `cpu.weight` are its flat number (section 2). |

### Decisions needed
Section 8 has the questions for the owner, each with a recommendation. In short:
1. The flat number is the sustained level with no margin per job; the 1.1x slack is the margin on a host judged by flat numbers: yes.
   Since replaced for a curve host, which has no slack and no margin: the reading corrects what is wrong (section 2, question 1).
2. On curve hosts, the rule on the host's sum over time replaces the check of summed flat CPU numbers: yes.
3. A curve slot books the 90th percentile of the class's runs at that age, held to a quarter of the host: yes.
   Since replaced: with a curve for every class from its first run, a point is the decayed mean of the class's runs that
   reached it, a run that had ended left out of the points past its end (section 2, [curve-sum.md](curve-sum.md)), held
   to the host's cores rather than a quarter of them.
4. Memory stays on today's rule: yes. Since decided otherwise: the owner asked for memory placement by the same curves on the
   hosts that report a cap and a swap ([memory-over-time.md](memory-over-time.md)).
5. The four per-class checks and their thresholds: yes, as starting values.
6. Canary on named hosts: yes.
7. A job waits for its curve to fit, however long, and is never tested with its flat number instead: decided by the
   owner (question 7).
8. The pack limit reads the largest total of the sum: yes.
9. Gate `on` on a replay that shows no loss against the flat step: yes.
10. Leave `MAX_PROFILES` at 2048 for now: yes, at first; raised to 16,384 once the canary showed classes of 64 runs evicted within the hour, and since bounded by bytes, not by a count: first a fixed 256 MiB, now a budget of a quarter of the server's memory limit (question 10).

## 2. What the live mode books

### Where stands (READ)
- **A booking is decided at each pass** and never stored on the job. Only the allocation records what it was
  booked (`sizes.rs:59-62`).
- **The profile** (`crates/js-sizing/src/profile.rs`):
  - It keeps a class's last 64 successful runs, weighted by `2^(-age / 6 h)` (`profile.rs:17-19`).
  - For each 2 s slot of ages 0 to 128 s it gives a decayed mean (`slot_mean`, which the four checks and the replay's
    curve read; the placer's curve is read from the runs' own series, [curve-sum.md](curve-sum.md)) and a load-weighted 90th
    percentile (`slot_p90`, `:273`) and how many kept runs reached the slot (`slot_runs`, `:278`). After 128 s it gives one decayed mean (`tail`, `:284`). Over
    the whole run it gives a decayed mean (`level`, `:259`). CPU slots are means of their seconds (`:65-70`).
  - A class is shaped when its curve's error over its last 16 scored runs is at most 80% of the flat level's
    (`profile.rs:25-27`, `shaped`, `:337`). No run is scored before 8 kept runs (`:21`).
  - At most 2048 classes are kept (`MAX_PROFILES`, `crates/js-sched-placer/src/sizes_profile.rs:30`; 16,384 since,
    question 10). They are
    kept in the state store and loaded at a start, or rebuilt from the job records, which are kept 7 days
    by default (`crates/js-lease-server/src/config/retention.rs:11`), when none were kept (`sizing.md`,
    "Where the history lives").
  - Shadow books nothing. The test `the_sizes_booked_are_the_same_with_the_profiles_off_and_in_shadow`
    (`crates/js-sched-placer/src/sizes_profile_tests.rs:663`) pins it, and it keeps pinning `shadow` against `off`.

### Every class from its first run: its curve
A class books its curve from its first kept run (a clean successful run whose CPU series agrees with its CPU time).
More runs only refine it: each point is the weighted mean of the runs, by the same statistic whatever their
number. Nothing turns a class flat for want of runs, and nothing widens a curve for having few: a curve that is wrong
is corrected by the host's reading (section 3), not by a margin, and no rule is tuned to one kind of job. The curve is
128 points of a period, each point the recency-weighted mean of what the kept runs used there, a run that had ended
left out of the points past its end rather than counted 0, rounded to the nearest millicore, with
no floor (the 250 m step and the clamp of the earlier slot curve are gone), and held to the host's cores per point where a
host judges it ([curve-sum.md](curve-sum.md), sections 2 and 3). A job whose class has no kept run, or that has outlived every
kept run, is its flat number for 62 s; its memory is its flat memory figure for as long as it runs (item 8).
- **Why the mean of each slot, not its 90th percentile (REPLAY, below).** While the checks gated the curve, only a
  shaped class booked one, and its 90th percentile per slot was its burst where the burst came. Booked for every
  class, the 90th percentile sits near a class's burst wherever its runs' bursts land: the curves booked 3.02 times
  what the jobs used, and the replay of the farm's day placed half the jobs an hour (3,725 against 7,486) with waits
  of 34,093 s at the median. The mean of each point books what the class's runs use there, and places it where they
  use it; what a run uses above it the host's reading takes (the replay below ran with the 1.1x slack of the time, which a curve host no longer has).
- **What the first runs miss (MEASURED, the 24 h export of the farm's six Linux hosts that the replay below uses:
  181,732 records, 4,681 classes with a series that agrees with its CPU time).** Each class's runs were taken in
  order, and each run laid against the curve its class would have booked from the runs before it. A class of one run
  leaves 43.1% of its next run's CPU-seconds above its curve, two runs 37.3%, and 16 runs or more 37.8%: after the
  first run, more runs refine the shape, not how much of the use lies above it. The curve books 0.93 to 1.06 times
  what the runs use at every count, as the flat step books 1.09.
- **Measured and not chosen: a margin of neighbouring slots** (each slot booking the largest of the slots within
  `8 / runs` of it). It covered more of the next runs' bursts with few runs (71.7% against 52.5% after one) for 1.6
  times the use, and in the replay it asked the hosts for 2.90 million core-seconds past their cores at 1x against the
  plain rule's 3.06 million, at the same jobs an hour and waits (7,485, 113 s at the median). The owner ruled it out: a margin shaped to where bursts land is tuned to
  one kind of job, and the next version of that job may change its shape; the reading corrects a curve that is wrong.
- **The replay (REPLAY).** `js-cpu-replay run` on the trace of that export (181,514 jobs, 181,461 with a CPU series),
  six hosts of 88 threads, every job living its recorded series; the gated rule is the release before this one on the
  same trace. Jobs an hour, CPU used, host-time asked for more than the cores, core-seconds asked past them, and
  waits at the median and the 90th percentile:

  | arm | speed | jobs/h | CPU used | over cores | core-s past cores | wait p50 / p90 s |
  |---|---|--:|--:|--:|--:|--:|
  | flat step | 1x | 7,483 | 61.0% | 22.1% | 3,579,449 | 112 / 847 |
  | gated 90th-percentile curves | 1x | 7,486 | 61.0% | 20.0% | 3,059,644 | 148 / 890 |
  | curves from the first run | 1x | 7,485 | 61.0% | 21.0% | 3,063,104 | 113 / 859 |
  | the same with the margin (not chosen) | 1x | 7,485 | 61.0% | 20.4% | 2,902,175 | 113 / 861 |
  | curves from the first run, 90th percentile | 1x | 3,725 | 30.3% | 1.2% | 480,169 | 34,093 / 80,839 |
  | each job's own series (oracle) | 1x | 7,488 | 61.0% | 9.3% | 203,855 | 208 / 1,041 |
  | flat step | 4x | 8,735 | 71.2% | 28.4% | 3,717,517 | 29,390 / 47,637 |
  | gated 90th-percentile curves | 4x | 8,489 | 69.2% | 24.1% | 3,044,594 | 29,863 / 49,760 |
  | curves from the first run | 4x | 8,737 | 71.2% | 28.1% | 3,579,887 | 29,401 / 47,626 |
  | the same with the margin (not chosen) | 4x | 8,696 | 70.8% | 27.3% | 3,383,926 | 29,631 / 47,976 |
  | each job's own series (oracle) | 4x | 8,298 | 67.6% | 11.8% | 237,047 | 30,611 / 51,440 |

  At the recorded load the curves from the first run place as many jobs as the gated curves, ask the hosts for as
  much past their cores (3.06 million core-seconds each, against the flat step's 3.58 million), and wait less (113 s
  at the median against 148 s). Saturated (4x) they place 2.9% more jobs an hour and use 2.0 points more CPU than the
  gated curves, and ask for 18% more past the cores, 4% less than the flat step: what is left of the overlap is
  prediction of the run, which the oracle bounds, and the live reading's fade (komira-ai/jobscheduler#1334) corrects.
- **`MIN_SLOT_RUNS` no longer holds a CPU slot flat or a charge unweighted.** It still sets the slots a run's score
  reads its curve from (section 4) and the memory curve's slots (section 2, "Memory over time").
- **Why the 90th percentile per slot, while the checks gated the curve (superseded).** The design first booked a
  slot's 90th percentile, so that a slot booked the class's peak where the peak is regular: the mean per slot would
  book the typical run, and every other run of the class would push its host over in its burst. It held while only
  shaped classes booked a curve; booked for every class it books the burst wherever bursts land, and the mean replaced
  it (above). The host's reading absorbs a run above its class's mean, and the slack does too on a host judged by flat numbers; a curve host
  has no slack.
- **No tail.** The earlier curve kept one decayed mean past 128 s per class, because only about 7.5% of jobs run that long
  (MEASURED, `cpu-over-time.md` section 3). A class's curve is now 128 points of a period long enough to cover its longest
  kept run, so a run of twenty minutes has points of 16 s and its burst at minute 15 is in the sum at minute 15. A burst
  shorter than a point is averaged into it, on purpose, and the host's reading catches it.
- **Why held to the host's cores, not a quarter of it.** The curve was first held to a quarter of the largest host,
  the bound of the flat number. Packing tests a job by its curve at every slot, so a curve held below what its runs
  use lets the jobs it under-books meet: a compile that runs a thread on every core of an 88-core host booked 22
  cores at its burst, four such compiles fit a host on paper, and their bursts asked for four times its cores. A point now books what the class's runs used there, and the placer holds it to the cores of the host it judges
  ([curve-sum.md](curve-sum.md), section 5). Two compiles whose bursts meet do not both fit a host; one whose burst fills it still runs
  there alone, and a small job still fits in the room beside it. The flat number keeps the quarter: it is the
  booking a job is stored with, its `cpu.weight`, and the CPU test of every host that does not book by curve.
- **The compile class above.** If its burst comes at the same age in most runs, it is shaped. It then books about
  4.3 cores in its quiet points and its burst's mean in its burst points, so two such compiles share
  a host freely while their bursts fall apart, and wait for each other where they would meet. If the burst moves from run to run, each point's mean spreads the bursts thin, near its
  flat 4.5 cores: it fails check 2 (a measurement), and its curve is much as it was flat.

### What a run demanded: a run its host squeezed
A class's CPU curve learns what each run asked, not only what its host gave it. A job whose threads can all run at
once (a compiler with a thread for every core) is elastic: on a host whose cores are all busy it gets a share of what
it asks, runs longer, and does the same work. Its CPU series records the share. Learned as recorded, its class booked
the squeezed shape, the placer put more such jobs on the host, and the host ran further over its cores: the class
learned less with every full host, the opposite of what the reading corrects.
- **The measurement (MEASURED, the usage listing of the farm's last 3 h at the compile wave, 18,111 runs with a
  series; each host's second-by-second CPU rebuilt from the series of its runs).** Of 2,799 Mojo compile runs,
  those whose host's other jobs held 0 to 30 cores peaked at about 37 cores (median per run) with a mean of 4.0 to 4.7
  cores; those whose host's other jobs held 60 to 80 cores peaked at about 22 cores, 88 less the others, with a mean
  of 3.5 cores, ran 1.3 times longer and did the same work (1.1 times the core-seconds, the median over 17 classes
  with runs on both kinds of host). Per class, the curve's highest slot learned from the runs on quiet hosts was 14.3
  cores against 10.1 from the runs on busy hosts (14 classes with three runs or more of each). The server's
  predicted CPU of the hosts was 72 to 81 cores while the readings showed 118 to 141 cores demanded.
- **Why the run's own pressure did not catch it (MEASURED, one host's agent log over 40 minutes, 237 compile
  runs).** A run that waited for a CPU a tenth of its time or more may only raise its class (`profile.rs`); 98% of
  those compiles waited less, 57 thousandths at the median when the host's other jobs held 60 to 80 cores. The
  squeeze lands in the seconds of the burst, a small part of the run.
- **The rule.** The placer keeps, per host, the windows between the readings it heard over the last hour (at most
  4,096), each with its squeeze: the cores the host demanded, busy and waiting for a CPU, as the reading counts them
  (section 3), over its cores, held to 1 at least and to 2 at most (the demand counts a busy core at most twice). A
  point of a run's series is read as what the job did at the squeeze `q` of the windows over its seconds,
  time-weighted, 1 where no window covers them: under a fair share every runnable thread gets the same share of a
  core, so the job asked its value times `q`, and did its work in its seconds over `q`. The series learned is that
  one, put back on points of its own granularity: the same CPU time, in less time, at more cores
  (`crates/js-sched-placer/src/sizes_profile_demand.rs`). A point is never raised above the cores of the host the
  run ran on: a run cannot ask more than every core there, so where its value times `q` would pass them it is read
  at the `q` that brings it to them, at least 1. A run recorded at every core, a point recorded above them and a run
  on a host of unknown cores are learned as recorded. A run on a host that was never over its cores is learned as
  recorded; so is a run the server did not hear the host over (a run read from the store at a start). A run whose own
  pressure says it waited is still learned only when it raises its class's level.
- **Memory is learned as recorded.** Memory is not shared out as CPU is: a run's memory is what it held, whatever
  its host. Both checks still hold on every placement: the CPU curve and the memory charge.
- **The flat number is unchanged.** A class's flat number (the median of its runs' mean CPU) is what its
  `cpu.weight` and a job with no curve book; only the curve learns the demand.
- **The check line** logs the run as learned: its mean, peak and errors are those of the series the curve learned.
  After its other fields it logs the mean of the series as the run recorded it (`cpu_recorded_mean_millicores`) and
  how far over its cores the host was over the run (`cpu_squeeze_permille`, the windows weighted by time; 1000 where
  it was not, or where the server did not hear the host), so the learned mean reads beside the recorded one. Last,
  for a run with a memory series, it logs where in the run its memory first reached its largest point
  (`memory_peak_offset_ms`), to read beside the placement line's predicted peak offset.

### A class with no kept run: one flat number
- **What it is.** For a curve host, `flat` is the class's sustained level: the median of its last 32 runs' mean CPU, as
  sampled, with no rounding, no floor, no 90th percentile of peaks and no ceiling but the host's cores
  (`Summary::curve_cpu_millis`, [curve-sum.md](curve-sum.md), section 3); a class with no CPU sample takes its kind's, its client's,
  then the cold CPU. The booking a job is stored with is the other figure, below.
- **No margin per job, and no slack on a curve host.** A host's limit is its cores, and what the curves miss the reading
  corrects. A margin per job on top would book every host x% emptier for the same effect. Question 1 asks to confirm.
- **Who is its flat number for 62 s:**
  - a class whose profile has kept no CPU run;
  - a class evicted past the profiles' budget (a quarter of the server's memory limit, read at its start; the classes
    no job names go first, the one whose last run ended earliest first, and none whose last run ended within the
    history retention before the budget is reached; a class a queued, placed or running job names is never evicted:
    question 10);
  - a class whose runs carry no usable series: an agent without `--cpu-series`, or runs whose series disagree with
    their CPU time. In the measured window, 17% of check lines carried no series (`cpu-over-time.md` section 10);
  - a job that has outlived every kept run of its class;
  - every class while the mode is `off` or `shadow`.
- **A job's stored booking is always its flat booking.** It is the figure the allocation records, the agent's
  `cpu.weight`, and what `Capacity::has_room` sums (`crates/js-jobs/src/record.rs:594`): the median of the last 32 runs' mean
  CPU, rounded up to a quarter core and held to a quarter of the host (`median_cpu` and `booking`, `summary.rs`). The curve
  exists only in the placer, rebuilt each pass from the profile. So the agent, the wire and the store see one number, as
  today.

### A cold class
- **No run of its own, its fallback class or its client.** It books `--cold-cpu-millis` (default 22 cores) and
  `--cold-memory-bytes` (default 4 GiB), or the `--cold-*-on <os>` entry for its os (`sizes.rs:161-166`,
  `crates/js-lease-server/src/lib.rs:54-56`). This is unchanged, as is the scheduler's cold cap.
- **A cold class books flat** at its cold size at every slot. A class's first runs move it from cold to flat after
  one run, and to its curve with that same run when its series is usable.

### Memory: a number on a flat host, the sum on a judged one
- **CPU over its booking runs slower.** Memory over its booking can kill.
  - A lease has no `memory.max` (`cgroup.rs:315`), so a host short of memory reclaims, swaps and then OOM-kills a
    victim, which may be another job.
  - The agent reports that kill as an ordinary exit: "a node short of memory is not the booking's fault"
    (`crates/js-agent/src/crun/spec.rs:225-241`). So no class learns from it.
- **A host not judged by memory curve books today's flat figure**, the larger of the 95th percentile of the last 32 runs'
  peaks and the heavy mode that came back over the last 256, times 1.2 plus 128 MiB, rounded up to 256 MiB, at least 1 GiB,
  never below the class's kill floor (`sizing.md`, 7.7). The stored booking is that figure in every mode.
- **A judged host books memory by the sum of its jobs' memory curves** under `on`: every curve host whose agent reports a
  memory cap (`memory-cap-bytes`) at or below its memory, or whose last reading carried `nonjob_memory_bytes`, and swap behind its jobs, unless `--memory-curve-hosts` narrows
  them, and a Mac that reports its compressor. The curve is a class's memory runs as 128 points and a period, a job read at its
  age, a run that ended left out of the points past its end (never counted 0), the host's reading one signed correction fading over 62 s, and no margin
  ([curve-sum.md](curve-sum.md); [memory-over-time.md](memory-over-time.md) for what protects a host when it is wrong).

### Memory over time, in shadow
Built under `shadow` and `on` (`crates/js-sched-placer/src/memory_shadow.rs`). Beside the flat memory booking, which still
places a job on a host not judged, the job service computes the memory sum of every host the room holds to a memory capacity
and whose last reading is at most 15 s old, judged or not, and a queued job fits it when its curve from age 0 fits the sum at
every point. Nothing it computes reaches a placement, a refusal, a commit or an agent on a host that is not judged.
- **Per decision:** a job placed nowhere while its curve fitted a host the flat memory booking refused starts a time; its
  placement then counts `sooner`, and logs `placement curves: a job's remaining maximum would have placed it sooner` with
  `job`, `class`, `host`, `sooner_ms`. A placement whose curve does not fit the chosen host's sum counts `later` and logs
  `... would not have placed it on its host`. Every other placement on a host with a memory capacity counts `same`. Lines go
  to the target `js_sched_placer::sizes::profile`. (The words "remaining maximum" in the lines are the first charge's name;
  they say the sum now.)
- **Operator read:** `/metrics` writes `js_memory_remaining_max_placements_total{verdict}` and
  `js_memory_remaining_max_sooner_milliseconds_total`, and per host `js_host_memory_measured_bytes` and
  `js_host_memory_remaining_max_bytes` (the largest total of the sum), all only under `shadow` and `on`.
- **What the recorded data says (MEASURED, one hour of usage records, no memory series):** [memory-over-time.md](memory-over-time.md),
  section 1, "Where things stand".

## 3. The packing rule, and current use

### On a host the scheduler judges, at slot 0 (READ, `horizon.rs:57-78`, #1055)
```text
L_h(0) = max( measured, max(before, F_covered) + U_seen ) + U_unseen + V_cpu
```
- `measured` is the larger of the last two 5 s reading windows.
- `before` is the window before the newest, the one that ended at the reading before it.
- `F_covered` is the bookings of the jobs the newest reading covered.
- `U_seen` is the jobs on the ledger when that reading was taken in but not covered by it.
- `U_unseen` is the jobs placed after it, added on top in full.
- `V_cpu` is VMs.
- A reading older than 3 windows (15 s) is stale (`crates/js-types/src/sched/usage.rs:13`). The host is then
  charged by bookings alone.

### Live: a curve host's CPU as a sum over time
A curve host's CPU is the exact sum of its jobs' step functions (`js_sizing::HostSum`,
`crates/js-sizing/src/host_sum.rs`; the placer's table over it is `crates/js-sched-placer/src/curve_table.rs`).
A class's curve is 128 points and a period (section 2). A job of age `t` contributes, at `s` milliseconds from now,
the point `floor((t + s) / period)` of its class's curve (the recency-weighted mean over the kept runs that reached
the point; a run that ended before it is left out, never counted 0), and nothing once every kept run has ended. The
figure at a point is the same whatever the job's age, so a job's term does not change as it outlives shorter runs. Two
jobs of different periods each change at their own offsets, and the sum changes at all of them: it is held as a list of
steps, and a maximum over any interval, a fit and a search for a start are exact to the millisecond.
```text
term_j(s) = max(0, curve_j(s) + fade(s) x c_j)               CPU: a job's curve, its own correction fading out
term_j(s) = max(curve_j(s), r_j) to the curve's end          memory: a job's curve, at least its own fresh report r_j
total(s)  = max(0, sum_j term_j(s) + L + fade(s) x h)        the host's sum
```
- A job with no curve (its class has no kept run, it named its CPU, or it has outlived every run it is read from, or its
  start is not known) is its flat number for the first 62 s of every walk and nothing after.
- `L` is what the scheduler books beyond the jobs: the host's leases and VMs, less the jobs' flat numbers, never below 0,
  constant in `s`.
- `h` is the host term, signed, one per host: the newest reading window's mean demand, less the sum of the terms at 0 of
  the jobs that were in the reading, less `L`. A job placed and not started, or started after the window closed, is not
  in the reading and is not subtracted; one that started inside the window is subtracted by the share of the window it
  ran. With no usable reading `h` is 0. The reading is the newest window alone, not the larger of the last two, so a fall
  lowers the sum at once. A reading no job ran in is the host's own use and no job's: `h` is then at most 0
  ([curve-sum.md](curve-sum.md), section 4).
- `fade(s)` is the share of a correction still there `s` ahead (`FADE_PERMILLE` in `crates/js-sizing/src/host_sum.rs`,
  steps of 2 s): 1 now, 0.76 at 2 s, 0.48 at 6 s, 0.20 at 16 s, 0.10 at 30 and 40 s, 0 from 62 s on; a faded figure is
  rounded up for both signs. MEASURED over three hours of the farm's ended jobs on its five 88-core Linux hosts: the
  regression on itself, second by second, of what the jobs on a host used beyond what they booked.
- A job that books flat is read the same way, its flat number standing for its curve for the first 62 s.
- A placement in the same walk adds its job as a term at age 0 with no correction.

### The packing rule
A job `n` fits host `h` when both hold:
```text
1. at each point i of n's curve above 0, over the span [i p_n, (i + 1) p_n):   max total(s) + v_i  <=  cores_h
2. the existing checks, unchanged: Capacity::has_room for memory, disk and GPUs, and js-sched's predicate
```
- **Rule 1 is the owner's packing.** Two shaped jobs whose bursts would meet at the same moment do not both fit. Two
  whose bursts fall apart do, whatever the periods of their classes. A flat job fills every offset to 62 s evenly. A
  point of the new job that is 0 is not tested, whatever the host's sum is there.
- **The limit is the host's cores.** There is no slack on a curve host (`--cpu-slack` keeps its meaning for the hosts
  the scheduler's own test judges). Each point of a job's curve is held to the host's cores: a job uses at most every
  core its host has, so on a host whose cores are below a point of the job's curve (the curve is held to the largest
  host's cores, which may be many times a smaller one's), the point is `cores_h`, not more. Its own peak, held so, fits
  the host once nothing else is predicted there; without the hold, a curve above every host it can run on would fit none
  of them, ever.
- **Rule 1 replaces two CPU checks on a curve host.** These are the CPU axis of `Capacity::has_room`, the sum of
  stored flat numbers (`crates/js-jobs/src/record.rs:594`, through `Room::fits` in
  `crates/js-sched-placer/src/room.rs`), and js-sched's slot-0 CPU test. Keeping the flat sum beside it would count
  every job at its full level until it ends. A curve could then only turn jobs away, never use the cores a past burst
  frees, which is the point (question 2). On a host not named in `curve_hosts`, and in `off` and `shadow`, both checks
  stay as they are.
- **The new job is charged its whole curve.** It is the job being admitted, and its burst is what the test is for. Once
  placed, it is a running job and is read at its own age like the others.
- **A job that waits** is tested by its curve at every walk, however long it has waited; the earliest start at which it
  would fit (the first offset at which every point of it fits the sum, searched over the whole horizon of the sum) is
  what a reservation holds for it (`Curved`, `jobs_backfill.rs`).
- **With every class flat and no profile kept** (a job that named its CPU, a class not yet seen), every job's term is its
  flat number for 62 s, so rule 1 reads `total + flat_n <= cores` for the first 62 s. That is today's slot-0 test with the
  flat numbers, at the cores instead of the slack's cores. Since best fit (below), `on` offers a job the curve host with
  the lowest resulting peak first, so it can place a job on another host than `shadow`, whose pack limit fills a host to
  half first; `shadow` still places as `off` does
  (`shadow_places_as_off_does_and_on_places_each_job_where_its_fullest_point_is_lowest`).

### Current use: readings plus predicted remaining use
- **Survival.** A job is read at age `t` as what the class's runs still running at `t` used: a job whose class mostly
  ends at 40 s and sometimes runs to 80 s is charged, at 60 s, what those long runs used, since a job still
  running then is one of them; it is nothing past the last run. A job that has outlived its recorded runs (no kept run
  reached its age) is its flat number for 62 s from every walk, corrected by the reading as any job is.
- **The reading fades into the predictions, both ways.** The host term is what the newest window shows beside the jobs'
  terms now: other work, or jobs above or below their curves. The first build carried its excess to every slot and let a
  reading below the charges lower nothing. MEASURED on the farm, that kept a host that read a burst full for the whole
  128 s, and a host whose jobs were in a quiet phase full by their bookings: three of the five hosts read 25% to 44% busy
  while their bookings refused work. The excess of a host halves in about 6 s and is gone within a minute (`fade`
  above), so it is in full now and fades out over 62 s, and a reading below the jobs lowers the sum the same way, never
  below 0. What the scheduler books beyond the jobs (`L`) is a booking and stays at every offset.
- **Ages.** A job's age is the time since its agent reported it started. A job allocated but not yet started is age
  0. The table is rebuilt for each host at every walk, and each placement adds its job's term.
  - The start is the store's time when the server records `running`, so from the container's start until then the
    job is read at age 0 and its burst sits in the table late by that delay. MEASURED in `start-latency.md`
    (agent 0.1.267, 343 jobs): the server heard `running` 1.4 s at the median after the container ran. The agent's own
    start time on the wire would close it, if a later measurement shows a tail that matters.
- **Why not js-sched's minute lanes.** js-sched already charges leases over a 30-minute horizon of 1-minute slots
  (`HORIZON`, `crates/js-sched/src/load.rs:127`). The job placer feeds them nothing (`life_minutes: 1`,
  `crates/js-sched-placer/src/jobs.rs:532`). Most jobs end within 128 s, so a minute slot would hold a job's whole
  life and book its peak for it. The sum lives in `js-sched-placer` and `js-sizing`.
- **Memory current use** on a host whose memory the placer does not judge by its sum (a host not named for memory, one
  whose agent reports neither a memory cap nor the compressor, and every host under `off` and `shadow`) is js-sched's, as
  before: the larger of the summed bookings and the working set plus the uncovered jobs' bookings, at slot 0
  (`horizon.rs:80-84`). A host whose memory the placer judges is held to its memory sum instead, from before its first
  reading, when it has no host term ([curve-sum.md](curve-sum.md)).

### The newest reading corrects a curve host's sum, so no bound on unread work is needed
- **The rule.** A curve host's sum is its jobs' curves, each read at the job's own age, plus the host term: the
  newest accepted reading less what the jobs' curves say at that moment, less what the scheduler books beyond the
  jobs. The term fades to nothing over 62 s and is signed: a reading above the jobs raises the sum, one below lowers it
  (`crates/js-sched-placer/src/curve_table.rs`, `curve_room.rs`). A job started after the reading's window is not
  subtracted from it; one started inside it is subtracted by its share of the window.
- **Why.** The earlier bound (a quarter of a host's cores of jobs no reading covered, refused as `unread-cpu`) held a
  host back because a reading could not see a job placed since. The sum now counts such a job at age 0 at its curve,
  and the term does not take it away, so the bound is gone and the refusal with it.

### The pack limit and the CPU slack
- **Slack:** a curve host's limit is its cores, with no slack. `--cpu-slack` (`s_cpu_permille`) still sets the cap of a
  host the scheduler's own CPU test judges, and the figure the shadow compares a curve host's table with.
- **Pack limit** (default 0.5, `DEFAULT_PACK_LIMIT_PERMILLE`, `load.rs:157`):
  - It orders hosts and never refuses one (`load.rs:338-372`).
  - It reads a host's "booked share", the larger of CPU and memory with the new job added. Its CPU share becomes
    `(the largest total of the host's sum over the new job's span, with the job added) / cores_h`: the fullest point of
    the host's predicted sum as its reading corrects it near now. What the scheduler books beyond the jobs (`L`) is in
    the sum.
  - **Best fit.** Of the curve hosts a job fits, the walk offers it first the one where that fullest point is the
    lowest, the host where its predicted peaks overlap least with the running jobs' (the first in the walk's order
    on a tie); the other curve hosts it fits are offered only when the scheduler refuses that one for something
    else (its memory, say). So a curve host is no longer packed to half before the next one takes a job: each job
    goes where the summed curve stays lowest, which spreads the bursts.
  - So "fill a host to half its booking" means half at its fullest booked moment, and "least full" past it means
    least full at that moment.
  - With every class flat it is today's share, since every offset is the same.
  - The memory share is unchanged.

## 4. Gates, and the fallback when a profile is wrong

### Per class: four checks, computed by the job service at each pass
The four checks are measurements of how well a class's curve fits, not gates: a class books its curve whatever they
say (section 2), and they are kept for tuning, to show where curves miss. They were gates until a class's first runs were found to
book flat for 24 runs (8 kept, then 16 scored), so that about 621 of about 16,900 classes had a curve; the owner asked
for a curve from the first run, with more runs adding fidelity. Each class's are logged with its check line
(`cpu_shaped` and `cpu_fit_permille` for checks 1 and 2, `cpu_overruns` for 3, `cpu_usable_series` for 4), and
`/metrics` counts the classes passing each
(`js_curve_class_checks{check}`).
- Checks 1 and 2 are the profile's own `shaped` rule, over the window of 16 scores it keeps (`profile.rs:322-337`).
- That window holds only each scored run's curve and flat errors (`profile.rs:190`), so checks 3 and 4 need new
  per-class state in `js-sizing`:
  - a ring of the last 16 scored runs' peak-overrun flags;
  - a ring of the last 16 runs' CPU series status, scored or not.
  Both are kept and loaded with the profile at a start, or rebuilt with it from the job records.
- `js-cpu-replay shadow` computes the same four from the log, so an operator reads in its table what the service
  decides.

| # | Check | Threshold | Printed by `shadow` today |
|---|---|---|---|
| 1 | Enough runs | 16 scored runs (`CHECK_RUNS`) | yes, `CPU scored` |
| 2 | Shape pays | curve error at most 80% of flat (`FIT_PERMILLE`) | yes, `CPU curve/flat %` and `CPU shaped` |
| 3 | Peak calibrated | at most 3 of the 16 runs peaked more than 25% above their predicted peak | no: computable from `cpu_peak_millicores` and `cpu_predicted_peak_millicores` in each line |
| 4 | Series usable | at least 12 of the class's last 16 check lines have a CPU status `learned` or `not-learned` | no: computable from the `cpu` status in each line |

- **Check 3 matters more once the curve is a booking.** Under-booking a burst slot is what lets two bursts meet.
  - The predicted peak is the largest per-slot 90th percentile over the slots the run reached
    (`profile.rs:434-436`). It is not the 90th percentile of the runs' peaks, so its overrun rate is not 10% by
    construction, and it is not yet measured.
  - A class whose burst lands in a different slot each run has a low 90th percentile in every slot, and most of
    its runs overrun it. Check 3 measures exactly that class; it books its curve all the same.
  - 3 in 16 with a 25% margin is ASSUMED, to be set from the decide-in-shadow days.
- **Check 4, ASSUMED.** In the measured window, 44% of the lines' series disagreed with the exact CPU time
  (MEASURED, komira-ai/jobscheduler#1077), before the check counted a run's last point for the time it covers and
  allowed for the points' rounding (`js_sizing::series_agrees`). A class that learns from only a minority
  of its runs learns from a biased minority, for example only its long runs.
- **`shadow` gains three columns:** `CPU peak over %`, `CPU series usable %`, and `CPU checks hold`, which is `yes`
  when all four hold at the class's last line (it was `CPU curve` while the checks gated the curve).

### The kind's curve, when a class and its target have none (`--placement-kind-curves`)
A class books its own curve from its first kept run, and a new class has none yet; a class whose runs carry no usable
series never has one. Such a class reads its target class's curve first (below). Flat sizing already falls back from a
class to its kind, the class its `size-fallback` label names (`sizing.md`, section 7.8). The curves now do too.
- **Taught.** While `--placement-kind-curves` (key `server.placement_kind_curves`) is `shadow` or `on`, and profiles are
  kept (`--placement-curves shadow` or `on`), each run is checked and taught to its kind's two profiles as well as its
  class's. A run that is no success also counts in the kind's check 4, and a kill counts in the kind's memory check 3.
  The kind's curve and its checks measure the kind itself, with every target of the kind mixed in, so a kind with no
  common shape fails check 2 and books a curve near its targets' bursts wherever they come. Only the class's check is counted on `/metrics` (`js_curve_checks_total`) and logged.
  A kind's profile is a class profile keyed as a class of the kind's name. It is bounded, evicted, kept in the store
  and counted in `js_curve_classes` like any other class.
- **Read.** A job whose class has a curve books its class's curve in every kind mode. If its class has none and its
  target class has one (the class its `size-class` label names, its sibling actions', `memory-host-charge.md`, section
  3.4), it books its target class's curve, also in every kind mode, and has no kind curve. If neither has one and its
  kind has one, the job has a kind curve (`crates/js-sched-placer/src/sizes_kind.rs`):
  - Under `shadow` it books flat, as before. Its placement's prediction records the kind curve
    (`CpuPrediction.kind_curve`, tag 12 of the prediction's bytes; `kind_curve_millis` on the wire). A placement with a
    kind curve logs one line, "placement curves: a job whose class has no passing curve has its kind's curve" (its
    words predate curves from a class's first run, and are kept so a search finds both releases' lines).
  - Under `on` (the default) the kind curve is the job's curve. It books, is judged on the curve hosts, and charges the host's table
    while the job runs, as a class's curve does. The prediction's basis is that curve, and `kind_curve` says it came from
    the kind.
  - Under `off`, no kind is taught and no kind curve is read.
- **Read at the larger of the 90th percentile and the class's own reading.** A curve of a class other than the job's own
  (its target class's, its target kind class's or its kind's, read because the job's own class has kept no run) stands in
  for the job's (`ClassCurve::stand_in_at`). Each point is the larger of two figures (`js_sizing` `stand_in_figure`). One is
  the unweighted nearest-rank 90th percentile (the `ceil(0.9 x n)`-th smallest, `js_sizing::STAND_IN_PERMILLE`). For a
  CPU point it is taken over what the kept runs still running there used. For a memory point it is the largest, over the
  lengths the kept runs reach past it, of that percentile over the runs at least that long. The other is the point
  `ClassCurve::at` gives there, the class's own reading: the recency-weighted mean of the kept runs still running for CPU,
  the largest weighted mean over the run-length cohorts for memory. The weighted mean is the larger where the heavy runs
  are few (under a tenth) and recent, which weigh the most; the stand-in then books what the class books for a job of its own,
  never below it. Which runs are kept, the survivor rule (a run counts only at the points it reached), the 128 points of
  one period and the time-aligned sum of the packing rule are as for a class's own curve. Of ten runs of a target, eight at
  one core and two that rise to 40 cores at 200 s, a new action of the target is predicted 40 cores from 200 s, where the
  mean is 8.8 (`crates/js-sched-placer/src/curve_stand_in_tests.rs`; the memory case is
  `crates/js-sched-placer/src/memory_stand_in_tests.rs`). The flat CPU such a job is charged when it has no curve is the
  larger of the median and the 90th percentile of the stand-in class's runs' means as sampled (`sizing.md`, section 7.8); a
  job's own class is read at the mean and the median as before.
- **Measured, and `on` by the owner's ruling.** The owner ruled that every job is booked by a curve from its first
  run, so `on` is the default: a job of a new class whose target has no curve books its kind's curve from the kind's
  first kept run, as a class books its own. `js-cpu-replay predicted` prints a "Kind curves" section. It gives the share of placements
  a kind curve booked or would have booked, and how often those runs overran it (a peak more than 25% above the curve's
  peak, the margin of check 3). It sets these against class curves. Before the ruling, the switch to `on` was to wait
  until kind curves overran no more often than class curves; the report now measures that beside `on`.
- **Why the target comes first.** A build farm sends each action's history key as its target, kind and output path, so
  each action is a class of its own and a new action has no run. Read by the kind, a compile of a small test binary
  100 s old is charged the mean of the kind's runs at least 100 s long, which past the short compiles are the largest
  targets' compiles alone, tens of cores, where its siblings used a few. Hosts running a few such compiles were
  predicted far fuller than their readings, now and 60 s ahead, by both readings of a curve (`ended0` too: every run at
  least that old outlives the next minute), and refused every queued action. Read by the target, the action is charged
  what its siblings used at its age (`curve_target_tests.rs`). `js_host_cpu_terms_millicores` shows, per host, which
  history the terms filling its sum are read from.
- Under `on` a job's memory is read from its kind's memory curve too, after its class's and its target class's, when none
  of those has a point at its age (`crates/js-sched-placer/src/sizes_profile_ahead.rs`); under `shadow` and `off` it is not.
  The kind of a build farm's action mixes every target of it, so its memory curve at an age is what its runs still running
  then held: a kind whose short runs end in a minute and whose long compiles grow for minutes reads, past the first minute,
  as the long compiles alone. The memory shadow reads the same term.

### Farm-wide, before `on`
1. **A day of check lines.** At least 24 h of normal builds, from every server task, sorted by time
   (`cpu-over-time.md` section 10).
   - A server start that loads the profiles the last server kept checks from its first pass. One that finds
     none logs no check until it has taught its ended jobs: minutes on the farm's store. The line
     komira-ai/jobscheduler#1083 added marks when the checks begin.
   - The one window measured so far is 4 h 10 min. A class needs 16 scored runs, and most classes run less often
     than that.
2. **Decide in shadow, two working days.** In `shadow`, the service also runs the packing rule on the curves, beside
   the flat placement it makes. For each job whose curve rule would choose a different host, or no host, it logs
   one line:
   `a job's curve booking would place it differently`, with `job`, `class`, `flat_host`, `curve_host` (absent when no
   host fits) and `offset_ms` (where the sum first fails the job, from now).
   - This says how many jobs the curves move or delay, and which classes, before any job is placed by a curve.
   - Built (`crates/js-sched-placer/src/curve_shadow.rs`, READ). The tables are the ones `on` would build, on the
     hosts `server.curve_hosts` names, and they follow the flat placements. The flat host is kept, and no line is
     logged, when the job's curve fits it at every point. Otherwise `curve_host` is the least full host, at its fullest
     point, of the round's other open hosts that the curve fits, that have room but for CPU and that the
     scheduler refused for nothing but its `cpu` test; when the flat placement placed the job, a host the settings do
     not name, which the round offered and the scheduler did not refuse, may be it too. `offset_ms` is the offset of the sum that failed the job on the flat host, in milliseconds, and it is absent when `flat_host` is. A job the flat placement leaves waiting is logged once while it
     waits, until it is placed or leaves the queue.
   - The line is a bound, not a replay (INFERRED). It does not model the scheduler's ranking among hosts both rules
     admit, refusals that carry no kind, or how long a job waits. A line with no `curve_host` is a delay under `on`
     until a host has room for the job's curve, not a job that never starts.
3. **The replay.** The replay's curve arm books the 2 s slot curve of `js_sizing::Curve` (`crates/js-cpu-replay/src/sim/curve.rs`),
   with the clamp of the rule before the exact sum, and carries the host's residual, not faded, to every slot: it does not yet
   run the exact sum of [curve-sum.md](curve-sum.md), so a pass here measures the superseded rule until the arm is rebuilt on
   `HostSum`. On recorded days held out from the learning days, the curve mode against the flat step must
   show three things:
   - total time (wait plus run) no worse, by more than the spread between two recorded days;
   - throughput within 2%;
   - fewer core-seconds asked of hosts past their cores, which is what overlapping bursts is for.
   This replaces `cpu-over-time.md` decision 2's 10% pass mark, which compared against peak booking (question 9).
   The trace carries each job's series for this (`crates/js-cpu-replay/src/trace.rs`, header `trace 2`), and
   `js-cpu-replay run <trace> --learn-days 2` prints the three, with a fourth: at least one held-out job booked by
   curve, so a trace without series cannot pass on the curve mode's other ranking of hosts alone
   (`crates/js-cpu-replay/src/gate.rs`).

### When a CPU curve is wrong
- **Nothing running is throttled, killed or moved** (the owner's ruling, `cpu-over-time.md` section 7). A host whose
  jobs' bursts do meet runs above its cores until they pass.
- **Within one reading** (5 s), what the host uses beyond its jobs' curves enters the host term, in full now and
  faded over 62 s. The next job is tested against what the host does.
- **At its next run** the class learns what the run used (its CPU as it would have run on a host with room,
  section 2, "What a run demanded"), and its curve follows; its overruns are counted (check 3) and exported, and change nothing. Nothing widens a curve or turns it flat.
  - A run with no usable series adds no score and no kept run, so it moves neither the checks 1 to 3 nor the curve.
- **No wait bound.** A job of a curve class whose curve fits no host waits, however long, and is tested by its curve
  at every pass. It is never tested with its flat number instead: the flat number is the class's sustained level,
  below its bursts, so a job tested by it after a wait is placed exactly where its bursts do not fit. (A bound of
  30 s, after which the job was tested flat, was built first and removed: on a busy farm the jobs that waited were
  the ones placed flat, and curve placement became flat placement.)
  - **It cannot starve.** The walk takes the queue in its order: the higher priority first, then the earlier submit
    less the job's class credit (`js_jobs::queue_order`, [queue-place.md](queue-place.md)). The first job placed nowhere holds the host
    where its curve fits first, at that start (`js_sched::walk_in_order`, [queue-backfill.md](queue-backfill.md)), and its
    curves are in that host's sums from that start for the rest of the walk, so a job submitted later, of any size, takes
    none of the room it waits for there: a job behind it uses that host only if it fits the sums with the held job in them. Each point of its curve is held to each host's cores (section 3), so the host it holds fits it
    once the host's other bookings and readings leave room. A job of higher priority queued after it is placed in front of
    it, as for any job; and nothing is marked or drained for it beyond the walk, so work that does not walk behind it (a
    lease) can keep a host from ever having room.
  - **What it costs.** While it waits, the host it holds takes no job behind it that would leave it no room at its start,
    so it drains toward room for it, and the other hosts keep taking the jobs behind it.

### When a memory figure is wrong
On a host judged by memory curve a wrong figure is corrected by the reading, which the sum carries for 62 s, and carried by
swap ([memory-over-time.md](memory-over-time.md), section 3). On every other host the live mode books today's memory figure,
so its fallback is today's:
- **A run above its booking** reports its whole peak; there is no `memory.max` to hold it. Its class's next booking
  is that peak x 1.2 + 128 MiB, rounded up to 256 MiB, at once (#1035, `summary.rs:493-509`).
- **A run that reached its booking** is a held sample, sized with the same margin. Its class books a step above the
  booking next time, and keeps stepping while its runs reach it (komira-ai/jobscheduler#1024). The placer judges
  whether a run reached its booking (`limit_hits` from `reached`, `sizes.rs:649-653`).
- **A run killed for its own limit** raises its class's floor to twice the larger of the booking it died at and the most it held
  (`sizes.rs`, `run_of`), and the job service runs the job again with that much (`js_jobs::memory_retry`).
- **For a later memory step (question 4):** booking memory below today's figure would need, per class, no run over
  64 runs whose peak exceeded the profile's booking. It would also need a farm signal for host OOM kills. Neither
  `/metrics` nor any class sees those today (`spec.rs:225-241`).

## 5. Rollout

### The switch
- **Farm-wide:** `server.placement_curves` (flag `--placement-curves`) gains `on`.
  - `off` and `shadow` keep booking every class flat, and the existing test keeps asserting it.
  - `on` needs `--agent-pool-config`, as `shadow` does, and learns and checks exactly as `shadow`, which alone logs the decide-in-shadow line.
  - The refusal text becomes `placement_curves must be off, shadow or on`. This is the value
    `cpu-over-time.md` section 12 reserved.
- **Canary:** `server.curve_hosts` (flag `--curve-hosts`, host ids separated by commas), a list of host ids.
  - Given: curves are booked only for jobs placed on the hosts it names. On every other host, every job is
    booked flat.
  - A job whose curve fits a named host is offered first the named host its curve fits with the
    lowest resulting peak, and the other hosts (the other named hosts it fits and the hosts not
    named) only when that one does not take it (the scheduler refuses it there for its memory, say). Without that the canary keeps few of the jobs it is named for: on
    another host such a job books its flat number, which is emptier to the pack limit than its
    curve's burst, so those hosts took it first. MEASURED on the farm's first canary hour, with
    one host named: classes passing the four checks were 2.1% of that host's placements
    against 6.7% to 9.6% of each other Linux host's.
  - Absent: curves are booked on every host. An empty list is refused at start, as are an empty name, a name twice
    and a name that is not a host id, each refusal naming the key or the flag and quoting the name. The flag and
    the key are read by the same code (`crates/js-lease-server/src/config/placement_curves.rs`), so a server
    configured by flags alone, as the live one is, can run the canary.
  - Per pool was considered. One engine places every pool, and pools must already share one memory percent
    (`crates/js-lease-server/src/config/agent_setup.rs:79-98`). A host list needs no setting per pool.
  - Per class is automatic (section 4). An operator list of classes was not chosen: there were 5,335 classes in 4 h,
    most named by a hash.
- **No wait bound.** `server.curve_max_wait_seconds` (flag `--curve-max-wait-seconds`) was removed. Given with any
  value it is refused at start, naming the key or the flag and saying it was removed, so an old file or command line
  fails loudly rather than starting as if it still bounded a wait.
- **Both are read once at start**, like every placement setting. A change is a restart through the server's
  update hook (`docs/lease-server-update.md`).

### Stages
1. **The flat step** lands and is measured on the farm (the separate change).
2. **The checks and the decide-in-shadow line** land under `shadow`. Collect a day of check lines, then two working
   days of decide-in-shadow lines. `shadow` prints the per-class `CPU curve` column.
3. **The replay** on recorded days with series. If it shows a loss against the flat step, stop here: the profiles
   stay in shadow and the code for `on` is not built.
4. **`on`**, with `curve_hosts` naming one host for one working day, then half the hosts, then empty (all).
5. **Memory** is a separate decision (question 4), not part of these stages.

### Metrics (on `/metrics`)
- **Curve waits** are a new reason, `cpu-curve`, of the existing `js_placement_refusals_total{host,reason}`
  (`crates/js-lease-server/src/metrics/render.rs:201`). That is an added label value, not a new metric.
- **`js_curve_classes{state}`:** a gauge with `state` one of `curve` (a CPU run kept) or `flat` (none), written
  under `shadow` and under `on` (under `shadow` no class is booked by its curve; the counts say which would be). `state` is
  a label name the metrics already use (`js_jobs{state}`); its values here are new.
- **`js_host_cpu_booked_peak_millicores{host}`:** the largest total of each host's sum, with a line for a host
  only under `on`. `js_host_cpu_booked_millicores` is the host's sum now (the corrected sum at s = 0) on such a host,
  and `js_host_cpu_booked_flat_millicores` keeps the sum of flat numbers. `js_host_cpu_booked_max_millicores` and
  `js_host_cpu_booked_max_offset_seconds` say the largest total and where it first comes; memory has the same four
  (`js_host_memory_booked_bytes`, `_flat_bytes`, `_max_bytes`, `_max_offset_seconds`) on a host whose memory it judges.
  `js_queue_oldest_age_seconds_while_free_cpu` counts a pass whose oldest job's CPU curve fits some curve host's sum.
- **`js_curve_checks_total{resource,status}` and `js_curve_overruns_total{resource}`:** the runs freed while serving
  by the status of their check, and those past their predicted peak (`placement-by-load.md`, Telemetry).
- **Memory shadow, under `shadow` and `on` only** (section 2, "Memory over time, in shadow"):
  `js_memory_remaining_max_placements_total{verdict}` (`same`, `sooner`, `later`),
  `js_memory_remaining_max_sooner_milliseconds_total`, and per host `js_host_memory_measured_bytes` and
  `js_host_memory_remaining_max_bytes`, of the memory sum. The metrics of the earlier per-slot projection
  were removed in memory charge step D. Nothing is booked from them.
- **`js_host_sum_prediction_*`:** what each host's sums predicted against what its readings later showed, at 0, 60, 300 and
  900 s, by `ended0` (the earlier reading, a run that ended counting 0, kept for this measurement alone) and `survivor`
  (what placement reads) ([curve-sum.md](curve-sum.md), section 7).
- **Watched alongside, already present:**
  - `js_queue_wait_seconds`;
  - `js_host_cpu_booked_millicores` against the hosts' busy cores (the gap that started this);
  - the hosts' CPU pressure series, which the curves aim to cut (`crates/js-lease-server/src/hosts.rs`).
- **The success measure** is total time (wait plus run) per build, against the flat step over matching working
  days, read from the job records.

### The `cpu-curve` refusal line
Each pass logs one debug line per host that refused queued jobs (`a host refused queued jobs in this pass`) and one info line with
the counts per reason and per host (`queued jobs were refused in this pass`); each refusal is a debug line (`a host refused a queued job`). For `cpu-curve` the figures read, in this order
(`crates/js-sched-placer/src/refusals.rs`, `figures`), all in millicores:

- `counted <n>m + new <n>m > limit <n>m`: what the host's sum is at the first point of the job's curve that does not fit
  (the largest total over the point, at the start of the step it is reached in), what the job books at that point, and
  the host's cores.
- `s=<secs>.<millis>s`: that step's offset from now, to the millisecond.
- `correction=<signed>m`: what the newest reading adds to the sum there (the host term and the jobs' own corrections,
  each faded to that offset), positive where the reading is above the jobs and negative where it is below.

The line is said at info for a host at most once a minute per kind (`cpu-curve` and `memory-curve` each have their own
minute), and at debug for every refusal.

### Predicted against used: the record of each placement and its report
The owner asked that what the algorithm said would happen be stored beside what then happened, so that its misses can be
found afterwards, and fixed where they are, rather than tuned around.

**What the server stored before this record (READ).**
- Per job attempt, at its end: the flat booking (`AllocationRecord.booked`), which history sized its memory
  (`sized_from`: class, fallback, cold or over-cap), the job's per-second CPU and memory series as its agent recorded them
  (`JobResult.cpu_series`, `memory_series`), and its peak and CPU time. The ended booking (`usage/ended/` rows, kept 90 days
  by `--history-retention-days`) copies the booking, the series, the class name and the attempt, and `GetUsage` serves
  them.
- Per host: one minute of busy CPU and the largest working set (`usage/node/`, 14 days); the per-second host lists of
  the heartbeat are kept in memory only, the newest beat's.
- Per class: the learned sizes and profiles, which a start loads (`sizing.md`, "Where the history lives"):
  what a class books, not what a placement predicted.

**What was missing.** Nothing kept what placement predicted. A job's curve, whether it was booked by it, why a class booked
flat (no profile, which of the four checks failed), the class's memory curve, and the host's projected CPU
and memory as the placer saw them were computed in each pass and dropped. The check line `a run was checked against its
class's profile` logs a level and a peak per run, not the slots, and nothing of the host. So a host that thrashed could not
be laid against what its placements expected.

**The record.** Under `shadow` and `on`, each placement the walk makes keeps a `Prediction`
(`crates/js-types/src/prediction.rs`) in its commit, on the allocation row (`AllocationRecord.prediction`, tag 17), so it
costs no row and no write of its own:
- the walk's time and the mode;
- the job's CPU: its flat number, and its curve (65 slots, 2 s each then one from 128 s on, each the largest total of the job's own curve over it) when its class passes the four
  checks, else why it is flat (`named`, `no profile`, `gated` with the checks that failed), and whether its host judged it by
  its curve;
- the job's memory: its flat booking, and its class's memory curve when it has one, else why not (`named`, `no profile`,
  `unscored`, or `held-out` while one of its last scored runs held more than it was charged);
- the host's CPU table as the placer saw it before the job was added (each slot's charges, the residual, the limit), on a
  host it keeps a table of, and the memory shadow's table of the host likewise.

Memory is in MiB rounded up and CPU in millicores; each slot is written as the difference from the one before, so a
record is a few hundred bytes. Under `off` nothing is recorded. When the allocation is freed, the ended booking copies the
record and the attempt's start, so the record is kept as long as the ended bookings, 90 days by default, and is bounded by
them: one record per attempt, of fixed slots. `GetUsage` serves it (`UsageRecord.prediction`, `started_at_ms`,
`class_name`), so `js usage --json` prints it.

**The report.** `js-cpu-replay predicted <records>` reads what `js usage --json` printed and, for each attempt, lays the
prediction against the series:
- per job, the CPU each second used past its predicted slot (core-seconds short) and under it (spare), and the most memory
  above its predicted slot;
- per placement, each 2 s slot of the host's projection with the job added against the CPU and memory the host's jobs in
  the input recorded at that moment. That sum counts only jobs whose series are in the input, so it is a lower bound of
  the host's use and leaves out what is no job's, which the projection's residual holds;
- per host and per class, the totals, and the largest misses of each kind.

It reads only the records it is given and changes nothing.

### Rollback
- **Set `server.placement_curves` to `shadow`** and restart. Every class books flat at the next pass. The profiles
  go on learning.
- **Nothing stored needs undoing.** A job's stored booking is its flat number in every mode. The new log line and metric
  values are additive. One stored format was added: a class's run series, in a row of kind `r` ([curve-sum.md](curve-sum.md),
  section 6). The build before reads the rows it wrote as before and deletes an `r` row as one of no kind it writes, so a
  rollback loses the series and keeps every profile; a later build converts the profiles' records into series again.
- **A host packed by curves may hold more flat bookings than its cores x 1.1.** After a rollback, the flat checks
  refuse it new jobs until enough of its jobs end. The longest is the longest run on it. No job is moved or stopped.
- **During a rolling update,** two server tasks may overlap, one at `on` and one at `shadow`. Each places by its own
  setting. The one at `shadow` sees curve-packed hosts as full, as after a rollback.

## 6. What the build pull requests test
These are the minimum tests, for the implementing pull requests. They are listed so the design can be checked
against them, not built in this one.
- **Flat equals the flat step.** With every class flat, `on` places the same as `shadow` and `off`, job for job. It
  extends `the_sizes_booked_are_the_same_with_the_profiles_off_and_in_shadow`; it does not replace it.
- **Bursts apart.** Two jobs of a class bursting at 20 s do not fit together on a host where one of them and a job
  bursting at 60 s do.
- **The curve at the job's own age.** Two running jobs of a class at different ages are summed at their own ages
  (`running_jobs_of_different_ages_are_summed_each_at_its_own_age`); a term ends where the class's runs end (for memory,
  where the last of its class's, target class's and kind's runs end: [curve-sum.md](curve-sum.md), section 3)
  (`a_term_ends_where_the_runs_end_and_an_outlived_jobs_reading_is_carried_by_the_host_term`); a burst in the fifteenth minute
  of a twenty-minute class refuses a new job at the fifteenth minute only
  (`a_burst_in_the_fifteenth_minute_of_a_twenty_minute_class_refuses_at_the_fifteenth_minute_only`); two jobs whose one-second
  bursts do not meet fit a host the 2 s slots refused
  (`two_jobs_whose_one_second_bursts_do_not_meet_fit_a_host_that_two_second_slots_refused`).
- **No floor, no clamp to a quarter.** A class curve has no floor and rounds to the nearest millicore
  (`a_class_curve_has_no_floor_and_rounds_to_the_nearest_millicore`); a new job above the host's cores is held to them
  (`a_new_job_above_the_hosts_cores_is_held_to_them`).
- **From the first run.** A class with one clean run books a curve, not flat; adding runs changes the points, and nothing
  falls back to flat for want of runs; a class failing a check keeps its curve.
- **The reading.** A reading above the jobs raises the sum and one below lowers it, each fading out by 62 s
  (`a_reading_above_the_jobs_raises_the_sum_and_fades_out_by_62_seconds`,
  `a_reading_below_the_jobs_lowers_the_sum_and_fades_out_by_62_seconds`); the reading is the newest window alone
  (`a_fall_in_the_newest_window_lowers_the_sum_at_once_though_the_larger_of_two_is_higher`); a job placed and not started, or
  started after the window closed, is never subtracted from it, and one started inside it is by its share
  (`a_job_started_after_the_reading_is_not_subtracted_and_one_inside_it_is_by_its_share`); a wave of compiles on every core
  is placed with no host over its cores by more than a core and a quarter
  (`a_wave_of_compiles_on_every_core_is_placed_with_no_host_over_its_cores_by_more_than_a_core_and_a_quarter`).
- **Two servers.** Two servers placing on one curve host at once never book it past its CPU room: the placing
  transaction refuses a placement decided without an allocation the host now holds (`multi-instance.md`, section 0.1).
- **Past the flat sum.** On a curve host, a job whose curve fits every point is placed even when the host's flat
  numbers with it pass the cap. On a host not in `curve_hosts`, it is refused. A point where the new job's figure is 0 does
  not refuse, whatever the sum is there (`a_point_where_the_new_term_is_zero_does_not_refuse_though_the_host_is_over_there`).
- **The limit is the cores.** `the_limit_of_the_sum_is_the_hosts_cores_not_its_cores_times_the_slack`.
- **Each check.** Each of the four checks is measured at its exact boundary (15 and 16 scored runs, 80% and 80.1%,
  3 and 4 overruns, 11 and 12 usable lines) and turns no class flat.
- **No wait bound.** A job whose curve fits no host is not placed at any wait on the injected farm clock (29.999 s,
  30 s, an hour), and is placed by its curve as soon as room frees; jobs submitted after it that name their CPU wait behind it on the
  host it holds, since the walk cannot tell when they end ([queue-backfill.md](queue-backfill.md)).
- **A curve above a host's cores.** On a host whose cores are below the job's burst, the burst books the host's
  cores: the job fits the empty host, and is refused once the host's other bookings and the held burst pass the cap.
- **The pack share.** With curves, it equals the fullest point of the sum with the job. With every class flat, it equals today's.
- **The start of a waiting job** is the first moment the fit test accepts it, to the millisecond and beyond 128 s
  (`a_waiting_jobs_start_is_the_first_moment_the_fit_test_accepts_it_to_the_millisecond`,
  `a_reservation_is_told_beyond_128_seconds_to_the_millisecond`).
- **Canary.** With `curve_hosts` naming host `a`, only jobs on `a` are booked by curve. Through the flags, a server
  started with `--placement-curves on --curve-hosts a` books a job on `a` by its curve and places a job that fits
  flat on another host flat there; without `--curve-hosts` it books by curve on every host.
- **Settings.** `on` is accepted and `On` is refused. `on` without `--agent-pool-config` is refused. `--curve-hosts`
  gives what the key gives and refuses what it refuses, and is refused without `--agent-pool-config` and beside
  `--config`. `curve_max_wait_seconds` and `--curve-max-wait-seconds` are refused with any value, as removed.
- **The shadow table.** It prints the new columns from the current release's lines, and reads a log of the release
  before without error.

## 7. Conflicts found while writing this
- **Pack-limit default.** The #1076 commit message says the pack limit defaults to 0.8. The code, the flag table and
  `placement-by-load.md` say 0.5 (`load.rs:157`, `crates/js-lease-server/src/lib.rs:52`). This document uses 0.5.
- **Stale agent doc.** `crates/js-agent/src/lifecycle/machine/mod.rs:500-502` still says a job's memory is "held to
  its booking by its lease's `memory.max`". That contradicts `cgroup.rs:315`. It needs a one-line doc fix, not part
  of this pull request.
- **Memory step-up.** komira-ai/jobscheduler#1024 describes js-agent as writing `memory.max` = booking. Since
  komira-ai/jobscheduler#1027 it writes none. Its step-up still applies, because the placer judges a run against its
  booking.
- **`cpu-over-time.md` on memory.** Its section 4 learns memory per class, while its section 14 lists memory
  curves as not chosen. This design keeps memory learned in shadow and booked by today's rule.
- **`cpu-over-time.md` decision 3 is reversed.** It kept today's booking as a flat ceiling, so the curve could only
  hold a job back. Here the curve is the booking for a shaped class, as the owner has directed. On a curve host, rule 1
  replaces the flat CPU checks.
- **`MAX_PROFILES`.** It is 2048, against 5,335 classes seen in 4 h. Only 330 of them had 16 lines, and eviction
  takes the earliest last run, so the classes that can pass check 1 are the ones kept (INFERRED). Question 10.
  The canary measured otherwise, and the cap became 16,384, then a bound of 256 MiB of bytes, then a budget of a quarter
  of the server's memory limit (question 10).

## 8. Open questions for the owner
1. **A margin per job on the flat number?**
   **Recommend: none.** The 1.1x slack was the margin, at the host. A margin per job books every host emptier by that
   share for the same effect, and the flat step books the median bare.
   **Since decided: no slack on a curve host either.** The limit there is the host's cores, and the reading corrects what the
   curves miss ([curve-sum.md](curve-sum.md), section 5).
2. **On a curve host, does rule 1 replace the check of summed flat CPU numbers?**
   **Recommend: yes.** Rule 1 keeps every point of the curve within the host's cores (first written as cores x 1.1), which is
   "never far over 100% booked" at every moment. The flat sum counts every job at its full level until it ends. Kept beside
   rule 1, it would stop the curve from using the cores a past burst frees.
   The cost: after a rollback, a curve-packed host takes no new job until enough of its jobs end. The canary
   (question 6) and the replay gate (question 9) come before it reaches every host.
3. **What a curve slot books: the 90th percentile at that age, held to a quarter of the host?**
   **Recommend: yes.** The mean per slot under-books half the runs of the class in its burst. The maximum books
   every rare spike. The quarter is the bound every CPU booking has.
   **Since decided: the mean, once every class books a curve.** Ungated, the 90th percentile booked three
   times what the jobs used and halved the replayed farm's jobs an hour (section 2, "Every class from its first run").
   **Since decided: held to the host's cores, not a quarter.** Held to a quarter, compiles that use every core fit
   four to a host and asked for four times its cores (section 2, "Why held to the host's cores, not a quarter of it").
4. **Does memory book from the profile, now or later?**
   **Recommend: not now.** Revisit only if all three hold:
   - `js_placement_refusals_total` shows `booked-memory` or `predicted-memory` refusing more often than `cpu` over a
     working week;
   - there is a host-OOM signal;
   - the memory gate of section 4 passes.
   A memory under-prediction kills jobs that are not its own and teaches no class. The memory shadow (section 2)
   gives the first condition's evidence in its own terms, how much sooner the curves would place and how often a
   host's projection is too low; the host-OOM signal is still missing.
   The owner has since asked for memory placement by profile. [memory-over-time.md](memory-over-time.md) designs
   it on this shadow, gated on its counts and a signal for host kills, as this answer asked.
5. **Are the four checks and their thresholds right?** They are 16 runs, 80%, 3 of 16 more than 25% over, and 12 of
   16 usable.
   **Recommend: yes, as starting values to set from the decide-in-shadow days.** Checks 1 and 2 are the profile's
   own rule already.
   **Since decided: they gate nothing.** The owner asked why a class needs 24 runs before it books a curve, and for a
   curve from the first run with more runs adding fidelity. They are measured and exported for tuning (section 2,
   "Every class from its first run").
6. **Canary by named hosts, by pool, or by class?**
   **Recommend: named hosts.** One engine places every pool, and classes are too many and too short-lived to list.
7. **The wait bound: 30 s, then flat?**
   **Decided: no.** This recommended yes, and the bound was built; the owner then asked why a job would revert to
   flat booking. A job tested flat after its wait is placed where its burst does not fit, and on a busy farm every
   job that waits is one, so the bound made curve placement flat placement. A job now waits for its curve, in queue
   order (section 4, "No wait bound").
8. **The pack limit's CPU share: the fullest booked slot, or the sum of flat numbers?**
   **Recommend: the fullest booked slot.** With curves, a host's booking is its curve, and "half its booking" should
   mean half at its fullest moment. With every class flat the two are equal.
9. **Gate `on` on no loss against the flat step, not on 10% against today?**
   **Recommend: yes.** The flat step will already take most of the gain against peak booking. The curve's own
   effect is fewer collisions. It should be measured against the flat step and must not cost total time.
10. **Raise `MAX_PROFILES`?**
    **Recommend: not now.** Eviction removes the classes that run least, which cannot pass check 1 anyway. If the
    longer window shows evicted classes with 16 runs, raise it then, after measuring the server's memory per
    profile.
    **Since raised to 16,384** (MEASURED, the farm's first canary): the farm ran 2,047 classes in its busiest
    hour and 5,233 in eight, so at 2048 a class that ran less often than hourly lost its profile before its next
    run, and compile classes of 64 runs were evicted while serving. The server
    held 110 MiB in all with 2048 classes. A class's two profiles hold at most 64 kept runs each, about 330 bytes
    a run, so 16,384 classes are 690 MB at the most (INFERRED; most classes keep one to three runs).
    **Since bounded by bytes, not by a count.** A count bounds no memory: a class holds about 1 KB with one run and
    about 42 KB with 64 runs of 128 s or more (COMPUTED from the structs, `class_bytes` in
    `crates/js-sched-placer/src/sizes_profile_bound.rs`; before the windows stopped doubling their buffer on the run past
    their size, about 53 KB), so 16,384 classes were anything from about 20 MiB to about 830 MiB. The profiles now hold
    at most a fixed 256 MiB (since a budget of the memory limit, below), each class's bytes counted as it learns; past it the classes whose last run ended
    earliest go, found through an index by last run (`O(log n)`, not a scan of every class). The 27,579 classes of the
    farm's last three days need about 140 MiB, and all 70,219 of its seven-day job store about 273 MiB, a third of them
    classes no job names any more (COMPUTED, with the allocator's rounding); 256 MiB still holds about 6,000 classes at
    the most a class holds, four times the 1,467 classes that ran 24 times or more in a day (MEASURED from the job
    store). The flat summaries are bounded the same way (`js_sizing::MAX_BYTES`, a quarter of it per client, about
    60,000 keys), trimmed by last run rather than by the day last seen and the key's order.
    **Since a budget of the server's memory limit, not a fixed 256 MiB.** The fixed bound dropped the curves of classes
    still in use: with the series of each run kept, the classes that ran in one day hold about 800 MiB, so a class that
    ran every few hours lost its curve and was booked from a fallback far below what it used. The classes that
    learned a run in the last day of a 29-hour export of the job store, each with the runs the export holds behind it,
    were 60,692 classes and 799 MiB (a median class 5.5 KB, the 90th percentile 37 KB, 11,074 classes of 64 runs);
    those of the last three days 110,716 classes and 954 MiB, and those of the 3.6 days two exports cover together
    141,861 classes and 1,028 MiB (COMPUTED offline from the exported job rows by the byte count of `class_bytes`, which
    the computation matches exactly on the two class sizes the tests measure; the runs a class kept from before the
    exports are not in them, so these are lower bounds). The job store keeps seven days of ended jobs, so nothing
    measures seven or thirty days. Now the budget is a quarter of the memory limit of the server's process, read once
    at its start: the lower of the lowest `memory.max` of its cgroup and the cgroups above it and the host's `MemTotal`
    (`crates/js-lease-server/src/memory_limit.rs`), logged with where it was read. A quarter, because the profiles are the one part of the
    server that grows with the farm's classes, and the rest is bounded by its own constants and the farm's queue, not by
    the limit: the flat summaries at most 64 MiB as counted for one client (`js_sizing::MAX_BYTES_PER_INSTANCE`), the
    job tables of a pass and its walkers some tens of MiB at the queue's peak of about 4,600 jobs in the export, the
    curve cache at most about 40 MiB, and the process itself; about half a GiB in all, with a teaching's interim
    summaries (ESTIMATED from the code's bounds, not measured: `process_resident_memory_bytes` on `/metrics` measures
    the whole). `class_bytes` counts no allocator rounding or spare tree slots, which add about a tenth to a quarter
    (ESTIMATED). So on a limit of 4 GiB the budget is 1,024 MiB, the last day's 799 MiB is under the release's nine
    tenths of it, and the profiles at their whole budget with that overhead and the rest of the server take under
    2 GiB, half the limit; under about 3.1 GiB a quarter no longer holds the last day's classes, and
    `js_profile_classes_dropped_total{reason="budget"}` shows it. A start that finds no learned sizes teaches them into
    the teaching's copy while the live profiles it replaces are empty (the passes hold their runs until it is taught),
    so the profiles are held once. At each pass, once the profiles hold more than nine tenths of the budget, the classes
    whose last run ended before the history retention (`--history-retention-days`) are released, the earliest first,
    until they hold four fifths of it; a class whose last run ended within the retention goes only at the budget itself,
    the earliest first. **A class in use is never let go.** A class is in use while a job queued, placed or running
    names it: the job's own class, its target class, its target kind class and its kind, the classes its curves are read
    from. The pass names the classes of every queued job before it teaches the jobs freed, the walk names those it
    walks, the engine names a live job once it reads its record, and a job that has ended or left the queue names
    nothing. The release and the eviction take the classes no job names, the earliest last run first; a class in use is
    kept out of the index they go by while it is in use. When the classes in use alone hold more than the budget, they
    are all kept, `js_profile_held_bytes` shows more than `js_profile_budget_bytes`, `js_profile_over_budget` is 1,
    `js_profile_over_budget_total` counts the crossing, `js_profile_classes_dropped_total` stays where it is, and one
    warning is logged for each crossing (`the class profiles hold more than their budget, every class left is one a job
    names, so none is let go`). A server with no limit to read (no procfs) bounds nothing. `/metrics` shows the bytes
    held, the budget, the classes dropped by reason and whether the profiles are over the budget
    (`js_profile_held_bytes`, `js_profile_budget_bytes`, `js_profile_classes_dropped_total`, `js_profile_over_budget`,
    `js_profile_over_budget_total`). The placement replay bounds its placer by the same budget, derived from the
    recorded server's memory limit (30.4 GiB, so 7.6 GiB; `placement-replay.md`), and its gate fails a part in which any
    class was let go.

## 9. Considered and not chosen
- **Keep today's peak booking and use the curve only to hold jobs back** (this document's first version, and
  `cpu-over-time.md` decision 3). Hosts stay full by booking while their cores sit idle.
- **Book every class at its sustained level and stop there** (the flat step alone). It is the immediate fix, and
  the gate compares against it. It lets the bursts of shaped classes meet.
- **Feed the job profiles into js-sched's minute lanes.** A minute holds most jobs' whole lives, so it books the
  peak, not the shape (section 3).
- **Fade the unexplained reading within 10 s** (`cpu-over-time.md` section 5, `B_h`). It books bursts onto hosts
  that are busy for reasons the curves do not see. Carrying it costs a wait until the readings fall.
- **A curve slot at the mean, or at the maximum** (question 3).
- **A per-class operator allow-list.** There are thousands of classes, named by hash, and it duplicates the
  automatic checks.
- **Memory curves by the remaining maximum** (question 4). The first shadow projected a job per slot at the 90th percentile,
  and the margin and the residual carried the risk. Booking by the sum of curves is designed and built in
  [memory-over-time.md](memory-over-time.md) and [curve-sum.md](curve-sum.md), on every curve host
  whose agent reports a memory cap (`memory-cap-bytes`) at or below its memory, or its non-job memory (`nonjob_memory_bytes`), unless `--memory-curve-hosts` narrows them.
- **A wait bound after which a job is tested with its flat number** (question 7). It placed the jobs that waited
  where their bursts did not fit.
- **Throttling or killing on a wrong estimate.** Ruled out by the owner (`cpu-over-time.md` section 7).
