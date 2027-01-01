# Charging a host's memory for what its jobs recently used

Status: Built in steps. Step A (the records of predicted against held) and step C (the mean charge on a host
whose agent reports swap and zswap) are on main (komira-ai/jobscheduler#1474 for C). Step D (the Macs, and the
deletion of the charge with margins) is built by the change after it. Step B's shadow of the mean charge beside
today's charge is removed, as there is no other charge to compare. Steps E, F, G and H are built. Section 6 says what each step did. The page sets
how a host judged by memory curves is charged:
- what its jobs' classes recently used, as a recency-weighted mean;
- with no safety margin of any kind.

**Replaced in its mechanics by the memory sum.** A judged host's memory is judged by the same exact sum as its CPU
(`js_sizing::HostSum`, `crates/js-sched-placer/src/memory_sum.rs`; [curve-sum.md](curve-sum.md)), in place of the slot rows
`m_j(k)` and `r_j(k)`, the residual `R` and the per-job floors that steps E, F and H below describe. Section 1 states the
charge now; the steps of section 6 say what was built when, and say where a later step replaced it. What is measured here
stands.
- **The refusal** is `memory-curve` with the sum, the point, the limit, the offset of the largest total and the readings'
  correction there, said at info once a minute per host. The diagnostic of the top jobs and classes (`memory_terms`) was
  removed with the rows.
- **Recorded, not placed**: the recorder (`recorder.rs`) keeps, as a walk begins, what each host's CPU and memory sums
  predict now, 60 s, 300 s and 900 s ahead, by the sum placement reads (`survivor`, each point the mean of the runs that
  reached it) and by the earlier reading (`ended0`, a run that ended counting 0, kept only for this measure), and compares
  them with the host's first reading at or after the moment (`js_host_sum_prediction_*`). A job the walk places on the host
  joins each waiting memory prediction by its curve at the prediction's offset, so the 60 s, 300 s and 900 s predictions
  are kept across placements and measured; a CPU prediction is dropped at a placement, and every prediction of a host is
  dropped when a whole-host job is committed there outside the walk or a job the predictions did not know is found there. The old mean rows and the per-job records are gone.

Swap and zswap are the host's emergency fallback, never planned on: the placer counts no swap as room, and the
target is no swap in use under full load. A job's own reading raises its charge for as long as it holds it. Nothing in our
code ends a job on memory. The page follows
[memory-over-time.md](memory-over-time.md), which has the rest of the memory booking and its build steps.
Appendix A compares Borg, Kubernetes, YARN and Twine.

Labels:
- **READ**: read in the code on main, with file and line.
- **MEASURED**: measured on the farm, with the figure and its source.
- **INFERRED**: reasoned, not run.

The farm is five Linux build nodes of 88 threads and 251 GiB, and a group of Macs.

## 1. The end state

A host judged by memory curve is charged by the exact sum of its jobs' memory curves ([curve-sum.md](curve-sum.md)),
a step function of the time ahead `s`:

```text
H(s) = max(0, L + N + fade(s) · h + Σ_j term_j(s))

term_j(s) = max(curve_j(s), h_j)   while s is before curve_j's end (for a flat figure for life: always)
term_j(s) = curve_j(s)             before curve_j's end when job j has no fresh report
term_j(s) = 0                      from curve_j's end, with a report or without
```

A queued job `x` fits when, at each point of its own curve above 0, the largest `H` over the point plus the point's figure
is at most `M`; a point of 0 is not tested. Written out, for every `s`: the running jobs' curves at their ages, the new
job's curve at `s`, `L`, `h(s)` and `N` together are at most `M`. Once placed, it joins the sum by that same curve from age 0, so no placement
puts `H` over `M` at a point by the figure it is then charged. A job is admitted only when the jobs already on the host,
each over the rest of its life, and the new job's own curve fit the limit together at every point.

The terms:
- **`j`** runs over the host's live jobs: running, placed and not started, and placed by this walk.
- **`curve_j(s)`** is the job's **curve at its own age** `t`: the recency-weighted mean, by run, of what its class's kept
  runs held at the age `t + s`, over the kept runs that reached `t + s`.
  - **A class's curve** is 128 points of one period (a power of two of seconds, the smallest that covers the longest
    kept run), each kept run brought to it by combining its points in pairs by their maximum, as the agent does (section 3.2).
  - **Population.** At each point, the kept runs of the class that reached it (still running there). A run that ended
    before the point is left out of it, never counted 0. A run that reached a point was at least that long, so the figure
    at a point is the same whatever the job's age: a job's charge at a moment of its age does not change as it outlives
    shorter runs ([curve-sum.md](curve-sum.md), section 8).
  - **Weights.** Each run is weighted by `2^(−age/6 h)`, from the age of its end. A run has one weight. The time it covers
    in a point does not change it.
  - **Unit.** What is kept for each point is the largest second in it (section 3.2); one rounding, to the byte, at the end.
  - **What a second holds.** What the run's group held in memory and in swap together: a Linux run's
    memory series counts its pages in swap (`memory.swap.current`, a page in zswap once, at its whole
    size; [agent-wire.md](agent-wire.md), `JobResult.memory_series`). A run of an agent from before
    that counts its memory alone, so a run its host pushed into swap was learned below what it held,
    and the next walk charged its class too little.
- **`h_j`** is what job `j` reports it holds now, in a report from its own host at most 15 s old
  (`FRESH_MS`). It is the memory series' last point, so it counts the job's pages in swap as the series does. With a
  report, the job's term at each offset up to its predicted end (its curve's end) is the larger of its curve there and the
  report: what the job measurably holds now it is charged for as long as it is predicted to run, and a later rise of its
  curve above the report is charged as the curve, never the curve plus the report. A report below the curve leaves the
  curve; the next fresh report replaces the last, so a job whose memory falls is charged less from its next report. Past
  its curve's end the term is 0, as without a report; a job charged a flat figure for life is charged the larger of it and
  the report for life. A job with no fresh report is charged its curve.
- **`h`** is the host term, signed, one per host: what the jobs' reading shows less `L` and less what each job the reading
  saw holds or is predicted to hold now (its report when it has a fresh one, else its curve at 0). A job's report is taken
  off the reading at the report, not at its term, so what a job holds is counted once: in its own term, which the report
  raises, and not again in `h`. A job the reading saw is one that
  had started by the time it was taken; a job placed and not started, or started after it, is not subtracted. That is what
  the jobs (and leases) hold beyond their predictions, in full now and faded over 62 s; it is not held at every offset (an
  earlier residual `R` was). A reading that saw no job is the host's own memory and no job's: `h` is then at most 0
  ([curve-sum.md](curve-sum.md), section 4).
  - The reading is what the actions group held (`jobs_memory_bytes` of the heartbeat's load: the actions cgroup, the parent
    of every lease's group, swap and zswap counted once). It holds nothing outside the jobs, so `h` never holds `N`: each is
    counted once. An agent that does not send it is read as before: the host's
    non-file memory and its swap in use together (`host_swap_used_bytes`; 0 from an agent that does not send it). Pages in
    swap have left the non-file memory and are still held; that reading holds the non-job memory, so such a host has no `N`.
- **`N`** is what the host holds outside its jobs: the storage service, the agent, the system's services and the kernel. It
  is the host's last non-job reading (`nonjob_memory_bytes` of the heartbeat's load), held flat at every offset, never
  faded, and standing until a newer reading. It is a reading, not a margin.
  - It is the agent's host non-file memory (`host_nonfile_bytes`, `memory_working_set_bytes`) less the actions group's
    resident non-file memory (`memory.current` less file plus shmem, less reclaimable slab, which holds the compressed
    copies of its pages in zswap) and less the group's swapcached, clamped at 0. Job pages in swap are in neither figure, so
    nothing of them is subtracted.
  - **When it is charged.** Only when the last reading carried `nonjob_memory_bytes` together with `jobs_memory_bytes` (a
    reading without `jobs_memory_bytes` is the whole host's non-file memory plus swap, which already holds the non-job
    memory), and only on a host whose agent does not report a memory cap (`memory-cap-bytes`) at or below its memory. On a
    capped host the offered memory is the jobs' slice and the non-job memory is outside it, so charging `N` there would
    count it against a capacity it does not take.
  - The recorder's predictions and the stored per-placement prediction leave `N` out: they are compared with the jobs'
    readings, which do not hold it. The held figure is the total less `N`; the prediction's held slots are the total less `L`
    and `N`, and its leases field stays `L`. `/metrics`' sum view (now, max) and the `memory-curve` refusal's sum include `N`.
- **`L`** is the flat memory of the host's other leases (VMs and action leases), constant in `s`.
- **`fade(s)`** is 1 now and falls to 0 at 62 s (`FADE_PERMILLE`, the CPU's table).
- **`M`** is `memory_schedulable_percent` of the memory the agent reports.
  - The pool default is 100 (it was 90): any value below 100 is a margin. The farm's percent is 100.
  - Swap is not booked: `M` is the offered memory (`MemTotal` on a host with no cap). Swap is the emergency fallback
    when the jobs hold more than they were charged; the placer never counts it as room.
  - The package sets no memory limit on the jobs' slice, so the agent reports the host's `MemTotal`
    (`packaging/js-agent/deb/jobscheduler-slice.conf` sets only `MemoryMin=512M`). A host with a
    `memory.max` on the agent's cgroup path set by hand still reports that cap and offers it as its
    memory. A Linux host whose agent reports `nonjob_memory_bytes` is judged by curve without a cap.

Jobs charged without a curve of their own class:
- **A job that names its memory** is charged what it named, for its life.
- **A job whose class has no kept run** is charged its target class's curve, each point the larger of the 90th
  percentile of the target's kept runs there (the largest, over the lengths the runs reach past it, of that percentile
  over the runs at least that long) and the point the target's own curve gives (the largest weighted mean over the
  run-length cohorts), when its target class has a kept run (section 3.4, step G), and by its kind's from where that ends when the kind's lasts longer
  ([curve-sum.md](curve-sum.md), section 3), else its kind's curve (the class its `size-fallback` label names) when the
  kind has one and `--placement-kind-curves` is `on`, the default. Else it is charged `f_j`, its class's flat figure
  (section 3.4), for as long as it runs, or its report when that is larger: the flat figure stands for its curve. A
  job whose memory demand is not known keeps a term until it ends; the reading of its host does not stand in for it.
