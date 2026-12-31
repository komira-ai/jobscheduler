# Booking memory from the learned profiles, without killing a job on a wrong estimate

Status: design for review. Built: the charge by the exact curve sum ([curve-sum.md](curve-sum.md); the page before it,
[memory-host-charge.md](memory-host-charge.md), steps A to H), step 1a, the retry of a job the kernel ends for host memory (at
once on another host, whatever its policy and however often), the pools' default of 100 for
`memory_schedulable_percent` (it was 90), step 1b, what such a run teaches its class
(komira-ai/jobscheduler#1317), step 1d, the retry with more memory of a job killed at its own
memory limit, step 2, the memory shadow (komira-ai/jobscheduler#1254), and step 3, the six checks and the shadow's counts
(komira-ai/jobscheduler#1319). The placer reads what the jobs hold from the agent's `jobs_memory_bytes`, or from the non-file
memory and the swap in use it reports (step 1c, komira-ai/jobscheduler#1315).

**The charge, now.** A judged host's memory is the exact sum of its jobs' memory curves, each read at the job's own age, with
the host's other leases and one signed correction of its reading ([curve-sum.md](curve-sum.md); section 2 here). A class's curve
is 128 points and a period; each point of a job's own class's curve is the recency-weighted mean of the kept runs still running
there, and a run that ended is left out of the points past its end; nothing is added to it. A job whose own class has no run is
read by another class's curve, each point the larger of two figures: the unweighted 90th percentile there (for memory the
largest, over the lengths the runs reach past the point, of the 90th percentile over the runs at least that long; for CPU the
90th percentile over the kept runs still running there) and the weighted mean the class's own curve holds there, so a point
is never below what the class's own reading gives ([curve-sum.md](curve-sum.md)). The charges this page designed first are
replaced, in order: one remaining-peak number per job, a 90th-percentile row at each of 65 slots (then 120, the last 56 spans
of 32 s), the mean charge of recency-weighted remaining rows with the host's residual `R` and a report floor. Where a section
below still describes one of them it says so; the measurements it carries stand.

**Changed by the owner's ruling for curves (as komira-ai/jobscheduler#1336 did for CPU):** a class
is charged by its curve from its first kept memory run, with no count of runs to wait
for; the six checks of section 4 are measured and counted on `/metrics` and gate nothing; and under
`on` every curve host whose agent reports a memory cap (`memory-cap-bytes`) at or below its memory, or the host's non-job memory (`nonjob_memory_bytes`, below), books memory by curve unless `--memory-curve-hosts` names some
(section 1, "Which hosts are judged by curve"); every other host books it flat.
Where the sections below say a class books flat until a check holds, or that a host must be named,
read them as the design this ruling replaced.

A host-memory kill is still retried and taught (step
1), and the reading's correction, the share of every host that is never booked and the store's capacity rule of
section 5 still hold. It follows [placement-profiles-live.md](placement-profiles-live.md), whose
`--placement-curves on` books CPU by curve; the owner asked that memory be placed by the same curves. This page says how,
and what keeps a host safe when a memory estimate is wrong.
Companions: [sizing.md](sizing.md) (today's flat memory booking), [cpu-over-time.md](cpu-over-time.md) (the
profiles), [placement-by-load.md](placement-by-load.md) (js-sched's load test, whose flat memory guard this page
skips for jobs on the hosts it names and nowhere else) and
[job-retry-and-completion-callback.md](job-retry-and-completion-callback.md) (what the job service retries).

Code references are `path:line` on main after komira-ai/jobscheduler#1259. Labels: **READ**, read in the code there.
**MEASURED**, a figure measured on the farm, named where it is used. **INFERRED**, reasoned, not run. **DECIDES**, a
number not yet measured that settles a choice. The memory shadow's counts on the farm measure each one.

## 1. First page

### What is asked
Place jobs by their memory profiles, not only by one flat memory number per job. Keep it simple. Add no new state
and no new race to the start path. Nothing kills, throttles or moves a running job on a wrong estimate.

### What this does to that rule, plainly
- **The scheduler kills nothing.** It does not throttle or move a running job either. A wrong estimate changes
  only where the next job goes.
- **The kernel can still end a job when a host runs out of memory.** It can do that on a flat host today. Booking
  by curves packs a named host closer to its memory, so the chance of a kill there goes up.
- **Which hosts are judged by curve.** A host that reports its non-job memory with a swap behind its jobs, a capped host, or a Mac that reports its compressor. A Mac has no jobs' slice and
  no cap; it is judged once its agent's hello reports `compressor` (true or false, `docs/design/agent-wire.md`), and is
  charged only when it is true (section 2). A Linux host whose last reading carried the non-job figure
  (`nonjob_memory_bytes`, with `jobs_memory_bytes`) and whose shape the engine knows is judged by its jobs' memory curves
  whenever a swap backs it, with no memory-cap requirement: its sum charges the non-job memory (`N`, section 2). A Linux
  host whose agent lacks the field keeps the earlier rule: it is judged only when its agent
  reports a memory cap on its jobs together (`memory-cap-bytes`: the lowest `memory.max` on the agent's cgroup path)
  at or below the host's memory, which is its
  schedulable memory plus the share `memory_schedulable_percent` leaves for the system. The js-agent package no
  longer sets such a cap (it sets no `MemoryMax=` on `jobscheduler.slice`), so such a cap exists only where someone
  set one by hand. Every other host keeps
  the flat memory test and js-sched's flat memory guard, whatever the curve mode: a host whose agent reports no
  cap (an agent of an earlier release, a host without a cap on its jobs), a value that is not a number of
  bytes, or a cap above its memory, which bounds nothing it could hold. A Mac whose agent predates the field books flat. The reason: on a capped host a wrong curve
  ends one job inside the slice, which is retried; on a host with no cap it takes the whole host. The cap is read
  from the host's last hello at each pass (`js host list` lists it), so a host whose agent is updated to report one
  is judged by curve at the next pass, with no restart of the server. Hosts can take the new agent in any order: each is
  judged by what its own agent reports, and no host is judged by curve with neither the cap on its jobs nor the non-job
  memory in its sum; a later reading without the field puts the host back on the cap rule. It is the last item of what bounds the
  chance below, made a condition.
- **What bounds the chance:**
  - the share of every host that `memory_schedulable_percent` leaves out (none at the default, 100) is never booked;
  - 64 GiB of swap on a farm node, with zswap in front, absorbs a miss before the kernel acts;
  - a host stops taking jobs once its measured memory reaches the booked limit;
  - a class's curve is the mean of what the runs still running held at each age, with the job's own reading correcting it: a
    run above the mean shows in the next reading, and a held-out check of the class's last 16 runs is measured and gates
    nothing (section 4);
  - the canary is one host, and the first such kill stops it;
  - the host's swap, which takes what the jobs hold beyond their charge (section 3, step 4), and the non-job reading
    `N`, which the sum charges beside the jobs on a host judged by curve without a cap (section 2).
- **A job the kernel ends for host memory is retried on another host, not failed.** It was not its fault. Its
  class is taught from the run. The job service has no such path today. Build step 1 adds it, and it is useful on
  flat hosts now.
- **So the rule is met only in the weaker sense:** nothing kills on an estimate, and the kernel's last resort is
  bounded, retried and stopped at its first case. Question 8 asks the owner whether that is acceptable.

### Where things stand (READ, MEASURED)
- **Memory is booked flat in the store and on every host the walk does not judge.** A job books the 95th percentile of its class's last 32 peaks (or the heavy
  mode that came back in two chunks of 32 of its last 256 to 288 runs, if higher, `sizing.md` 7.7), x1.2 +
  128 MiB, rounded up to 256 MiB, at least 1 GiB. It is never below the class's held samples or its kill floor
  (`Summary::peak_memory` in `crates/js-sizing/src/summary.rs`, [sizing.md](sizing.md)).
- **The class's runs are learned, and the curve sum reads them.** Under `shadow` and `on` the service learns a memory
  profile and the series of each kept run per class (`RunCurves`). On the hosts whose memory the walk judges under `on`,
  the placer charges each job its class's curve read at the job's age (a point is the same whatever the age), and tests a queued job by the same curve from
  age 0 (section 2). Nothing else books or places by it.
  - **The 90th-percentile curve remains, and charges no host.** `MemoryCurve::of`
    (`crates/js-sizing/src/memory_curve.rs`) holds, per 2 s slot before 128 s and per 32 s span from then on, the 90th
    percentile by run (each run its decay weight) of what the kept runs held, a run that had ended counting as 0,
    with the flat margin, held to at most flat, and 0 where the percentile is 0. A class has no such curve until it has
    scored 16 runs. The held-out checks of section 4 score against it, and a placement's stored prediction states the
    job's own memory by it; backfill's end reads the class's curve ([curve-sum.md](curve-sum.md)).
  - The memory shadow counts each placement `same`, `sooner` or `later` by the sum, on every host
    (section 2, "The shadow's counts").
- **The series is a prerequisite.** An agent records a run's memory series only with `--memory-series`, which is off
  by default (`crates/js-agent/src/cli_runtime/settings.rs:253-257`, `:391`). A Mac's native runtime sends it too
  with the flag (`docs/design/agent-wire.md`). The series is sampled about once a second.
  - Without the flag a host's runs teach no curve, so every class books flat and the shadow's counts are empty.
  - The lead read the flag on one Linux node's agent flags. It has not been checked on every host, so build step 0
    makes sure of it.
- **A job has no memory limit of its own.** Since komira-ai/jobscheduler#1027 the agent's leases (`TrackedMemory`)
  get no `memory.max`, `memory.high` or `memory.swap.max` (`crates/js-contain/src/cgroup.rs:313-315`). They get
  `memory.oom.group`, so a kernel kill takes the whole job (`cgroup.rs:306`). The only memory bound placement applies
  is the booking test against `memory_schedulable_percent` (rule B14); the jobs' slice has no memory limit either
  (section 3, step 5). A job above its booking runs on, and its class books higher
  next time. A kill at a job's own limit (`OomOutcome::OwnLimit`, the agent's `out-of-memory`) therefore comes only
  from a lease an agent of an earlier release made with its booking as `memory.max` and this one adopted, or from a
  limit the job put on a cgroup of its own (`crates/js-agent/src/crun/spec.rs`, `exit_of`). The service used to end
  such a job `Failed`, reason `MEMORY`, and never retry it; kbf reran it as a new job up to 2 times (build step 1d).
- **A host short of memory is not seen, and its victim is failed.**
  - The agent tells a kill for host memory from a kill for the lease's own limit (`OomOutcome::BusyNode`,
    `cgroup.rs:414-428`). But `exit_of` drops it (`crates/js-agent/src/crun/spec.rs:226-241`), so the job reaches the
    service as a plain failed exit 137.
  - The job service ends a job `Failed` for that (`JobEnd`, `crates/js-jobs/src/result.rs:194`, `:255-266`) and
    does not retry it. It
    retries only a start failure or a lost host, and only for a job that asked for retries
    ([job-retry-and-completion-callback.md](job-retry-and-completion-callback.md), decision 3).
  - A lost or failed attempt teaches the class nothing about memory.
  - The heartbeat carries the host's non-file memory, its swap in use (`host_swap_used_bytes`) and what the jobs' group
    holds (`jobs_memory_bytes`, `NodeLoad`, [agent-wire.md](agent-wire.md)), and the placer reads them in its walk. A job's
    own swap peak is reported at its end.
  - Nothing in this repository sets up swap on a host.
- **The farm is full by memory booking (MEASURED, one hour of 10,288 jobs read with `js usage`).**
  - Memory booked was 1.45x the peak used: 3,577,691 GiB-s against 2,473,172.
  - Per job (runs of 5 s or more), booked over peak used was p10 1.2, p50 1.7 and p90 9.7.
  - The six Linux hosts (88 cores, 252 GiB each) reached 97% booked memory and 94% booked CPU in their peak minutes.
    The four Macs (384 GiB together) ran 36 of the jobs.
  - The median wait for a host was 142 s.
  - The long 11 to 12.75 GiB classes hold about half the booked memory-time, at 1.2 to 1.4x their peak. 891 jobs at
    4 cores and 16 GiB hold 10.5%, at 3.0x their peak.
- **Few classes have a shape (MEASURED, komira-ai/jobscheduler#1077, 4 h of check lines).** 38 of 330 classes with
  16 lines (11.5%) had a memory profile whose error was at most 80% of the flat line's.
- **What the recorded peaks say (MEASURED, komira-ai/jobscheduler#1254, one hour of usage records, no memory
  series).**
  - Runs past 128 s hold 76.6% of the booked memory-time.
  - A tail booking from peaks could give back at most 5.3% of all booked memory-time.
  - With classes approximated by their booking pair, a projection from history was too low for 18.4% of the long
    runs judged (9 of 49), once classes that often overran were left out. It was short by 2,418 MiB at the median.
    That figure is INFERRED, and the proxy overstates it.
- **The shadow's counts on the farm do not exist yet.** They need a release with komira-ai/jobscheduler#1254 running
  `shadow` for two working days. Each choice below names the count that settles it.

### Likely outcome (INFERRED)
- **The gain is small.** It is the memory that running jobs no longer hold once their peak has passed. Queued jobs
  still book flat.
  - From the tails, the recorded peaks allow at most 5.3% of booked memory-time.
  - The rest would come from the first 128 s of runs, which only the shadow's counts on the farm can show.
- **The 3x bookings of the 4-core, 16 GiB jobs** are a sizing matter for [sizing.md](sizing.md). Fixing them needs
  no curve and risks no kill.
- **So the go bar of section 6 may well say no.**
  - Build step 1 is worth building anyway, because it retries and counts host kills on flat hosts today.
  - Step 2 is built.
  - No host is named before the shadow's counts and this page are both in.

### Decisions needed
| # | Question | Recommend |
|---|---|---|
| 1 | What a running job is charged | Its class's curve at the job's own age (each point the recency-weighted mean of the kept runs still running there, a run that ended left out past its end, so a job's charge at a moment of its age does not change as it outlives shorter runs), as a step function of the time ahead, summed with the host's other leases and one signed correction of the host's reading; its own fresh report raises its term to the report at every offset up to its predicted end, never added to its curve; a candidate is tested by its own curve from age 0, the curve it is charged once placed ([curve-sum.md](curve-sum.md)). A queued job books flat in the store (section 2). A judged host with no swap behind its jobs is refused every job as `memory-no-swap` |
| 2 | The margin, and how it is learned | None. Swap is the emergency fallback, never planned on; a job's own report raises its charge until its predicted end ([memory-host-charge.md](memory-host-charge.md), section 2). A class's checks are measured and gate nothing (sections 2, 4) |
| 3 | What protects a host when real memory passes the projection | No per-job limit (as today). The measured reading: the sum's total at 0 is the reading plus the terms of the jobs it does not hold (placed and not yet started), never below it, once the reading saw a job (a reading that saw none is the host's own memory, and its host term is at most 0), and the host term fades the rest over 62 s. `memory_schedulable_percent` 100, the pools' default, as the level where a host stops taking jobs. Swap with zswap in front (64 GiB on a farm node) as the emergency fallback, never planned on. The scheduler never kills, throttles or moves a job (section 3) |
| 4 | A job the kernel ends for host memory | Retried at once on another host, outside the job's retry policy and with no count; a job whose memory the service sizes books at least twice what it booked or held; its class is taught from the run (build step 1) |
| 4b | A job the kernel kills at its own memory limit | Run again at once with twice the larger of its booking and the most it held, outside the job's retry policy, while its booking can still grow; its class is taught the kill (build step 1d) |
| 5 | Fallback to flat | Six checks. Any failure books flat at the next pass (section 4) |
| 6 | Canary | `--memory-curve-hosts` (file key `server.memory_curve_hosts`), named hosts, a subset of the CPU curve hosts (section 5) |
| 7 | What the lead reads, and off | One table of go numbers and one of stop numbers (section 6). Off: drop `--memory-curve-hosts` and restart (section 5) |
| 8 | Is a kernel kill as the last resort acceptable on named hosts, given the rule never to kill on a wrong estimate? | Yes, for the canary only: one host, swap in place, a stop on the first kill. Build step 1 first, and name no host before the shadow's counts are in |

### Build steps, each its own pull request and each useful alone
0. **The series on every host.** Every agent runs with `--memory-series` (and `--cpu-series`). Without it no class
   has a curve. It is a flag in each host's agent flags, not code.
1. **A host-memory kill is retried, taught and counted.** Three pull requests, and a kbf change.
   - **1a: retried.**
     - **Agent.** It reports the kill it already tells apart (`OomOutcome::BusyNode`) in a new optional field of
       its job result, not only as exit 137. The field is additive on the agent wire.
     - **Job API.** It gains `RESULT_REASON_HOST_MEMORY`, appended to `ResultReason`
       (`crates/js-proto/proto/jobscheduler/v1/job.proto:524-540`), additive (B8). `JobEnd` and the attempt's end
       gain a host-memory case.
     - **Job service.** It ends the attempt with that reason and puts the job back in the queue at once, barring the
       host as a retry does (`crates/js-lease-server/src/job_retry.rs`).
       - It does this whatever the job's retry policy, and however often: there is no count. Today `next` ends a job that has none (`job_retry.rs:90-98`),
         so this is a branch of its own before that.
       - The branch keeps `next`'s gates: the job is placed, starting or running, and no cancel was asked for.
       - The requeue does not count against `max_attempts`, as the retry design plans for an evicted attempt (D63).
         The policy's decision, and the backoff it computes, are given the attempt number less the host-memory
         attempts. So a later real retry keeps its whole budget.
       - A job whose memory the service sizes (it names none and does not book the whole host) books at least twice
         the larger of its booking and what it held (`js_jobs::host_memory_retry`, `after_kill`), and never less
         than an earlier retry asked (`JobRecord::retry_memory_bytes`). A job that names its memory or books the
         whole host runs again as booked.
       - The only end is an attempt that held at least all its booking when the booking could not grow. A job that
         names its memory ends `FAILED`, reason `MEMORY`. A service-sized job booked less than an earlier retry
         asked, because the largest host held it back, ends `FAILED`, reason `MEMORY` too. So each raise doubles
         until the largest host, and a job that fills every host cannot loop. `RESULT_REASON_HOST_MEMORY` is the
         reason of a retried attempt, and of a job's final result only when a cancel was asked for before the
         kill (a cancel wins over the retry).
     - **The same pull request amends** [job-retry-and-completion-callback.md](job-retry-and-completion-callback.md):
       its decision 3 and the table of what retries gain the host-memory row.
   - **1b: taught.**
     - The attempt's usage (its peak, and its memory series up to the kill) is kept on its attempt record. That is a
       new optional field of the stored attempt, additive (B8).
     - Its class is taught from it as a held sample, as a run that swapped is: its next booking is at least that
       peak.
     - The memory profile scores it in check 3, by its series up to the kill and its exact peak. It does not count
       toward check 5. If it was above its charge, the class books flat.
     - The kernel tends to pick the largest job, which is often the one that was above its charge.
   - **1c: signals.** The agent reports the host's swap size in its facts and its swap in use in each heartbeat.
     `js host list` shows the swap size. The server counts host-memory ends per host.
   - **1d: a kill at the job's own memory limit, run again with more memory.** Built. The owner's rule: kbf sends no
     memory, so the service, which sized the job, steps it up and runs it again; no client sizes memory or reruns for
     a kill.
     - **What it is.** The agent's `out-of-memory`, which ends the attempt `FAILED`, reason `MEMORY` (READ above). The
       agent tells it apart from 1a's host-memory kill; the service tells it apart by its reason.
     - **Job service.** For a job that names no memory and does not book the whole host, `end_or_retry` puts the job
       back in the queue at once, in a branch before the policy's decision, as 1a's: whatever the job's retry policy,
       with `next`'s gates (placed, starting or running, no cancel asked for), outside `max_attempts`
       (`AttemptTrail::policy_number` leaves out the attempts run again for memory), and with no host bar: the kill
       was the booking's. The next attempt books at least twice the larger of the killed attempt's booking and the
       most it held (its group's `memory.peak` or its series' peak), held at the largest host's bookable memory. The
       job keeps that least for every later attempt (`JobRecord::retry_memory_bytes`, job tag 77, additive: B8), so
       a server restart or a class floor that decays does not book the next attempt less.
     - **How much larger, with no setting.** The peak at the kill is where the kernel stopped the job, not what it
       needed. Twice the larger of it and the booking is the step whose ladder places a job, whatever its need above
       the booking, at most four times the memory-time of a run booked at its need: a constant step `r` costs
       `r × r / (r - 1)`, least at 2. It is the step by which a kill already raised its class's floor.
     - **The bound, with no setting.** A retry follows only when the kill came at or above the attempt's booking (a
       kill below it hit a limit the job set itself, which no booking moves) and the attempt was booked at least what
       the kill before it asked for. So each retry books at least twice the one before, none books more than the
       largest host, and a job is run again for memory at most one more time than the doublings from its first
       booking to that host's memory: from 1 GiB, the least a class books, to 256 GiB, 9. The booking that first
       reaches the largest host runs once more at that size (the rule does not know the hosts), and that attempt's kill,
       booked less than it asked for, ends the job `FAILED`, reason `MEMORY`. Each retry's `RETRY_SCHEDULED` event
       says what the attempt booked and what the next books, in MiB.
     - **Taught.** The retry clears the attempt's result, so the kill teaches its class from the job's attempt
       history when the attempt's allocation is freed (`crates/js-sched-placer/src/sizes_retried.rs`): a kill at its
       booking, raised to what the retry asked for, so the next job of the class books at least that while the floor
       holds (`js_sizing::kill_floor`). A kill that ends a job raises its class by the same rule (it was twice the
       booking alone). A server that starts after the retry does not teach that kill again: it reads the ended jobs'
       results, and the job's own later run teaches its class when it ends.
     - **Shared with 1a and 1b, when they land.** 1a's host-memory kill is to take the same branch before the policy's
       decision, the same count of the attempts outside the policy (`AttemptTrail::policy_number`) and the same store
       commit (`JobStore::retry_txn`'s, which `retry_for_memory` shares), each with a case per cause. Once 1b keeps an
       attempt's usage on its record, a kill run again for memory is to give its class its peak from it too.
     - **The same pull request amends** [job-retry-and-completion-callback.md](job-retry-and-completion-callback.md):
       its decision 3, the row of the table of what retries, and its sections on backoff, host bars, metrics,
       compatibility and kbf.
   - **kbf** sees only the final end of a job: `HOST_MEMORY` no longer ends a job, since the service retries it
     whatever the policy and however often. `MEMORY` now also ends a job whose own memory filled a host its booking
     could not grow past. kbf stops rerunning a `MEMORY` end (its `RESUBMITS`): the service already ran the job up to
     the largest host. That is kbf's change, because kbf owns its budgets.
   - **The host reserve: the default of 100.**
     - A pool that sets no `memory_schedulable_percent` books 100% of each host's memory (`MemoryPercent::POOL_DEFAULT`,
       `crates/js-types/src/memory.rs`). It was 90, and before that 100; any value below 100 is a margin. The pool files of the agent, elastic and joined pools read it.
       `MemoryPercent::FULL` still exists, and the scheduler's own default (`crates/js-sched/src/scheduler.rs`) and
       the fake pool are unchanged.
     - The room for one job's peak, 22 GB, on a 252 GiB host was 25.2 GiB left unbooked at 90. At 100 none is left: the
       sum charges the host's non-job memory (`N`) and swap absorbs what jobs hold beyond their predictions.
     - The agent and the storage service are in `N`, the host's last non-job reading.
     - `memory.min` on the agent's supervisor leaf is a separate flag, added by its own change. `memory.min` or
       `MemoryLow` for the storage service is set in that service's own unit, outside this repository.
2. **The memory shadow.** Built (komira-ai/jobscheduler#1254). Its per-slot projection with the margin is deleted
   (memory charge step D); its counts are now of the mean charge (section 2).
3. **The charge by the curve sum on named hosts** (first the remaining maximum, then the mean charge of
   [memory-host-charge.md](memory-host-charge.md), now the sum of section 2), behind
   `--memory-curve-hosts`, with the checks of section 4 and the tests of section 7. Under `shadow` its `sooner` and
   `later` counts are those of the sum (`js_memory_remaining_max_*`, the name kept from the first charge; its too-low counts
   were replaced by the recorder, `js_host_sum_prediction_*`). It runs under `shadow` for at least two working days before
   step 4. Built; no host is named yet.
4. **Host preparation, then the canary.** Swap on the named host; `memory_schedulable_percent` is already the pools' default, 100. Then one
   host for a working day, three hosts, all six.

## 2. What a job is charged

### The charge
There is one charge: the exact sum of [curve-sum.md](curve-sum.md), which that page defines
(`crates/js-sched-placer/src/memory_sum.rs`, `memory_room.rs`, over `js_sizing::HostSum`). It is not repeated here.
Which hosts take it:
- **A judged host whose hello reports a swap behind its jobs** is charged by it. On Linux that is `swap-bytes` above 0
  with `zswap` on. On a Mac it is `compressor` true (section 1, "Which hosts are judged by curve").
- **A judged host whose hello reports none** (no swap, zswap off or not reported, the compressor or its swap
  inactive, or an agent of a release that reports neither) is not charged. Every queued job is refused there as
  `memory-no-swap` until a hello or a heartbeat says otherwise (below). No margin stands in for the missing swap.
- **Every other host** (not named, no cap or compressor fact, or `shadow`) books memory flat. A named host with a cap or
  the compressor and no reading yet is judged by its sum with no host term.

The terms, in short:
- each job is its class's curve read at the job's own age (for a job whose own class has no run, the curve of its target,
  kind or fallback class, each point the larger of its 90th percentile and the weighted mean below,
  [curve-sum.md](curve-sum.md)): at each point, the recency-weighted mean (the profile's decay
  weights, 6 h half-life, the newest 64 runs) of what the kept runs still running there held (a class's curve is 128 points
  of a period of 1 s or a power of two of seconds), a run that had ended before a point left out of it, never counted 0; as
  a run that reached a point was at least that long, the figure at a point is the same whatever the job's age, so the term
  does not change as the job outlives shorter runs. It is a step function of the time ahead; past the end of the class's
  runs it is its target class's curve and then its kind's, where those last longer (the curve it is charged by once it is
  that old), and the term ends where the last of them ends;
- a job with a fresh report of its own from its host (at most 15 s old) is charged, at every offset up to its predicted end
  (its curve's end), the larger of its curve there and the report, and nothing past that end; the report is never added to
  the curve, one below the curve leaves the curve, and no class-mate's report is read for it;
- a job that names its memory, or whose record is not read, is charged its booking for its life; a job whose class has
  kept no memory run, or that has outlived every kept run, is charged its target class's curve, else its kind's (under
  `--placement-kind-curves on`), at its age, the kind's following from where the target class's ends, and when neither has a point there its flat figure (the mean of its class's last
  32 peaks, never a margin; the cold figure only for a class never seen) for as long as it runs, or its report for as long
  as it runs when that is larger; a job whose memory chain ends, before any curve, at a class that kept no run but whose runs measured a memory figure is charged the largest of that class's last 32 peaks instead, and no class after it is read
  ([curve-sum.md](curve-sum.md), section 3);
- the host's other leases are charged flat at every offset (`L`), and the reading is one signed host term, in full now and
  faded over 62 s;
- a queued job is tested by its own curve from age 0, the curve it is charged by once placed, and is booked flat in the
  store (below);
- the margin of the earlier charge (90th percentile by run with x1.2 + 128 MiB, held to the flat booking), the class's
  live floor, the report at every slot, the residual `R` held at every slot and the largest of the ages a slot covers are
  gone. Swap is the emergency fallback, never planned on.

History in one line: the first charge was one remaining-peak number per job (section 8), then a per-slot row of the 90th
percentile, then the same cut into spans, then a mean row of the runs still running at each age, then the mean with ended runs
counting 0 ([curve-sum.md](curve-sum.md), section 8, records why that was left). The first four are replaced; the charge reads
the runs still running at each point again, as in the terms above. The
90th-percentile row remains in `js-sizing` for the held-out checks (section 4) and the prediction.

### The host's charge
At offset `s` ahead the host's total is `max(0, sum_j term_j(s) + L + N + fade(s) * h)`, where `term_j(s)` is the job's
curve at `s`, or, for a job with a fresh report `r_j` of its own, `max(curve_j(s), r_j)` up to the curve's end and 0 from
it (for a job charged a flat figure for its life, `max(f_j, r_j)` for its life). `L` is the host's leases that are not
jobs, at their flat memory. `h` is the host term: what the actions group held (`jobs_memory_bytes` of the heartbeat's load,
swap and zswap counted once; for an agent that does not send it, the non-file memory with the swap in use) less `L` and less
what each job the reading saw holds now (its fresh report, else its curve now). `N` is the host's last non-job reading, below. A job the reading saw is one that had started by the time the reading
was taken; one placed and not started, or started after it, holds nothing the reading saw and is not subtracted, so its memory
is not counted as the job's and again in `h`. A reading that saw no job is the host's own memory and no job's, and `h` is
then at most 0. `fade` is 1 now and 0 from 62 s on (`FADE_PERMILLE`). So the total now is the reading and `N` once it saw a job, and
a reading that falls lowers the sum as one that rises raises it.

**The test.** A candidate is tested by its own curve from age 0, the curve it joins the sum by once placed: it fits when, at
each point of it above 0, the largest total over the point plus the point's figure is at most the host's schedulable memory.
A point of 0 is not tested. The first point over refuses it as `memory-curve`. Jobs whose peaks come at different ages share
a host; jobs whose peaks would meet are refused. A queued job is booked flat in the store; from the next pass a placed job
counts by its curve.

**What the refusal says.** The info line of a host (`a host refused queued jobs as memory-curve; what filled its memory sum`,
with `host=`, `refused=` the count of the pass, `job=` the latest, and `detail=`), at most once a minute of farm time per host,
and the debug line of each refusal, give the figures at the first point over:

```text
counted 13772MiB + new 12416MiB > limit 20480MiB s=0.000s correction=+0MiB
```

- `counted`: the sum there (the largest total over the point); `new`: the candidate's figure at the point; `limit`: the
  host's schedulable memory.
- `s`: the offset at which the sum is largest over the binding point, in seconds to the millisecond; `correction`: what the readings add to the sum there,
  signed (the host term faded to that offset, and what the jobs' own reports raise their terms above their curves
  there).
- The earlier line named the top five jobs and classes by charge, the residual and `undercharged`; those were read from the
  slot rows and are gone.

A host refused for want of swap says it by one line of the same pass, with the swap facts its agent last stated (in its hello or a heartbeat since):

```text
memory-no-swap x3 (latest job c-2: not schedulable for memory: its agent reported no swap to take what its jobs hold
beyond their charge (swap-bytes=0 zswap=none compressor=none))
```

- The facts are `swap-bytes`, `zswap` and `compressor` as the agent last stated them, `none` for each it did not.
- The pass that first refuses a host so logs one warning naming its facts (`a host is refused every queued job: ...`), and the first pass that judges it and no longer refuses it so logs one info line (`a host is no longer refused queued jobs for want of swap`), whatever the number of passes between; `js_host_memory_no_swap{host}` is 1 meanwhile. An agent reads its swap facts again once a minute and sends each one that changed in its heartbeats, so a swap set up after the agent started is used from the next walk, with no restart.
- The refusal is counted in `js_placement_refusals_total` with the reason `memory-no-swap`, once per queued job.

### Why ended runs count as 0 (MEASURED, with komira-ai/jobscheduler#1438's refusal line)
History: placement no longer counts an ended run as 0 ([curve-sum.md](curve-sum.md), section 8, supersedes this): each point
is the mean of the runs still running there (section 2). What follows is what was measured when it did.
For a time (komira-ai/jobscheduler#1377), a run that had ended was left out of a class's figure instead, so a job
charged at slot `k` was charged as one still running there. For a class of many short runs and a few long, large ones,
that is the long runs from the age the short ones end on, for every young job of the class at once. On one Linux host,
19 running compiles that held 82,962 MiB were charged 208,101 MiB at 320 s ahead and the host refused about 1,200
placements a pass, 156 GiB available: two young compiles of a class whose runs that day peaked at 5 to 10 GiB but for 3
of 71 (34 to 36 GiB, 30 to 48 minutes long) were charged 24,704 MiB each there and 39,860 MiB at 23 minutes ahead. The
mean charge counted an ended run as 0 and weighed it as any other. Memory charge steps E and F (komira-ai/jobscheduler#1486,
komira-ai/jobscheduler#1490) went back to the runs still running at each age; the curve sum reverses them, with the job
conditioned on its own age ([curve-sum.md](curve-sum.md), section 8). That reading is itself replaced: placement reads the runs
still running at each point again, so a job read at any age gives the same figure, and `ended0` keeps the ended-0 reading
for the recorder alone.

### What it covers, and what it does not
- **It covers a peak still ahead on the clock.** Suppose a job whose class peaks at 20 s is now 10 s old. At the
  points around 20 s its curve holds that peak, so it counts there; before and after, it counts less.
- **A job that holds more than its charge shows in its host's reading, and in its own report.** Its report raises its term
  to the report at every offset up to its predicted end, and the host term takes in the rest of what the host holds beyond
  its jobs. Where the jobs together hold more than they were charged before their reports show it, reclaim gives their
  memory to zswap and the host's swap (on a Mac, the compressor and its swap files), the emergency fallback, and the jobs
  slow down. Nothing of the scheduler's ends a job for it.
- **It does not cover a slow job.**
  - A job running behind its class has its peak ahead of it in its own work, but behind its age on the clock.
  - Say its class peaks at 20 s and it runs at half speed. At 30 s its peak is still coming at 40 s, but its
    term has already dropped to the points after 30 s.
  - CPU curves on the same hosts make jobs late by design, so this is the case to expect, not a rare one.
  - **What protects a slow job:**
    - the share of each host that is never booked;
    - swap;
    - the reading, which sees the job's memory as it rises and corrects the sum for 62 s;
    - the held-out check, after the fact.
  - The stop table of section 6 watches for late runs.
- **A burst placed before any of its jobs has grown** is charged each job's curve. Swap carries what the jobs then
  grow past it (`memory-host-charge.md`, section 5).
- **A job older than every kept run** is read by its target class's or its kind's curve at its age when one of them has a
  run that long, else it is the larger of its flat figure and its report for as long as it runs. A job still running past
  the runs its class kept is the case its report is for.
- Between passes the profile can change, through decay weights or a newly taught run. Then a charge can rise at the
  same age. That is the class learning.

What the profile gains for this. It is learning state, kept in the state store with the profile and loaded at
a start, or rebuilt from the job records when none was kept, as the profile is (`sizing.md`, "Where the history
lives"). None of it is on the start path.
- **A window of 16 runs for whether the memory series was whole.** The existing window counts the CPU series.
- **A window of 16 runs for the held-out check** (section 4, checks 3 and 4).
- **The series of each kept run** (`RunCurves`, a store row of kind `r`, [curve-sum.md](curve-sum.md), section 6).

**The bound on new state.**
- Per class: two 16-run windows and the runs' series, for the classes the profiles' budget holds (a quarter of the
  server's memory limit, `ProfileBudget` in `crates/js-sched-placer/src/sizes_profile_bound.rs`; the series count in it).
- Per curve host and pass: one memory sum, beside the CPU table it is computed with.
- Per job: no count of host-memory attempts; each raise of a service-sized job's booking doubles it, up to the largest host.

### The shadow's counts
Under `shadow` and `on` the memory shadow (`crates/js-sched-placer/src/memory_shadow.rs`) computes the sum
beside the memory test that places each job, on every host the room holds to a memory capacity and whose reading is
fresh, judged or not.
- **What it counts.** Each placement is `same`, `sooner` or `later`: `sooner` when an earlier walk placed the job
  nowhere while its curve fitted a host the flat memory booking refused, `later` when its curve does not fit the sum
  of the host it was placed on. They are `js_memory_remaining_max_placements_total` and
  `js_memory_remaining_max_sooner_milliseconds_total`. `js_host_memory_remaining_max_bytes` is the largest total of a
  host's sum at the last walk. The names keep "remaining_max" from the first charge; they count the sum.
- **What it no longer does.** The shadow's per-slot projection of each host by its jobs' curves with the margin, its
  counts against it (`js_memory_curve_placements_total` and its kin) and the count of placements the charge admitted
  and the projection refused are removed with that projection. There is one charge to count.
- **The records.** Beside them, each host's sums are compared with what its readings later showed
  (`js_host_sum_prediction_*`, the recorder of [curve-sum.md](curve-sum.md), section 7), for CPU and memory, at 0, 60, 300 and
  900 s ahead, by `definition` `survivor` (the sum placement reads) and `ended0` (the earlier reading, kept to measure); a host's memory reading there is what
  its jobs held, or, from an agent that does not report it, its non-file memory and its swap in use together.
- **The counts are taken while the farm packs by flat bookings** on every host not judged. Packing by the sum
  is denser by design. A miss that is harmless at flat density can cost swap at 95%.
- **DECIDES:** keep the sum on a named host only while the readings above it stay under section 6's
  go bar for the whole canary.

### No margin
The charge has no margin and its class learns none: swap is the emergency fallback, never planned on, and a job's own
report raises its charge until its predicted end (memory-host-charge.md, section 2). What a
class learns is whether its curve passes section 4's checks, which are measured and gate nothing. The 90th-percentile
curve with x1.2 + 128 MiB (`MemoryCurve::of`, `crates/js-sizing/src/memory_curve.rs`) stays for the held-out checks and
the prediction's memory basis. It charges no host.

## 3. What protects a host when its real memory passes the projection
From the first defence to the last.

1. **The class's own checks** (section 4). They are measured and counted, and gate nothing.
2. **The reading, as the sum's correction.** A host's total is `max(0, sum_j term_j + L + fade * h)` (section 2).
   - `term_j(s)` is each job's curve at its own age, so a job past its peak adds less at the offsets after it and one before
     its peak adds it at the offsets where it reaches it.
     - A running job's term now is what it reports holding when its report is fresh (at most 15 s old, from its own host;
       the heartbeat lists each running job with `memory_bytes`, the last point of the memory series its runtime
       records, its pages in swap included on Linux), and at each later offset up to its predicted end the larger of its
       curve there and that report. A class learns a larger
       population only when its runs end, which takes a quarter of an hour for the longest, so until then its running
       jobs are what shows it. A job with no fresh report (an agent from before the field, a runtime that records no
       memory) is its curve.
     - The flat booking holds neither figure: it is learned from the runs that ended, as the curve is, so a class
       whose live jobs outgrow its history shows it in their reports alone. MEASURED on the farm (komira's Mojo
       compiles of one target): the class's 538 ended runs peaked at 10.8 GiB at most and booked 12,800 MiB flat,
       and a group of its compiles that began later grew to 19 to 22 GiB and had not ended 20 minutes in.
   - `L` is the leases on the host that are not jobs, at the flat memory cost js-sched charges them.
     - Action leases and VMs can share a host with jobs: the registry's placer places a lease seeing the job
       allocations (`crates/js-sched-placer/src/jobs.rs:107-108`, INFERRED from that).
     - A whole-machine lease or a whole-host job holds the whole host, so it never shares one.
   - `N` is what the host holds outside its jobs: the storage service, the agent, system services and the kernel. It is
     the heartbeat's `nonjob_memory_bytes`, the last reading, held flat at every offset and never faded, standing until
     a newer reading ([agent-wire.md](agent-wire.md)). It is a reading, not a margin. It is charged only when the last
     reading carried it with `jobs_memory_bytes` (a reading without it is the whole host's non-file memory plus swap, which
     already holds the non-job memory), and only on a host whose agent does not report a memory cap at or below its
     memory: on a capped host the offered memory is the jobs' slice and the non-job memory is outside it.
   - `h` is what the host's jobs (and leases) hold (`jobs_memory_bytes`; else its non-file memory with its swap in use)
     beyond what the jobs the reading saw are predicted to hold and `L`, signed. It never holds `N`: each is counted once.
     - What a job holds in it is what the job reports holding by a fresh report, else its curve now; 0 for a job not yet
       started, or started since the reading.
     - A job that holds less than its prediction is netted of what it is predicted to hold: the difference is in `h`, and
       fades with it, so it is not given out for good at the offsets where the job grows to its curve (the earlier
       residual `R` was held at every slot: a compile holds about 512 MiB in its first seconds against a figure of
       5.8 GiB, and five of them gave the next walk 27 GiB at every slot ahead).
     - The total at offset 0 is the reading, `N` and what no reading saw.
   - A job fits when, for every `s`, the running jobs' curves at their ages, the new job's curve at `s`, `L`, `h(s)` and `N`
     together are at most the host's schedulable memory (the offered memory times `memory_schedulable_percent`);
     the first point over refuses it as `memory-curve`.
   - **There is no class floor.** `L` is held at every offset; the correction of the reading fades by 62 s. A job's
     report is carried ahead no further than its curve, and swap carries what a burst grows past it.
   - Swap in use is part of the reading the placer reads (`jobs_memory_bytes` counts it once; the fallback reads the
     non-file memory and the swap in use together). Swapped pages have left the non-file figure and are still held: read
     alone, that figure fell when the jobs' slice sat at its cap and pushed the rest into swap, and the walk filled the
     host again while its swap was full. Swap in use is held memory, and swap is never room.
   - A placed job that has not started yet is a term at age 0, so it counts before it uses anything.
   - A miss stops new jobs within one heartbeat.
   - A reading stands until a newer one comes on a judged host; the reports count while at most 15 s old
     (`FRESH_MS`, `crates/js-sched-placer/src/memory_shadow.rs`). A named host never read since the engine took it up is
     judged by its sum with no host term: its jobs' terms, `L` and `N` (if it has a reading of it) alone, as the CPU sum of a host with no reading is.
3. **The level where a host stops taking jobs: its schedulable memory.**
   - Once measured use reaches it, nothing fits, flat or curve, until use falls.
   - B14 allows one memory setting, `memory_schedulable_percent`, so the level is that setting.
   - **The pools' default is 100** (`MemoryPercent::POOL_DEFAULT`), where a pool sets no key; it was 90, which left room
     for one job's peak, 22 GB, on a 252 GiB host (25.2 GiB unbooked). Any value below 100 is a margin. Swap is not
     booked: capacity is the offered memory, and swap only absorbs what jobs hold beyond their predictions.
   - **It applies to every host.** The setting is one per server: every pool must give the first pool's percent
     (`crates/js-lease-server/src/config/agent_setup.rs:102-107`). So the flat hosts and the Macs book the same share.
   - **Cost, measured at 95:** 94.7 GiB of the farm's 1,894 bookable: 75.5 on the Linux hosts and 19.2 on the Macs.
     At 90 the cost was larger, and this page states it rather than hides it (below). At 100 there is none of it.
     - In the measured hour the Linux hosts could book 1,435 of 1,510 GiB, against a peak minute of 1,472 booked.
       INFERRED: about 37 GiB of jobs wait longer in peak minutes.
     - The Macs ran 36 jobs in that hour, so their cost is small (INFERRED).
     - 90, the former default, cost the Linux hosts 113 GiB in that minute (the same hour's figures). It bought the
       room above: more jobs waited longer in peak minutes, and a host was less often killed for its memory.
   - **At a value below 100, a job that names more than that share of a host's memory cannot be placed (INFERRED from the fit test against
     the cut capacity).** It waits with no host. Before the
     change the lead reads the largest named memory in `js usage`. Today's largest common booking is 16 GiB.
4. **Swap with zswap in front: the emergency fallback, never planned on.**
   - **The farm's Linux nodes run a 64 GiB swap file with zswap (lz4) in front.** The agent reports both in its
     hello (`swap-bytes`, `zswap`), and a judged host that reports both is charged by the mean charge (section 2):
     where its jobs then hold more than they were charged, the jobs' slice reclaims their memory into zswap, and the
     jobs slow down. Nothing of ours ends a job for it.
   - **The jobs' pages that zswap cannot keep go to the swap file: the agent keeps zswap writeback on for them**
     (`memory.zswap.writeback` 1 on `actions/`, `crates/js-contain/src/delegate.rs`, step 8). The agent writes 1
     whenever the file exists, even when it reads 0, because an older agent's 0 persists in the live cgroup. Reclaim
     compresses the jobs' pages into zswap, and writes a page zswap cannot keep (its pool full, at most
     `max_pool_percent` of memory, 10% on a farm node; or incompressible) to the swap file, 64 GiB on a farm node.
     The jobs slow down; nothing ends a job for it. On a kernel without the file (before Linux 6.8, or no zswap)
     the agent leaves it alone and does not warn. The runbook's section "Memory of the jobs together" in
     `docs/runbooks/crun-host-setup.md` has the figures.
   - Why: on 2026-12-16 (two nodes) and 2026-12-17 (one node) the jobs filled a node's 64 GiB swap through zswap's
     writeback. Writeback runs inside reclaim, and the kernel charges the page it decompresses into past the slice's
     `memory.max` (reclaim's own allocations may exceed the limit rather than fail). The kernel's OOM report for the
     slice read a usage of 233.5 GiB against its 214 GiB limit (another node: 239 GiB), with `zswap_writeback_entry`
     in the stacks of failing allocations. The host's free memory fell below its minimum, new TCP connections
     failed, and the SeaweedFS filer beside the jobs stopped answering for about 25 minutes, until the kernel ended
     a job. Its own `memory.min` did not help: it keeps pages from reclaim, it does not make room for new ones.
     The agent turned writeback off for the jobs then. That was removed with the limit: the slice has no
     `memory.max` now, so reclaim has no limit to be charged past, and the host's swap takes what the jobs hold beyond
     its memory: the emergency fallback, which placement aims never to reach.
   - **A Mac does the same through macOS's compressor and its swap files,** which its agent reports as `compressor`
     (`memory-host-charge.md`, section 3.6).
   - **A judged host that reports no swap is not charged: it is refused every queued job as `memory-no-swap`.** No
     margin takes the place of swap there.
   - The earlier recommendation was 32 GiB of swap per named host, encrypted with a key made at each boot, with
     zswap (zstd) in front.
   - zswap keeps the first pages compressed in memory, so a small miss costs CPU, not disk.
   - Encryption is needed because run files on a tmpfs can be swapped (`crates/js-agent/src/cli.rs:221-224`).
   - Swap is never room: nothing books it.
   - **DECIDES:** the size is at least twice the mean absolute error of the host's memory sum against its readings,
     the largest over the offsets (`js_host_sum_prediction_error_abs_sum_total` over `js_host_sum_predictions_total`,
     resource `memory`, `definition="survivor"`). The counters hold sums, so the largest single shortfall is not
     recorded; the swap in use of the named host during the stages (section 6) is what shows it. If the mean is above
     8 GiB, the cushion grows to match. If it is above 16 GiB, the step stops.
   - Swap is set up by the host's own configuration, outside this repository. The lead checks the size in
     `js host list` (build step 1) once, before naming the host. There is no runtime check (B20).
5. **The kernel, for the whole host.** If all of these fail, the host runs out of memory and swap, and the kernel's
   host-wide OOM killer ends a job (its `oom_score_adj` is 0, before `tierstore@a`, `js-agent-crun` and `hostkeeper`
   at -900, measured on the build hosts; [memory-host-charge.md](memory-host-charge.md), section 3.5, says where the
   scores and the daemons' floors come from), as it can on a flat host today. The
   lease's `memory.oom.group` 1 makes the job end whole. The agent reports it `BusyNode` and the job service retries it
   on another host as a host-memory end, and its class is taught (build step 1). One such end on a named host means
   the lead turns memory curves off (section 6), and on a host charged by the mean charge it stops the switch of the
   next node ([memory-host-charge.md](memory-host-charge.md), step C).
   - The js-agent package sets no memory limit on the jobs or their slice. `jobscheduler-slice.conf` gives
     `jobscheduler.slice` only `MemoryMin=512M`, so the slice's `memory.max` reads "max". The jobs' margin is the
     host's swap (step 4). The host is protected by placement, which charges the real non-job reading, and by floors
     (`MemoryMin=`) and OOM scores (`OOMScoreAdjust=`) on the host's daemons, which are the host's own
     configuration, not this package's. On upgrade the package's `postinst` clears the old live limit with
     `systemctl set-property --runtime jobscheduler.slice MemoryMax=infinity`.
   - Why: on 2026-12-01 at 21:32Z a farm node's jobs slice reached 250 GB of a 251 GiB host with no swap. The host
     thrashed, `systemd-networkd` put the link in `Failed`, and the node lost its address and left the pool for
     five hours. The package then gave the slice `MemoryMax=85%` so that an overrun was an OOM inside the slice.
     That limit was removed: a limit makes the kernel end a job while the host's swap is still free, and the farm
     nodes now have swap behind the jobs.
   - Placement books by `memory_schedulable_percent` and the curves. Nothing here is a booking input.
     The figures and the reserve arithmetic are in `docs/runbooks/crun-host-setup.md`.

**No per-job limit.** Each job keeps today's limit, which is none, and so does the jobs' slice. A `memory.max` at the
charge would turn a wrong estimate into a kill. A `memory.high` would throttle. B14 forbids both.

**What replaces the flat memory guard on a named host.**
- js-sched's flat guard keeps the sum of every lease's flat memory within the host's memory
  (`flat_memory_refusal`, `crates/js-sched/src/admission/horizon.rs:161-172`). It is on by default.
- It is skipped only on a host judged by curve: one whose agent reports a memory cap at or below the host's memory
  (`memory-cap-bytes`) or the host's non-job memory (`nonjob_memory_bytes`), "Which hosts are judged by curve"
  above. Without the cap, runs that hold more than
  their curve charges have nothing to bound them but the host's swap. With the non-job reading, the sum holds the jobs
  and the rest of the host together within the host's memory, and what the jobs hold beyond their charge goes to
  zswap and the swap file. The js-agent package no longer sets a cap, so a packaged host is judged by curve through
  its non-job reading and swap, or keeps the flat guard where its agent reports neither.
- It exists to bound a memory misfit shared by many keys, which the curves cannot see (`horizon.rs:34-41`), such as
  a toolchain change that raises every class at once.
- It must be skipped on a named host. Left on, it holds the flat sum to the host's memory, and curves give nothing
  back.
- What stands in its place is reactive: the measured floor, the non-job reading `N` in the sum, and swap
  (`memory_schedulable_percent` leaves nothing unbooked at its default, 100).
  - A shared rise is seen as the host's memory rises, within one heartbeat, not before.
  - Each class goes flat once one of its runs fails check 3.
- That is the main risk this page takes, and the canary is how it is measured.

## 4. Fallback to flat
Since the ruling at the top of this page, the six checks below are measurements: a class is
charged by its curve from its first kept memory run whatever they say, and `/metrics`
counts the classes that pass each (`js_memory_curve_class_checks`). As designed, a class booked
flat at the next pass unless all six held. The checks score runs against the 90th-percentile curve, which charges no
host; they do not measure the sum placement reads (the records of `js_host_sum_prediction_*` do).
1. **Scored:** 16 scored memory runs (`CHECK_RUNS`), as CPU's check 1.
2. **Shaped:** the memory profile's existing `shaped` test, curve error at most 80% of flat (`FIT_PERMILLE`). A class
   whose memory does not change over its life gains nothing.
3. **Held out:** each of the last 16 runs was compared, when it was taught, with the charges the class booked before
   it. At each age `a`, its memory from `a` on was at most its remaining maximum at `a` (the 90th-percentile curve of the checks). The count allowed is zero
   (CPU allows 3 in 16), because a memory overrun is a kill risk.
   - A run of a class with no curve yet passes, since it was booked flat.
   - A run that outlived every kept run is a miss only if its memory then rose above the charge it had just before.
     Counting every such run would fail about 1 class in 4 per 16-run window by chance alone, because a new run
     outlives 64 kept runs about 1 time in 65 (INFERRED). A run the kernel ended for host memory is
   scored here too (build step 1).
   - This is the per-class check [placement-profiles-live.md](placement-profiles-live.md) section 4 asked for.
   - It uses 16 runs, not the 64 that page named. Every check then reads one window (`CHECK_RUNS`), and a run tested
     before it was learned is a stricter test than one judged among the runs it shaped.
   - It is new because the profile's overrun flag cannot serve memory. That flag compares a peak with the start slots
     only, so every late peak counts (komira-ai/jobscheduler#1254).
4. **Exact peak:** each of the last 16 runs' exact peak, as the job's usage reports it (`memory.peak`), is at most
   the age-0 charge the class booked before it.
   - The series is sampled about once a second, so a spike shorter than that is missing from it and from check 3.
   - The exact peak includes page cache of files the job read, so it can read high. That only sends a class flat.
5. **Series whole:** 12 of the last 16 runs recorded a whole memory series. A Mac sends it with `--memory-series`
   too: a Mac is judged by its memory sum once its agent reports its compressor (section 3, item 4), so named hosts are
   Linux and Macs.
6. **Spread not too wide:** the 95th percentile of the kept runs' peaks is at most twice their median.
   **DECIDES:** if the shadow's classes between 1.5 and 2 miss more often than those below 1.5, the bound becomes 1.5.

Also flat:
- a job that names its memory;
- a whole-host job;
- a class with no profile;
- a host not named;
- a host whose agent reports neither a memory cap at or below its memory nor, on a Mac, its compressor (section 1);
- nothing else: as for CPU, a job whose curve fits no host waits for one, and is never booked flat after a wait
  (the CPU wait bound `server.curve_max_wait_seconds` was removed, and memory has none).

**Compile classes.** Mojo compiles are the likeliest late or spiky runs: a link step near the end. The checks of
section 4 measure such a class and gate nothing, so it is charged its curve from its first run. A spike of one run shorter than a
point is averaged into it, the job's own reading shows it when it comes, and check 4's exact peak is the number to read for them.

The stored booking is the flat number in every mode, as for CPU. It is what the store, the agent and a rollback see.

## 5. Where it sits, the canary and the off line

### In the placement pass, not the start path
- **The memory sum is built in the pass** that builds the CPU table for each curve host (`curve_room.rs`,
  `begin_curve_walk`; `memory_sum.rs`). It reads the live jobs' ages, the class curves, the host's other leases and the latest
  heartbeat. Like the CPU table, it is rebuilt each pass, kept in memory and never stored.
- **The room and the store lift memory on a judged host, as for CPU on a curve host.** A flat total cannot hold a
  rule over time, so on a judged host (`on`, a memory curve host, a reading) `Room::judge_memory` takes no
  charge: its line is held to every axis but memory, `Room::fits`, `fits_without_cpu` and `capacity` test no memory
  there, `Room::memory_refusal` reports none, and `commit_capacity` hands the store `u64::MAX` of memory. The
  engine judges memory itself, in `try_job` before the CPU curve test (`Engine::within_memory`): the candidate's
  age-0 curve against the host's sum, refused as `memory-curve` at the first point over. A judged host
  whose hello reports no swap is refused every queued job there, as `memory-no-swap` (`Engine::book_no_swap`), before
  the scheduler sees the job. The flat booked-memory figures are still reported by `booked_memory_refusal`.
  - **Two servers are kept apart by `Placement::seen`,** as for CPU curves. A placement carries the live
    allocations of its host the pass decided on, and the store refuses it (`HostMoved`) when the host holds another:
    a job another instance committed since this pass read the store, or one that ended and freed room, is a
    reason to decide again, not a hole in the test.
  - **This pass's placements** are added to the host's sum by their curves at age 0, so a later placement in the same
    pass is tested against them.
  - **A host that is not judged** (a host never read since the engine took it up, a host not named, a Linux host whose agent reports no
    memory cap at or below its memory, a Mac whose agent reports no compressor fact, or `shadow`) keeps today's flat memory test in the room and the store, and
    js-sched's flat memory guard.
  - Placement is serial on the store's commit head ([multi-instance.md](multi-instance.md)).
- **The pass judges memory itself on a named host.** That needs a memory-judged switch beside `set_cpu_judged`
  (`crates/js-sched/src/scheduler/gate.rs:192`).
  - It reaches the attempt and js-sched's `admits` (`crates/js-sched/src/admission/ledger.rs`).
  - There it skips the minute-0 predicted-memory test (`crates/js-sched/src/admission/horizon.rs:137-149`) and the
    flat-path memory test of `admits`.
  - It also skips the flat memory guard (`flat_memory_refusal`, `horizon.rs:161-172`, called from `admits`). Today
    that guard has only a global switch.
  - **The VM path keeps the guard** (`crates/js-sched/src/servable.rs:393-398`). A VM is booked flat. A VM refused
    on a curve-packed host is safe, and it waits for a host with room.
  - The room's `fits_without_memory` and `memory_capacity`, which the shadow added
    (`crates/js-sched-placer/src/room.rs:144-161`), serve the fit on a host not judged.
  - This is larger than one flag. It follows the CPU curve's route, a placer table with js-sched's test skipped.
    js-sched's own memory charge by a lease curve's remaining maximum (`horizon.rs:137-140`) is a different curve,
    per minute and per lease key. It is not reused, so that one host has one memory judge.
- **Nothing else changes.** The agent, the job's cgroup and the stored booking stay as they are. The start path gains
  no state, no message and no wait.

### The canary
- **`--memory-curve-hosts`, or the file key `server.memory_curve_hosts`,** a list of host ids, read once at start. It
  mirrors `--curve-hosts` and `server.curve_hosts` (komira-ai/jobscheduler#1250), and the job service runs on flags.
  It takes the same checks (`crates/js-lease-server/src/config/placement_curves.rs:75-97`): valid ids, no repeats, at
  least one.
- **It acts only under `on`.** The server refuses at start a named host outside a non-empty `server.curve_hosts`, so
  memory goes on only where CPU curves have already run.
- **An absent key means no host,** unlike `server.curve_hosts`. Widening to all means naming all six.
- **Stages:** the CPU canary host after its own working day passes, then three hosts, then all six. Each stage runs a
  working day, and the lead reads section 6 before the next.
- **Compatibility.** Everything new is optional and additive (B8): the agent's host-memory field, the heartbeat and
  facts fields, the end reason, and the stored attempt's usage.
  - A host whose agent sends no swap figure is not named.
  - The server is updated before the agents. An agent of the release before sends no host-memory field, and its
    kills stay plain failures, as today.
  - A client of the release before reads `RESULT_REASON_HOST_MEMORY` as an unknown reason on a failed job.
  - A server of the release before reads a stored attempt and ignores its usage. After a rollback it reads a
    host-memory attempt's reason as unknown, so it no longer treats that attempt as one of the attempts outside the policy.
  - A kbf of the release before reads `HOST_MEMORY` as an unknown reason on a failed job, and treats it as a failure,
    as today. It now sees that reason on a job's final result only for a job it cancelled before the kill.
  - A server of the release before the unbounded host-memory retry bounds a job's host-memory attempts at 3. Rolled
    back, it ends a job that already has 3 of them `FAILED`, reason `HOST_MEMORY`, at its next such kill, and books the
    job at least the job tag 77 a host-memory retry raised.
  - The retry for memory (build step 1d) adds job tag 77 and nothing on any wire. A client of the release before sees
    a job it did not ask to retry go back to `QUEUED`, with fields it already reads. A server of the release before
    carries the tag, sizes such a job by its class alone and counts the retried kill as an attempt of the policy.
    The tag's tests read a row without it (an older build's) and keep a value they cannot read (a later build's).
  - The build pull request names the test that runs the previous release against the new data, and the reverse.

### The off line
- **Drop `--memory-curve-hosts` from the service's arguments, or delete its file key, and restart** through the
  update hook. Every class books memory flat at the next pass. CPU curves and the profiles are untouched.
  `--placement-curves shadow` turns both off.
- **`memory_schedulable_percent` is the pools' default, 100.** A pool that sets a lower value books that much less than a
  host holds: any value below 100 is a margin.
- **Nothing stored needs undoing,** because bookings are stored flat.
- **A host may stay full for a while.** A host packed by memory curves may hold more flat bookings than its
  schedulable memory. The flat check refuses it new jobs until enough of them end, which can take as long as its
  longest job: the 12 GiB class averaged 639 s (MEASURED, the same `js usage` hour). No running job is touched.

## 6. What the lead reads
**Before naming a host:**

| Read | Source | Go when |
|---|---|---|
| Every host's agent records series | the agents' flags (`--memory-series`) | on every host |
| Placements the mean charge would make sooner, Linux hosts | the `sooner` count of `js_memory_remaining_max_placements_total` in shadow over its three verdicts | at least 5% |
| Readings above the host's sum | the signed error over the pair count (`js_host_sum_prediction_error_signed_sum` over `js_host_sum_predictions_total`, resource `memory`, `definition="survivor"`), per host and offset: positive when the readings are above the sum. The records the earlier gates (the share of readings above under 1%, the shortfall when above at most 12.6 GiB) read are gone; the counters hold sums, so the gate is on means | the mean signed error at 0 s and 60 s is at most 1% of the host's schedulable memory above 0, and the mean absolute error at 900 s at most 12.6 GiB (`abs_sum_total` over `predictions_total`) |
| Hosts refused as `memory-no-swap` | `js_placement_refusals_total`, reason `memory-no-swap` | none on a host that has swap; each is a hello that reports none |
| Refusals by reason, `booked-memory` against `cpu` and `cpu-curve` | `js_placement_refusals_total` | memory refuses at least as often as CPU |
| Largest memory a job names | `js usage` | below the host's schedulable memory |
| Host-memory ends on the flat farm | `/metrics` (build step 1) | the rate before, to compare with |

These are measured at flat density (section 2). Only the canary measures a named host packed by curves.

**During each stage, the named host against one flat host:**

| Read | Source | Stop when |
|---|---|---|
| Host-memory ends | `/metrics` (build step 1) | any one on a named host |
| Swap in use | `/metrics` | above half the swap at any time |
| Readings above the host's sum | the mean signed error as in the gate above | on the named host, above 1% of its schedulable memory at 0 s or 60 s |
| Late runs: runs longer than their class's 90th percentile run time | job records | on the named host, more than twice the flat host's share |
| Run time per class | job records | p50 more than 5% slower than on the flat host |
| Queue wait and jobs per hour | `js usage` | no better than the flat host after a working day: memory curves buy nothing there, so turn them off |

- **A host-memory end is a stop, whoever it ended.** The job is retried and its class is taught (build step 1).
- **The class that caused the miss may be another one.** That class stays on its curve until one of its completed
  runs fails check 3. Stopping on the first end is what covers that gap.
- **Late runs** are the case the sum does not cover (section 2).

The build adds to `/metrics`:
- per host: host-memory ends, swap in use and the memory charge (build steps 1 and 3);
- the sum's own placement verdicts (`js_memory_remaining_max_*`, step 3; the shadow's own verdicts and
  projection counters are deleted). Its too-low and check counters, which
  read the largest figure of a host's per-slot charge, were replaced by the records of
  the recorder of [curve-sum.md](curve-sum.md) (`js_host_sum_prediction_*`);
- a `memory-curve` refusal reason, now the first point over of a candidate's curve, a `memory-no-swap` refusal reason for a
  judged host with no swap behind its jobs, and a count of memory-curve classes against flat.

## 7. What the build pull requests test
The minimum, in the repository's simulator and unit tests:
- **Two jobs at their own ages:** two running jobs of one class at different ages are charged exactly their class's curve at
  each age (`two_running_jobs_are_charged_exactly_their_curves_at_their_own_ages`); a job past its class's peak is charged
  less than flat, and a queued job fits beside it where the flat booking queues.
- **Peaks at different ages:** two jobs whose class peaks come at different ages share a host that one
  remaining-peak number each would have filled; two whose peaks fall at the same point are refused as
  `memory-curve` there, naming the sum, the candidate's figure, the limit and the offset.
- **The curve:** a job's term is, at each point, the recency-weighted mean, by run, of what the kept runs that reached that
  point held there; a run that ended is left out of the points past its end and never counts 0; with no margin and no cap
  at flat (`a_class_with_two_kept_runs_is_charged_their_weighted_mean_not_the_larger`,
  `an_ended_run_is_left_out_of_the_points_past_its_end`,
  `nine_short_runs_and_one_long_run_charge_a_young_and_an_older_job_the_runs_still_running`).
- **The report raises its own job's term to its predicted end, and only its own:** at every offset before its curve's end a
  job's term is the larger of its curve there and its fresh report, never the two added, a report below the curve leaves the
  curve, and a class-mate's report raises no other job (`a_job_s_report_is_a_floor_under_its_term_until_its_curve_ends`,
  `a_report_above_the_curve_is_held_to_the_curve_s_end_not_added_to_it`,
  `a_class_mate_s_higher_report_does_not_raise_another_job_s_term`).
- **The reading:** the host term is the reading less the jobs it saw and the leases, read from `jobs_memory_bytes` and, from
  an agent that sends none, from the working set and the swap in use
  (`the_reading_is_what_the_actions_group_held_and_falls_back_to_working_set_and_swap`); a job started after the reading is not
  subtracted from it.
- **No removed term:** no class floor, margin, report at every slot or residual held at every slot raises a charge.
- **A point of 0 is not tested:** a candidate whose figure is 0 at a point is not refused there, whatever the sum is
  (`a_point_where_the_new_term_is_zero_does_not_refuse`).
- **No swap:** a judged host whose hello reports no swap (Linux: no swap or zswap off; Mac: compressor false) is
  refused every queued job as `memory-no-swap` with the facts its agent stated, whatever its reading; one that
  reports a swap (or the compressor) is charged.
- **Judged host:** the room and the store test no memory on it (capacity `u64::MAX`); `booked_memory_refusal`
  still reports the flat figures; two servers deciding on one host are kept apart by `Placement::seen`.
- **A class with one run or none:** a class with one kept run is charged that run; a class with none whose runs measured a
  memory figure is charged the largest of its last 32 peaks for as long as the job runs, with no margin, and no class after it
  is read ([curve-sum.md](curve-sum.md), section 3); a class with none and no figure is its target class's or its kind's curve
  when one has a run, read the same way; a key never seen the cold memory
  (`a_class_with_no_kept_run_is_the_most_of_its_peaks_for_its_life`, `a_key_never_seen_takes_cold_memory_bytes_for_its_life`).
- **Outlived every run:** a job that outlives every kept run is its kin's curve at its age, else its flat figure for as long as
  it runs, or its report when that is larger. It is a miss in check 3 only if its memory then rose.
- **The shadow's counts:** under `shadow` the `js_memory_remaining_max_*` counts are those of the sum (its too-low and check
  counts were replaced by the recorder, `js_host_sum_prediction_*`).
- **A slow job:** a job at half its class's speed is charged below its coming peak, and the reading refuses the next job
  once its memory rises.
- **One charge with the shadow's counts:** the shadow's sum is the placer's, so a host the placer charges
  has the same sum in the counts; ten jobs of one class on a host that fits six are placed six.
- **Above its profile:** a running job above its charge raises the sum at the next heartbeat. The next job is charged what the host
  then holds, and the running job runs to its end.
- **Each check at its boundary:**
  - one held-out miss in 16;
  - an exact peak 1 byte over the age-0 booking;
  - 11 against 12 whole series;
  - spread 2.0 against 2.01.
- **Other leases:** an action lease or a VM on a named host counts in `L` at its flat cost. A VM is still refused by
  the flat guard on a curve-packed host.
- **Stop level:** measured use at schedulable memory refuses every job, flat or curve.
- **The store's capacity:** on a judged host the store is handed no memory limit; on a host not judged, two
  placements in one pass, and a job committed by another instance after the read, still meet the flat test.
- **Canary and off:**
  - an unnamed host books flat;
  - a named host outside `server.curve_hosts` is refused at start;
  - with the key absent, placement matches main's placer on the same queue, job for job.
- **Host-memory end:**
  - a job the kernel ended for host memory ends with `RESULT_REASON_HOST_MEMORY`;
  - it is requeued at once without a retry policy and outside `max_attempts`, a service-sized job booking at least
    twice the larger of its booking and what it held;
  - it avoids that host, and it is retried however often;
  - an attempt that held all its booking when the booking could not grow ends the job `FAILED`, reason `MEMORY`;
  - a job with a retry policy keeps its whole `max_attempts` for its own retries after a host-memory end;
  - its class is taught a held sample of its peak, and the run is scored in check 3 by its series up to the kill;
  - an agent of the release before sends a plain failure, handled as today.
- **Own-limit end (build step 1d):**
  - a job whose memory the history sizes, killed at its own limit, is queued again at once without a retry policy,
    booking twice the larger of its booking and what it held, and succeeds there;
  - a job with a retry policy keeps its whole `max_attempts` after a retry for memory;
  - a job that names its memory, a kill below its booking and a cancel end the job `FAILED`, reason `MEMORY`;
  - a job every booking kills ends after its booking reached the largest host, its events naming each booking;
  - the next job of its class books at least what the kill asked for.

## 8. Considered and not chosen
- **A per-job limit, `memory.high`, or evicting or moving a job when a host runs short.** Each kills, throttles or
  moves a running job on an estimate. B14 forbids a per-job, per-lease or per-pod memory limit, and any
  limit on the jobs' slice. The package once gave the slice `MemoryMax=85%` as a backstop (section 3, step 5). It
  was removed: the host's swap is the jobs' margin, and the host is protected by placement, floors and OOM scores.
- **One remaining-peak number per job** (the first build of section 2). It charged a job its late peak from its
  first second: five compiles that will each peak at 44 GiB near their end were charged 220 GiB of a 243 GiB host
  while holding far less. The per-slot charge replaced it, and the exact sum of [curve-sum.md](curve-sum.md) that.
- **A margin, a percentile above the middle or a class floor in the charge.** The owner's ruling (2026-12-12) is that
  swap is the margin; its ruling of 2026-12-30 makes swap the emergency fallback, never planned on, with a job's own
  report raising its charge ([memory-host-charge.md](memory-host-charge.md), section 2). They were deleted in memory charge
  step D, and a host with no swap is refused, not charged with them.
- **Charging by a job's progress, not its age.** It would cover a slow job, but the job service has no measure of
  progress.
- **Keeping js-sched's flat memory guard on named hosts.** Curves would give nothing back (section 3).
- **A host-memory end as `Lost`.** A lost attempt retries only under the job's own retry policy, and it teaches
  nothing.
- **A fixed number of retries for memory, or a step set per pool.** Either is a setting no measurement fixes. The
  doubling up to the largest host bounds the retries by what the hosts have.
- **Running a kill below its booking again.** Its limit is the job's own, so every booking up to the largest host
  would be killed at the same point.
- **A learned margin per class.** It is one more estimate that can be wrong. The held-out check does its job.
- **Charging a queued job's flat booking in the pass.** The candidate is tested by its own age-0 row; the store
  books it flat.
- **Keeping the store's flat memory check on a judged host.** A flat total cannot hold a rule over time, so the
  store's memory is lifted as CPU's is, and `Placement::seen` keeps two servers apart.
- **A new setting, or a per-host percent, for the stop level.** B14 allows only `memory_schedulable_percent`, and it
  is one per server.
- **Counting swap as room.** A host would book onto disk, and its jobs would slow.
- **A runtime check that a named host has swap.** It is machinery for a config mistake (B20). The lead checks once.
- **`earlyoom` or `systemd-oomd` on the hosts.** They kill earlier than the kernel and pick victims by their own
  rule.
- **Memory curves on `server.curve_hosts` itself.** Memory could not be turned off while CPU curves stay on.
