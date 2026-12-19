# Booking memory from the learned profiles, without killing a job on a wrong estimate

Status: design for review. Built: the mean charge as the one charge (memory charge steps C and D of
[memory-host-charge.md](memory-host-charge.md), komira-ai/jobscheduler#1474 and the change after it), step 1a, the retry of a job the kernel ends for host memory (at
once on another host, whatever its policy and however often), the pools' default of 90 for
`memory_schedulable_percent`, step 1b, what such a run teaches its class
(komira-ai/jobscheduler#1317), step 1d, the retry with more memory of a job killed at its own
memory limit, step 2, the memory shadow (komira-ai/jobscheduler#1254), and step 3, the remaining
maximum with its checks and its own shadow counts (komira-ai/jobscheduler#1319; its charge is replaced, see the
notes below). The placer reads
the swap in use the agents report (step 1c, komira-ai/jobscheduler#1315) beside the non-file
memory, so `R` reads both: what the jobs pushed out to swap is still held.

**Read the notes below as history.** The charge they describe was changed a fourth time, and section 2 says what is
charged now. The slot rows, remaining rows and report floors they describe are
replaced by the exact memory sum, which the note at the top of [memory-host-charge.md](memory-host-charge.md) says.

**Changed by the owner's ruling for curves (as komira-ai/jobscheduler#1336 did for CPU):** a class
was charged its remaining maximum from its first kept memory run, with no count of runs to wait
for; the six checks of section 4 are measured and counted on `/metrics` and gate nothing; and under
`on` every curve host whose agent reports a memory cap (`memory-cap-bytes`) at or below its memory books memory by remaining maximum unless `--memory-curve-hosts` names some
(section 1, "Only a capped host is judged by curve"); every other host books it flat.
Where the sections below say a class books flat until a check holds, or that a host must be named,
read them as the design this ruling replaced.

**Changed again: a running job is charged slot by slot, not by one number.** The remaining maximum
below was one figure per job, its largest remaining peak, charged from the job's first second.
Five compiles that will each peak at 44 GiB near their end were charged 220 GiB of a 243 GiB host
while holding far less, and work queued on idle hosts. A running job is now charged, at each of the
65 slots ahead, a figure by run of what the runs that reached its age held at that slot (then the 90th
percentile, now the mean: section 2); the host's charge is the sum of its jobs' rows with `L` and `R`, a
candidate is tested by its own age-0 row, and the first slot over refuses it as `memory-curve` (sections 2, 3 and 5).
Jobs whose peaks come at different ages share a host, and jobs whose peaks would meet are refused.
Where the sections below speak of the remaining maximum as the charge, read the row of it at the
slot in question; the remaining maximum is the largest of the 90th-percentile row's figures, which the held-out
checks of section 4 still read.

**Changed a third time: from 128 s on the row is cut into spans of 32 s.** The row above had one
tail slot for every age from 128 s on, so a job 128 s old or more was charged its class's peak
after 128 s at every slot ahead, whatever its age: a compile past its peak was still charged it,
and compiles whose peaks came minutes apart were charged all of them at once. Hosts that book
memory by curve counted about 100 GiB more than their jobs held and refused work. The row now has
120 slots: 64 of 2 s to 128 s, then 56 spans of 32 s, the last from 1888 s on. For each memory run
its profile keeps, a class keeps the most the run held in each span (a store row of kind `t` beside
its class row), and a job is charged at each slot ahead what the runs that reached its age held at
the ages that slot covers, as the start slots already were (section 2). The CPU table, the
predictions' 65 slots and the backfill read the memory row's tail as one slot, its most.

**Changed a fourth time: the charge with margins is deleted, and a Mac is judged.** Every judged host is charged by
the mean charge of [memory-host-charge.md](memory-host-charge.md), section 1: each job its class's recency-weighted
mean row, no 90th percentile, no x1.2 + 128 MiB margin, no cap at the flat booking, no class floor, no report at every
slot and no largest of the ages a slot covers. A judged host whose agent reports no swap behind its jobs is refused
every queued job as `memory-no-swap`, not charged with margins. A Mac is judged through its compressor: its agent's
hello reports `compressor` (section 1). The memory shadow's per-slot projection with the old terms is deleted with its
metrics (section 2, "The shadow's counts"). Where the sections below still describe the removed terms, they say so.

A host-memory kill is still retried and taught (step
1), and the measured floor, the 10% that is never booked and the store's capacity rule of
section 5 still hold. It follows [placement-profiles-live.md](placement-profiles-live.md), whose
`--placement-curves on` books CPU by curve on named hosts and keeps memory on one flat number in every mode (its
question 4), and whose section 2, "Memory over time, in shadow", projects memory by curve and books nothing. The
owner has since asked that placement use the memory profiles too. This page says how, and what keeps a host safe
when a memory estimate is wrong.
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
- **Only a capped host, or a Mac that reports its compressor, is judged by curve.** A Mac has no jobs' slice and
  no cap; it is judged once its agent's hello reports `compressor` (true or false, `docs/design/agent-wire.md`), and is
  charged only when it is true (section 2). A Linux host is judged by its jobs' memory curves only when its agent
  reports a memory cap on its jobs together (`memory-cap-bytes`: the lowest `memory.max` on the agent's cgroup path,
  the js-agent package's `MemoryMax=` on `jobscheduler.slice`) at or below the host's memory, which is its
  schedulable memory plus the share `memory_schedulable_percent` leaves for the system. Every other host keeps
  the flat memory test and js-sched's flat memory guard, whatever the curve mode: a host whose agent reports no
  cap (an agent of an earlier release, a host without the package's slice), a value that is not a number of
  bytes, or a cap above its memory, which bounds nothing it could hold. A Mac whose agent predates the field books flat. The reason: on a capped host a wrong curve
  ends one job inside the slice, which is retried; on a host with no cap it takes the whole host. The cap is read
  from the host's last hello at each pass (`js host list` lists it), so a host whose agent is updated to report one
  is judged by curve at the next pass, with no restart of the server. It is the last item of what bounds the
  chance below, made a condition.
- **What bounds the chance:**
  - 5% of every host is never booked;
  - 32 GiB of swap, with zswap in front, absorbs a miss before the kernel acts;
  - a host stops taking jobs once its measured memory reaches the booked limit;
  - a class books its curve only after a held-out check of its last 16 runs;
  - the canary is one host, and the first such kill stops it;
  - the kernel's cap on the jobs' slice (section 3, step 5), which a host must report to be judged by curve at
    all.
- **A job the kernel ends for host memory is retried on another host, not failed.** It was not its fault. Its
  class is taught from the run. The job service has no such path today. Build step 1 adds it, and it is useful on
  flat hosts now.
- **So the rule is met only in the weaker sense:** nothing kills on an estimate, and the kernel's last resort is
  bounded, retried and stopped at its first case. Question 8 asks the owner whether that is acceptable.

### Where things stand (READ, MEASURED)
- **Memory is booked flat in every mode.** A job books the 95th percentile of its class's last 32 peaks (or the heavy
  mode that came back in two chunks of 32 of its last 256 to 288 runs, if higher, `sizing.md` 7.7), x1.2 +
  128 MiB, rounded up to 256 MiB, at least 1 GiB. It is never below the class's held samples or its kill floor
  (`Summary::peak_memory` in `crates/js-sizing/src/summary.rs`, [sizing.md](sizing.md)).
- **The profile is learned, and the mean charge reads it.** Under `shadow` and `on` the service learns a memory
  profile per class from the runs' memory series. On the hosts whose memory the walk judges under `on`, the placer
  charges each job its class's recency-weighted remaining row from it, and tests a queued job by the same row from age
  0 (section 2). Nothing else books or places by it.
  - **The 90th-percentile curve remains, and charges no host.** `MemoryCurve::of`
    (`crates/js-sizing/src/memory_curve.rs`) holds, per 2 s slot before 128 s and per 32 s span from then on, the 90th
    percentile by run (each run its decay weight) of what the kept runs held, a run that had ended counting as 0,
    with the flat margin, held to at most flat, and 0 where the percentile is 0. A class has no such curve until it has
    scored 16 runs. It is the memory a prediction states, the curve the held-out checks of section 4 score against, and
    backfill's end estimate.
  - The memory shadow counts each placement `same`, `sooner` or `later` by the mean charge, on every host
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
  is the booking test against `memory_schedulable_percent` (rule B14); the kernel's one bound is the host backstop of
  section 3, step 5, on all the jobs together. A job above its booking runs on, and its class books higher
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
  - The heartbeat carries the host's non-file memory (`crates/js-agent/src/usage/host.rs:62-86`) but not its swap in
    use. A job's own swap peak is reported at its end.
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
| 1 | What a running job is charged | Its class's recency-weighted remaining row (at each age ahead, what the runs still running at that age held there; `memory-host-charge.md` steps E and F) at each of 120 slots (64 of 2 s, then 56 spans of 32 s), from its age on: an ended run is not counted, its own report is carried ahead by the share of runs still running, and a candidate is tested by its own remaining row from age 0, the row it is charged once placed. A queued job books flat in the store (section 2). A judged host with no swap behind its jobs is refused every job as `memory-no-swap` |
| 2 | The margin, and how it is learned | None. Swap is the margin ([memory-host-charge.md](memory-host-charge.md), section 2). A class's checks are measured and gate nothing (sections 2, 4) |
| 3 | What protects a host when real memory passes the projection | No per-job limit (as today). The measured reading, which `H(0)` is never below. `memory_schedulable_percent` 90, the pools' default, as the level where a host stops taking jobs. 32 GiB of encrypted swap with zswap as the cushion. The scheduler never kills, throttles or moves a job (section 3) |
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
   - **The host reserve: the default of 90.**
     - A pool that sets no `memory_schedulable_percent` books 90% of each host's memory (`MemoryPercent::POOL_DEFAULT`,
       `crates/js-types/src/memory.rs`). It was 100. The pool files of the agent, elastic and joined pools read it.
       `MemoryPercent::FULL` still exists, and the scheduler's own default (`crates/js-sched/src/scheduler.rs`) and
       the fake pool are unchanged.
     - The reason is room for one job's peak, 22 GB, on a 252 GiB host: 25.2 GiB stays unbooked.
     - The reserve for the agent and the storage service is the measured floor plus the unbooked tenth. Both appear in
       the host's non-file memory reading that placement counts.
     - `memory.min` on the agent's supervisor leaf is a separate flag, added by its own change. `memory.min` or
       `MemoryLow` for the storage service is set in that service's own unit, outside this repository.
2. **The memory shadow.** Built (komira-ai/jobscheduler#1254). Its per-slot projection with the margin is deleted
   (memory charge step D); its counts are now of the mean charge (section 2).
3. **The remaining maximum on named hosts** (since changed to the mean charge of section 2), behind
   `--memory-curve-hosts`, with the checks of section 4 and the tests of section 7. Under `shadow` its `sooner` and
   `later` counts are those of the mean charge (`js_memory_remaining_max_*`; its too-low counts were replaced by step
   A of [memory-host-charge.md](memory-host-charge.md)). It runs under `shadow` for at least two working days before
   step 4. Built; no host is named yet.
4. **Host preparation, then the canary.** Swap on the named host; `memory_schedulable_percent` is already the pools' default, 90. Then one
   host for a working day, three hosts, all six.

## 2. What a job is charged

### The charge
There is one charge: the mean charge of [memory-host-charge.md](memory-host-charge.md), section 1, which that
page defines (`crates/js-sched-placer/src/memory_room.rs`, `memory_mean.rs`). It is not repeated here.
Which hosts take it:
- **A judged host whose hello reports a swap behind its jobs** is charged by it. On Linux that is `swap-bytes` above 0
  with `zswap` on. On a Mac it is `compressor` true (section 1, "Only a capped host is judged by curve").
- **A judged host whose hello reports none** (no swap, zswap off or not reported, the compressor or its swap
  inactive, or an agent of a release that reports neither) is not charged. Every queued job is refused there as
  `memory-no-swap` until a hello says otherwise (below). No margin stands in for the missing swap.
- **Every other host** (not named, no fresh reading, no cap or compressor fact, or `shadow`) books memory flat.

The terms, in short:
- each job is charged its class's recency-weighted remaining row by run (`memory-host-charge.md` steps E and F), from its age on, at each of the 120 slots ahead
  (64 of 2 s, then 56 spans of 32 s). A run that had ended by an age is not counted there, and 0 is charged where
  every run had ended. A slot that covers several ages takes the largest (the mean row, which nets the reading, takes
  their mean, an ended run holding 0);
- its own report is carried ahead only by the share of its class's runs still running;
- a job that names its memory is charged what it named at every slot; a job whose class (and target class) has kept
  no memory run is charged the larger of its class's flat figure, the mean of its last 32 peaks, and its fresh report
  (`memory-host-charge.md` step H); a job that has outlived every kept run is charged its report, else its flat
  figure;
- a queued job is tested by its own remaining row from age 0, the row it is charged once placed, and is booked flat in
  the store (below);
- the margin of the earlier charge (90th percentile by run with x1.2 + 128 MiB, held to the flat booking), the class's
  live floor, the report at every slot and the largest of the ages a slot covers are gone. Swap is the margin.

History in one line: the first charge was one remaining-peak number per job (section 8), then a per-slot row of the 90th
percentile, then the same cut into spans. Those are replaced. The 90th-percentile row remains in `js-sizing` for the held-out checks (section 4) and the prediction.

### The host's charge
At each slot `k`, `H(k) = L + R + sum_j b_j(k)`: `b_j(k)` each live job's figure at slot `k`, `L` and `R` held at
every slot (section 3). A placed job not yet started adds its remaining row from age 0, the row that was tested.
- `L` is the host's leases that are not jobs, at their flat memory.
- `R` is the host's reading less what the jobs it saw hold, never below 0. A job the reading saw counts its fresh
  report, at most its charge now, else its charge now (its slot 0). A job not started, or started after the
  reading was taken, holds nothing the reading saw and is charged in full beside `R`. So `H(0)` is never below the
  reading.

**The test.** A candidate is tested by its own remaining row from age 0, `b(k)`, the row it joins `H` by once placed: it fits when `H(k) + b(k)` is at most the
host's schedulable memory at every slot. The first slot over refuses it as `memory-curve`, naming the memory `H(k)`
held there, the candidate's `b(k)` and the limit. Jobs whose peaks come at different ages share a host; jobs whose
peaks would meet are refused. A queued job is booked flat in the store; from the next pass a placed job counts at
its row.

**What the refusal says filled the charge.** After those figures, the refusal (on the pass's line `a host refused
queued jobs in this pass`, and on its debug line) says what made up `H(k)` at the slot it names. Both of those are
debug lines, so the pass also says it at info, on a line of its own for the host (`a host refused queued jobs as
memory-curve; what filled its memory charge`, with `host=`, `refused=` the count of the pass, `job=` the latest, and
`detail=` the figures and terms below), at most once a minute of farm time per host
(`MEMORY_TERMS_EVERY_MS`, `crates/js-sched-placer/src/refusals.rs`):

```text
memory-curve x1 (latest job c-2: counted 13772MiB + new 12416MiB > limit 20480MiB slot=0 ahead=0s jobs=13772MiB
leases=0MiB residual=0MiB reading=1356MiB reported=0/2 held=0MiB above_held=0MiB top=[c-1 compile age=-
charge=12416MiB held=- by=curve; run-1 compile age=30s charge=1356MiB held=- by=curve] classes=[compile n=2
charge=13772MiB held=0MiB] undercharged=[])
```

- `slot` and `ahead`: the first slot over, and how far ahead it starts.
- `jobs`, `leases`, `residual`: `sum_j b_j(k)`, `L` and `R`; they sum to `counted`.
- `reading`: the host's fresh reading, its non-file memory and its swap in use together. `reported`: how many of the host's jobs have a fresh report of what they hold,
  of how many. `held`: what those jobs hold. `above_held`: what those jobs are charged at the slot beyond it.
- `top`: the five jobs charged the most at the slot, each with its class (`-`: it named its memory), its age (`-`:
  not started, or placed by this walk), its charge there, what it reports holding (`-`: no fresh report) and what set
  the charge (`by`): `curve` (its class's row, or its target class's), `flat` (its flat figure) or `held` (its own
  report, carried ahead, above its row).
- `classes`: the five classes whose jobs on the host are charged the most at the slot, with how many jobs, their
  charge there and what they hold.
- `undercharged`: the five jobs charged the furthest below what they report holding at the slot, the furthest first,
  in the form of `top`; a job with no fresh report, or charged at or above it, is not among them.

A host refused for want of swap says it by one line of the same pass, with the swap facts its hello stated:

```text
memory-no-swap x3 (latest job c-2: not schedulable for memory: its agent reported no swap to take what its jobs hold
beyond their charge (swap-bytes=0 zswap=none compressor=none))
```

- The facts are `swap-bytes`, `zswap` and `compressor` as the hello stated them, `none` for each it did not.
- The refusal is counted in `js_placement_refusals_total` with the reason `memory-no-swap`, once per queued job.

### Why ended runs count as 0 (MEASURED, with komira-ai/jobscheduler#1438's refusal line)
For a time (komira-ai/jobscheduler#1377), a run that had ended was left out of a class's figure instead, so a job
charged at slot `k` was charged as one still running there. For a class of many short runs and a few long, large ones,
that is the long runs from the age the short ones end on, for every young job of the class at once. On one Linux host,
19 running compiles that held 82,962 MiB were charged 208,101 MiB at 320 s ahead and the host refused about 1,200
placements a pass, 156 GiB available: two young compiles of a class whose runs that day peaked at 5 to 10 GiB but for 3
of 71 (34 to 36 GiB, 30 to 48 minutes long) were charged 24,704 MiB each there and 39,860 MiB at 23 minutes ahead. The
mean charge counts an ended run as 0 and weighs it as any other.

### What it covers, and what it does not
- **It covers a peak still ahead on the clock.** Suppose a job whose class peaks at 20 s is now 10 s old. At the
  slots around 20 s its row holds that peak, so it counts there; before and after, it counts less.
- **A job that holds more than its charge shows in its host's reading, and in its own report.** Its report raises its
  charge to what it holds at slot 0 and carries it ahead by the share of its class's runs still running. `R` takes in
  the rest of what the host holds beyond its jobs. Where the jobs together hold more than they were charged, the jobs'
  slice (on a Mac, the whole host) gives their memory to zswap (on a Mac, the compressor and its swap files) and the
  jobs slow down. Nothing of the scheduler's ends a job for it.
- **It does not cover a slow job.**
  - A job running behind its class has its peak ahead of it in its own work, but behind its age on the clock.
  - Say its class peaks at 20 s and it runs at half speed. At 30 s its peak is still coming at 40 s, but its
    charge has already dropped to the slots after 30 s.
  - CPU curves on the same hosts make jobs late by design, so this is the case to expect, not a rare one.
  - **What protects a slow job:**
    - the 5% of each host that is never booked;
    - swap;
    - the measured reading, which sees the job's memory as it rises;
    - the held-out check, after the fact.
  - The stop table of section 6 watches for late runs.
- **A burst placed before any of its jobs has grown** is charged each job's remaining row. Swap carries what the jobs then
  grow past it (`memory-host-charge.md`, section 5).
- Between passes the profile can change, through decay weights or a newly taught run. Then a charge can rise at the
  same age. That is the class learning.
- **No survival weighting.** A job still running is charged as if it runs on, by the share of runs that did.

What the profile gains for this. It is learning state, kept in the state store with the profile and loaded at
a start, or rebuilt from the job records when none was kept, as the profile is (`sizing.md`, "Where the history
lives"). None of it is on the start path.
- **A window of 16 runs for whether the memory series was whole.** The existing window counts the CPU series.
- **A window of 16 runs for the held-out check** (section 4, checks 3 and 4).

**The bound on new state.**
- Per class: two 16-run windows, for the classes the profiles' 256 MiB holds (`PROFILE_BYTES`; 2048 classes,
  `MAX_PROFILES`, when this was written).
- Per curve host and pass: one memory charge of 120 slots, beside the 65-slot CPU table it is computed with.
- Per job: no count of host-memory attempts; each raise of a service-sized job's booking doubles it, up to the largest host.

### The shadow's counts
Under `shadow` and `on` the memory shadow (`crates/js-sched-placer/src/memory_shadow.rs`) computes the mean charge
beside the memory test that places each job, on every host the room holds to a memory capacity and whose reading is
fresh, judged or not.
- **What it counts.** Each placement is `same`, `sooner` or `later`: `sooner` when an earlier walk placed the job
  nowhere while its row fitted a host the flat memory booking refused, `later` when its row does not fit the charge
  of the host it was placed on. They are `js_memory_remaining_max_placements_total` and
  `js_memory_remaining_max_sooner_milliseconds_total`. `js_host_memory_remaining_max_bytes` is the fullest slot of a
  host's charge at the last walk. The names keep "remaining_max" from the first charge; they count the mean charge.
- **What it no longer does.** The shadow's per-slot projection of each host by its jobs' curves with the margin, its
  counts against it (`js_memory_curve_placements_total` and its kin) and the count of placements the charge admitted
  and the projection refused are removed with that projection. There is one charge to count.
- **The records.** Beside them, each host's sums are compared with what its readings later showed
  (`js_host_sum_prediction_*`, the recorder of memory-host-charge.md), for CPU and memory, at 0, 60, 300 and 900 s
  ahead, by `definition` `ended0` (the sum placement reads) and `survivor`; a host's memory reading there is what
  its jobs held, or, from an agent that does not report it, its non-file memory and its swap in use together.
- **The counts are taken while the farm packs by flat bookings** on every host not judged. Packing by the mean
  charge is denser by design. A miss that is harmless at flat density can cost swap at 95%.
- **DECIDES:** keep the mean charge on a named host only while the readings above its charge stay under section 6's
  go bar for the whole canary.

### No margin
The charge has no margin and its class learns none: swap is the margin (memory-host-charge.md, section 2). What a
class learns is whether its curve passes section 4's checks, which are measured and gate nothing. The 90th-percentile
curve with x1.2 + 128 MiB (`MemoryCurve::of`, `crates/js-sizing/src/memory_curve.rs`) stays for the prediction's memory,
the held-out checks and backfill's end estimate. It charges no host.

## 3. What protects a host when its real memory passes the projection
From the first defence to the last.

1. **The class's own checks** (section 4). They are measured and counted, and gate nothing.
2. **The measured floor.** A host's charge is `H = L + R + sum_j b_j` (section 2).
   - `b_j(k)` is each job's remaining row at slot `k` ahead, so a job past its peak adds less at the slots after it and one before its peak adds it at the slots it reaches it.
     - A running job is charged at slot 0 at least what it holds now, whatever its flat booking. The
       heartbeat lists each running job with what it holds (`memory_bytes`, the last point of the memory series
       its runtime records, its pages in swap included on Linux), and a report counts while at most 15 s old and from the job's own host. A class
       learns a larger population only when its runs end, which takes a quarter of an hour for the longest, so
       until then its running jobs are what shows it. The report is carried ahead only by the share of the class's
       runs still running. A job with no fresh report (an agent from before the field, a runtime that records no
       memory) is charged its remaining row.
     - The flat booking holds neither figure: it is learned from the runs that ended, as the row is, so a class
       whose live jobs outgrow its history shows it in their reports alone. MEASURED on the farm (komira's Mojo
       compiles of one target): the class's 538 ended runs peaked at 10.8 GiB at most and booked 12,800 MiB flat,
       and a group of its compiles that began later grew to 19 to 22 GiB and had not ended 20 minutes in.
   - `L` is the leases on the host that are not jobs, at the flat memory cost js-sched charges them.
     - Action leases and VMs can share a host with jobs: the registry's placer places a lease seeing the job
       allocations (`crates/js-sched-placer/src/jobs.rs:107-108`, INFERRED from that).
     - A whole-machine lease or a whole-host job holds the whole host, so it never shares one.
   - `R` is what the host's non-file memory shows beyond what its jobs hold in it and `L`,
     never below 0.
     - What a job holds in it is what the job reports holding by a fresh report (at most its charge now), else its
       charge now, `b_j(0)`; 0 for a job not yet started, or started since the reading.
     - A job that holds less than its charge now is netted of what it holds. Netted of its charge, the difference
       would be taken off `R`, which is held at every slot, and so given out at the slots where the job grows to its
       row: a compile of the farm's case holds about 512 MiB in its first seconds against a figure of 5.8 GiB, and
       five of them gave the next walk 27 GiB at every slot ahead.
     - A job's present figure is its row's slot 0, so `H(0)` is never below the measured non-file use.
   - A job fits when `H(k) + its age-0 row(k) <= the host's schedulable memory` at every slot `k`; the first slot
     over refuses it as `memory-curve`.
   - **There is no class floor.** `R` and `L` are held at every slot: what the host holds beyond its jobs now
     is assumed to stay. A job's report is carried ahead by the share of its class's runs still running, and swap
     carries what a burst grows past it.
   - Swap in use is added to the reading the placer reads, so `R` reads the non-file memory and the swap in use
     together. Swapped pages have left the non-file figure and are still held: read alone, that figure fell when the
     jobs' slice sat at its cap and pushed the rest into swap, and the walk filled the host again while its swap was
     full. Swap in use is held memory, and swap is never room.
   - A placed job that has not started yet is charged its age-0 row, so it counts before it uses anything.
   - A miss stops new jobs within one heartbeat.
   - Readings count while at most 15 s old, as for the shadow (`FRESH_MS`,
     `crates/js-sched-placer/src/memory_shadow.rs:44`). A named host whose last reading is older books flat.
3. **The level where a host stops taking jobs: its schedulable memory.**
   - Once measured use reaches it, nothing fits, flat or curve, until use falls.
   - B14 allows one memory setting, `memory_schedulable_percent`, so the level is that setting.
   - **The pools' default is 90** (`MemoryPercent::POOL_DEFAULT`), where a pool sets no key. The reason is room for one
     job's peak, 22 GB, on a 252 GiB host: 25.2 GiB stays unbooked. At 95 it was 12.6 GiB, which one such peak
     fills.
   - **It applies to every host.** The setting is one per server: every pool must give the first pool's percent
     (`crates/js-lease-server/src/config/agent_setup.rs:102-107`). So the flat hosts and the Macs book 10% less too.
   - **Cost, measured at 95:** 94.7 GiB of the farm's 1,894 bookable: 75.5 on the Linux hosts and 19.2 on the Macs.
     At 90 the cost is larger, and this page states it rather than hides it (below).
     - In the measured hour the Linux hosts could book 1,435 of 1,510 GiB, against a peak minute of 1,472 booked.
       INFERRED: about 37 GiB of jobs wait longer in peak minutes.
     - The Macs ran 36 jobs in that hour, so their cost is small (INFERRED).
     - 90 costs the Linux hosts 113 GiB in that minute (the same hour's figures). It is the default all the same,
       for the room above: more jobs wait longer in peak minutes, and a host is less often killed for its memory.
   - **A job that names more than 90% of a host's memory can no longer be placed (INFERRED from the fit test against
     the cut capacity).** It waits with no host. Before the
     change the lead reads the largest named memory in `js usage`. Today's largest common booking is 16 GiB.
4. **Swap with zswap in front: the only margin.**
   - **The farm's Linux nodes run a 64 GiB swap file with zswap (lz4) in front.** The agent reports both in its
     hello (`swap-bytes`, `zswap`), and a judged host that reports both is charged by the mean charge (section 2):
     where its jobs then hold more than they were charged, the jobs' slice reclaims their memory into zswap, and the
     jobs slow down. Nothing of ours ends a job for it.
   - **The jobs' pages in zswap stay in memory: the agent turns zswap writeback off for them**
     (`memory.zswap.writeback` 0 on `actions/`, `crates/js-contain/src/delegate.rs`, step 8). Their compressed pages
     are charged to the slice and never written to the swap file; the swap file's slots hold their place, and its
     disk is the rest of the host's. With writeback off the kernel writes none of the jobs' pages to a swap device:
     a page zswap refuses (incompressible, or its pool full) stays in memory, and on a host with zswap off the jobs
     swap nothing, which is what `memory-no-swap` already assumes of such a host.
   - Why: on 2026-12-16 (two nodes) and 2026-12-17 (one node) the jobs filled a node's 64 GiB swap through zswap's
     writeback. Writeback runs inside reclaim, and the kernel charges the page it decompresses into past the slice's
     `memory.max` (reclaim's own allocations may exceed the limit rather than fail). The kernel's OOM report for the
     slice read a usage of 233.5 GiB against its 214 GiB limit (another node: 239 GiB), with `zswap_writeback_entry`
     in the stacks of failing allocations. The host's free memory fell below its minimum, new TCP connections
     failed, and the SeaweedFS filer beside the jobs stopped answering for about 25 minutes, until the kernel ended
     a job. Its own `memory.min` did not help: it keeps pages from reclaim, it does not make room for new ones.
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
     resource `memory`, `definition="ended0"`). The counters hold sums, so the largest single shortfall is not
     recorded; the swap in use of the named host during the stages (section 6) is what shows it. If the mean is above
     8 GiB, the cushion grows to match. If it is above 16 GiB, the step stops.
   - Swap is set up by the host's own configuration, outside this repository. The lead checks the size in
     `js host list` (build step 1) once, before naming the host. There is no runtime check (B20).
5. **The kernel, inside the jobs' slice.** If all of these fail, the kernel ends a job, as it can on a flat host today;
   on a host with swap, only once the slice's memory, zswap's pages included, is full and zswap takes no more of it. The job is retried on another host
   and its class is taught (build step 1). One such end on a named host means the lead turns memory curves off
   (section 6), and on a host charged by the mean charge it stops the switch of the next node
   ([memory-host-charge.md](memory-host-charge.md), step C).
   - The js-agent package gives `jobscheduler.slice` `MemoryMax=85%` (`packaging/js-agent/deb/jobscheduler-slice.conf`),
     the one host-level backstop B14 allows. It is a cap on all the jobs together, above the 90% of it that is booked,
     and it leaves the daemons beside the jobs what they use at their peak (93% left 17.6 GiB of 251.7, less than
     that), so
     the kernel's OOM runs inside the slice and never for the whole host. A job it ends has no OOM of its own in its
     lease, so the agent reports it `BusyNode` and the job service retries it as a host-memory end.
   - Why: on 2026-12-01 at 21:32Z a farm node's jobs slice reached 250 GB of a 251 GiB host with no swap. The host
     thrashed, `systemd-networkd` put the link in `Failed`, and the node lost its address and left the pool for
     five hours. With the backstop the same overrun is an OOM inside the jobs' slice.
   - Placement still books by `memory_schedulable_percent` and the curves. The backstop is not a booking input.
     The figures and the reserve arithmetic are in `docs/runbooks/crun-host-setup.md`.

**No per-job limit.** Each job keeps today's limit, which is none. A `memory.max` at the charge would turn a wrong
estimate into a kill. A `memory.high` would throttle. B14 forbids both.

**What replaces the flat memory guard on a named host.**
- js-sched's flat guard keeps the sum of every lease's flat memory within the host's memory
  (`flat_memory_refusal`, `crates/js-sched/src/admission/horizon.rs:161-172`). It is on by default.
- It is skipped only on a host whose agent reports a memory cap at or below the host's memory
  (`memory-cap-bytes`, "Only a capped host is judged by curve" above). Without the cap, runs that hold more than
  their curve charges have nothing to bound them: the host runs out of memory as a whole. With it, the jobs together
  stay within the slice and the host stays up: what they hold beyond their charge goes to zswap where the host has
  it, and the kernel ends a job inside the slice only when its memory, zswap's pages included, is full.
- It exists to bound a memory misfit shared by many keys, which the curves cannot see (`horizon.rs:34-41`), such as
  a toolchain change that raises every class at once.
- It must be skipped on a named host. Left on, it holds the flat sum to the host's memory, and curves give nothing
  back.
- What stands in its place is reactive: the measured floor, the 5% that is never booked, and swap.
  - A shared rise is seen as the host's memory rises, within one heartbeat, not before.
  - Each class goes flat once one of its runs fails check 3.
- That is the main risk this page takes, and the canary is how it is measured.

## 4. Fallback to flat
Since the ruling at the top of this page, the six checks below are measurements: a class is
charged its mean row from its first kept memory run whatever they say, and `/metrics`
counts the classes that pass each (`js_memory_curve_class_checks`). As designed, a class booked
flat at the next pass unless all six held. The checks score runs against the 90th-percentile curve, which charges no
host; they do not measure the sum placement reads (the records of `js_host_sum_prediction_*` do).
1. **Scored:** 16 scored memory runs (`CHECK_RUNS`), as CPU's check 1.
2. **Shaped:** the memory profile's existing `shaped` test, curve error at most 80% of flat (`FIT_PERMILLE`). A class
   whose memory does not change over its life gains nothing.
3. **Held out:** each of the last 16 runs was compared, when it was taught, with the charges the class booked before
   it. At each age `a`, its memory from `a` on was at most its remaining maximum at `a`. The count allowed is zero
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
   too. Named hosts are Linux.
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

**Compile classes.** Mojo compiles are the likeliest late or spiky runs: a link step near the end. Checks 3, 4 and
6 are what keep such a class flat until its runs show it safe. The tail booking under-weights a short late spike
(section 1), so check 4's exact peak matters most for them.

The stored booking is the flat number in every mode, as for CPU. It is what the store, the agent and a rollback see.

## 5. Where it sits, the canary and the off line

### In the placement pass, not the start path
- **The charge rows are computed in the pass** that builds the CPU table for each curve host (`curve_room.rs`,
  `begin_curve_walk`). It reads the live jobs' ages, the class profiles, the host's other leases and the latest
  heartbeat. Like the CPU table, it is rebuilt each pass, kept in memory and never stored.
- **The room and the store lift memory on a judged host, as for CPU on a curve host.** A flat total cannot hold a
  per-slot rule, so on a judged host (`on`, a memory curve host, a fresh reading) `Room::judge_memory` takes no
  charge: its line is held to every axis but memory, `Room::fits`, `fits_without_cpu` and `capacity` test no memory
  there, `Room::memory_refusal` reports none, and `commit_capacity` hands the store `u64::MAX` of memory. The
  engine judges memory itself, in `try_job` before the CPU curve test (`Engine::within_memory`): the candidate's
  age-0 row against the host's per-slot charge, refused as `memory-curve` at the first slot over. A judged host
  whose hello reports no swap is refused every queued job there, as `memory-no-swap` (`Engine::book_no_swap`), before
  the scheduler sees the job. The flat booked-memory figures are still reported by `booked_memory_refusal`.
  - **Two servers are kept apart by `Placement::seen`,** as for CPU curves. A placement carries the live
    allocations of its host the pass decided on, and the store refuses it (`HostMoved`) when the host holds another:
    a job another instance committed since this pass read the store, or one that ended and freed room, is a
    reason to decide again, not a hole in the test.
  - **This pass's placements** are added to the host's charge by their rows, so a later placement in the same
    pass is tested against them.
  - **A host that is not judged** (a reading older than 15 s, a host not named, a Linux host whose agent reports no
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
- **`memory_schedulable_percent` stays at the pools' default, 90, until a pool sets it higher.** That is a change to
  the pool config, in the same restart or a later one. At 90 the farm books 10% less than a host holds.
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
| Readings above the host's sum | the signed error over the pair count (`js_host_sum_prediction_error_signed_sum` over `js_host_sum_predictions_total`, resource `memory`, `definition="ended0"`), per host and offset: positive when the readings are above the sum. The records the earlier gates (the share of readings above under 1%, the shortfall when above at most 12.6 GiB) read are gone; the counters hold sums, so the gate is on means | the mean signed error at 0 s and 60 s is at most 1% of the host's schedulable memory above 0, and the mean absolute error at 900 s at most 12.6 GiB (`abs_sum_total` over `predictions_total`) |
| Hosts refused as `memory-no-swap` | `js_placement_refusals_total`, reason `memory-no-swap` | none on a host that has swap; each is a hello that reports none |
| Refusals by reason, `booked-memory` against `cpu` and `cpu-curve` | `js_placement_refusals_total` | memory refuses at least as often as CPU |
| Largest memory a job names | `js usage` | below 90% of a host |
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
- **Late runs** are the case the remaining maximum does not cover (section 2).

The build adds to `/metrics`:
- per host: host-memory ends, swap in use and the memory charge (build steps 1 and 3);
- the mean charge's own placement verdicts (`js_memory_remaining_max_*`, step 3; the shadow's own verdicts and
  projection counters are deleted). Its too-low and check counters, which
  read the largest figure of a host's per-slot charge, were replaced by the per-slot records of
  the recorder of [memory-host-charge.md](memory-host-charge.md) (`js_host_sum_prediction_*`);
- a `memory-curve` refusal reason, now the first slot over of a candidate's row, a `memory-no-swap` refusal reason for a
  judged host with no swap behind its jobs, and a count of memory-curve classes against flat.

## 7. What the build pull requests test
The minimum, in the repository's simulator and unit tests:
- **Past its peak:** a job past its class's peak is charged less than flat, and a queued job fits beside it where
  the flat booking queues. A job before its peak is charged its peak at the slots where its runs held it.
- **Peaks at different ages:** two jobs whose class peaks come at different ages share a host that one
  remaining-peak number each would have filled; two whose peaks fall at the same slot are refused as
  `memory-curve` at that slot, naming the memory held, the candidate's figure and the limit.
- **The row:** a job's mean row is the recency-weighted mean, by run, of what the runs that reached its age held at
  each slot, an ended run holding 0, with no margin and no cap at flat; a slot that covers several ages takes their
  mean; its report is carried ahead only by the share of runs still running (`MemoryCurve::mean_charge`); the reading
  is netted by it. A job on a host is charged its remaining row, and a queued job is tested by it from age 0: at each
  age, the mean of what the runs still running at that age held there, a slot over several ages taking the largest.
- **No removed term:** a job is never charged above its remaining row except by its own report; no class floor raises
  it, and a class-mate's higher report does not raise another job's charge.
- **No swap:** a judged host whose hello reports no swap (Linux: no swap or zswap off; Mac: compressor false) is
  refused every queued job as `memory-no-swap` with the facts its hello stated, whatever its reading; one that
  reports a swap (or the compressor) is charged.
- **Judged host:** the room and the store test no memory on it (capacity `u64::MAX`); `booked_memory_refusal`
  still reports the flat figures; two servers deciding on one host are kept apart by `Placement::seen`.
- **The sparse end:** in a class where 1 to 3 kept runs reached a slot, a younger job's charge is their weighted
  mean there, as for any class, not their largest and not flat.
- **Outlived by one slot:** a job that outlives every kept run is charged its report, else its flat figure. It is a
  miss in check 3 only if its memory then rose.
- **The remaining maximum's own counts:** under `shadow` the `js_memory_remaining_max_*` counts are those of the mean
  charge (its too-low and check counts were replaced by step A of [memory-host-charge.md](memory-host-charge.md)).
- **A slow job:** a job at half its class's speed is charged below its coming peak, and the measured floor refuses
  the next job once its memory rises.
- **One charge with the shadow's counts:** the shadow's `H(k)` is the placer's, so a host the placer charges
  has the same `H` in the counts; ten jobs of one class on a host that fits six are placed six.
- **Above its profile:** a running job above its charge raises `H` at the next heartbeat. The next job is charged what the host
  then holds, and the running job runs to its end.
- **Too little history:** a class with no kept memory run (nor its target class) is charged its flat figure, raised at
  every slot to the job's own fresh report.
- **Each check at its boundary:**
  - one held-out miss in 16;
  - an exact peak 1 byte over the age-0 charge;
  - 11 against 12 whole series;
  - spread 2.0 against 2.01.
- **Other leases:** an action lease or a VM on a named host counts in `H` at its flat cost. A VM is still refused by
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
  moves a running job on an estimate. B14 forbids a per-job, per-lease or per-pod memory limit. It allows one
  host-level backstop, the `MemoryMax=` of `jobscheduler.slice` (section 3, step 5): that limit is on all the jobs
  together, above the booked share, and turns a host-wide OOM, which stalled a node's network daemon until the node
  left the pool, into an OOM inside the jobs' slice.
- **One remaining-peak number per job** (the first build of section 2). It charged a job its late peak from its
  first second: five compiles that will each peak at 44 GiB near their end were charged 220 GiB of a 243 GiB host
  while holding far less. The per-slot charge replaced it.
- **A margin, a percentile above the middle or a class floor in the charge.** The owner's ruling (2026-12-12) is that
  swap is the margin ([memory-host-charge.md](memory-host-charge.md), section 2). They were deleted in memory charge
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
- **Keeping the store's flat memory check on a judged host.** A flat total cannot hold the per-slot rule, so the
  store's memory is lifted as CPU's is, and `Placement::seen` keeps two servers apart.
- **A new setting, or a per-host percent, for the stop level.** B14 allows only `memory_schedulable_percent`, and it
  is one per server.
- **Counting swap as room.** A host would book onto disk, and its jobs would slow.
- **A runtime check that a named host has swap.** It is machinery for a config mistake (B20). The lead checks once.
- **`earlyoom` or `systemd-oomd` on the hosts.** They kill earlier than the kernel and pick victims by their own
  rule.
- **Memory curves on `server.curve_hosts` itself.** Memory could not be turned off while CPU curves stay on.