- **A job that has outlived every kept run** of its class (none is as old as the job) is read by its target class's or
  its kind's curve at its age when one of them has a run that long, else charged `f_j` for as long as it runs, and its
  report raises its term to the report for as long as it is charged, as for any job. The flat figure is the mean of runs that all ended younger than the job;
  what the job holds now says more of what it will hold than they do, which is why a report carries a job past its runs.

So the total now is the reading plus `N` (`H(0)` is the reading, `N` and what no reading saw), and no job charged by its class is charged
below its own fresh report now.

**What this page adds and removes.**
- It adds no setting, cap, reserve, multiplier, percentile above the middle, or floor.
- It removes every margin term the charge had before step D (section 4), and the rows of steps E, F and H (section 6):
  the sum replaces them.
- `M` is a limit, not a margin on the charge (section 3.5).

**When the prediction is wrong.** The jobs then hold more than they were charged.
1. The host reclaims the jobs' memory into zswap (lz4, compressed in memory, charged to the jobs).
   The slice's `memory.swap.max` and `memory.zswap.max` are `max` (MEASURED: read on the nodes), the
   slice's `memory.max` reads `max`, and the agent writes 1 to `memory.zswap.writeback` on
   `actions/`. Pages zswap cannot keep (its pool is full, or they do not compress) go to the 64 GiB
   swap file. That swap is the host's emergency fallback, not a margin the placer plans on
   (`docs/runbooks/crun-host-setup.md`, "Memory of the jobs together").
2. The cost is a slowdown of the jobs whose pages are swapped. No job is ended by the scheduler,
   the agent or any guard of ours.
3. Nothing ends a job for it while the host has memory or swap left. If the whole host runs out of
   memory and swap, the kernel's host-wide OOM killer ends a process host-wide, a job (score 0)
   before the daemons that run at -900 (MEASURED: section 3.5). The lease's `memory.oom.group` makes that the whole job; the agent classifies it
   `BusyNode` and the job service retries it as `HostMemory` on another host. Swap is the bound.
4. The next walk sees the jobs' larger reports, and charges each job its report at every offset up
   to its predicted end, so it places nothing more onto that memory for as long as the jobs are
   predicted to hold it. It places again as the jobs' reports fall or the jobs end.

**Which hosts are judged by curve** (under `--placement-curves on`, named for memory, booking CPU by curve):
- A Linux host whose last reading carried the non-job figure (with the jobs' figure) and whose shape the engine knows,
  whenever a swap backs it (swap above 0, zswap on), with no memory-cap requirement.
- A host whose agent lacks the field, and one with the field but no swap behind its jobs, keeps the earlier rule exactly:
  by curve if its `memory-cap-bytes` is at or below its memory, else the flat test. A later reading without the field puts
  a host back on that rule.
- A Mac, by its compressor, as before.
- A host judged by its cap or its compressor with no swap is refused as `memory-no-swap`, as before.
So hosts can take the new agent in any order: each is judged by what its own agent reports, and no host is judged by curve
with neither the cap on its jobs nor `N` in its sum. A host on the flat test books the pool's share of its memory, which is
now all of it by default (`M` above).

A Mac follows the same rule, through macOS's compressor and swap files (section 3.6). A judged host whose agent reports
no swap behind its jobs is not charged: every queued job is refused there as `memory-no-swap`, with the swap facts its
hello stated.

## 2. Why

### The owner's decision (2026-12-12)
- Charge what jobs previously used, weighted to the most recent.
- Remove the concept of safety margins. Swap is the safety margin.
- On a wrong prediction, let memory go to zswap and move on. Do not kill.
- Every Linux node gets swap and zswap, with a 64 GiB swap file.

### The owner's decision (2026-12-30), which replaces "swap is the safety margin"
- Swap is the emergency fallback for a prediction that was wrong, never planned on. The target is no swap in use under
  full load.
- A job is charged what its class's recent runs used, raised only by real readings: its own report and the host's
  non-job use. No margin, multiplier, percentile, floor or kill is added.
- A job's own report raises its charge at every offset up to its predicted end, not only now: the farm's reading of
  2026-12-30 (section 5, "The engine compiles that went to swap") is why.

### Which offsets a fit tests (MEASURED: the placement replay gate, komira-ai/jobscheduler#1577)
The rule a job is admitted by is that the host's jobs, each at its own age, and the new job are within capacity at every
offset of the new job's predicted life. The fit tests the points of the new job's curve above 0, for memory and for CPU
alike (section 1). Wider tests were replayed through the gate ([placement-replay.md](placement-replay.md), section 4).
None is built, for these figures.

Every offset from now on, after the new job's end too, on the placer before komira-ai/jobscheduler#1604 (memory
over-capacity host-seconds and the run-seconds waiting while a host had room, placer then and with the test):

| Test | Part | Over capacity, host-s | Waiting with room, run-s |
|---|---|---|---|
| CPU and memory | evening | 0 → 0 | 68,910 → 197,250 |
| CPU and memory | night | 310 → 110 | 3,799,590 → 5,262,720 |
| CPU and memory | incident | 110 → 340 | 2,034,750 → 8,918,820 |
| memory only | evening | 0 → 0 | 68,910 → 68,910 |
| memory only | night | 310 → 590 | 3,799,590 → 3,738,300 |
| memory only | incident | 110 → 15 | 2,034,750 → 2,240,610 |

At an offset after the new job's end the test does not depend on the new job: a host predicted over its capacity
anywhere ahead takes no job, even one that ends before the overrun and adds nothing to it. Those offsets are not of the
new job's life, so the rule does not test them.

Every offset of the new job's life, its points of 0 included, for memory only, on the placer with
komira-ai/jobscheduler#1604 (the gate's baselines, then with the test):

| Part | Over capacity, host-s | Waiting with room, run-s |
|---|---|---|
| cancelled | 0 → 0 | 0 → 0 |
| evening | 0 → 0 | 68,910 → 70,560 |
| engine compiles | 0 → 0 | 651,300 → 651,300 |
| incident | 0 → 0 | 2,464,680 → 2,457,390 |
| night | 0 → 250 | 4,001,640 → 4,001,220 |

