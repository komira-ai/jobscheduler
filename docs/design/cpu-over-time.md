# Scheduling on CPU use over time

Status: design for review. Built so far: the replay (`crates/js-cpu-replay`), step 1 (record) and step 2 (learn in shadow, `--placement-curves shadow`); step 4 and the checks of step 3 are built as [placement-profiles-live.md](placement-profiles-live.md) revised them, behind `--placement-curves on`; the decide-in-shadow part of step 3 is built: for CPU under `--placement-curves shadow` (placement-profiles-live.md section 4), and for memory, its shadow under `shadow` and `on` (section 4, and [placement-profiles-live.md](placement-profiles-live.md) section 2). **The placement rule built is not the one this page first designed.** The class's curve is 128 points and a period, a job is read
at its own age, a host's CPU is the exact sum of its jobs' step functions with a faded correction of the newest window, and the
limit on a curve host is its cores ([curve-sum.md](curve-sum.md)). Where a section below describes 2-second slots, a 65-slot table,
the slack or a blur, it is the design as first written. Companion to
[sizing.md](sizing.md) (how a class's CPU is booked) and [placement-by-load.md](placement-by-load.md) (the
load rule and the time profiles designed for leases, never wired to jobs).

Labels: **READ**, read in the code. **REPLAY**, printed by `js-cpu-replay` from a trace in this pull request and
pinned by `tests/farm.rs` (the three-day `export.trace.gz`, and `farm.trace.gz` giving `farm.report.md`, the hours
with no CPU limit). **MEASURED**, counted from the export or the farm's metrics, with no test pinning it.
**ASSUMED**, a choice not yet tested. **UNKNOWN**, with the build step that measures it.

## 1. First page

