# Booking memory from the learned profiles, without killing a job on a wrong estimate

Status: design for review. Built: step 1a, the retry of a job the kernel ends for host memory (at
once on another host, whatever its policy and however often), the pools' default of 90 for
`memory_schedulable_percent`, step 1b, what such a run teaches its class
(komira-ai/jobscheduler#1317), step 1d, the retry with more memory of a job killed at its own
memory limit, step 2, the memory shadow (komira-ai/jobscheduler#1254), and step 3, the remaining
maximum with its checks and its own shadow counts (komira-ai/jobscheduler#1319). The placer does
not read the swap in use the agents report (step 1c, komira-ai/jobscheduler#1315) yet, so `R`
reads the non-file memory alone.

**Changed by the owner's ruling for curves (as komira-ai/jobscheduler#1336 did for CPU):** a class
is charged its remaining maximum from its first kept memory run, with no count of runs to wait
for; the six checks of section 4 are measured and counted on `/metrics` and gate nothing; and under
`on` every curve host whose agent reports a memory cap (`memory-cap-bytes`) at or below its memory books memory by remaining maximum unless `--memory-curve-hosts` names some
(section 1, "Only a capped host is judged by curve"); every other host books it flat.
Where the sections below say a class books flat until a check holds, or that a host must be named,
read them as the design this ruling replaced.

**Changed again: a running job is charged slot by slot, not by one number.** The remaining maximum
below was one figure per job, its largest remaining peak, charged from the job's first second.
Five compiles that will each peak at 44 GiB near their end were charged 220 GiB of a 243 GiB host
while holding far less, and work queued on idle hosts. A running job is now charged, at each of the
65 slots ahead, the 90th percentile by run of what the runs that reached its age held at that slot
(section 2); the host's charge is the sum of its jobs' rows with `L` and `R`, a candidate is tested
by its own age-0 row, and the first slot over refuses it as `memory-curve` (sections 2, 3 and 5).
Jobs whose peaks come at different ages share a host, and jobs whose peaks would meet are refused.
Where the sections below speak of the remaining maximum as the charge, read the row of it at the
slot in question; the remaining maximum is now the largest of the row's figures.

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
- **Only a capped host is judged by curve.** A host is judged by its jobs' memory curves only when its agent
  reports a memory cap on its jobs together (`memory-cap-bytes`: the lowest `memory.max` on the agent's cgroup path,
  the js-agent package's `MemoryMax=` on `jobscheduler.slice`) at or below the host's memory, which is its
  schedulable memory plus the share `memory_schedulable_percent` leaves for the system. Every other host keeps
  the flat memory test and js-sched's flat memory guard, whatever the curve mode: a host whose agent reports no
  cap (an agent of an earlier release, a host without the package's slice), a value that is not a number of
  bytes, or a cap above its memory, which bounds nothing it could hold. The reason: on a capped host a wrong curve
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
- **The profile is learned and projected, not booked.** Under `shadow` and `on` the service learns a memory profile
  per class from the runs' memory series. The memory shadow turns it into a class's memory curve
  (`MemoryCurve::of`, `crates/js-sizing/src/memory_curve.rs:32`).
  - **Before 128 s:** per 2 s slot, the 90th percentile by run (each run its decay weight) of the slot's largest
    second over every kept run, a run that had ended counting as 0: the row a job at age 0 is charged (section 2,
    "The per-slot charge").
  - **From 128 s on:** per 32 s span, the same of each run's most in the span.
  - Each slot carries the flat margin and is held to at most flat, and is 0 where the percentile is 0. A class has no
    curve here until it has scored 16 runs.
  - The shadow projects each host per slot (`crates/js-sched-placer/src/memory_shadow.rs`). It counts each placement
    `same`, `sooner` or `later`, and compares each heartbeat reading with the projection.
  - Nothing that books or places a job reads it.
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
| 1 | What a running job is charged | A row of 120 slots (64 of 2 s, then 56 spans of 32 s): at each slot ahead of its age, the 90th percentile, by run, of what its class's kept runs that reached the job's age held at that slot (an ended run holds 0), with the flat margin, never above flat, and the flat booking at every slot once it has outlived every kept run. A candidate is tested by its own age-0 row. A queued job books flat in the store (section 2) |
| 2 | The margin, and how it is learned | The curve's own margin, x1.2 + 128 MiB on the class's 90th percentile, not tuned per class. A class learns whether it may use its curve, from a held-out check (sections 2, 4) |
| 3 | What protects a host when real memory passes the projection | No per-job limit (as today). A measured floor. `memory_schedulable_percent` 90, the pools' default, as the level where a host stops taking jobs. 32 GiB of encrypted swap with zswap as the cushion. The scheduler never kills, throttles or moves a job (section 3) |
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
2. **The memory shadow.** Built (komira-ai/jobscheduler#1254). Its per-slot counts on the farm set the margin and the
   cushion.
3. **The remaining maximum on named hosts** (since changed to the per-slot charge of section 2), behind `--memory-curve-hosts`, with the checks of section 4 and the tests
   of section 7. Under `shadow` it adds the remaining maximum's own `sooner` counts beside the per-slot
   ones (its too-low counts were replaced by step A of [memory-host-charge.md](memory-host-charge.md)), so the
   two can be compared on the same days. It runs under `shadow` for at least two working days before
   step 4. Built; no host is named yet.
4. **Host preparation, then the canary.** Swap on the named host; `memory_schedulable_percent` is already the pools' default, 90. Then one
   host for a working day, three hosts, all six.

## 2. What a job is charged

### On a host with swap and zswap: the mean charge
A judged host whose agent's hello reports swap (`swap-bytes`, more than 0) and zswap on (`zswap`) is charged by
the mean charge of [memory-host-charge.md](memory-host-charge.md), section 1, in place of the charge this section
describes (that page's step C; `crates/js-sched-placer/src/memory_room.rs`, `memory_mean.rs`):
- each job is charged its class's recency-weighted mean row by run, with no margin, no 90th percentile, no cap at
  flat and no class floor; a slot that covers several ages takes their mean;
- its own report is carried ahead only by the share of its class's runs still running;
- a queued job is tested by its mean row from age 0.

The rest of this section is the charge of every other judged host: one that reports neither fact, or one of them.
A host that stops reporting them is charged by it again from the next walk.

### The charge at each slot ahead
The remaining maximum below is the largest of a job's charge row, and the figure the shadow's own
counts and section 6's tables still name. The charge itself is the row of section 2's last part,
"The per-slot charge". The enforced charge is built from the curve the shadow already computes (`MemoryCurve`,
`crates/js-sizing/src/memory_curve.rs`) and the kept runs it is read from. The shadow's per-slot booking and
projection are read from the same rows (`MemoryCurve::booking` is the row at age 0, `MemoryCurve::charge` a slot of
the row ahead), so the shadow and this charge judge one rule.

For a running job of age `a`, its **remaining maximum** is read from the kept runs that reached `a`'s slot:
- **each such run's remaining peak:** its largest value from that slot to its end, its peak after 128 s included;
- **their 90th percentile by run:** the first value, from the lowest, at which the runs' decay weights reach 90% of
  all (nearest rank). Each run weighs its decay weight alone, not its load, so a few heavy runs do not carry the
  percentile by their size. With fewer than ten runs of equal weight it is their largest; when every run is too old
  to weigh, their largest;
- **in the tail,** the same of the peaks after 128 s of the kept runs that lasted past it;
- **with the flat margin** (x1.2 + 128 MiB).

It is held to at most the job's flat booking, and is the flat booking once no kept run reached the job's slot. A
job's **age-0 charge** is its remaining maximum at age 0: the 90th percentile of the class's runs' peaks.

**Why a percentile, not the largest (MEASURED, 0.1.554).** As first built, the remaining maximum was the largest,
over every slot from `a` on, of the curve's figure there, and a slot that only a few long runs reached carried their
own value. One build target's compile actions are one class (its history key, `<target> <kind>`): hundreds of small
compiles of 2 to 4 GiB and a few large ones of 12 to 50 GiB. Only the large ones last long, so the late slots were
theirs, and every job of the class was charged the large compiles' peak from its first second. Ten minutes after the
service took the remaining maximum on, every Linux host held 6 jobs booked about 44 GiB each (257 to 262 GiB booked,
about 73 GiB used), 100 jobs were queued, and each host refused about 600 placements as `memory-curve`; booked flat,
the same hosts had held 7 to 29 jobs. The percentile charges a new job what nine in ten of its class's runs held.

- **The charge rises as a job outlives the small runs.** The runs that reached a later age are the long ones, so a
  job still running when the small runs of its class have ended is charged what the long runs held. For a fixed
  profile it no longer only falls with age.
- **A job that holds more than its charge shows in its host's reading, and in its own report.** A job's present
  figure (what the shadow's curve says it holds now) is held to at most its remaining maximum, so the residual `R`
  of section 5 takes in, in full, whatever the host holds beyond its jobs' charges. Under `on` a job that reports
  holding more than its row is charged that at every slot ahead, whatever its flat booking, and so is every job of
  its class as young or younger at the slots where it will be in its tail, queued or running (section 3): `R`
  alone would carry the excess once, now, and charge the slots ahead and the class's other jobs the old row again. The 10% of a host that is never booked, the host memory
  kill's retry on another host and the retry with more memory of a job killed at its own limit (section 3, build
  step 1) cover the large job placed at a small job's charge.
- Between passes the profile can change, through decay weights or a newly taught run. Then a charge can rise at the
  same age. That is the class learning, and the measured floor holds the host meanwhile.
- **A job that outlives every kept run of its class is charged flat.** A job that reaches 128 s in a class no kept
  run of which lasted that long is such a job. The shadow charges it the same (below).
- **A queued job is charged its flat booking in the store.** A pass tests each candidate by its own age-0 row
  (below); the store books it flat, and from the next pass on a placed job counts at its row.
- **No survival weighting,** as in the shadow. A job still running is charged as if it runs on.

What the profile gains for this. It is learning state, kept in the state store with the profile and loaded at
a start, or rebuilt from the job records when none was kept, as the profile is (`sizing.md`, "Where the history
lives"). None of it is on the start path.
- **A window of 16 runs for whether the memory series was whole.** The existing window counts the CPU series.
- **A window of 16 runs for the held-out check** (section 4, checks 3 and 4).
The figures the charge needs, each kept run's slot maxima and its peak after 128 s, are already kept
(komira-ai/jobscheduler#1254).

**The bound on new state.**
- Per class: two 16-run windows, for the classes the profiles' 256 MiB holds (`PROFILE_BYTES`; 2048 classes,
  `MAX_PROFILES`, when this was written).
- Per curve host and pass: one memory charge of 120 slots, beside the 65-slot CPU table it is computed with.
- Per job: no count of host-memory attempts; each raise of a service-sized job's booking doubles it, up to the largest host.

### The per-slot charge
One remaining-peak number charged a job its late peak from its first second. Five compiles that will
each peak at 44 GiB near their end were charged 220 GiB of a 243 GiB host while holding far less, and
work queued on idle hosts. The charge is now a row, `MemoryCurve::ahead(age)`
(`crates/js-sizing/src/memory_curve.rs`), over the 120 slots ahead of a running job of age `a` (64 of 2 s
to 128 s ahead, then 56 of 32 s, the last open-ended):
- **At slot `k`** (the ages `a` reaches over slot `k`; from 128 s of age on, the spans of 32 s, the last from
  1888 s): the most, over those ages, of the 90th percentile by
  run (decay weight, nearest rank, as above) of what the kept runs that reached the job's own slot held there, a run
  that had ended by then counting as holding 0. In a span, each run's most in that span (`TailSpans`; a run its class
  kept before spans were stored is read at its peak after 128 s in every span it reached). 0 where nine in ten of
  them by weight had ended: the job is charged its class's curve from its age on, over the runs it is one of.
  This is #1364's choice of runs and the tail rule, kept.
- **Why ended runs count as 0 (MEASURED, with komira-ai/jobscheduler#1438's refusal line).** From
  komira-ai/jobscheduler#1377 to this change, a run that had ended was left out instead: a job charged at `k` was
  charged as one still running there. For a class of many short runs and a few long, large ones, that is the long
  runs from the age the short ones end on, for every young job of the class at once. On one Linux host, 19 running
  compiles that held 82,962 MiB were charged 208,101 MiB at 320 s ahead and the host refused about 1,200 placements
  a pass, 156 GiB available: two young compiles of a class whose runs that day peaked at 5 to 10 GiB but for 3 of 71
  (34 to 36 GiB, 30 to 48 minutes long) were charged 24,704 MiB each there and 39,860 MiB at 23 minutes ahead. The
  rule had been chosen after one walk placed 15 jobs of a class of nine short runs and one long 46 GiB run on a 251
  GiB host, their long runs came together, and the host stopped answering. A host whose memory is judged by curve
  now holds its jobs in a slice capped below its memory (section 3, step 5), so such a burst ends a job inside the
  slice and the host stays up; the job's host-memory kill raises its class's booking (komira-ai/jobscheduler#1317),
  and the class's live floor charges its next jobs what its large ones hold. A run that is one in ten or fewer of
  the class's weight at an age is the one the 90th percentile leaves out, as it is at every other step of the
  charge.
- **Margined and capped:** the flat margin (x1.2 + 128 MiB) on that figure, held to at most the flat booking, and
  0 where the percentile is 0.
- **A job whose own age no kept run reached** is charged the flat booking at every slot.
- **Never above the remaining maximum** for a job younger than 128 s: no run holds more at an age than its peak from
  the job's age on. Under `on`, a job that reports holding more is charged that instead, whatever its flat booking
  (section 3).

**The host's charge.** At each slot `k`, `H(k) = S(k) + L + R`: `S(k)` the sum of the running jobs' figures at
slot `k`, `L` and `R` held at every slot (section 3). A job with no curve, or that names its memory, adds its flat
booking at every slot; a placed job not yet started adds its age-0 row. `R` is the host's reading less the jobs'
present figures (each row's slot 0; 0 for a job not started, or started after the reading was taken, which holds
nothing the reading saw and is charged in full beside it) and `L`, never below 0.

**A job between two slots of its age.** Rows are per 2 s slot of a job's age, and the table's slots are 2 s from
now. A job partway into a slot of its age passes into the next one within each slot of the table, so each slot
charges it the larger of its row there and at the next. Without that, a peak beginning inside a table slot could
meet a queued job's peak for up to 2 s uncharged.

**The test.** A candidate is tested by its own age-0 row, `booking(k)`: it fits when `H(k) + booking(k)` is at
most the host's schedulable memory at every slot. The first slot over refuses it as `memory-curve`, naming the
memory `H(k)` held there, the candidate's `booking(k)` and the limit. Jobs whose peaks come at different ages
share a host; jobs whose peaks would meet are refused.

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
charge=13772MiB held=0MiB])
```

- `slot` and `ahead`: the first slot over, and how far ahead it starts.
- `jobs`, `leases`, `residual`: `S(k)`, `L` and `R`; they sum to `counted`.
- `reading`: the host's fresh reading. `reported`: how many of the host's jobs have a fresh report of what they hold,
  of how many. `held`: what those jobs hold. `above_held`: what those jobs are charged at the slot beyond it.
- `top`: the five jobs charged the most at the slot, each with its class (`-`: it named its memory), its age (`-`:
  not started, or placed by this walk), its charge there, what it reports holding (`-`: no fresh report) and what set
  the charge (`by`): `curve` (its class's row), `flat` (its flat booking), `held` (its own report, above its row) or
  `floor` (its class's live floor, above its row and its report).
- `classes`: the five classes whose jobs on the host are charged the most at the slot, with how many jobs, their
  charge there and what they hold.

### What it covers, and what it does not
- **It covers a peak still ahead on the clock.** Suppose a job whose class peaks at 20 s is now 10 s old. At the
  slots around 20 s its row holds that peak, so it counts there; before and after, it counts less.
- **It does not cover a slow job.**
  - A job running behind its class has its peak ahead of it in its own work, but behind its age on the clock.
  - Say its class peaks at 20 s and it runs at half speed. At 30 s its peak is still coming at 40 s, but its
    charge has already dropped to the slots after 30 s.
  - CPU curves on the same hosts make jobs late by design, so this is the case to expect, not a rare one.
  - **What protects a slow job:**
    - the 5% of each host that is never booked;
    - swap;
    - the measured floor, which sees the job's memory as it rises;
    - the held-out check, after the fact.
  - The stop table of section 6 watches for late runs.
- **The per-slot charge gives back the time before a peak, and covers a late job less.** It charges a job each
  slot's figure at the slot it will be in. That lets a job whose peak is late start beside one whose peak has
  passed, or has not come. A job late against its class moves its peak onto another job's, whichever charge is
  used. The row is wrong about it for longer than one number was, because it also drops a peak still ahead once
  the clock passes it.

### The shadow's counts check it, at flat density only
- **One rule, two tables.** The shadow books a queued job by the row of a job at age 0 and projects a running job by
  its row ahead, as this page charges them, whatever the class's runs (alike or mixed, a slot one run reached or
  many), with the same two floors of what jobs report holding (section 3): a running job at least what it holds
  now, and a job of a class, queued or running, at the slots where it will be in its tail at least what its
  class's jobs in their tail and at least as old hold. Its table is its own: built from its readings, its residual
  measured against what every live job holds now (its report, else its figure now)
  (a job placed since the reading included) and with no `L` (the reading holds the leases' memory).
- **Where they still differ.** The shadow reads a class's curve only once its profile has scored 16 runs and while
  its held-out check passes, and books the class flat before then; this charge reads it from the first kept run. Its
  residual is at most the charge's `L + R`. So where the queued job's class and those of the host's jobs have a
  curve in the shadow, the shadow's table at a slot is never above `H` there, and a job the charge admits on a
  judged host the shadow fits too.
- **The disagreement count.** A placement the charge admitted on a host it judged (under `on`) and the shadow
  refused is counted (`js_memory_curve_on_admitted_shadow_refused_total`), beside `later`: a class the shadow books
  flat, or a defect in one of the two tables. Step 3's own too-low counts, written under `shadow` beside the
  shadow's, measure the charge against the readings directly, and the go table reads both.
- **The counts were taken while the farm packs by flat bookings.** Enforcing curves packs a host denser by design.
  A miss that is harmless at flat density can be a kernel kill at 95%.
- **So the go table measures misses at flat density, and only the canary measures them at curve density.** That is
  why its first kill stops it.
- **DECIDES:** keep the per-slot charge on a named host only while the too-low share stays under section 6's go
  bar for the whole canary.

### The margin, and how it is learned
- The margin is the curve's: x1.2 + 128 MiB on the class's 90th percentile, the same sizing as the flat booking. The
  class's runs are the learned part.
- The margin is not tuned per class, because a learned margin is one more estimate that can be wrong.
- What a class learns is whether it may use its curve at all: section 4's checks.
- **DECIDES:** the shortfall, measured minus projected, from the shadow's "a host held more memory than its jobs'
  memory curves projected" lines on the Linux hosts.
  - If its p99 is above 12.6 GiB (5% of a host), the margin becomes x1.3 and the shadow runs again before any host is
    named.
  - The line's measure includes memory that belongs to no job, so this reads high.

## 3. What protects a host when its real memory passes the projection
From the first defence to the last.

1. **The class's own checks** (section 4). A class that misses books flat at the next pass.
2. **The measured floor.** A host's projected memory is `H = S + L + R`.
   - `S` is the sum of the running jobs' charges, taken at each slot ahead: `S(k)`, so `H(k) = S(k) + L + R`
     (section 2). Each job's row is its by-run 90th percentile at that slot, so a job past its peak adds less at
     the slots before and after it.
     - A running job is charged at every slot at least what it holds now, whatever its flat booking. The
       heartbeat lists each running job with what it holds (`memory_bytes`, the last point of the memory series
       its runtime records), and a report counts while at most 15 s old and from the job's own host. A class
       learns a larger population only when its runs end, which takes a quarter of an hour for the longest, so
       until then its running jobs are what shows it. A job with no fresh report (an agent from before the field,
       a runtime that records no memory) is charged its row and its class's floor (below).
     - The flat booking holds neither figure: it is learned from the runs that ended, as the row is, so a class
       whose live jobs outgrow its history shows it in their reports alone. MEASURED on the farm (komira's Mojo
       compiles of one target): the class's 538 ended runs peaked at 10.8 GiB at most and booked 12,800 MiB flat,
       and a group of its compiles that began later grew to 19 to 22 GiB and had not ended 20 minutes in. Held to
       the flat booking, their reports charged the class's next jobs 12,800 MiB at their tail; one host that books
       219,119 MiB took ten of them in two minutes and its jobs' slice sat at its cap with memory pressure full at
       97%.
   - `L` is the leases on the host that are not jobs, at the flat memory cost js-sched charges them.
     - Action leases and VMs can share a host with jobs: the registry's placer places a lease seeing the job
       allocations (`crates/js-sched-placer/src/jobs.rs:107-108`, INFERRED from that).
     - A whole-machine lease or a whole-host job holds the whole host, so it never shares one.
   - `R` is what the host's non-file memory plus its swap in use shows beyond what its jobs hold in it and `L`,
     never below 0.
     - What a job holds in it is what the job reports holding by a fresh report, else `M_j(0)`, its figure at its
       present slot, the row's slot 0; 0 for a job not yet started, or started since the reading.
     - A job that holds less than its figure now is netted of what it holds. Netted of its figure, the difference
       would be taken off `R`, which is held at every slot, and so given out at the slots where the job grows to its
       row: a compile of the farm's case holds about 512 MiB in its first seconds against a figure of 5.8 GiB, and
       five of them gave the next walk 27 GiB at every slot ahead.
     - It is the shadow's residual with swap added, read by this page's rule. A job's present figure is its row's
       slot 0, so `H` is never below the measured use plus swap.
   - A job fits when `H(k) + its age-0 row(k) <= the host's schedulable memory` at every slot `k`; the first slot
     over refuses it as `memory-curve`. At every slot from 128 s ahead on its row is at least its class's floor for
     age 0.
   - **The class's floor.** For a job of age `a`, the most that a live job of its class at least `a` old and at
     least 128 s old reports holding, on any host. Such a job is a run of the class that reached `a` and still runs,
     so a job of age `a` may come to hold what it holds, as the remaining maximum counts the runs that ended. Every
     job of the class is charged at least its floor at every slot at which it will be in its tail: a queued job at
     every slot from 128 s ahead, a job placed and not started the same (so its charge does not fall when it is placed), a running
     job from the slot where it reaches 128 s, and one already in its tail at every slot. A job older than every
     reporting job of its class is not raised by them: they say nothing of a run that reached its age. Neither this
     nor the floor of a running job sees a burst of a class placed before any of its jobs has grown. `R` and `L` are held at every slot: what the host holds beyond its jobs now
     is assumed to stay. A host charged by the mean charge (section 2) has no class floor: there a job's report is
     carried ahead by the share of its class's runs still running, and swap carries what a burst grows past it.
   - Swap is added because swapped pages have left the non-file figure.
   - A placed job that has not started yet is charged its age-0 row, so it counts before it uses anything.
   - A miss stops new jobs within one heartbeat.
   - Readings count while at most 15 s old, as for the shadow (`FRESH_MS`,
     `crates/js-sched-placer/src/memory_shadow.rs:43`). A named host whose last reading is older books flat.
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
4. **Swap with zswap in front: the cushion, and on a host charged by the mean charge the only margin.**
   - **The farm's Linux nodes run a 64 GiB swap file with zswap (lz4) in front.** The agent reports both in its
     hello (`swap-bytes`, `zswap`), and a judged host that reports both is charged by the mean charge (section 2):
     where its jobs then hold more than they were charged, the jobs' slice reclaims their memory into zswap and then
     swap, and the jobs slow down. Nothing of ours ends a job for it.
   - The earlier recommendation was 32 GiB of swap per named host, encrypted with a key made at each boot, with
     zswap (zstd) in front.
   - zswap keeps the first pages compressed in memory, so a small miss costs CPU, not disk.
   - Encryption is needed because run files on a tmpfs can be swapped (`crates/js-agent/src/cli.rs:221-224`).
   - Swap counts in `H` and is never room. A host that swaps takes nothing new.
   - **DECIDES:** the size is at least twice the largest shortfall in the shadow's "held more memory than ...
     projected" lines. If that is above 16 GiB, the cushion grows to match. If it is above 32 GiB, the step stops.
   - Swap is set up by the host's own configuration, outside this repository. The lead checks the size in
     `js host list` (build step 1) once, before naming the host. There is no runtime check (B20).
5. **The kernel, inside the jobs' slice.** If all of these fail, the kernel ends a job, as it can on a flat host today;
   on a host with swap, only once the slice's memory and the swap are both full. The job is retried on another host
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
  stay within the slice and the host stays up: what they hold beyond their charge goes to zswap and swap where the
  host has them, and the kernel ends a job inside the slice only when its memory and the swap are both full.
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
charged its remaining maximum from its first kept memory run whatever they say, and `/metrics`
counts the classes that pass each (`js_memory_curve_class_checks`). As designed, a class booked
flat at the next pass unless all six held.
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
- a host whose agent reports no memory cap at or below its memory (section 1);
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
  age-0 row against the host's per-slot charge, refused as `memory-curve` at the first slot over. The flat
  booked-memory figures are still reported by `booked_memory_refusal`.
  - **Two servers are kept apart by `Placement::seen`,** as for CPU curves. A placement carries the live
    allocations of its host the pass decided on, and the store refuses it (`HostMoved`) when the host holds another:
    a job another instance committed since this pass read the store, or one that ended and freed room, is a
    reason to decide again, not a hole in the test.
  - **This pass's placements** are added to the host's charge by their rows, so a later placement in the same
    pass is tested against them.
  - **A host that is not judged** (a reading older than 15 s, a host not named, a host whose agent reports no
    memory cap at or below its memory, or `shadow`) keeps today's flat memory test in the room and the store, and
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
| Placements the remaining maximum would make sooner, Linux hosts | its `sooner` count in shadow (build step 3) over all of `js_memory_curve_placements_total` | at least 5% |
| Readings above the projection | `js_host_memory_projection_low_total` over `js_host_memory_projection_checks_total`, per host | under 1% |
| Readings above the host's charge | `js_host_memory_held_above_total` over the `js_host_memory_held_over_predicted` count, `charge="today"`, per host and slot | under 1% |
| Shortfall when above: p99, and the largest | the "held more memory than its jobs' memory curves projected" lines, measured minus projected | p99 at most 12.6 GiB; largest at most half the swap |
| Refusals by reason, `booked-memory` against `cpu` and `cpu-curve` | `js_placement_refusals_total` | memory refuses at least as often as CPU |
| Largest memory a job names | `js usage` | below 90% of a host |
| Host-memory ends on the flat farm | `/metrics` (build step 1) | the rate before, to compare with |

These are measured at flat density (section 2). Only the canary measures a named host packed by curves.

**During each stage, the named host against one flat host:**

| Read | Source | Stop when |
|---|---|---|
| Host-memory ends | `/metrics` (build step 1) | any one on a named host |
| Swap in use | `/metrics` | above half the swap at any time |
| Readings above the host's charge | `js_host_memory_held_above_total` over the `js_host_memory_held_over_predicted` count, `charge="today"`, per host and slot | above 1% |
| Late runs: runs longer than their class's 90th percentile run time | job records | on the named host, more than twice the flat host's share |
| Run time per class | job records | p50 more than 5% slower than on the flat host |
| Queue wait and jobs per hour | `js usage` | no better than the flat host after a working day: memory curves buy nothing there, so turn them off |

- **A host-memory end is a stop, whoever it ended.** The job is retried and its class is taught (build step 1).
- **The class that caused the miss may be another one.** That class stays on its curve until one of its completed
  runs fails check 3. Stopping on the first end is what covers that gap.
- **Late runs** are the case the remaining maximum does not cover (section 2).

The build adds to `/metrics`:
- per host: host-memory ends, swap in use and the memory charge (build steps 1 and 3);
- the remaining maximum's own placement verdicts, beside the shadow's (step 3). Its too-low and check counters, which
  read the largest figure of a host's per-slot charge, were replaced by the per-slot records of
  [memory-host-charge.md](memory-host-charge.md), section 6, step A (`js_host_memory_held_*`, `js_job_memory_held_*`);
- a `memory-curve` refusal reason, now the first slot over of a candidate's row, and a count of memory-curve classes against flat.

## 7. What the build pull requests test
The minimum, in the repository's simulator and unit tests:
- **Past its peak:** a job past its class's peak is charged less than flat, and a queued job fits beside it where
  the flat booking queues. A job before its peak is charged its peak at the slots where its runs held it.
- **Peaks at different ages:** two jobs whose class peaks come at different ages share a host that one
  remaining-peak number each would have filled; two whose peaks fall at the same slot are refused as
  `memory-curve` at that slot, naming the memory held, the candidate's figure and the limit.
- **The row:** `ahead(age)` is the by-run 90th percentile of what the runs that reached the job's slot held at each
  slot, an ended run holding 0, margined and held to flat, 0 where the percentile is 0, and, for a job younger than
  128 s, never above the remaining maximum; a job past every kept run gets the flat booking at every slot.
- **Judged host:** the room and the store test no memory on it (capacity `u64::MAX`); `booked_memory_refusal`
  still reports the flat figures; two servers deciding on one host are kept apart by `Placement::seen`.
- **The sparse end:** in a class where 1 to 3 kept runs reached a slot, a younger job's charge counts those runs'
  own values there, not flat. It is at most flat, and below it when those runs held less. A class with 1 to 3
  heavy runs past 128 s is flat at every age.
- **Outlived by one slot:** a run that lasts one slot past every kept run is charged flat. It is a miss in check 3
  only if its memory then rose.
- **The rise:** a class whose longest runs are its heaviest gives a charge that does not rise with age. A job that
  outlives every kept run, including one that reaches 128 s where no kept run did, is charged flat, and that run
  counts as a miss when its memory then rose (check 3).
- **The remaining maximum's own counts:** under `shadow` its `sooner` counts are written beside the shadow's (its
  too-low and check counts were replaced by step A of [memory-host-charge.md](memory-host-charge.md)).
- **A slow job:** a job at half its class's speed is charged below its coming peak, and the measured floor refuses
  the next job once its memory rises.
- **One rule with the shadow:** a class's booking is its row at age 0 at every slot a kept run reached (a mixed class
  of 64 runs, its tail spans included), a running job is projected as its row ahead at every age, a host's `P(k)`
  is its `H(k)` at every slot, and ten jobs of one class on a host that fits six are placed six by the charge and
  fitted six by the shadow; a placement the charge admits and the shadow refuses is counted (section 2).
- **Above its profile:** a running job above its charge raises `H` at the next heartbeat. The next job is refused, the
  class books flat at the next pass, and the running job runs to its end.
- **Too little history:** 15 scored runs book flat, 16 may book the curve.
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