The 250 host-seconds are one host, at most 15.9 GiB above its capacity, in four stretches from 02:20:40Z to 02:25:45Z
of 2026-12-29, the longest from 02:22:05Z to 02:25:45Z (the replay's report lists them). Why a
test that refuses more puts a host over is INFERRED: refusing a job at one of its points of 0 moves which jobs start
when, and a later placement met a peak on that host. So the memory fit keeps testing the points above 0. The CPU fit
keeps them too, as an exception to the rule: CPU and memory tested together at every offset kept runs waiting 1.4 to 4.4
times as long, and memory alone did not (the first table), so that cost comes from the CPU side (INFERRED from the two
runs; CPU alone was not replayed, nor the CPU's points of 0 within the job's life alone).

### What the margins cost (MEASURED: the job service's refusal lines, 2026-12-11, 19:29Z to 22:29Z)
These are the 73,035 `memory-curve` refusal lines on the five Linux nodes. The limit in every line
is 219,119 MiB.
- **The jobs were charged about twice what the hosts held.**
  - The jobs' charges summed to a median of about 198 GiB.
  - The hosts' readings had a median of 82 to 104 GiB per node.
  - The charge less the reading, at the median refusal pass, was 101 to 126 GiB per node, of a
    limit of about 214 GiB.
  - The reading never passed 90% of the limit on any node.
- **Most refusals were for growth ahead.** In 97.4% of passes the job fitted now. It was refused
  at a slot 4 s or more ahead; the median refusing slot is about 10 minutes ahead.
- **The class live floor set the charge of 18.9%** of the top five jobs in each refusal line. Those
  jobs were charged about 2.8 times what they held. The flat booking set 0% on Linux.
- **The ceiling of the gain.** Every latest-job memory refusal would have cleared if the host were
  charged its reading plus the new job. This is a ceiling, not a forecast: `cpu-curve` also
  refuses 43% to 54% of the same passes, so memory alone does not admit them.

### What a wrong prediction costs today (MEASURED: a node's kernel log, 2026-12-05)
This is the case swap must absorb.
- **The burst.** One node took a burst of Mojo compiles that grew to 19 to 22 GiB each.
- **The slice at its cap.** (That cap was removed: the package no longer sets `MemoryMax=`.) The slice reached its cap and held 213 GiB of anonymous memory, with
  39 MiB of file cache left.
- **The stall.** Memory pressure `full` was 97.8% and the load was 473 on 88 cores, for at least 36
  minutes.
- **The kills.** The kernel then ended three compile jobs inside the slice, about 59.5 GiB
  together. The host stayed up because of the slice cap. That limit is gone, and swap is the margin now.
- **No swap.** The kernel log shows `swap: usage 0kB` and `zswap 0`. The kernel could reclaim only
  file pages, so it evicted the compiler's own files again and again.

### Today's swap (MEASURED: read on the five nodes, 2026-12-12)
- zswap is off on every node.
- One node has an 8 GiB swap file. The other four have none.
- So a wrong prediction on those nodes then ended in a stall and then a kill, as on 2026-12-05. That is why the
  switch (section 6, step C) waits on each node for its own swap.

## 3. How it works

### 3.1 The curve, from the store that exists
- **The store is already recent.**
  - A memory class keeps its last 64 kept runs (`MAX_RUNS`, `crates/js-sizing/src/profile.rs:20`).
    The oldest is dropped when a new one comes.
  - Each run is weighted by `2^(−age/6 h)`, from the age of its end (`HALF_LIFE_MS`,
    `profile.rs:22`; the weight at `profile.rs:703`).
  - No all-time average is kept.
- **The read was not recent.** Before step D the charge took the 90th percentile by run
  (`by_run_p90`, `profile.rs:698`), not the mean. It stays in `js-sizing` for the held-out checks and the
  prediction, and charges no host.
- **So the change is in the read.** `ClassCurve::at(age)` (`crates/js-sizing/src/class_curve.rs`) gives a job its curve: the
  weighted mean by run over the population of section 1, the runs that reached each point, a run that ended not counted
  there. (`ClassCurve::at_ended0` keeps the earlier reading, a run that ended counting 0 and conditioned on the job's age,
  for the recorder alone.) It reads the runs' own series (`RunCurves`, kept beside the profile), not the profile's slots,
  for two reasons:
  - `Profile::slot_mean` weights each run by its weight times the time it covers in the slot;
  - it does not depend on the job's own age.

  The CPU curve now reads the same function, with CPU's units.

**Why a weighted mean, not the last `n` runs.** The owner named both.
- The weighted mean has no cliff: no run leaves all at once.
- A class that runs often fills its 64 runs in about 1.5 hours (INFERRED). The weights then barely
  matter, and the mean follows the class within the window.
- A quiet class forgets its old runs smoothly. A last-`n` would keep them however old they are.
- A class with one run is charged that run, either way.

**A long-tailed class** has many small runs and a few very large ones. It is charged less than its
large runs hold, because under a mean each large run counts only at its weight.
- Once a large job reports, `h_j` charges it what it holds, for as long as it is predicted to run.
- Before its first report, and for growth past its report, the prediction is wrong and swap is the fallback until the
  job's next report raises its charge.
- This page adds no margin for it. That is the owner's rule.

### 3.2 The unit: a mean of point maxima
- **What the store keeps.** For memory the agent sends at most 128 points of a power-of-two number of seconds, and when a run
  outlasts them neighbouring points are combined in pairs by their maximum ([agent-wire.md](agent-wire.md),
  `JobResult.memory_series`). A class keeps those series of its kept runs (`RunCurves`, a store row of kind `r`) and brings
  each run to its period by the same pairing, never by interpolation ([curve-sum.md](curve-sum.md), section 2). The 2 s slots
  of the first 128 s and the spans of 32 s after them (`crates/js-sizing/src/tail_spans.rs`) are what the profile keeps; they
  convert an old class's runs into series when the class has none (section 6 of that page) and feed the held-out checks.
- **So the curve is a mean of point maxima.** It is above the second-by-second mean by the variation inside one point.
  The difference is nothing for a run of 128 s or less (one-second points) and grows with the period of a longer class: a
  class of runs of twenty minutes has points of 16 s.
- **This page accepts that unit.** The maximum is the safe side of a charge that has no margin.
- **The size of the difference is not measured.** Step A's records measure the sum against the readings, which is the figure
  that matters.

### 3.3 Which runs are learned
- **Every success with a whole memory series is learned** into its class's memory runs, whatever
  slowed it: a run whose host's CPU was contended, whose CPU was held, or whose memory went to swap
  is kept as its series recorded it (READ: `check_class` in
  `crates/js-sched-placer/src/sizes_profile.rs` passes the memory profile `clean` for every
  success). The series is the job's non-file memory in RAM (`memory.current` less its page cache
  and reclaimable slab: `crates/js-agent/src/crun/memory_series.rs`); what the job pushed out to
  swap is not in it. So a run that went to swap is learned below what it held, by what it had in
  swap (READ; counting it is left to a later change). The rule `out.learned = clean | raises`
  (`profile.rs:299`), which keeps a slowed run only when its mean is above the class's level,
  is the CPU profile's: a run slowed by contention used less CPU a second than it needed.
- **A run that failed or was ended is not learned:** an exit other than 0, a wall limit, a failed
  input, a cancel (a build that timed out cancels its actions), a kill at its own memory limit and a
  stop for its host's memory (READ: `run_of` in `crates/js-sched-placer/src/sizes.rs`). Such a run
  was cut short. Counted as 0 after its end, it would lower the mean for the very runs that were
  the largest. A kill and a stop for host memory still give the flat ring a sample of what they
  held.
- **Measured.** Step A counts the runs not learned, per class.

### 3.4 The flat figure: the mean of the last 32 peaks
- **Where a flat figure is used.** It is the charge per job wherever there is no curve:
  - a class with no kept run;
  - a Mac whose agent predates the `compressor` field (section 3.6).

  A judged host never read since the job service took it up is not among them: it is judged by its
  sum with no host term, its jobs' terms and `L` alone, until its first reading. A judged host whose
  reading is older than `FRESH_MS` keeps its last reading (decision 10).
- **The figure.** For the job's own class it is the plain mean of the class's ring of its last 32 peaks (`RING`,
  `crates/js-sizing/src/summary.rs:66`). This is the owner's "keep the `n` most recent", with
  `n` = 32. A class with no peaks of its own is charged the larger of another class's 90th percentile and its mean (below). One exception: a job whose memory chain ends, before any curve, at a class that kept no run but whose runs measured a memory figure is charged the largest of that class's ring, not its mean
  (the bullets "When the profiles' bound drops a class" and "What changed" of section 6, step G).
- **A job's target class.** A job whose client sends a history key (`JobSpec.history_key`) and a
  `size-class` label has a target class: the class the label names, under the same client and
  platform, when that is not its own class (`target_key_of`,
  `crates/js-sched-placer/src/sizes_target.rs`). A build farm sends each action's history key as
  its target, its kind and its output path, and its label as its target and kind, so the target
  class holds the runs of the action's sibling actions: every action of its target and kind. Every
  run is taught to it as to the job's own class, its peak to the ring and its series to the kept
  runs.
- **A class with no kept run of its own** is charged its target class's rows when the target class
  has a kept run (step G), and its flat figure only when neither has.
- **A class with no peaks of its own** takes, from its target class's ring, else its fallback
  class's (its kind's), else its client class's ring, each only below the most memory a host has,
  the larger of the nearest-rank 90th percentile (the `ceil(0.9 x n)`-th smallest) and the plain
  mean of the ring's last 32 peaks, with no margin (`Summaries::stand_in_memory_charge`, through
  `stand_in_figure`). The mean can be the larger: 29 peaks of 1 GiB and 3 of 40 GiB give a 90th
  percentile of 1 GiB and a mean of 4.66 GiB. That is the mean charge's flat figure
  (`mean_memory_under`, `crates/js-sched-placer/src/sizes_mean.rs`); a class's own ring gives its
  mean. The flat booking (`size_of`, `crates/js-sched-placer/src/sizes.rs`), which a host that is
  not judged books, does not read the target class: it takes its own class's peaks, else its
  fallback class's figure (the larger of the 90th percentile and the median, each with the margin),
  else its client class's, else the cold memory ([sizing.md](sizing.md), 7.8).
- **A class whose runs were cancelled or lost** after their memory was measured has a lower bound,
  the most one of its last 32 runs held before it ended so, peak plus swap peak, with no margin
  (`memory_lower_bound`, `crates/js-sizing/src/summary.rs`). Such a run adds nothing to the ring or
  the kept runs. A class with no sample but a bound has measured its memory (`measured_memory`,
  `crates/js-sched-placer/src/sizes_mean.rs`), so a class that kept no curve and has one ends the
  chain, and a job with no curve before it is charged the most the class measured, the larger of
  its largest sample and its bound (`Summaries::max_memory`). A job of the class is charged at
  least the bound: a term whose largest figure (its curve's largest point, else its flat figure)
  is below it is the bound, flat, for the job's life (`at_least_bound`;
  [sizing.md](sizing.md), 7.7, "A run cancelled or lost").
- **A key never seen,** with no fallback or client class, is charged the server's
  `cold_memory_bytes`.
  - This is the only figure in the charge that is not measured use. It is a guess for a class with
    no history.
  - The class's own runs replace it after its first run.
- **One bound is kept.** A figure at or above the host's memory books the whole host (`OverCap`,
  `crates/js-sizing/src/run.rs`). That is a limit, not a margin.

### 3.5 The limit `M`, and why it is not a margin
- **What `M` is.** `memory_schedulable_percent` (100 on the farm) of the memory the agent reports.
  The package no longer sets a cap on the jobs' slice, so the agent reports the host's `MemTotal` and sends no
  `memory-cap-bytes`. Before, it reported the slice cap `MemoryMax=85%`, 219,119 MiB on these nodes (MEASURED, in
  every refusal line); the figures below are from that time.
- **What the 15% outside the slice holds** (MEASURED: read on the five nodes, 2026-12-12):
  - The system slice held 40 to 66 GiB of file cache, most of it tierstore's local cache.
  - Tierstore's local cache served about 100% of the build's file opens.
- **What the cap prevented.** Without it, the jobs could grow into that cache. Tierstore's reads
  would then go to disk, as the compiler's files did on 2026-12-05 (INFERRED).
- **zswap does not use the 15%.** It charges compressed pages to the slice's own memory (kernel
  cgroup v2 documentation).