### The problem, in five lines
1. A job's CPU booking is the median of its class's last 32 runs' mean CPU (CPU time over wall time,
   komira-ai/jobscheduler#1026), whatever its runs' five-second peaks (`sizing.md`, 7.11; the heavy-tail booking of 7.10
   books no job of the placer). A class is a job type, for example the compile of one target. MEASURED in the first
   8 minutes after the change, against the hour before: jobs per host 3 to 4 became 30 to 36; hosts about 20% busy
   became about 99%; jobs finished per minute 58 became 128; median queue wait 15 min became 4 min; median run time
   32 s became 65 s; load average on an 88-thread host 13 to 26 became 250 to 330.

   That was a queue of waiting jobs released at once. MEASURED 25 minutes after the change, with the backlog
   drained: load 78 to 113 on 88 threads, 14 to 20 jobs per host, and jobs waiting for a CPU 11 to 15% of the time
   (the kernel's pressure "some" over 60 s). The overshoot is mostly at bursts of arrivals, not a steady 3x.
   - **Until komira-ai/jobscheduler#1036 no host was read at all.** The crun agent opened its node's `cpu.stat` at the
     wrong path, so every host was charged by bookings alone (each job at least a core). With every host tied on
     trust, the fit packed the fullest hosts: two at load 113 and 306 while four idled (MEASURED). Every farm
     figure above is of booking-only placement; load-based placement runs once #1036's agent is on the six hosts.
2. A booking is one number. A class can average a few cores and burst to 20 for a few seconds. The sum of bookings
   can then sit at 1.1x of a host's cores while the real demand in some seconds is several times that.
3. Even read, a host cannot measure above its cores (READ: `NodeLoad::busy_millicores_since`, `WorkerLoad::left`):
   it reads 88 and admits until bookings reach 96.8. Only pressure shows overload, and no agent sent it. (Since
   then the agent sends the host's `/proc/pressure/cpu` `some` total and the measured term is the cores demanded,
   busy plus waiting: `NodeLoad::demand_millicores_since`, `docs/design/placement-by-load.md`, Signals.)
4. The agent reads every job's CPU counter once a second, keeps the highest five-second rate, and throws the rest
   away (READ: `crates/js-agent/src/crun/peak.rs`, `PeakWindow`). The server therefore cannot tell a steady 2 cores
   from 1 core for 60 s followed by 20 cores for 3 s.
5. The owner's design: record CPU per second, learn each class's shape over its run, and place jobs so that a busy
   phase lands on other jobs' quiet phases. It aims at 1.0x to 1.1x of the cores at every moment, not only on
   average.

### What the data says first (section 9 has the detail)
- The jobs carry far more CPU than the history booking them saw.
  - Over the three days, runs of 30 s or more carry 96.2% of the CPU (REPLAY).
  - Over the three days their mean CPU had a median of 1.0 core (p25 0.7, p75 1.2) (REPLAY). Most of those runs
    were held by a `cpu.max` of their booking.
  - In the six hours with no limit the same runs had a median of 4.2 cores (p25 2.8, p75 5.0) (REPLAY).
  - Bookings learned from held runs are about four times too low for the runs now free to burst. That alone puts
    30 to 36 jobs on a host asking for well over 88 cores, before any burst. The level error may be most of
    today's overload; the shape is the second question.
- **Size of the prize, against the owner's 20%.** At steady load, jobs waited for a CPU 11 to 15% of the time
  (MEASURED). On the six hours replayed with jobs flat over their runs, a perfect per-job curve cuts mean time in
  system (wait plus run) from 65.2 s to 60.0 s, 8.0% (REPLAY, recorded arrival speed). At saturation, the replay's
  sharing loses no CPU to overcommit, so there the rules that overcommit most finish soonest. The rest of the 20% can
  only come from what the model leaves out: cache and switching cost at 3x, and bursts the flat data hides. Step 1
  measures both (section 10).
- **The replay assumes readings every 5 s** (section 10). The same rule without readings, as deployed before #1036,
  spends 10.3% of host-time over the cores against 8.4% (REPLAY). The replay's bookings are learned from free runs,
  about four times the live ones, so the missing reading cost more live.
- **The replay's own check is not yet met:** its waits with the recorded bookings are 2.3x shorter than recorded
  (575 s against 1,322 s after the first hour, REPLAY). Read differences between rules, not absolute waits.

### The design, in ten lines
1. The agent keeps each job's per-second CPU rate as a series of 128 points whose granularity doubles, by the
   mean, each time it fills (section 3), and sends it with the job's result. It also sends its own measured run length, because the server's stamps are wrong for short jobs:
   - 11.3% of jobs show 10 ms or less (MEASURED);
   - a run of a few seconds can show more CPU than 88 cores give in its recorded time (REPLAY: the replay holds
     such runs to 24 cores, the most any run of 10 s or more averaged, 23.3).
2. The heartbeat reports the WHOLE HOST, per second: busy cores and CPU pressure from host-wide counters, so the
   agent and everything else count (the owner's ruling). A job's series comes from its own cgroup.
3. For each class the server keeps a decayed distribution of per-second CPU (section 4): a level, a start shape
   for ages 0 to 128 s in 2-second slots, and a tail; and, since the exact sum, the series of each kept run, from which the
   class's curve of 128 points is read ([curve-sum.md](curve-sum.md)). Memory is learned per class the same way (section 4).
4. Today's median booking stays the flat ceiling beside it (decision 3). Reversed by
   [placement-profiles-live.md](placement-profiles-live.md): under `--placement-curves on`, on a curve host, the
   curve rule replaces the flat CPU checks.
5. For each host the placer adds up, at every offset ahead (as first designed, for every 2-second slot of the next 128 s), what
   its jobs are expected to use at their current ages.
6. A job fits a host if, at every point of its curve above 0, that sum plus the job's own point stays at or under the host's
   cores (as first designed, cores x slack, slack default 1.1; a curve host has no slack now). With all-flat profiles this
   is today's rule. Testing every offset instead, the offsets after the job's end too, for CPU and memory together kept
   runs waiting 1.4 to 4.4 times as long on the placement replay gate, and memory alone did not, so the cost comes from
   the CPU side (INFERRED) and the points above 0 stay the test: the figures are in
   [memory-host-charge.md](memory-host-charge.md), section 2, "Which offsets a fit tests".
7. A job that does not fit stays queued and is retried on the existing triggers (heartbeat change, submit, 5-second
   tick). As running jobs age past their bursts, hosts open up. The queue keeps its order with backfill
   ([queue-backfill.md](queue-backfill.md)): the first job that waits holds the host where it fits first.
8. The measured host CPU enters as a correction that fades (first designed to fade in 10 s, built as a signed correction that
   fades over 62 s, section 5), so a wrong prediction is noticed within one heartbeat. Nothing is ever killed, throttled or moved because an estimate was wrong: a host that turns out
   overcommitted runs overcommitted until its jobs finish (the owner's ruling; heavy overcommit is an accepted
   fallback, not an emergency). Only a job that has not started is ever held.
9. A class uses its curve only while the curve predicts its recent runs better than a flat line does; otherwise it
   is flat, as today.
10. A job was to be held on a forecast for at most a set time (30 s), then decided by today's rule. Reversed by
    [placement-profiles-live.md](placement-profiles-live.md) section 4 ("No wait bound"): a job waits for its curve
    to fit, however long, and is never tested with its flat number instead.

### What changes where
| Part | Change |
|---|---|
| Agent | A per-job recorder beside `PeakWindow` (no new file read); host busy and pressure per second; its own run length. New flags, off by default. |
| Wire | One optional field on the job result (258 B, or 514 B for a job over 128 s if the variant of section 3 is chosen), and per-second host arrays in the heartbeat. Old peers ignore them (precedent: `cpu_peak`). |
| Store | The job record keeps the series (about 160 MB for 7 days of jobs at 128 a minute, estimate). `GET /v1/usage` returns it. |
| Placer | A profile per class (about 4.5 KB), a table per host (first a 65-slot table, now the exact sum of step functions), one extra test in the fit check. Memory, disk, GPUs and the queue rules are unchanged. |

### Build steps, each behind a flag and each useful alone
1. **Record.** Per-second series, host busy and pressure, agent run length; no placement change. Alone it says
   whether jobs are phased, sizes the prize (decision 2) and fixes short-job timing.
2. **Learn, in shadow.** Per-class distributions and the self-check, logged against each run.
3. **Decide in shadow.** Log what the curve rule would have done beside the flat rule. **The replay gate is here.**
4. **Enforce**, on named hosts first, then all six. Off returns to today's rule at once.
5. Later, only if measured worth it (section 11): a horizon of minutes, credit for jobs about to end.

### Decisions needed
1. **Approve step 1 now.** Recommend yes. It is cheap (no new file read per job), reversible, and the only way to
   learn whether jobs are phased. Cost of no: any later design is guesswork, and short-job timing stays wrong.
2. **Success measure: total time**, queue wait plus run time summed over a build's actions (the replay's "time in
   system"). Pass mark: 10% less total time than today's rule on recorded series (half the owner's expected 20%),
   throughput within 2%. The machinery of steps 2 to 4 is worth weeks only at that size; if step 1's data bounds the
   prize below it, stop at step 1.
3. **Keep today's flat ceiling beside the curve rule** (the curve rule only holds a job, never admits more).
   Recommend yes. Reversed by [placement-profiles-live.md](placement-profiles-live.md) section 7: on a curve host
   the curve rule replaces the flat CPU checks, so it can admit more as well as fewer. The overshoot comes with bursts of arrivals, so the curve rule's value is spreading their starts.
4. **Hold bound: 30 s**, enough to spread one burst of arrivals (section 6); a shorter bound gives it back to today's
   rule. Reversed by placement-profiles-live.md section 4: there is no hold bound, and the bound that was built is
   removed.
5. **Gate on the replay, and stop if shape does not pay.** Recommend yes, with the pass mark of decision 2. On flat
   data a lower limit is not the cheap answer: at 1.0 it cuts slowdown but adds more wait than it saves (section 10).

## 2. Why this shape

Three designs were compared. All three start with the same recording; they differ in what placement does with it.
- **Direct curves** (laying each class's mean-by-age profile over the host's other jobs): closest to the owner's
  idea; conditioning on age is exact; with flat profiles it equals today's rule. This is the base of this document.
- **Statistical bound** (expected level plus a spread term): it assumes jobs are independent, which jobs placed in
  the same second are not. Deferred. REPLAY: 0.8% less total time than today's rule at the recorded speed, 1.5% more at
  4x.
- **Minimal** (host pressure gate plus a 30-second start charge): its strongest point is that measured busy cores
  cannot show overload (line 3 above). That point is adopted: pressure is recorded from step 1.

### What others do
Read from the papers' and projects' own text, except where marked "abstract only" or "unverified".
- **For long recurring jobs, a curve over time is established practice.**
  - **Morpheus** (Microsoft, OSDI 2016): over 60% of jobs in the busiest clusters recur. A linear program fits one
    "skyline" (resources at each step, "typically one minute") to about a month of runs, and reserves it for every
    later run; a run that falls behind gets extra resources a minute at a time.
  - **Rayon** (Microsoft, SoCC 2014; in Apache Hadoop 2.6): production jobs reserve resources that vary over time; a
    planner places the reservations ahead, and capacity a reservation leaves idle goes to best-effort jobs.
  - Both deal in jobs of minutes to hours, at a minute's resolution, reserved before the job runs.
- **For short tasks, a level from history plus feedback on the host.**
  - **Borg** (EuroSys 2015, section 5.5): a task's reservation "is set equal to the resource request (the limit);
    after 300 s, to allow for startup transients, it decays slowly towards the actual usage plus a safety margin",
    and "is rapidly increased if the usage exceeds it". Non-prod work is placed on reservations. When they are
    wrong, Borg will "kill or throttle nonprod tasks, never prod ones". About 20% of a median cell's work runs in
    reclaimed resources.
  - **Autopilot** (EuroSys 2020, section 3.2):
    - samples: 1 s, kept as a histogram of about 400 buckets per 5-minute window;
    - decay: weights 2^(-age / half-life), "tuned to long-running jobs: we use a 12 hour half life for the CPU
      signal";
    - batch CPU: the weighted mean, "since if a job tolerates CPU throttling, the most efficient limit for the
      infrastructure is the job's average load";
    - serving CPU: the 90th or 95th percentile of load-weighted usage;
    - then a 10 to 15% margin, and the maximum over the last hour.
  - **What carries over to jobs of seconds:** the per-second sample, a decayed distribution per class, the mean for
    batch CPU, and load weighting.
  - **What does not:** Borg's 300 s startup grace (92.5% of our jobs end within 128 s); Autopilot's 12 h half-life
    and hour of smoothing (our classes run many times an hour); and their remedy for a wrong estimate, throttle or
    kill, which the owner rules out.
  - **Kubernetes VPA, Azure Resource Central** (per-class histograms; documentation and abstracts only, targets
    unverified); **Mesos** stops offering, then evicts, on a loaded host; **`make -l`** stalls on a lagging load.
  - No system was found that schedules jobs of seconds on a per-job curve; that is a negative search, not proof.
- **How usage over time is stored.**
  - **RRDtool:** fixed-size round-robin archives at several resolutions, each consolidating by AVERAGE, MIN, MAX or
    LAST; an AVERAGE and a MAX archive side by side show level and spikes.
  - **Google's cluster traces:** one record per task per 5-minute period. The 2011 trace adds one randomly picked
    1-second sample of CPU. The 2019 trace adds a 21-bucket histogram of CPU per period, biased to high
    percentiles; its paper measures slack against the peak in each 5-minute sample.
- **What it says here.** The doubling series is RRDtool's AVERAGE archive, with a resolution that coarsens as the
  job ages; the five-second peak beside it is the MAX archive. For long jobs the design follows Morpheus and Rayon.
  For jobs of seconds it goes beyond published practice, which is why it is gated on the replay and keeps the
  host-level feedback (`B_h`, pressure).

## 3. What is recorded, and how

**Per job, on the agent.** READ: `CrunRuntime::read_status` (`crun/mod.rs`) reads the job's `cpu.stat` on every
poll (worker step every 1 s), and `PeakWindow::observe` keeps samples at least 1 s apart. The rates are discarded. A
new recorder beside `PeakWindow` receives the same `(monotonic time, usage_usec)` pairs.
- Rates come from differences over real elapsed time. A gap of k seconds spreads its CPU evenly over k seconds.
- A point is a 16-bit number in 1/16 core (error under 32 millicores; range 4,096 cores).
- **The series (the owner's scheme).** One series per job of at most 128 points, and one unsigned integer, its
  granularity in seconds per point. It starts at 1 s a point. When all 128 points are full, adjacent points are
  combined in pairs by their **mean** (never the max, so long runs are not booked at their spikes) and the
  granularity doubles: 128 s at 1 s, 256 s at 2 s, 512 s at 4 s, and so on. The size is fixed at 128 x 2 B plus the
  granularity; no part of a long run is flattened to one number. The five-second peak stays as its own number.
- **Consequences.** A class's profile combines runs stored at different granularities: each run is spread evenly
  over its points before it is resampled to the profile's 2 s slots, so the coarsest run sets how much detail a
  slot really has. For a long job a burst shorter than a point is averaged away on purpose; the host's measured
  reading (`B_h`, section 5) is what catches it.
- **Open question for the owner: keep the first 128 s at 1 s for every job**, doubling only the rest (a second
  series, sent only past 128 s). The start is what the placer forecasts at admission. MEASURED on `farm.trace.gz`:
  92.5% of jobs (66.6% of the CPU) end within 128 s and are the same either way. The other 7.5% carry 33.4% of the
  CPU, and their starts would otherwise be stored at 2 to 16 s a point. It costs 514 B against 258 B for a long job,
  7% more on average. **Recommended.**
- Also sent: the agent's own run length, and a flag when the series is partial (an adopted run after an agent
  restart, never learned from).
- **Guard:** the server ignores a series whose total CPU differs from the exact `cpu_usage_usec` by more than 5%
  and by more than the rounding of its points can account for (half a sixteenth of a core over the run). The last point
  counts for the part of its span the run lived, to the microsecond.

**Per host, on the agent: the whole host** (the owner's ruling). Today the heartbeat carries the jobs' group's CPU
time every 5 s (READ: `NodeLoad.cpu_usage_usec`, the actions cgroup). It becomes the whole host's: five per-second
values of busy cores (`/proc/stat`) and of `cpu.pressure` "some" (`/proc/pressure/cpu`) in each heartbeat. The
agent, the tree store and anything else on the host then count. Each job's series stays its own cgroup's.

**How it travels.** One optional field on the job result, beside `JobUsage` (which is `Copy`, READ). A receiver
ignores unknown fields; precedent `cpu_peak`, with a test that the previous release reads a result that carries it.

**On the server.** The job record codec (`js-jobs`) and `GET /v1/usage` gain the optional field. The record is kept
7 days. A restart loads the profiles the last server kept in the state store (`sizing.md`, "Where the
history lives"), and rebuilds them from the records only when none were kept.

## 4. What the server learns per class
Class and fallbacks are unchanged (READ: `sizes.rs` `key_under`: class, fallback class, client, cold 22 cores).

**The estimate is a distribution, not a number.**
- **Samples.** Every point of a run's series (section 3) is a sample of its class's per-second CPU. A point of
  granularity g counts g times.
- **Decay.** A run's samples are weighted 2^(-age / 6 h) by the run's end, with at most the last 64 runs.
  - 6 h, not Autopilot's 12 h, because a class here runs tens of times an hour and changes with a commit. Over a
    working day a run's weight falls to 1/4.
  - REPLAY: as a whole-run booking, a decayed mean with a 1 h and with a 12 h half-life gave total times 0.8% apart
    (65.2 s and 64.7 s), under a tenth of what the perfect curve takes off, so the choice is not the deciding one.
- **Kept per class:**
  - a histogram of all its samples, in 64 log-spaced buckets from 1/16 core to 88 cores;
  - for each 2 s slot of ages 0 to 128 s, the decayed mean and the decayed load-weighted 90th percentile;
  - after 128 s, the decayed mean of its points.

**What placement takes from it, and for what:**
- **The level:** the decayed mean of the samples (Autopilot's rule for batch CPU). As first designed it was the charge of a
  job beyond its first 128 s, and of a class with no shape; the placer's flat figure for a job with no curve is now the
  median of its class's runs' mean CPU, as sampled ([curve-sum.md](curve-sum.md), section 3). REPLAY: as a whole-run booking
  it is close to today's median in total time (64.7 s against 65.2 s).
- **The start:** for each 2 s slot of the first 128 s, the load-weighted 90th percentile. This is what a new job is
  checked against at admission, the only moment placement acts, and so the only place a high quantile pays.
  REPLAY: used for a whole run, the load-weighted 90th percentile packs far less (1.9% slowdown, against 14.1%) but
  adds 2.9% total time, so it is kept to the start. Since a curve is booked for every class from its first run, the
  start books each slot's decayed mean: the 90th percentile, booked for every
  class, booked three times what the jobs used (`placement-profiles-live.md` section 2).
- **The tail:** the decayed mean after 128 s. A burst shorter than a point is averaged away, and the host reading
  (`B_h`, now the host term) catches it. The built curve has no tail: it is 128 points of a period that covers the class's
  longest kept run.
- **Today's median stays the flat ceiling** (decision 3, reversed by
  [placement-profiles-live.md](placement-profiles-live.md)). The distribution feeds only the curve rule.

**A wrong estimate.** It is never acted on against a running job. It overcommits its host until the jobs end, and it
teaches the class: a run slowed by contention may only raise it, as today.

**Self-check, cold start.** A class keeps its shape only while its slots predict its runs better than a flat line
(error at most 80% of the flat one, over 16 runs). With no runs it is cold (flat 22 cores, as today); with fewer than
8 runs, it is flat.

**Memory.** It starts from komira-ai/jobscheduler#1035:
- **Today's rule.** From its first run, a class books its own largest peak over its last 256 to 288 runs (since replaced by the
  95th percentile of its last 32 runs, or the heavy mode that came back if higher, `sizing.md` 7.7): 1.2 x
  + 128 MiB, rounded up to 256 MiB, at least 1 GiB, never below its kill floor. Only a class with no run books its
  kind's figure, else its client's, else the cold 4 GiB. There is no `memory.max` (#1027): a run above its booking
  raises the next at once. The only bound on a host is `memory_schedulable_percent`.
- **Autopilot** (EuroSys 2020, section 3.2) uses the peak, not a mean, for memory: "we typically want to provision
  for (close to) the peak memory usage". It records only each window's peak, with a 48 h half-life. It takes the
  maximum for minimal tolerance of out-of-memory kills, the 98th percentile for low tolerance, and between them the
  larger of the 60th percentile and half the peak; then a 10 to 15% margin and the maximum over the last hour.
- **What is taken here:** #1035's rule, with the peak of each run's non-file memory (`memory.current` less
  `file - shmem` and `slab_reclaimable`, sampled about once a second into the result's `memory_series`, pairs combined by their maximum)
  in place of `memory.peak`, which also counts the page cache of files the job read (`sizing.md`, 7.7). The maximum
  over recent runs is Autopilot's choice for minimal tolerance, which is ours because a job here may not be killed.
- **The host's measured memory:** the whole host's non-file memory (`host_nonfile_bytes` of the heartbeat's load,
  from `/proc/meminfo`), the same measure, in place of the jobs' group's working set.
- **Nothing is ever killed for memory.** A host whose bookings leave no room is refused as `booked-memory`.
- **Memory over time.** Section 14 left memory curves out; the owner has since asked for placement by
  them. Under `shadow` and `on` the job service computes each host's memory sum and records per placement whether a booking
  that followed it would have placed the job sooner or not at all, and books nothing by it
  ([placement-profiles-live.md](placement-profiles-live.md) section 2, "Memory over time, in shadow"). On the memory curve hosts
  (every curve host whose agent reports its non-job memory (`nonjob_memory_bytes`) with a swap behind its jobs or a memory
  cap (`memory-cap-bytes`) at or below its memory, and every Mac that reports its
  compressor, unless `--memory-curve-hosts` narrows them) memory is booked by the exact sum of each job's memory curve at its
  own age ([memory-over-time.md](memory-over-time.md), [curve-sum.md](curve-sum.md)).

## 5. The placement rule

**As built** ([curve-sum.md](curve-sum.md), sections 3 to 5; [placement-profiles-live.md](placement-profiles-live.md), section 3).
Per job `j` on a host at age `t`, its term at offset `s` ms ahead is the point `floor((t + s) / p)` of its class's curve
(each point the recency-weighted mean of the kept runs still running there, a run that ended left out, so the point's figure
is the same whatever the job's age), held to the host's cores. The host's total is
`max(0, sum_j term_j(s) + L + fade(s) · g)`, with `L` what the scheduler books beyond the jobs and `g` the host term: the newest
window's busy cores plus its waiting beyond the idle cores ([curve-sum.md](curve-sum.md)) less what the jobs it saw are predicted to use and `L`, signed, `fade` 1 now and 0 from 62 s. A job fits the host when
at each point of its curve above 0, the largest total over the point plus the point is at most the host's cores. Among the
hosts where the job fits, the walk offers first the one whose fullest point with the job is lowest.

**As first designed.** Per job j on host h, its age slot `i` = floor(age / 2 s); a job not yet seen running is treated as started. Expected
CPU at slot k ahead (cores):

```text
if class flat, or N < 8, or n[i] < 4:        E_j(k) = f_j            (today's flat booking)
else with s = i + k:
    s >= 64:                                  E_j(k) = tail
    else:                                     E_j(k) = lambda * p[s] * N / n[i]
then blur: average with neighbours k-1, k+1; cap each slot at host_share (22 cores).
```
Host load and fit, with `cap = cores x slack`:
```text
L_h(k) = sum_j E_j(k) + B_h * max(0, 1 - k/5)
B_h    = max(0, measured_busy_h - sum over covered jobs of E_j(0))          // 0 when the reading is stale
fits(n, h)  <=>  for every slot k in 0..64:  L_h(k) + E_n(k) <= cap
```
`measured_busy_h` is the whole host's measured CPU (section 3; the cores demanded, busy plus waiting), the larger of the
last two windows, stale after 15 s (READ: `WorkerLoad::measured`); work that is no job's shows in `B_h` at every reading. "Covered" means running at the previous reading. At slot 0 this is today's load rule; with all profiles
flat every slot holds the same number. That equality is the first test. Among hosts where the job fits, the existing
scorer ranks them. The two flat checks that exist (`Room::fits`, and `Capacity::has_room` in `place_claimed`) stay,
so the curve rule can only hold a job that today would be placed. (The two flat checks no longer stay on a curve host, and
this section's 30 s hold bound, after which the job skipped the curve test, was removed: placement-profiles-live.md section 4.)
Memory, disk and GPUs stay flat bookings (memory on a host judged by curve is [memory-over-time.md](memory-over-time.md)).

## 6. Worked example (illustrative numbers, not measured)
An 88-thread host (cap 96.8) runs 20 flat tests at 2 cores (40 cores). Sixteen 30 s compiles arrive in the same
second, each 1 core for ages 0 to 20 s, 20 cores for 20 to 24 s, then 1 core, so each books its mean of 3.5 cores.
- **Today's rule** places all 16 at once (40 + 56 = 96). At ages 20 to 24 s they all burst: 360 cores, 3.7x the host.
- **The curve rule** places two per 5-second pass, their bursts falling one after another. All 16 are placed within
  about 40 s and demand peaks near 94. The last starts up to 35 s later; the replay measures whether that pays. If
  the compile is flat in reality, the self-check sets the class flat and all 16 start at once.

## 7. When the prediction is wrong
Nothing running is ever killed, throttled or moved: the host runs overcommitted until its jobs end, which the owner
accepts. What corrects is the next placement:
- **A job runs longer than every recorded run, or bursts at another time:** it is charged flat; the whole host's
  measured busy above the expectations enters `B_h` for 10 s; the profile learns it when the run ends.
- **A class whose curve misfits:** the self-check turns it flat within about 16 runs.
- **No oscillation, no starvation** (argued, not shown): only the next job is held; an empty host fits any job;
  the job that waits holds the host where it fits first, and a job behind it uses that host only if it fits the host's sums
  with the held job in them from its start (queue-backfill.md). (A 30 s bound once skipped the curve test after it; it was removed, and starvation is ruled out by
  that hold and by holding each slot to the host's cores: placement-profiles-live.md section 4.) In the replay every
  arm finishes every job.

## 8. Unknowns that change the design
1. **Learning from held and contended runs.** A run with pressure of 10% of its wall time or more only raises its
   class (READ: `sizes.rs`, `js-sizing` `CpuSample`). Runs held by `cpu.max` before komira-ai/jobscheduler#999 sit in
   today's rings with means that are lower bounds (section 9). Step 1 reports the share of clean runs per class.
2. **Start-time lag.** The time from placement to start holds a booking but is not in the usage export; it is the
   first suspect for the replay's 2.3x gap in waits (REPLAY), and the job store's rows hold it.
3. **Whether jobs are phased at all.** Step 1 answers it. The three-day 1.0 core (REPLAY) is mostly held runs.
4. **The class count.** The replay's stand-in classes are booking pairs; `convert --rows` reads the real keys.

## 9. Where the data disagrees with the draft this document began as
- **The draft said** jobs of 30 s or more averaged 1.4 to 2.5 cores, "fits steady use". REPLAY: a median of 1.0 core
  (p25 0.7, p75 1.2) over the three days, mostly runs held at their booking. In the six hours with no limit it was
  4.2 cores (p25 2.8, p75 5.0, 6,932 runs).
  - So bookings are about four times low for free runs, and the 3x load after the median change needs no burst to
    explain it.
  - Test with the rows: compare each live class's booking with its free runs' median.
- **Smaller counts.** MEASURED: 41% of jobs run under 5 s with 0.23% of the CPU (draft: 36%, 0.3%). REPLAY: jobs of
  30 s or more carry 96.2% (draft: 94.6%). The data replays levels (section 10); shapes need step 1.

## 10. How it is proven

**The replay** (`crates/js-cpu-replay`, kept Rust, no clock or random source).
- It turns an export of `GET /v1/usage`, and optionally the store's rows, into an anonymised trace.
- It replays the trace on six hosts of 88 threads and 251 GiB, with:
  - the job service's walk, in arrival order;
  - the placer's sizing (mirrored from `JobSizes` over `js-sizing`) and its score (keys 1, 3, 5);
  - host readings every 5 s, as #1036 makes real (the arm "as deployed" has none, as before it);
  - the memory rule before #1035.
- The arm `A median, curves packed, 1.1` replays the curve mode of `placement-profiles-live.md`. The trace carries
  each job's CPU series when the export has it (`GET /v1/usage`'s `cpuSeries`, or the store row's), as a sixteenth
  field under the header `# js-cpu-replay trace 2`; a trace with no series is written as before, under `trace 1`.
  Each class learns as the job service's history does: a successful run's recorded series when it is whole and
  agrees with the run's CPU time, and an unusable series (check 4) for a run without one, a partial or disagreeing
  one, or a failure of a class that exists. A job of a class that has kept a run books its curve
  (`placement-profiles-live.md` section 2), a host takes
  a job when the curves fit at every slot ahead (`Rule::Packed`), and a job whose curve fits no host waits at the head
  until one does, never tested flat. Its `booked/used` integrates the curve over each job's wall time. The residual of the design is the replay's
  measured CPU beyond the jobs' charges. A trace that carries series is also replayed under the shape `recorded`, each
  job living its series (a job without a usable one as the burst). On a trace that records no series no class keeps
  a run, so the arm books every job flat and differs from `A median, 1.1` only in how it ranks hosts.
- **The gate** (`run --learn-days N`, N at least 2): the section `placement-profiles-live.md` section 4 step 3 asks
  for, the curve mode against the flat step on the jobs that arrive after the trace's first N days, every job living
  its recorded series, the curve mode's classes learning only from the first N days (`crates/js-cpu-replay/src/gate.rs`).
- **Contention** (ASSUMED): a host asked for more than its cores gives each job cores/demand of what it asks, and the
  job runs longer by that factor. Nothing is lost to cache or switching.
- `js-cpu-replay shadow <log>` reads the job service's own log under `--placement-curves shadow` (step 2) and
  prints, per class of at least `--min-runs` check lines (default 16), the runs, the mean and peak error of the run
  against the profile, the curve's error as a share of the flat level's, whether the profile is shaped, and the CPU
  error the curve removes against the flat line, and the three that read the class's last 16 lines for the booking
  mode (`CPU peak over %`, `CPU series usable %`, and `CPU checks hold`: `yes` when all four checks of
  `placement-profiles-live.md` section 4 hold at the last line, which gate nothing); `--hide-classes` numbers the
  classes instead of
  naming them. The
  check line holds no booking, so the last figure is prediction error, not CPU a booking gives back. The log is read
  in time order: with several server tasks, sort their lines by timestamp first. A job logged by two servers (the
  overlap of a rolling update) counts once.
- The check lines and the line that starts them are logged under the target `js_sched_placer::sizes::profile`.
  A start reads and teaches every ended job its store keeps before any check is logged (MEASURED on the farm, two
  starts of release 0.1.391, from each start's `listening` line to its `the job sizes were taught` line, which
  gives `taught` and `pages`: 560,413 and 568,989 jobs, 683 and 690 pages, 6 min 57 s and 4 min 45 s); the runs
  that end meanwhile are held. Once taught,
  the server logs `placement curves: the shadow checks start, the profiles learned from the ended jobs` with
  `classes`, `ended_jobs` and `took_secs`, then the held runs' checks in one burst, then each run as a pass frees
  it.
- `js-cpu-replay predicted <records>` reads the usage records `js usage --json` prints (one `GetUsage` page or one record
  per line, `.gz` allowed) of jobs placed under `--placement-curves shadow` or `on`, and lays each placement's stored
  prediction (the job's own CPU and memory by its curve or its flat number, and the host's projected CPU and memory
  over the next 128 s and the rest of the sum's horizon) against the per-second CPU and memory series the agents recorded. It prints, per host, the
  2 s slots of the projection that the host's jobs used more than; per class, the CPU used above and below the
  prediction and the memory peak against the prediction; and the `--top N` (default 20) largest misses of job CPU, job
  memory, host CPU and host memory. A "Kind curves" section counts the placements booked by their class's curve, by
  their kind's curve (`--placement-kind-curves on`) and those a kind's curve would have booked (`shadow`), with the
  share of all placements, how many runs overran the curve (peak CPU more than 25% above the curve's peak over the
  slots the run reaches) and the CPU above the curve, and the same for each class that had a kind curve.
  `--hide-classes` numbers the classes. A host's use counts only the jobs in the
  input with a series, so it is a lower bound of the host's use.
- `js-cpu-replay pressure <samples>` judges a recorded series of the hosts' CPU pressure against the host-load
  bound. The series is tab-separated with a header line naming its columns (`time_utc`, `host` as the job service
  names it, `cpu_psi_some_avg10` and `cpu_psi_some_avg60` from `/proc/pressure/cpu` in percent, `load1`, `cores`, and
  for a host without pressure files `cpu_measured_millicores` and `cpu_capacity_millicores`, the job service's
  gauges); a host that did not answer is a row of empty cells. A host with an `avg60` reading passes when the 95th
  percentile (nearest rank) of its readings is under 50% and none is over 80%; a host without one (a Mac) passes when
  the 95th percentile of its measured CPU over its capacity is at most 1.00; a host with neither fails. A row without
  the host's reading (a sample it did not answer) is left out of its percentile and counted in `rows without it`. `load1` per
  core and `avg10` are printed and not judged: a build runs many threads per job and FUSE reads put tasks in
  uninterruptible sleep, both counted by `load1`. The command fails when a host does not pass or the series has no
  row, and says when the series covers less than 7 days. With `--records` (what `js usage --json` printed for the
  same window), each failed host gets the `--top N` (default 10) classes that ran in the minute before its samples
  at or above 50% (a Mac: over 1.00), by the core-seconds they used above their booking (the curve's slot when the
  host booked the job by its curve, else `booked.cpuMillis`), second by second, each second of a run counted once.
- **Step 2 on the farm** (MEASURED, 4 h 10 min of normal builds, releases 0.1.379 to 0.1.383 under `shadow`):
  29,256 check lines over 5,335 classes, 330 of them with at least 16 lines. Of those 330, 28 (8.4%) were shaped by
  CPU and 38 (11.5%) by memory. Over their scored runs the curve's CPU error was 95.4% of the flat line's: it removed
  56,920 core-seconds of 1,217,183 (4.6%), and the 28 CPU-shaped classes 2,908 of them. Not every run is in it: 44%
  of the lines' CPU series disagree with the run's exact CPU time by more than 5% (mostly short runs: the check then
  counted a run's last point for a whole second, and made no allowance for the points' rounding; it has since done both), and
  17% carry no series (the Macs record none). The check lines were 16% of the server's log bytes. These were the measurements the four checks were set from, while
  they gated the curve; they now measure it and gate nothing (`placement-profiles-live.md` sections 2 and 4).
- **Shapes:** each job's CPU is bracketed by a "blip" (five seconds at its peak) and a "burst" (its peak while its
  CPU lasts). Without a recorded peak both are flat.
- **Arms:** listed in the table below. Each runs at the recorded arrival speed and at 4x.

**The window.** The jobs that started from 16:00 UTC on 2026-11-22, the first hour in which no job ran above its
booking (REPLAY trace: 14,140 jobs, 5.9 h, 19.8% of the farm's cores on average). Before then every job ran under a
`cpu.max` of its booking, so its CPU is a lower bound.

**First check, on the replay itself: not yet met.** Replayed with the recorded bookings, the median wait is 575 s
against 1,322 s recorded after the first hour (REPLAY). The time from placement to start is not in the usage export
(section 8); the rows carry it. A replayed job also waits up to a second for its tick. Until the check holds within
20%, read the differences between rules, not absolute waits.

**Results on that window, jobs flat over their runs** (REPLAY, `farm.report.md`).
- The replay sizes memory as the job service does: a run whose peak came within 5% of its booking was held there (the
  window's jobs ran under a `memory.max` of their booking), and its class books a step above that booking next.
- Time in system is mean wait plus run, in seconds.
- Slowdown is the time lost to contention, over the jobs' own time.
- 1x is the recorded arrival speed; 4x reaches saturation.

| rule | time in system 1x | 4x | slowdown 1x | 4x | jobs/h 4x |
|---|---|---|---|---|---|
| as deployed, no readings, 1.1 | 65.9 | 406.2 | 18.0% | 16.3% | 9,194 |
| today: median, 1.1 | 65.2 | 417.3 | 14.1% | 16.8% | 9,190 |
| heavy tail p90, 1.1 (`sizing.md`, 7.10) | 65.2 | 417.3 | 14.1% | 16.8% | 9,190 |
| median, 1.0 | 66.9 | 573.0 | 8.5% | 2.4% | 9,073 |
| median, 0.9 | 68.8 | 796.3 | 4.9% | 2.6% | 8,385 |
| decayed mean (12 h), 1.1 | 64.7 | 414.8 | 12.0% | 17.5% | 9,192 |
| decayed mean (1 h), 1.1 | 65.2 | 411.7 | 12.7% | 18.5% | 9,199 |
| load-weighted p90 (1 h), 1.1 | 67.1 | 621.7 | 1.9% | 4.4% | 8,780 |
| reserve z=2, 1.1 | 64.7 | 423.6 | 11.3% | 13.9% | 9,189 |
| measured load only, 1.0 | 65.6 | 546.9 | 14.1% | 5.0% | 9,133 |
| measured load only, 1.1 | 65.2 | 400.1 | 23.7% | 31.2% | 9,193 |
| perfect curve, 1.0 | 60.0 | 460.5 | 0% | 0% | 9,211 |
| perfect curve, 1.1 | 59.2 | 420.7 | 1.6% | 4.2% | 9,215 |

What to read from the table:
- **The heavy-tail row equals today's median:** the window's records carry no five-second peak, so no class has a tail
  to book. `farm.report.md` also gives, per row, the most CPU booked on a host at once, the Gini coefficient of the
  jobs placed per host and the core-seconds the hosts were asked for past their cores.
- **At the recorded speed only the perfect curve clearly wins:** 8.0% less total time. Lower limits and higher
  quantiles cut slowdown but add more wait than they save.
- **At saturation the model rewards overcommit:** its sharing loses no CPU, so the cost of overcommit beyond
  slowdown (cache, switching) is not in it.
- **With readings or without:** the as-deployed row differs little here because its bookings come from free runs.
  Once #1036's readings flow, the comparison is run again with recorded readings and the measured-load rule as the
  baseline.

**Next:** an export of three days with step 1's series (`convert`, then `run --learn-days 2`): curves learned on two
days and replayed on a held-out third. The code for it is built; the run on the farm's days is not yet made.

**Pass mark** (decision 2, replaced): `placement-profiles-live.md` section 4 step 3 replaces it with no loss against
the flat step, which is what `run --learn-days` checks. As first written: on held-out recorded days the curve rule takes 10% or more off total time against today's
rule, by more than the spread between two days, with throughput within 2%; and the perfect curve does better still.

**Kept Rust tests** (injected clock, no sleeps), for the curve rule when built: flat profiles equal the flat rule; a
burst-first and a quiet-first job fit where two burst-first jobs do not; an empty host fits any job; `B_h` is never
negative and fades; each release reads the other's results.

## 11. Full version, and the measurements that decide
- **A horizon of minutes.** Decided by the share of CPU time, in jobs over 60 s, spent after 128 s in bursts at least
  twice the job's mean and lasting 3 s or more. If it is under about 20% (ASSUMED threshold), 128 s is enough.
- **Credit for jobs about to end.** Decided by whether the step 3 shadow shows the flat sum over-counting hosts.
- **Delay on purpose** (a job not yet started), decided by the perfect-curve arm; **a spread term**, by step 3.

## 12. Mac hosts, settings
- **Mac hosts:** the Mac runtime reports each run's usage and, with `--cpu-series`, its CPU series, from the samples of the
  run's processes (`docs/design/mac-runtime.md`, section 4), so Mac classes learn as Linux's do.
- **Settings** (flags, each off or at today's value by default): agent `--cpu-series`, `--host-second-samples`;
  server `--placement-curves off|shadow|on`; the CPU slack stays 1.1 for the hosts the scheduler's own CPU test judges (a curve host is held to its cores). Off equals today's behaviour exactly. The
  live mode's other setting is `--curve-hosts`, the flag of the file key `server.curve_hosts`
  ([placement-profiles-live.md](placement-profiles-live.md) section 5); a job waits for its curve to fit with no wait
  bound (the removed `--curve-max-wait-seconds` and `server.curve_max_wait_seconds` are refused at start); the slot length, horizon, run minimum and fit
  ratio are the profile's constants, not settings, and the reading's correction is signed and fades over 62 s, in both directions
  ([placement-profiles-live.md](placement-profiles-live.md) section 3).

## 14. Considered and not chosen
- **A reserve from the classes' spread:** 0.8% less total time than today's rule at the recorded speed, 1.5% more at 4x
  (REPLAY).
- **Measured host load alone:** it lags and cannot read above the cores.
- **A pressure gate and a start charge only:** the lightest design; it drops the owner's idea before there is data.
  Its gate is designed in shadow (step 3, whose decide-in-shadow line is built under `--placement-curves shadow`).
- **Others:** sampled recording (starves rare classes); `js-sched`'s minute slots (unused by jobs); a one-second
  heartbeat (more passes); CPU quotas or cpusets (against the owner's rulings); memory curves are observed in shadow
  (section 4), and booking by them is designed in [memory-over-time.md](memory-over-time.md).
- **Killing, throttling or moving a running job on a wrong estimate:** ruled out by the owner.