- **zswap in the reading.** A page in zswap holds a swap slot, so it counts in the swap in use at
  its whole size, and its compressed copy counts in the non-file memory. The reading counts that
  compressed copy twice (INFERRED from the kernel's accounting, not measured): it errs towards
  refusing, by at most the size of zswap's pool. That is the reading of an agent that sends no `jobs_memory_bytes`; that figure
  is the actions group's own, in which a page in zswap counts once, and the host term reads it when it is there.
- **So the cap was a kernel limit that protected the storage cache, and it is removed.**
  - Rule B14 allows no memory limit on the jobs or their slice: the kernel ended a job at `memory.max`
    although the host had swap left.
  - Placement does not charge that cache. The non-job reading `N` is non-file memory: `MemTotal` less
    `MemFree`, less the page cache that is not shared memory (`Buffers + Cached - Shmem`), less the
    reclaimable slab, less what the jobs hold (`crates/js-agent/src/usage/host.rs`,
    `crates/js-agent/src/usage/sampler.rs`). The 40 to 66 GiB of file cache is page cache, so it is not in `N`.
  - When the jobs press the host's memory, the kernel reclaims that cache like any other page cache, except
    what the `MemoryMin=` of its cgroups protects: on the build hosts `system-tierstore.slice` keeps 9.4 GiB
    and `system.slice` 8.75 GiB (MEASURED, below). Past those floors tierstore's reads go to disk, as the
    compiler's files did on 2026-12-05 (INFERRED).
  - OOM scores and floors, measured on the ten build hosts on 2026-12-28: `tierstore@a.service`, `js-agent-crun.service` and `hostkeeper.service` run with `OOMScoreAdjust=-900`, `systemd-journald` with -250 and `ssh` with 0; `system.slice` has `MemoryMin=` 8.75 GiB and `system-tierstore.slice` 9.4 GiB. The js-agent package sets neither: its unit has no `OOMScoreAdjust=` and its slice drop-in only the agent's `MemoryMin=512M`, so the -900 of `js-agent-crun.service` and these floors come from the host's own setup outside this repository (hostkeeper's host setup is the likely source; this page has not checked it). A job runs with `oom_score_adj` 0 (`crates/js-contain/src/oci/spec.rs`).
  - `M` is then a limit on what placement books, not a kernel limit.

### 3.6 Macs
- **How a Mac is judged.** It has no jobs' slice and no reading in placement of a cap. Its agent reports whether
  macOS's memory compressor and its swap are active, as `compressor` in its hello
  ([agent-wire.md](agent-wire.md), [capabilities.md](capabilities.md)): true when
  `vm.compressor.config.compressor_active` and `vm.compressor.config.swap_active` both read 1, false when it read
  both and either is 0, absent when it could not read them. A Mac that reports it is judged by memory curve, as a
  Linux host that reports a cap is, and is charged by the mean charge when it is true. A Mac that reports it false
  is refused every queued job as `memory-no-swap`. **A Mac whose agent predates the field** reports nothing, is not
  judged, and keeps the flat sum test: the sum of its jobs' flat figures against the memory it reports
  (`room.rs:288-303`). The flat booking that test sums keeps its margins (section 4, "Still to remove").
- **MEASURED: the compressor's state on the four farm Macs** (read 2026-12-14, macOS 27.2.1, as an unprivileged user):
  - `sysctl -n vm.compressor.config.compressor_active vm.compressor.config.swap_active` read `1` and `1` on all four.
  - `vm.compressor.config.compressor_present` and `swap_present` read 1.
  - `vm.compressor_mode` does not exist there (unknown oid), so the agent does not read it.
  - `vm.swapusage` read `total = 0.00M used = 0.00M free = 0.00M (encrypted)`. macOS creates swap files on demand
    (`vm.compressor.swapper.swapfile_limit` 100, `swapfile_size_max` 1 GiB), so a total of 0 is not a host without swap.
  - No Mac with the compressor or its swap off was found. macOS's own controls of them are boot arguments, not seen
    on the farm.
- **Its charge.** The same rows as a Linux host, in place of the flat figure with margins (section 4).
- **When the prediction is wrong** (INFERRED, from Apple's documentation of the memory compressor
  and dynamic swap):
  - macOS compresses inactive memory in its compressor first.
  - Past that, it writes to swap files on the system disk, which it creates as needed.
  - The cost is a slowdown, and nothing in our code ends a job.
  - This page does not claim what macOS does if its system disk fills.

### 3.7 What is kept, and why each is accounting
Each is a measured or booked figure, with nothing added.
- **The job's own report, `h_j`** (`JobTerm::reported`, `crates/js-sizing/src/host_sum.rs`).
  It is what the job holds.
  - Before step D it raised the charge at all 120 slots. That charged a job its report for up to half an hour after its
    class said it would have ended, which is a margin.
  - Under this page it raises the job's term to the report at every offset up to the job's predicted end (its curve's
    end), never past it: the charge holds what the job holds for the time its class says it runs, and no longer. A report
    below the curve leaves the curve, so it lowers nothing.
- **`h`, the host term** (`HostCharge`, `memory_sum.rs`). It is measured from the reading (MEASURED: median 13 to 21 GiB
  per node for the residual that `h` replaced), signed, and faded.
- **`L`, the other leases.** It is the figure the scheduler booked for them (MEASURED: 0 in every
  12-11 line).
- **The walk's own placements.** A job placed in this walk joins the sum at once, by its curve from age 0, so
  the walk does not place twice into the same room.
- **`FRESH_MS`** (15 s, `crates/js-sched-placer/src/memory_shadow.rs`). It is an age bound on
  each job's report `h_j`, and on the reading of a host the walk does not judge (the shadow's
  counts). It adds no memory. A judged host's reading has no age bound: it stands until a newer one
  comes (decision 10).
- **The look-ahead, as a mean forecast.**
  - A job's age is a fact. The mean of what its class held at each later age is the expected use.
  - Most of today's refusals are ahead (section 2). So the look-ahead stays, over the whole horizon of the
    sum, and only its figure changes.
- **Ended runs are left out.** Each point is the mean of the runs still running there, so a run that ended never counts 0
  after its end (an earlier reading counted it 0; [curve-sum.md](curve-sum.md), section 8). That is the expected value
  while the job runs, not a cushion.
- **The store's `n` and half-life, 64 runs and 6 h.** This page does not change them. Step A's
  measurement can tune them later.
- **`memory_schedulable_percent`.** It is the one setting of `M` (rule B14), and the farm's value is
  100.

## 4. What is removed

Each item charges more than the jobs used. The line numbers are on main when this page was written.
The sizes are from the 12-11 refusal lines unless marked.

**Deleted from the charge in step D** (the charge of every judged host is the mean charge, and none of these is read
by it): the 90th percentile by run, the memory margin, the thin-class largest run, the class live floor, the report at
every slot, the largest of the ages a slot covers, and the cap at flat. Their entries below say where they were. The
90th-percentile curve (with its margin) stays in `js-sizing` for the prediction's memory and the held-out checks, and charges
no host; backfill's end reads the class curves ([curve-sum.md](curve-sum.md)).

**Still to remove, for a later step**, because they shape the flat booking (which a host not judged, the store and a
queued job's stored booking still use) or the held-out check: the flat 95th percentile, returning mode and largest
sample; the 256 MiB round-up and the 1 GiB minimum; the fallback median with margin; the kill floor and raise-only;
and the percentile in `remaining_max`.

**The 90th percentile by run**
- **Where (READ):** `profile.rs:681-701` (`p90`, `by_run_p90`); read at `memory_curve.rs:156-162`
  (`held_at`) and `:239-264` (`ahead`).
- **What it does:** charges each slot ahead the weighted 90th percentile of the runs that reached
  the job's age.
- **Size:** the charge less the reading has a median of 101 to 126 GiB per node (MEASURED). That
  covers this item and the items below; the log does not split it between them.

**The memory margin, x1.2 + 128 MiB**
- **Where (READ):** `summary.rs:69` (`SLACK`) and `:99-103` (`sized`); applied at
  `memory_curve.rs:88` and `:160`, and in the flat figure.
- **What it does:** makes every curve figure and flat booking the sample, plus a fifth, plus
  128 MiB.
- **Size:** at most about a sixth of the jobs' charge, plus 128 MiB per job: about 33 GiB of the
  198 GiB median (a bound, INFERRED).

**The thin-class largest run**
- **Where (READ):** `memory_curve.rs:171-181` (`figure`: `top[slot]` where fewer than
  `MIN_SLOT_RUNS` = 4 runs reached the slot; `profile.rs:29`).
- **What it does:** charges a slot reached by one to three runs the largest of them, with the
  margin.
- **Size:** not measured. Under this page, one to three runs give their weighted mean, by the same
  function as any class.

**The class live floor** (superseded: deleted in step D; the class curve no longer reads runs by the job's age either,
[curve-sum.md](curve-sum.md), section 3)
- **Where (READ):** `memory_room.rs:270-282` (`tail_at_least`) and `:407` (`class_floor`).
- **What it does:** from 128 s on, charges every job of a class at least the most that any live job
  of the class, at least as old, holds now.
- **Size:** it set 18.9% of the top five jobs' charges, at about 2.8 times what they held
  (MEASURED).

**The report at every slot**
- **Where (READ):** `memory_room.rs:250-254` (`held_at_least`).
- **What it does:** charges a job its report at all 120 slots, even after its class says it will
  have ended.
- **Size:** not split in the log. It is replaced by `h_j · s_j(k)`.

**The largest of the ages a slot covers**
- **Where (READ):** `memory_curve.rs:257-262` (`ahead`, with `covered` at `:304`).
- **What it does:** gives a slot that covers several ages the largest of them.
- **Size:** part of the growth charge ahead. 97.4% of refusals are at a slot ahead (MEASURED).

**The cap at flat, `min(flat)`**
- **Where (READ):** `memory_curve.rs:88` and `:160`.
- **What it does:** cuts a curve figure to the flat booking.
- **Size:** it lowers a figure, but to a number with margins. It goes once flat is a mean.

**The flat 95th percentile, returning mode and largest sample**
- **Where (READ):** `summary.rs:48` (`PEAK_PERMILLE`), `:253` (`returning_max`) and `:551-560`
  (`peak_memory`).
- **What it does:** makes the flat booking 1.2 times the largest of three figures, plus 128 MiB:
  the 95th percentile of the last 32 peaks, the returning heavy mode, and the largest held sample.
- **Size:** 0% of the Linux top-five charges (MEASURED). It is the whole charge on the Macs.

**The 256 MiB round-up and the 1 GiB minimum**
- **Where (READ):** `summary.rs:8` (`MIN_MEMORY`), `:522-529` and `:558`.
- **What it does:** rounds the flat booking up to 256 MiB, and makes it at least 1 GiB.
- **Size:** up to 256 MiB per job, and up to 1 GiB for a small job (a bound).

**The fallback median with margin**
- **Where (READ):** `summary.rs:572` (`median_memory`); used at `sizes.rs:520-530`. The flat
  booking now reads the larger of the fallback class's 90th percentile and its median there
  (`stand_in_memory`, [sizing.md](sizing.md), 7.8).
- **What it does:** gave a class with no peaks 1.2 times its fallback class's median, plus
  128 MiB, rounded up. The flat booking now gives it the larger of that figure and the
  same figure with the fallback class's 90th percentile in place of its median
  (`stand_in_memory`); the mean charge's flat figure for a class with no peaks is the larger of
  the 90th percentile and the mean of the other class's peaks, with no margin
  (`stand_in_memory_charge`).
- **Size:** not measured.

**The kill floor and raise-only**
- **Where (READ):** `summary.rs:17-23`, `:434-455` (`record_kill`) and `:470-485`; `key_floor` at
  `sizes.rs:511`.
- **What it does:** a kill raises the class's floor for days. A second kill makes the class
  raise-only for 7 days.
- **Size:** not in the 12-11 data. Nothing is ended on purpose now, so a kill no longer raises the
  charge.

**The percentile in `remaining_max`**
- **Where (READ):** `memory_curve.rs:209` (`remaining_max`); `remaining_p90s` in `profile.rs`.
- **What it does:** feeds only the held-out check and its counters, not placement.
- **Size:** none on placement. Step A's measurement replaces the check.

**The pooled reserve of this page's first draft**
- **Where:** earlier commits of this pull request.
- **What it did:** added κ, `U`, `X_c`, and a refusal on a memory stall.
- **Size:** it was a reserve under another name, so it is dropped.

## 5. What the change does

### On the 12-11 kind of load (INFERRED from the measured figures)
- **The charge falls towards what the jobs held.** The 12-11 nodes had 101 to 126 GiB of room per
  node at the median refusal pass, counted by the owner's rule.
- **How much more is placed is not known** before step B's shadow:
  - the CPU curve refuses many of the same passes;
  - the mean still charges growth ahead.

### On the 2026-12-05 burst (INFERRED, from the figures of `crates/js-sched-placer/src/memory_outgrown_tests.rs`)
- **The figures.**
  - The test's class charges a new job a mean of 7,194 MiB at its tail.
  - The host reads 145,781 MiB of a 219,119 MiB limit, so the room is 73,338 MiB.
- **The mean placed the whole burst** before step E. With no class floor, each compile was charged
  its mean row, so the walk could place all ten of the burst in one pass: 10 x 7,194 = 71,940 MiB.
  Under step E each placement joined the host by its remaining row (7,706 MiB from slot 0), so
  the walk placed nine. Since step F the row is 9,592 MiB from the job's 128th second, what the
  long runs held there once the short ones had ended, so the walk places seven. Under the sum
  ([curve-sum.md](curve-sum.md)) the reading fades out of the sum over 62 s, so what limits the burst is the class's curve at
  the seconds the jobs hold most together: 30 jobs at 7,194 MiB (215,820 MiB) fit the 219,119 MiB, the 31st does not
  (`memory_outgrown_tests.rs`, `thirty_jobs_of_the_class_are_placed_each_charged_its_curve_from_age_0`). The sum places
  more of such a burst than step F did, and the reading and swap carry the rest.
- **The overshoot is larger than swap.** On the farm those compiles grew to 19 to 22 GiB. Ten at
  20 GiB is about 128 GiB above the charge, more than a 64 GiB swap file.
- **On a node with swap:**
  - the slice reclaims into zswap, and the jobs slow down;
  - pages zswap cannot keep go to the swap file;
  - if the host's memory and swap both run out, the kernel's host-wide OOM killer ends a job;
  - the host stays up.
- **The charge with margins placed four** (the test before step D). What held it there was the class floor, which is
  a margin this page removed.
- **Only a margin would hold such a burst:** an upper percentile or a floor. The owner removed both.
  The class learns from these runs, and the next burst is charged their mean.
- **The test changed.** `memory_outgrown_tests.rs` asserted the margins. Steps C and D replaced its
  assertions with the mean's figures, and those pull requests say so. The test is not deleted.

**This is the cost of the decision, stated so the owner sees it:**
- a class that suddenly grows past all its runs is placed by its old mean;
- zswap, not the charge, carries the difference;
- the bound is the host's memory and swap, with zswap's compressed pages inside the memory.

### The engine compiles that went to swap (MEASURED: the job store and a build host's memory, 2026-12-30)
- Eight engine compiles were placed on one build host within a minute, each charged its class's curve. Each then held far
  more than its curve: one held 27 GiB against a 10 GiB curve.
- Sixteen minutes later the host had 210 GiB booked, 176 GiB resident and 57 GiB in swap.
- The jobs' reports said what they held, but a report counted in full only now and faded to the curve over 62 s, so
  60 s ahead the host's sum read the compiles at their curves again, and the walk kept placing onto memory the compiles
  still held. Swap took the difference, as a planned margin would.
- **Now:** a job's fresh report holds its term at the report up to its predicted end, so a compile at 27 GiB on a 10 GiB
  curve is charged 27 GiB at every offset a queued job is tested at until its class says it ends. The walk places onto the
  host only what fits beside what the compiles hold. The tests are the cases of a report held to its predicted end
  (`js-sizing`'s `own_reading`, the engine's `memory_own_reading_tests`, and the Mojo port's). The replay of that window
  (`placement.engine.runs.gz`, [placement-replay.md](placement-replay.md), section 6) holds the placer to the three
  hosts the window's runs filled most with a stand-in reading of the memory outside their jobs; the placer before this
  change kept them under their memory there too, so the part guards against a placer that packs past them and does not
  show the swap itself. On the replay's night and incident parts the placer before this change stood above capacity
  for 310 and 110 host-seconds; with it, for none ([placement-replay.md](placement-replay.md), section 5).

## 6. Order of work

The order: measure first, then a shadow, then switch one node at a time. Each step is its own pull
request, and the tests come first in each step.

### Step A. Record predicted against held, with no decision changed
Built, and replaced by the recorder of the memory sum (`crates/js-sched-placer/src/recorder.rs`). The first records
kept the mean rows by slot and the per-job rows; they are gone, with their histograms.
1. **Per host, per offset.** The offsets are now, 60 s, 300 s and 900 s ahead.
   - At each walk, the recorder keeps the total of the host's sum for those offsets, with the time each is for, for CPU
     and for memory, by two definitions: `survivor` (the sum placement reads: each point the weighted mean over only the
     runs that reached it) and `ended0` (the earlier reading, a run that ended counting 0, kept for this measure only).
   - When a reading at or after that time comes, at most 15 s after it, it records the reading against the prediction.
   - It counts only a prediction with no placement on the host since it was made, and no job the walks found there that
     it did not know. So the reading has no jobs the prediction did not charge.
2. **Exported on `/metrics`, for each host, resource, offset and definition:** the signed error sum
   (`js_host_sum_prediction_error_signed_sum`), the absolute error sum
   (`js_host_sum_prediction_error_abs_sum_total`) and the pair count (`js_host_sum_predictions_total`). The mean error is
   the sum over the count. The per-job series is not kept.
3. **A store dump, read once.** It gives the span maximum less the span mean, by class and slot
   (section 3.2), and the runs not learned (section 3.3).

**Tests first.**
- A scripted curve and reading. The recorded pair equals the figures exactly.
- A placement since the prediction excludes the pair.
- A reading older than 15 s past the moment records nothing.

**What a bad result looks like.** The mean signed error is positive and large in the near offsets. Then the sum
predicts too low, and swap pays often.

### Step B. Shadow the mean charge beside today's
Built, and removed in step D. The memory shadow (`memory_shadow.rs`) computed `H(k)` by section 1 beside today's. For
each pass it logged sooner, later or same, and what would have been placed. With no other charge left, the log line
of the comparison is deleted. The shadow's counts remain, now of the mean charge alone
(`js_memory_remaining_max_*`, [memory-over-time.md](memory-over-time.md), section 2).

**Tests first.** Each fails on today's code.
- A job is charged exactly its mean row: no x1.2 and no +128 MiB (its remaining row since step E).
- A class-mate's higher live report does not raise another job's charge.
- A job above its mean row is charged its report at slot 0 (its remaining row since step E).
- A job's report is not carried past its class's last run: `h_j · s_j(k)` falls to 0 when every
  run has ended.
- A class with two kept runs is charged their weighted mean, not the larger.
- In the population, a run that ended before a slot is left out there, not counted 0. A job's charge
  at each point ahead does not change as it outlives shorter runs.
- A slot that covers several ages takes their mean.
- A flat figure is the mean of the ring.
- A key never seen takes `cold_memory_bytes`.

### Step C. Switch one node at a time, only where swap and zswap are on
- **Swap and zswap come first.** The operator turns on swap (a 64 GiB file) and zswap (lz4), one node
  at a time. That rollout is outside this repository.
- **Which hosts take the mean charge.** The agent reports the host's swap size and whether zswap is
  on, as new optional fields of its hello (additive).
  - A host judged by curve takes the mean charge only when it reports both.
  - So each node switches when its own swap is on, and no setting is added.
  - A node whose root disk cannot hold the swap file does not switch until it can.
- **The first node.** Steps A and B are read there for a working day under load before the second
  node switches. Its memory pressure `full`, its swap-in rate and its kernel log are read too.
- **Stop conditions.** On a switched node, switching stops on any of:
  - a kernel OOM end of a job;
  - memory pressure `full` that stays high;
  - late agent heartbeats.
- **Going back.** The release before is run. No job is ended. A node whose swap facts are taken back is, since step
  D, refused every queued job as `memory-no-swap`, not charged with margins.
- **The deletions moved to step D.** Step C kept today's charge on a host that reports no swap. The removed terms of
  section 4 are deleted in step D, with `memory_outgrown_tests.rs` changed to the mean's figures.
- **The Macs come last** (section 3.6), in step D.

### Step D. The Macs, and the charge with margins deleted
Built (the change after komira-ai/jobscheduler#1474).
- **The Macs.** A Mac's agent reports `compressor` in its hello (section 3.6). A Mac that reports it is judged by
  memory curve, and is charged by the mean charge when it is true.
- **One charge.** Every judged host is charged by the mean charge. A judged host whose hello reports no swap behind
  its jobs (Linux: `swap-bytes` above 0 with `zswap` on is the swap; Mac: `compressor` true) is refused every queued
  job as `memory-no-swap`, with the swap facts its agent stated (in its hello or a heartbeat since). No margin takes the place of swap. A host that
  reports no cap (Linux) or no compressor fact (Mac) is not judged, and books flat as before.
- **Deleted from the charge** (section 4): the 90th percentile by run, the margin x1.2 + 128 MiB, the thin-class
  largest run, the class live floor, the report at every slot, the largest of the ages a slot covers, and the cap at
  flat.
- **Deleted with them:** the memory shadow's per-slot projection of each host with those terms and its metrics
  (`js_memory_curve_placements_total`, `js_memory_curve_sooner_milliseconds_total`,
  `js_memory_curve_on_admitted_shadow_refused_total`, `js_host_memory_projected_bytes`,
  `js_host_memory_projection_checks_total`, `js_host_memory_projection_low_total`,
  `js_host_memory_projection_short_bytes_total`) and their log lines; step B's log line of the mean charge against
  today's. The `js_memory_remaining_max_*` families and `js_host_memory_remaining_max_bytes` keep their names and now
  count the mean charge against the flat booking. A placement's prediction `host_memory` is the walk's mean charge of
  the host.
- **What stays for later** (section 4, "Still to remove"): the flat 95th percentile and returning mode, the 256 MiB
  round-up and 1 GiB minimum, the fallback median with margin, the kill floor and raise-only, and the percentile in
  `remaining_max`, because they shape the flat booking or the held-out check.
- **Unchanged:** `--memory-curve-hosts` and `--placement-curves` choose which hosts are judged. The class checks gate
  nothing.

### Step E. Charge the jobs on a host over the rest of their lives
Built (komira-ai/jobscheduler#1486), and replaced by the sum ([curve-sum.md](curve-sum.md)): its `r_j(k)` rows are gone.
- **Why.** On the farm a host's Mojo compiles, placed minutes apart, grew 46 GB past what they were
  charged. Each was charged what its class's runs held at each age ahead, the runs that ended
  counting 0. A slot did not see the growth still to come after it, so the walk booked again room
  the compiles were still to grow into. The 120 slots already reach every age (the last is
  open-ended), so the fault was the figure, not the horizon.
- **What changed.** A job on a host is charged `r_j(k)` (section 1) in place of `m_j(k)`. A queued job is
  still tested by `m_j` (until step H). No margin, cap or kill is added.
- **The cost.** In a model of a class of compiles of 20 to 50 minutes growing to 12 to 20 GiB, placed
  as the walks place them on a 219,119 MiB host (INFERRED, not measured), a host held at most 10
  to 13 such compiles at once in every case modelled, where the mean row let it reach 21.
- **Replaced by step F:** each run's most from an age to its end, charged at every slot before.

### Step F. Charge each job what it holds at each age ahead, not its later peak at every slot
Built (komira-ai/jobscheduler#1490), and replaced by the sum: it charged, at each age ahead, the mean of only the runs still
running there. The sum first counted an ended run 0 and conditioned the job on its own age, and now reads the runs still
running at each point again, as a curve of the class ([curve-sum.md](curve-sum.md), section 8).
- **Why.** Step E charged each job on a host, at each slot, the most its class's runs still held from
  then to their ends. A compile holds about 5.8 GiB for most of its life and 10 GiB in its last
  three minutes, so each was charged its 10 GiB from its start, and a host's slot summed the late
  peaks of compiles that reach them at different times. The farm's Linux nodes refused jobs while
  they held far less than they counted: one refusal line read `counted 214704MiB ...
  reading=104829MiB`, and at the replayed samples below the count was 1.3 to 1.6 times the reading.
- **What was measured** (MEASURED: the job service's ended runs from 16:40Z to 21:40Z on 2026-12-15,
  each with its memory series, class and start; the walk's charge replayed every 30 s on each of the
  five Linux nodes, 3,000 samples, against the placer's own recorded charge at each placement: means
  within 1% on every node, single placements within about 10 GiB). At the 160 to 215 samples per
  node when a node's charge was within 3% of its limit, it counted 214 to 216 GiB and its reading
  showed 134 to 162 GiB. The gap of 53 to 81 GiB was:
  - 12 to 16 GiB of growth the node's jobs together went on to make: charged rightly;
  - 68 to 72 GiB of each job's later peak charged at once, though the jobs reached their peaks at
    different times and the node never held them together;
  - 1 to 6 GiB of curves above what the runs went on to hold, on the jobs charged by their class's
    runs, and −6 to −32 GiB on jobs whose class had kept no run yet: they were charged their flat
    figure, below what they held, and the reading carried the rest;
  - under 1 GiB of jobs placed and not started; the residual is on both sides and makes no gap.
- **What changed.** At each age a slot covers, `r_j(k)` counts only the runs still running at that
  age, by their mean of what they held there, and the slot takes the largest of its ages (section
  1). A run that ended counts nothing there, as in step E, but no longer lowers what the runs still
  running hold. No margin, cap or kill is added, and a queued job is still tested by `m_j` (until
  step H).
- **What it does to the measured nodes** (MEASURED, the same replay). On the jobs charged by their
  class's runs, the most the charge held a node's jobs to at once was above what they went on to
  hold at their fullest in 92% of the samples, by 7 GiB on the mean (step E: 98%, by 42 GiB; the
  mean row: 63%, by 1 GiB). At the samples near the limit it would have counted 159 to 183 GiB
  where step E counted 214 to 216.
- **The two compiles that waited** 31 and 35 minutes for a node (`komira_bench_runner_main`,
  `komira_bench_q6_phases_main`; INFERRED: the placer's recorded charge at the placement nearest
  their queue time on each node, less the replayed difference of the two rows). Step E's charge
  there was 186 to 214 GiB of the 214 GiB the nodes book; this one's was 127 to 156 GiB, and left 49 to
  78 GiB beside each compile's own mean row on every node. In 7 of the 10 cases the node then held at
  most what it projected; in the other three it held 3, 7 and 30 GiB more, the 30 GiB of a job
  whose class had kept no run, charged its flat figure under either rule.
- **A class of short and long runs.** Where most of a class's runs end early and a few run long,
  a job past the short runs' end is charged what the long runs hold, not their share of the class:
  in the placer's model of eight 20 s runs of 2 GiB and two that then hold 46 GiB to 120 s, a host
  of 191 GiB takes four jobs, where step E took eighteen. Step E's own case (the next point) is
  the reason: jobs of one class on one host tend to run alike, and there thirteen full compiles
  were charged as if half of them would end short. A job that does end short leaves the host at
  the next walk with its charge, so the jobs behind it wait only as long as the short runs last;
  one that runs long was charged what it then holds.
- **Step E's case still holds.** In its model of a class of short and full compiles, the thirteen
  compiles still refuse a fourteenth, now at slot 89 (928 to 960 s ahead, 218,045.5 MiB counted
  with the residual and its 8,934 MiB mean row) where step E refused it at slot 0 (241,725 MiB),
  and six still take one (`crates/js-sched-placer/src/memory_rest_of_life_tests.rs`).

### Step G. Charge a job of a new action by its target's runs
Built (the change after komira-ai/jobscheduler#1490). Kept by the sum: the target class's curve stands for a class with no run.
- **Why.** The build farm's client names each action's history by its target, its kind and its
  output path (komira-ai/jobscheduler#1487 had shown one key of a target and kind mixing a target's
  library compiles with its test compiles). So the first runs of every action are of a key that has
  kept no run, and such a job was charged its flat figure at every slot: its kind's mean, which
  mixes every target's compiles of the kind, most of them small (section 3.4).
  - MEASURED (the job service's log, 2026-12-16, ten minutes from 15:15Z, read by the operator): the
    jobs charged `by=flat` were charged 3,112 to 6,119 MiB and held 9,321 to 15,974 MiB. Two keys of
    one target at one moment were charged the same figure, the kind's. A job charged by its class's
    curve was charged 11,699 MiB and held 10,505 MiB.
  - MEASURED (read on the nodes, 15:19Z to 15:24Z): four Linux nodes had filled or nearly filled
    their 64 GiB swap, one at memory pressure `full` 95%, and placements on them stopped.
- **What changed.** A job whose client sends a history key and a `size-class` label has a target
  class (section 3.4). Every run is taught to it: its peak to its ring, its memory series to its kept
  runs. A job whose own class has kept no memory run (and measured no memory figure: the bullet
  "When the profiles' bound drops a class" below) is charged its target class's rows as if they
  were its class's, each point the larger of the largest, over the lengths the target's runs reach past it, of the 90th
  percentile over the runs at least that long, and the largest weighted mean the target's own curve gives there
  (`ClassCurve::stand_in_at`; the same for its kind's rows after them): tested by its mean row when queued (by its remaining row since step H), charged
  its remaining row on a host, its own report carried ahead by their share. Its flat figure takes the larger of its target class's 90th
  percentile and mean before its kind's (its target class's largest peak when that class ends its chain, as below). No margin, cap, floor or setting is added, and no new figure: the target's runs are what
  the job's sibling actions held at each age.
- **Why the target, not the kind.** The target and kind is the history key the client sent before
  it added the output path. It is the nearest history of a new action that has runs: the target's
  own compiles. The kind is every target's.
- **What it does to the farm's case** (`crates/js-sched-placer/src/memory_new_key_tests.rs`, a model
  with the farm's figures, not a measurement): a host that books 219,119 MiB, shows 16,445 MiB
  beyond its jobs, and is offered twenty coverage test compiles of one target, each a key that has
  never run, whose sibling actions held 15,360 MiB to their end. Charged the kind's mean of
  3,264 MiB, all twenty were placed, and they grow to 323,645 MiB with the residual, past the host
  and its swap. Charged their target's rows, thirteen are placed, which hold 216,125 MiB at their
  fullest. A running compile of a new key 310 s old holding 15,888 MiB is charged 15,888 MiB, not
  3,264 MiB.
- **The cost.** A target class is one class of the target's actions of a kind. A new library
  compile of a target whose test compiles are large is charged what the target's compiles held at
  its age, more than it will hold, until its own first run ends. That charges memory a job does
  not use, but it is measured use of the nearest history, not a margin.
- **Not changed.** A key whose own class has kept a run is charged by its own runs, whatever its
  target held, to where they end; past that, by its target's and then its kind's runs, as it is
  charged once it is that old (the bullet "When an action's own kept runs are its shortest" below). The flat booking (`size_of`), which a host that is not judged books, still reads the
  fallback class after the job's own; the prediction's memory (`memory_curve_of`) and step A's
  records read the job's own class.
- **Why the keys stayed flat for a day** (READ, see section 3.3): a run is learned only when it
  succeeds. A compile slowed by swap is learned as its series recorded it, but a compile cancelled
  when its build timed out teaches nothing. While the hosts were full, a large test compile could
  finish rarely, and its key kept no run. Its target class learns from every action of the target
  that finishes.
- **When a target's kept runs are its shortest.** A target whose actions run for the first time learns first from
  those that finish first. MEASURED (the job service's log, a node's journal and its jobs' memory groups): a target's
  coverage compiles had five kept runs, 56 to 99 s long and 3,987 MiB at the most, when a node began to take ten more
  of them. The target's curve ended with those runs, so each was tested as holding nothing after its second minute.
  All ten still ran 14 minutes after the last was placed and had held up to 17,995 MiB each. The node's jobs held
  131,210 MiB more than their curves said, and its swap filled. The kind's runs still running at 600 s had peaked at
  13,202 MiB on average, and a compile was charged by them only once it had outlived its target's runs, on the node by
  then. The kind's curve now follows the target's from where it ends, before the job is placed
  ([curve-sum.md](curve-sum.md), section 3; `crates/js-sched-placer/src/memory_short_kin_tests.rs`). Up to that end the
  target's short runs are still what a new action is charged, and past it the kind's mean, so an action larger than both
  is still charged less than it holds.
- **When an action's own kept runs are its shortest.** The same holds of an action's own class. Two build hosts thrashed
  (swap full, memory pressure stalls up to 95.6% of a minute) while the job service's own sums for them stood at 272.2 and
  272.8 GB now and 283.4 GB at their largest, 238 s ahead, of the 228.6 GB each books. Each ran five and more Mojo
  compiles placed within about 70 s of each other, sized by their own class's history, 737 to 806 s old and holding 12.6 to
  21.3 GB each. MEASURED from the gauges alone: 238 s ahead every reading's correction has faded to nothing, so the sum there
  is the jobs' curves, `L` and `N`, and each placement had been tested against those curves at every point of its own; a
  sum of them over what the host books means one of them rose after the placements were tested. INFERRED from the code
  (the log of those minutes was not read, and its placement lines carried no memory figure): a job read by its own class's
  curve was charged nothing past that class's longest kept run, and once older than it, its target's or its kind's curve
  at its age, else its flat figure for as long as it runs; a relearned curve or a larger `N` could add to it. A job read by
  its own class's curve is now read past that curve's end by its target's and then its kind's curve, before it is placed
  ([curve-sum.md](curve-sum.md), section 3;
  `crates/js-sched-placer/src/memory_own_short_tests.rs`). The cost: a job of an action whose own runs end early is
  charged its kin's runs from there, so fewer of them are admitted at once, as many as fit when each is charged what it
  will be charged on the host if it runs that long. A job that outlives every curve of its classes is still charged its
  flat figure for as long as it runs, which no placement tested. The line that logs a placement now says what it did to its
  host's sum ([curve-sum.md](curve-sum.md), section 7), so the next such host can be read from the log.
- **When a target class is empty** (READ). A target class has no kept run until the first run of
  one of its sibling actions ends with a whole memory series. A restarted server loads each target
  class as the last server wrote it (`a_restarted_server_keeps_the_target_class_s_memory_runs`,
  `crates/js-sched-placer/src/sizes_target_tests.rs`), so a restart empties none; a target that has
  never had a run learned since profiles were first kept is empty until one is. Its new keys are
  then charged their flat figure, raised by their own reports (step H).
- **A key whose runs are never kept** (READ). A key whose runs all fail, are cancelled or are ended
  keeps no run, so its jobs stay on its target class's rows for as long as that lasts, and on its
  flat figure, raised by their reports, when the target class has none either.
- **When a target class holds only coverage compiles** (MEASURED, the job service's log). A build farm
  names a coverage compile's target class by its target, its kind and its first directory (`cov/`),
  so it holds the target's coverage compiles alone. Every one of the 78 coverage compiles of one
  engine-sized target that ended in seven hours ended without success, so neither their keys nor
  their target class kept a run, and they were charged their kind's curve: 3.3 to 4.3 GB to their
  third minute, its last 64 runs being short compiles. They held 15 to 21 GB for 8 to 12 minutes;
  a build host took nine of them in 16 s, its swap filled and the kernel killed seven compiles. A
  placement line of one such compile said `sized_from` `class` beside the kind's curve: that word
  names what booked it flat (its own class held a peak with no series), not the curve its host
  charged it.
- **The target kind class.** A job whose history key has a target, a program and an output path
  has a target kind class: the class of those first two words (`target_kind_key_of`,
  `crates/js-sched-placer/src/sizes_target.rs`), every action of its target that its kind's program
  ran, whatever directory it writes under. Every run is taught to it. A job whose own class and
  target class have kept no run (and measured none, as below) is charged its rows before its kind's, and past their end by the
  next that lasts longer; its flat figure takes its mean after its target class's and before its
  fallback class's. It is the nearest history that measures the same work after the target class:
  a coverage compile of a test compiles the same sources with the same program as the test's own
  compile, which its target kind class holds, where its kind mixes every target. No margin, floor
  or setting is added (`crates/js-sched-placer/src/memory_target_kind_tests.rs`). The cost: a new
  library compile of a target whose test compiles are large is charged what they held at its age
  until its own first run ends, measured use of its kin, not a margin. A coverage compile still
  holds more than the target's compiles without coverage (15 to 21 GB against 9,460 to 11,840 MiB), so
  it is charged less than it holds until a coverage compile of its target finishes.
- **When the profiles' bound drops a class.** MEASURED (the job service's log, read by the operator):
  in the three hours before a build host thrashed (64 job actions holding 212 GiB of its 250 and all
  of its 63 GiB of swap), each of 25 placements of one target's coverage compiles, across different
  test files, logged `sized_from` `class` beside `memory_peak_bytes` 4,472,176,640 at
  `memory_peak_offset_ms` 400,000, one figure for every file; two other targets' coverage compiles
  showed one figure each too. Another build host had taken 14 of the target's coverage compiles
  within five minutes, which each held 10.6 to 17 GB with their swap. MEASURED (the job store's rows
  of the day before, decoded offline): each of the target's 95 coverage compiles of 32 test files
  succeeded with a whole memory series, holding 13,103 to 20,479 MiB for 576 to 1,038 s; none was
  killed, cancelled or cut short. Its 339 test compiles of the same files held 5.3 GiB at the median
  for 336 s at the median (427 s at the longest), and the 64 compiles of the target and program to
  end last were all test compiles, whose mean at their 360th second was 4,086 MiB. INFERRED from the
  code: the profiles hold at most 256 MiB (`PROFILE_BYTES`) and drop the classes whose last run
  ended earliest, while the summaries the flat sizes read keep them; an estimate from those rows
  (each class's last 64 runs at the bytes their series take, not a measurement of the server) puts
  the day's classes at about 400 MiB, so a class whose last run is hours old is dropped. A coverage
  compile's own class and its target class, run a few times a day, were dropped, and its own peaks
  still sized it flat (`sized_from` `class`), but its memory curve was read by the next class of
  the chain that had one, its target kind class: the test compiles' curve, 4,265 MiB at its 400th
  second and nothing after.
- **What changed** (`crates/js-sched-placer/src/memory_own_dropped_tests.rs`). A class of the chain
  that has kept no memory run but whose runs measured a memory figure (its fresh summary's mean,
  `JobSizes::measured_memory`) ends the chain: no class after it is read, and a job with no curve
  before it is charged, for as long as it runs, the most that class's last 32 runs measured (the
  largest of its summary's memory samples, `Summaries::max_memory`, held at the most memory a host
  has), not their mean: these compiles' runs differ by several GiB, and a mean books a compile
  below what its heaviest runs held at the moment it holds most. A coverage compile whose own runs
  were measured is so charged the most they held, whatever its file; a new action whose target
  class was dropped is charged the most its target's coverage compiles held, not the target kind
  class's test compiles. A class with a peak and no whole series (the bullet "When a target
  class holds only coverage compiles" above) is charged its own peaks too. No margin, floor,
  multiplier or setting is added, and the bound is not changed.
- **The cost.** Such a job is charged the most its class's runs measured, flat, for its whole life: more than a curve
  would charge it before its peak and after it, and the backfill cannot tell when it ends, so it is
  not placed on a host held for another job. Until its class keeps a run again (its next run that
  records a whole series), its host is booked for it at that figure.

### Step H. Never charge a job below its own report, and test a job by the row it is charged
Built (the change after komira-ai/jobscheduler#1491), and replaced by the sum: a report now raises a job's term to the
report at every offset up to its predicted end (section 1), and a queued job is tested by its curve from age 0 ([curve-sum.md](curve-sum.md)).
- **Why** (MEASURED, the job service's refusal lines, read by the operator): every job charged by a
  learned row was charged at or above what it held. The jobs whose class and target class had no
  kept run were not: they were charged their flat figure at every slot, whatever they reported.
  On one node nine new test compiles were charged about 2.4 GiB each while holding 11.8 GiB each,
  and the walk counted fourteen running jobs at 127 GiB while they held 215 GiB. On another, one
  job was charged 1.5 GiB while it held 33 GiB for 30 minutes. And 48 of 219 refusal lines showed
  `+ new 0` with the count above the limit at far slots right after an admission (median 3.4 GiB,
  at most 21.6 GiB over): a queued job was tested by its mean row and then charged its remaining
  row, which is larger wherever some of its class's runs had ended.
- **What changed.**
  - A job with no kept run in its class or its target class is charged `max(f_j, h_j)` at every
    slot, `f_j` without a fresh report (section 1). The reading is netted by the same figure, so a
    job the reading saw leaves `R` what the host holds beyond it.
  - A queued job is tested by its remaining row from age 0, the row it joins `H` by once placed;
    the walk's estimate of when a job could start and how full a host would be read the same row.
    So no admission puts `H` over `M` at any slot.
  - A `memory-curve` refusal's line names, beside the jobs charged the most, those charged the
    furthest below what they report holding (`undercharged=[...]`, the same form as `top`).
  - A job the walk places by its target class's rows is named `by=curve` in a later refusal of the
    same walk, as a running job charged by them is.
- **Not changed.** No margin, cap, floor, multiplier, kill or cordon is added.
  A job that has outlived every kept run is charged its report alone (section 1 says why). A job
  that names its memory is charged what it named.
- **The cost.** A queued job of a class some of whose runs end early is tested by what the runs
  that run longer hold, not by their mean with the ended ones, so fewer jobs of such a class are
  admitted at once: as many as fit when each is charged what it will be charged on the host.
- **Tests:** `crates/js-sched-placer/src/memory_no_run_tests.rs`.

## 7. Decisions

| # | Question | Decision |
|---|---|---|
| 1 | What a job is charged | A job on a host: its class's curve at the job's own age, as a step function of the time ahead: the recency-weighted mean, by run, over the kept runs that reached each point, a run that ended left out there and never counted 0 ([curve-sum.md](curve-sum.md), section 8; step E charged each run's most to its end instead). A queued job is tested by the same curve from age 0. Its own report raises its term to the report at every offset up to its predicted end, never added to its curve. No margin of any kind |
| 2 | Weighted mean or last `n` | The weighted mean, over the store that exists: 64 runs, 6 h half-life. For the flat figure, the mean of the last 32 peaks |
| 3 | The unit | Accept the mean of point maxima (section 3.2). Step A's records measure the sum against the readings |
| 4 | Runs that were not clean | Memory learns every success, slowed or not; a run that failed or was ended is not learned. The CPU profile keeps a slowed run only when it raises the level |
| 5 | A class with no history | Its target class's rows when that class has a kept run (step G); else the kind's rows under `--placement-kind-curves on`; else the larger of the 90th percentile (nearest rank) and the mean of the target class's last 32 peaks, no margin, else the target kind class's, else the fallback class's, else the client class's, else `cold_memory_bytes` (the one figure that is not measured), for as long as the job runs; a class of that chain that kept no run but measured a memory figure ends the chain and charges the largest of its last 32 peaks for as long as the job runs; replaced now by the job's own fresh report |
| 6 | `M` | The memory the agent reports (the host's `MemTotal` when no cap is set), at 100%. A limit, not a margin |
| 7 | A wrong prediction | Swap is the emergency fallback, never planned on: zswap, with writeback on, so pages it cannot keep go to the swap file; each job's next report raises its charge to what it holds until its predicted end. The kernel ends a job only when the host's memory and swap are both gone. Nothing of ours ends a job. A host-level guard that would end the largest job stays off |
| 8 | Which hosts switch | Those whose agent reports swap and zswap on (Linux) or the compressor on (Mac), one node at a time, after steps A and B. A judged host that reports no swap is refused as `memory-no-swap`, not charged with margins |
| 9 | The 2026-12-05 burst | The mean admits it, and swap carries it until the jobs' reports raise their charges (section 5) |
| 10 | A judged host's late or missing reading | Its last reading stands until a newer one comes: a heartbeat later than `FRESH_MS`, one with no reading, or a walk that did not offer the host leaves the host charged by what it last showed, never put back on the flat sum of its bookings. Only a host the job service forgets loses its reading. A host whose non-file memory and swap in use are at or past `M` then takes no job until a reading shows less. A job started since the reading is charged on top of it, and a job ended since stays in it (komira-ai/jobscheduler#1487: two nodes with full swap took about 260 jobs, `crates/js-sched-placer/src/memory_late_tests.rs`) |

**OOM scores.** On a host-wide OOM, the kernel picks its victim by `oom_score`. When this page was
first written the agent and the storage daemons had the default score (MEASURED then). They have
scores now, measured on the ten build hosts on 2026-12-28: `tierstore@a.service`, `js-agent-crun.service` and `hostkeeper.service` run with `OOMScoreAdjust=-900`, `systemd-journald` with -250 and `ssh` with 0; `system.slice` has `MemoryMin=` 8.75 GiB and `system-tierstore.slice` 9.4 GiB. The js-agent package sets neither: its unit has no `OOMScoreAdjust=` and its slice drop-in only the agent's `MemoryMin=512M`, so the -900 of `js-agent-crun.service` and these floors come from the host's own setup outside this repository (hostkeeper's host setup is the likely source; this page has not checked it). A job runs with `oom_score_adj` 0 (`crates/js-contain/src/oci/spec.rs`). The kernel therefore ends a job before any of those daemons. The scores
are the host's configuration, outside this package.

## Appendix A. What others do

Each figure is from the source named. All four systems overcommit memory only where something can
end the work when the bet is lost. This farm uses swap in that place, as an emergency fallback, and raises each job's
charge to its own reading so that the bet is not made twice on the same memory.

| System | What a machine promises | When memory runs out |
|---|---|---|
| Borg | Non-prod tasks are placed against reservations, which decay to measured use plus a margin (Verma et al., EuroSys 2015, sections 5.5 and 6.2). Autopilot sets limits from a 98th percentile of decayed peaks, plus 10 to 15% (Rzadca et al., EuroSys 2020) | The Borglet ends the lowest-priority tasks |
| Kubernetes | The sum of requests is at most allocatable. The Vertical Pod Autoscaler sets a request to the 90th percentile of decayed peaks, plus 15% | The kubelet evicts. The kernel's OOM killer is last, by QoS class |
| YARN | The sum of allocations is at most the node. Opportunistic containers and over-allocation come from measured use (YARN-1011, YARN-4512, YARN-6750) | Opportunistic containers are preempted. Elastic control ends the most recent container (YARN-4599) |
| Twine | No memory overcommit by default (Tang et al., OSDI 2020) | oomd ends a cgroup on memory pressure. Meta runs zswap to offload cold memory (Weiner et al., TMO, ASPLOS 2022) |

**What this page takes from them.**
- **From Borg:** the reservation that decays towards measured use. It is the closest to a charge of
  recent use.
- **From Meta:** the zswap and pressure work. It shows that compressed swap can take cold memory
  without harm to the work (TMO).

**What none of them does:** charge the mean with no margin and no kill. That is a bet on swap, which
this farm has not yet measured. Steps A and C measure it before it ships and while it ships.

## Sources
- Verma et al., "Large-scale cluster management at Google with Borg", EuroSys 2015.
  https://research.google/pubs/large-scale-cluster-management-at-google-with-borg/
- Rzadca et al., "Autopilot: workload autoscaling at Google", EuroSys 2020.
  https://research.google/pubs/autopilot-workload-autoscaling-at-google-scale/
- Kubernetes documentation: node-pressure eviction; pod quality of service classes.
  https://kubernetes.io/docs/concepts/scheduling-eviction/node-pressure-eviction/
  https://kubernetes.io/docs/concepts/workloads/pods/pod-qos/
- Vertical Pod Autoscaler recommender flags.
  https://github.com/kubernetes/autoscaler/blob/master/vertical-pod-autoscaler/docs/flags.md
- Apache Hadoop YARN: opportunistic containers; memory control; YARN-1011.
  https://hadoop.apache.org/docs/stable/hadoop-yarn/hadoop-yarn-site/OpportunisticContainers.html
  https://hadoop.apache.org/docs/current/hadoop-yarn/hadoop-yarn-site/NodeManagerCGroupsMemory.html
  https://issues.apache.org/jira/browse/YARN-1011
- Tang et al., "Twine: A Unified Cluster Management System for Shared Infrastructure", OSDI 2020.
  https://www.usenix.org/conference/osdi20/presentation/tang
- Weiner et al., "TMO: Transparent Memory Offloading in Datacenters", ASPLOS 2022.
  https://www.pdl.cmu.edu/PDL-FTP/NVM/tmo_asplos22.pdf
- Linux kernel documentation: cgroup v2 (memory and zswap), and zswap.
  https://docs.kernel.org/admin-guide/cgroup-v2.html
  https://docs.kernel.org/admin-guide/mm/zswap.html
