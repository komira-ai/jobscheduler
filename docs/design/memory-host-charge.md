# Charging a host for what its jobs will hold together

Status: Designed, not built. This page changes no code. It proposes how a host judged by memory
curves is charged: what its jobs will hold together, instead of the sum of each job's 90th
percentile. It keeps every live correction added after the over-admission of Mojo compiles on
2026-12-05. It follows [memory-over-time.md](memory-over-time.md) (the charge on main, its live
floor and its build steps) and extends the replay of
[placement-profiles-live.md](placement-profiles-live.md) (`js-cpu-replay`). Appendix A compares
Borg, Kubernetes, YARN and Twine.

Labels, as on the pages it follows:
- **READ**: read in the code on main.
- **MEASURED**: a figure measured on the farm, with its source where it is used.
- **INFERRED**: reasoned, not run.
- **DECIDES**: a number not yet measured that settles a choice, with the measurement that settles it.

## 1. The end state

A host whose memory is judged by curve (`--placement-curves on`, a memory curve host, a memory cap
reported, a fresh reading: [memory-over-time.md](memory-over-time.md), section 5) is charged, at
each of the 120 slots `k` ahead:

```
H(k) = L + R + Σ_j b_j(k) + U(k) + min( Σ_c X_c(k),  κ · √( Σ_c X_c(k)² ) )

  U(k)   = Σ over unconfirmed jobs j  of ( q_j(k) − b_j(k) )
  X_c(k) = Σ over confirmed jobs j of class c  of ( q_j(k) − b_j(k) )
  κ      = z(0.99) / z(0.90) ≈ 1.815
```

A queued job `x` fits when `H(k) + q_x(k) ≤ M` at every slot `k`, the same test as today, and the
host's jobs' slice showed no full memory stall since its last heartbeat (section 3.6).

The terms:
- **`j`** runs over the host's live jobs: running, placed and not started, and placed by this walk.
  **`c`** runs over their classes (the history key, `<target> <kind>`).
- **`q_j(k)`** is today's charge of the job at slot `k`, unchanged (READ: `charge_of`,
  `crates/js-sched-placer/src/memory_room.rs:554`). It is the job's row (`MemoryCurve::ahead` at its
  age: the 90th percentile by run of what the runs that reached its age held there, a run that had
  ended holding 0, with the margin x1.2 + 128 MiB, at most flat). It is raised to what the job
  reports holding now, and, at the slots where it will be in its tail, to its class's live floor.
  A job with no curve, or that names its memory, is charged its flat booking. Here `q_j` is also
  raised to `b_j(k)` where that is higher.
- **`b_j(k)`** is the job's **base**: the same, with the decay-weighted **mean** by run in place of
  the 90th percentile. It reads the same runs at the same slot, counts a run that had ended as 0,
  takes the same margin and is at most flat. It is raised to the job's report and its class's live
  floor exactly as `q_j` is. A job with no curve, or that names its memory, has `b_j = q_j =` its
  flat booking.
- **A confirmed job** has started and has a fresh report of what it holds, from its own host, at
  most 15 s old (`FRESH_MS`, as today). Every other job is **unconfirmed**: placed and not started,
  placed by this walk, the candidate, or a running job with no fresh report.
- **`U(k)`** is the unconfirmed jobs' excess, added in full. So an unconfirmed job is charged
  exactly `q_j`, as today.
- **`X_c(k)`** is the **excess** of class `c`: what its confirmed jobs' 90th percentiles add above
  their means. One class's excess adds up across its jobs. The excesses of different classes are
  **pooled**.
- **`L` and `R`** are today's, unchanged: the host's other leases at their flat memory, and what its
  reading shows beyond `L` and what the jobs started by the time of the reading hold (each job's
  fresh report, else its charge now).
- **`M`** is the host's schedulable memory, `memory_schedulable_percent` of the memory it offers.
  That is rule B14's one setting. This page adds no setting, cap or reserve.

**In words.** Every job is charged what its class's runs held on average at each age ahead. That
figure is never less than what the job holds now, or than what its class's live jobs show it will
hold. On top, the host keeps a reserve for jobs that hold more than their average:
- A job the host has not yet seen running (the candidate, a burst just placed, a job with no report)
  keeps its whole reserve, as today.
- Jobs seen running pool their reserves, class by class.
- Jobs of one class are assumed to rise together, so their reserves add up.
- Jobs of different classes are assumed to rise independently, so their reserves are pooled and
  sized for the 99th percentile of the host's sum. Each job alone stays at its 90th.
- The pooled reserve is never more than today's sum.

**What this gives** (each shown in section 3.4):
- **Never more than today, but where a class's mean is above its 90th percentile.** `R` is today's,
  and a candidate is charged today's row.
- **Exactly today's charge when one class carries all the pooled excess, or no job is confirmed.**
- **Any one class may reach its 90th percentile on every one of its jobs at once** while the others
  hold their average, and the host still holds. The pooled term is never below the largest `X_c`.
- **The live reading still corrects it.** A confirmed job is charged at least what it holds at every
  slot ahead, so `H(k)` is never below the reading, with today's one exception: a job with no
  report whose row falls.
- **As jobs grow, the reserve becomes base.** A job that reaches its 90th percentile has no excess
  left. A host whose jobs all reach theirs together is charged today's sum, at the heartbeat that
  shows it.

## 2. Why: the refusals the farm shows, and the case it must not repeat

### The refusals (MEASURED: the job service's refusal lines, 19:29Z to 22:29Z on 2026-12-11)
- Five Linux nodes of 88 threads and 251 GiB. Each refusal names a memory limit of 219,119 MiB.
- `memory-curve` refuses in 81% to 91% of the placer's refusal passes. 51% of passes refuse on
  memory alone, 36% on memory and CPU, and 14% on CPU alone. Memory, not CPU, is the main gate.
- At those refusals the jobs' charges summed to a median of 195,045 to 201,467 MiB per node, while
  the node's reading was 83,905 to 106,578 MiB. The nodes were charged about twice what they held:
  1.8 to 2.4 times, from the extremes of those ranges.
- The terms of the line (`jobs`, `leases`, `residual`) add up to `counted` exactly, and nothing is
  counted twice (READ: `crates/js-sched-placer/src/memory_terms.rs`, `refusals.rs`).
- About half of each node's memory sat unused while work queued, and long builds timed out waiting
  for hosts.

### Where the gap comes from (READ and INFERRED)
The charge is the design of [memory-over-time.md](memory-over-time.md) section 2, working as
written. Four parts make up the gap:
- **Each job's 90th percentile, summed.** Jobs are not all at their 90th percentile at once. For
  jobs whose memory varies independently, the sum of their 90th percentiles lies far in the tail of
  what they hold together. This is the only part this page gives back.
- **The margin.** x1.2 + 128 MiB on every job: about 1.2x by itself.
- **Real growth ahead.** The refusals fall up to about 9 to 14 minutes ahead, at slots where young
  compiles will hold far more than they hold now. That memory is real, and the charge is right to
  keep it.
- **The live corrections.** The class floor is the most that one live job of the class, at least as
  old, holds. A job is charged what it holds now at every slot ahead, even after its class's runs
  would have ended. Both stay unchanged here (section 4 says why).

The refusal line names the five jobs and classes charged the most, and what set each charge
(`by=curve|flat|held|floor`). It does not split the whole sum, so the share of each part is not
measured. Build step 1 (section 7) logs the split, and the replay (section 6) measures it before
anything changes.

### The case it must not repeat (MEASURED, 2026-12-05: memory-over-time.md section 3 and komira-ai/jobscheduler#1422)
- One class of Mojo compiles had 538 ended runs, which held at most 10.8 GiB. It booked 12,800 MiB
  flat and charged 11,532 MiB at its tail.
- A group of its compiles that began later grew to 19 to 22 GiB, and had not ended 20 minutes in.
- One node, booking 219,119 MiB beside a reading of 145,781 MiB, took ten of them in two minutes.
  Its jobs' slice then sat at its cap, with memory pressure `full` at 97% and load 473 on 88 cores.
- The live floor, the uncapped report and the netting by what jobs hold were added after it.
  `crates/js-sched-placer/src/memory_outgrown_tests.rs` replays the window. With the large jobs
  reporting 16 GiB, four of the burst are placed and the fifth is refused, with 211,317 MiB counted,
  16,384 MiB new and the 219,119 MiB limit.

The design must not admit an earlier case either (memory-over-time.md section 2, "Why ended runs
count as 0"): 15 jobs of a class whose runs were nine short and one long, 46 GiB, run. Their long
runs came together and the host stopped answering.

### A finding on the limit (INFERRED from two documented figures; to confirm once)
- **There is no room between the limit and the cap.** The limit the refusals name, 219,119 MiB, is
  the jobs' slice cap, to the MiB. The cap is `MemoryMax=85%` of a node's `MemTotal`: `memory.max`
  is 229,763,780,608 bytes, 219,119.8 MiB (`docs/runbooks/crun-host-setup.md`). The runbook expects
  the scheduler to book 90% of the 214.0 GiB the agent reports, 192.6 GiB, leaving 21.4 GiB between
  the bookings and the cap. The refusals show no such room.
- **The likeliest cause** is a pool `memory_schedulable_percent` of 100 on nodes whose offered
  memory is the cap. Any other cause would need the offered memory times the percent to land on the
  cap by chance.
- **What it means.** A host booked to its limit is booked to the level at which its slice thrashed
  on 2026-12-05. That is true today and under this page alike. This page's argument is stated
  against `M`, so it holds whatever `M` is. But the margin the runbook counts on for what the curves
  miss is not there.
- **What to do.** This page recommends restoring it at the source before build step 4: the pool's
  percent, once (B20). That costs 21.4 GiB of each node's limit. Decision 5 asks the owner.

## 3. How it works

### 3.1 Two rows per job, from the same runs
- **The base is a second row of the same data.** `MemoryCurve` keeps each kept run's held value at
  each slot, and its decay weight (READ: `crates/js-sizing/src/memory_curve.rs`, `runs`). `held_at`
  (`:156`) reads the 90th percentile by run of the runs that reached the job's own slot. The base
  reads their weighted mean: the same runs and slot, an ended run as 0, the same margin, the same
  cap at flat. It is `MemoryCurve::mean_ahead`, beside `ahead` (`:239`).
- **From the first run.** The base is read from a class's first kept run (`from_first_run`, `:74`).
  A class with one kept run, or whose runs agree at a slot, has its mean equal to its 90th
  percentile there. It has no excess and is charged as today. Pooling gives back only what a class's
  own runs show to vary.
- **The live corrections act on both rows.** `held_at_least` (`memory_room.rs:250`) and
  `tail_at_least` with the class floor (`:270`, `:407`) raise the base and the 90th-percentile row
  alike. A job that holds more than its 90th percentile, or whose class floor is above it, has
  `b_j = q_j`: no excess, all base.
- **A mean above the 90th percentile is charged as base.** This happens in a class of many small
  runs and a few very large ones, at the ages only the large ones reach. Today's row charges such a
  slot 0 once nine in ten of the class's runs by weight have ended. The mean charges what the
  class's jobs hold there on average.
  - Take the 15-job case of section 2, at a slot that only its one long 46 GiB run in ten reached.
    Today's row is 0 per job.
  - The base is 4.6 GiB, 5.65 GiB with the margin: 84.7 GiB for the 15 jobs, where 1.5 long runs
    would hold 69 GiB (INFERRED, from the case's figures).

### 3.2 What is pooled, and what moves together
- **Only jobs seen running are pooled.** The candidate, the jobs this walk placed, a job placed and
  not started, and a running job with no fresh report all add their whole excess (`U`). They are
  charged today's row.
  - A burst is placed before any of its jobs has run, so it is charged exactly as today, whatever
    else the host holds.
  - Pooling acts only on jobs whose report the next heartbeat can raise (section 3.6, defence 1).
- **One class adds up.** The jobs of one class are one target's compiles. A change to that target,
  or a group of large inputs, moves them together, as on 2026-12-05. So one class's excess is
  summed over its jobs, as today.
- **Different classes pool.** Different targets' compiles hold memory for their own code. Their
  excesses are taken as independent and pooled as the root of the sum of their squares.
- **The objection [cpu-over-time.md](cpu-over-time.md) raised.** It deferred a statistical bound
  for CPU because "it assumes jobs are independent, which jobs placed in the same second are not".
  This page answers it four ways:
  - jobs placed together are not pooled until each is seen running;
  - one class is summed, not pooled;
  - only the excess above each job's mean is pooled, and each mean is charged in full;
  - growth seen in a report turns that job's excess into base (property 6).
- **The shared rise.** What is left is a change that raises many classes at once after their jobs
  were seen running, such as a new toolchain whose compiles grow late. It breaks the independence
  this page assumes. It is the risk this page takes, as memory-over-time.md section 3 names it for
  the flat guard.
  - Its defences are section 3.6.
  - The replay measures how often classes on one host rose together (section 6, the co-movement
    count).
  - **DECIDES:** if the replay finds one would-have-thrashed placement caused by classes rising
    together, the group widens from the class to the kind (all compiles of one toolchain), and the
    replay runs again.

### 3.3 The level, κ
- **Why a higher level for the host.** Each job alone is charged its 90th percentile, the owner's
  level for a job. A host's OOM costs every job on it, so the host's sum is charged its 99th
  percentile.
- **Where κ comes from.** Suppose each job's excess over its mean is its 90th-percentile spread,
  `z(0.90) σ_j`, and the classes are independent. Then the pooled root sum of squares is
  `z(0.90) σ` of their sum. Scaling it by `κ = z(0.99) / z(0.90) = 2.326 / 1.282 ≈ 1.815` gives the
  sum's 99th percentile.
- **That is a normal approximation.** Memory is heavy-tailed: a few large runs, as section 3.1
  shows. The sum of a few such classes has a heavier tail than the normal. So the replay checks κ
  against the sum's 99th percentile computed without that assumption (section 6, "The κ check"), and
  may raise it.
- **Not a per-admission probability.** The 99th percentile is of the host's sum at one slot. A
  host is tested every pass, so its chance of ever passing the charge is higher. The replay measures
  that directly.
- **The `min` with `Σ_c X_c` keeps the pooled term at or below today's.** With fewer than about
  `κ² ≈ 3.3` classes of equal excess, the pooled term is today's sum. A host must hold several
  classes before anything is given back.
- **It is a constant of the code, not a setting.** All arithmetic is integer: the sum of squares in
  `u128`, an integer square root, and κ as 1815/1000. Every architecture agrees, as for the curves.
- **DECIDES:** the replay raises κ, never lowers it. It raises it to the least value at which no
  replayed placement would have thrashed, and the resampled 99th percentile is never above `κ ‖X‖₂`.
  If that value is above about 3, pooling gives back little, and the go bar says so.

### 3.4 Properties, and why each holds
Write `E = min(Σ_c X_c, κ ‖X‖₂)`. Every `X_c ≥ 0`, and `κ ≥ 1`.
1. **Never above today, but where a mean is above the 90th percentile.**
   - Each job has `b_j + (q_j − b_j) = q_j`, and `q_j` is today's charge raised to `b_j`.
   - `L` and `R` are today's, and `E ≤ Σ_c X_c`.
   - So `H(k)` is at most today's `H(k)` plus `Σ_j (b_j(k) − q_j^row(k))⁺`, where `q_j^row` is the
     charge before it is raised to `b_j`.
   - A candidate adds `q_x(k)`, today's row raised to its base.
2. **Today's charge when one class holds the pooled excess, or none is confirmed.**
   - With one `X_c > 0`, `‖X‖₂ = X_c`, and `κ ≥ 1` makes `E = X_c`.
   - With no confirmed job, `E = 0` and every excess is in `U`.
3. **Any one class at its 90th percentile on every job, the rest at their mean, fits.**
   - `κ ‖X‖₂ ≥ ‖X‖₂ ≥ max_c X_c`, and `Σ_c X_c ≥ max_c X_c`, so `E ≥ max_c X_c`.
   - More generally, what pooling gives back, `Σ_c X_c − E`, is at most the sum of all but the
     largest `X_c`.
4. **Never below the reading, with today's exception.**
   - A confirmed job has `b_j(k) ≥` its report at every `k`.
   - `R` is the reading less `L` and what the jobs the reading saw hold.
   - So `H(k) ≥` the reading at every `k`, except as today: an unconfirmed job that the reading saw,
     whose charge falls ahead.
5. **A candidate is charged exactly today's row.** It is unconfirmed, so it adds `q_x(k)` at every
   slot: no less than its 90th percentile, and no more.
6. **Growth becomes base.**
   - As a confirmed job's report rises towards `q_j`, `b_j` rises and `q_j − b_j` falls.
   - When every job of the host is at its 90th percentile, every `X_c` is 0 and `H` is today's sum.
   - The reserve is used up by evidence, at the heartbeat that carries it.

### 3.5 The test, and what the refusal says
- **What the walk keeps, per host and slot:**
  - `Σ_j b_j(k)`, `U(k)`, `Σ_c X_c(k)` and `Σ_c X_c(k)²`;
  - each class's `X_c(k)`, in a `BTreeMap` by class.
- **The test.** A candidate is tested by `H(k) + q_x(k) ≤ M`, at O(slots) per host, as today. Once
  placed, it is added to `Σ b` and to `U`, so a later placement in the walk is tested against it.
  Confirmed jobs are read once a walk, from the fresh reports the walk already reads
  (`Engine::jobs_memory_heard`).
- **The refusal.** The first slot over refuses the candidate as `memory-curve`, as today. The
  refusal line (`memory_terms.rs`) appends four fields after its present ones, and renames or
  re-means none:
  - `base=` (`Σ b_j`);
  - `unconfirmed=` (`U`);
  - `excess=` (`Σ_c X_c`);
  - `pooled=` (`E`).

  So `jobs = base + unconfirmed + pooled`, and the line still adds up. The `top` and `classes`
  lists gain each entry's base beside its charge.
- **No other change to placement.** The store and the room still lift memory on a judged host, and
  `Placement::seen` still keeps two servers apart (memory-over-time.md section 5). The stored booking
  stays flat. The start path gains nothing.

### 3.6 When jobs grow together beyond the charge
The defences, first to last. None of them touches a running job.
1. **Their reports raise their own charge, at the next heartbeat.**
   - A report at or above a job's base makes it the job's base at every slot ahead.
   - Its excess shrinks, and the pool is given back as the job uses it (property 6).
   - A host whose jobs rise together is charged today's sum before it takes another job, and then
     its reading.
2. **Their class's live floor raises the class's next jobs,** queued or placed, on any host, at
   every slot of their tail, as today. This is what holds the 2026-12-05 burst (section 4).
3. **`R` carries whatever the reports miss**, at every slot ahead.
4. **The stop level is `M`.** Once the reading reaches `M`, nothing fits: `H(0)` is never below the
   reading (property 4).
5. **A host whose jobs stall on memory takes nothing (new; a reactive floor, not the guard).**
   - The agent already parses `memory.pressure` per lease
     (`crates/js-contain/src/cgroup_usage.rs`). It also reads the jobs' slice (`jobscheduler.slice`)
     and sends its `some` and `full` totals, in microseconds, in each heartbeat. These are new
     optional fields of the agent wire, additive (B8).
   - A judged host whose slice's `full` total grew since its last heartbeat fits no job until a
     heartbeat shows no growth. Growth means an interval in which every task of the slice stalled on
     memory. The refusal is `memory-pressure`, naming the stall's share of the interval.
   - It measures the thrash itself; 2026-12-05 showed `full` at 97%. It acts a heartbeat after the
     stall, so it does not stop a burst placed in one walk. The charge does that.
   - It does stop a host from taking work while it thrashes. Today nothing does, because the
     reading of a thrashing host can sit below `M` while its page cache is evicted
     (INFERRED: the reading counts non-file memory only).
   - It answers growth the curves miss, not a config mistake (B20).
   - Meta's oomd reads the same signal and kills. This reads it and waits.
   - **DECIDES:** `full`, not `some`, and any growth, not a share. If the replay of healthy windows
     shows `full` growing on hosts well under `M`, the bound becomes the least share no healthy
     window reached. The replay also states the lag: how long before 2026-12-05's cap `full` first
     grew, against the heartbeat interval.
6. **The kernel, inside the jobs' slice.** If the running jobs alone pass the slice's cap, the
   kernel ends one job inside the slice.
   - `memory.oom.group` takes the whole job.
   - The agent reports it as a host-memory kill. The job service runs it again at once on another
     host, with twice the memory, and teaches its class (memory-over-time.md, build step 1a).
   - The host stays up. This is the backstop B14 allows, as today.
   - It limits how bad a failure is; it is not a guard against one. 2026-12-05 shows the slice can
     sit at its cap and thrash before the kernel ends anything.

**What this page does not claim:** that jobs already running cannot thrash a host. No admission rule
can promise that without a kill.
- Defences 1 to 4 bound the chance that they do.
- Defence 5 stops adding to a host that shows it.
- Defence 6 ends one job when they do.
- The replay measures the chance on recorded windows before anything ships, and the canary measures
  it on the farm (section 7).

### 3.7 What does not change
- Hosts not judged by curve, `shadow` and `off`: flat, as today.
- A job that names its memory, a whole-host job, a lease or a VM: at its flat memory, with no excess.
- The curves, the profile, the margin, the class floor, the held report, `R`, the host-memory retry
  and the slice's cap.
- No per-job, per-lease or per-pod memory limit, no cordon, no fixed cap, and no new setting (B14,
  B20).

## 4. The 2026-12-05 case is refused

**The claim.** On the 2026-12-05 burst as recorded (the class's large jobs reporting what they
held), the new charge places exactly what the merged test asserts. Four of the ten are placed, and
the fifth is refused at its tail slot with 211,317 MiB counted.
- The burst is unconfirmed, so each of its jobs is charged its full row with the class floor
  (property 5).
- On a host whose other started jobs report, `H(k)` is at least the reading (property 4).
- So a walk places no more of the burst than `⌊(M − reading) / 16 GiB⌋`, whatever other classes the
  host holds.

**The figures (MEASURED, held by `crates/js-sched-placer/src/memory_outgrown_tests.rs`).**
- The class, `sdk_exec` in the test, is shaped as on the farm: 64 kept runs, 16 short and 48 long,
  four of the long ones large.
- It books 12,800 MiB flat. It charges a new job 4,864 MiB with the margin from its 8th second, and
  11,532.8 MiB at its tail.
- Three jobs of the class on another host, 364 to 390 s old, report 16 GiB each.
- The host books `M =` 219,119 MiB and reads 145,781 MiB before the burst.

**The first walk.**
- Each burst job is a candidate, then a placement of the walk: unconfirmed, charged `q`.
- At its tail slot `q` is the class floor, 16,384 MiB. That is above its 90th-percentile row
  (11,532.8 MiB) and its mean row. The class's tail mean is
  `(44 × 9,504 + 4 × 10,560) / 64 = 7,194` MiB, 8,760.8 MiB with the margin.
- At the tail slot, `H` = 145,781 + 4 × 16,384 = 211,317 MiB after four placements. The fifth
  would make it 227,701 MiB, over the 219,119 MiB limit. It is refused: the same job, at the same
  slot, with the same figures as today.

**The second walk, 10 s later.**
- The four are running, report 512 MiB each and are confirmed.
- At their tail slot, `b = q =` the floor, 16,384 MiB, so their excess there is 0 and pooling gives
  nothing back.
- The reading is netted of the 512 MiB each holds, as today.
- So `H` at the tail is again 211,317 MiB, and the fifth is refused again, with the figures the
  test asserts.

**Beside other classes.** In the test the 145,781 MiB is all residual. On the farm it was other
jobs, whose charges fall under the new rule. That does not change the count:
- Those jobs, if they report, are charged at least what they hold, at every slot. `R` covers the
  rest of the reading (property 4).
- The burst is charged its floor at its tail, in full.
- So `H(tail) ≥ reading + n × 16,384` MiB for `n` placed, and the fifth is refused.

The lower bound alone refuses the burst. It needs no term this page changes.

**The qualifier.** An other job with no fresh report, whose row falls between now and the tail
slot, can lower `H(tail)` below the reading, by its fall. This is today's exception, unchanged.
Agents that record memory series report every job.

**With no report** (the burst before any of its class's jobs has grown; not the recorded case, but
the gap today's design names).
- The test places six by the curve (145,781 + 6 × 11,532.8 = 214,977.8 MiB) and refuses the
  seventh.
- Under the new rule the burst is unconfirmed, so each job is charged its row as today, and the six
  are placed the same way.
- Beside other classes, the others' charges fall to their base plus a pooled excess. That is at
  least what they hold, and at least their largest class's excess in full (property 3). So the burst
  may find more room than today: the excess pooling gave back.
- Once the burst's jobs report, they are pooled. Their class's excess is the host's largest, so it
  is charged in full (property 3) until a larger one comes.
- The replay measures how often such a burst grew past its charge (section 6).

**What would admit the recorded case.** Weighting the live floor by the share of the class's runs
that reach each age, about three in four here:
- It would charge 12,288 MiB at the tail.
- That places five (207,221 MiB) and refuses only the sixth: one more compile that will grow to about
  20 GiB, on a host already near its cap.
- So the floor and the held report stay unweighted (section 8).

**The tests the build adds** (section 7, step 4):
- The six tests of `memory_outgrown_tests.rs` pass unchanged under the new rule. None is edited
  (T7).
- One new test places the same burst beside running jobs of six other classes. Each class has
  excess, and each job reports what it holds, so that the reading is still 145,781 MiB. It asserts
  four placed and the fifth refused, with the same figures, in both walks.
- A second test places the no-report burst beside them. It asserts that each burst job is charged
  its full row, and that the host's charge is at least the reading plus the largest class's excess.

## 5. The 2026-12-11 kind is placed more

**Why it places more.**
- At those refusals the charge was about twice what was held, across many classes of Mojo compiles.
- The new charge is never above today's, apart from means above the 90th percentile (property 1).
- It gives back `Σ_c X_c − κ ‖X‖₂` at each slot, over the confirmed jobs. That grows with the number
  of classes holding excess: about `1 − κ / √n` of the excess, for `n` classes of equal excess.

**An example, not a measurement (INFERRED).**
- A host holds 20 confirmed jobs. Each is charged 10 GiB at its 90th percentile and 6 GiB at its
  mean. Six classes have two jobs on it, and eight have one.
- Today's charge is 200 GiB, about what the 12-11 refusals counted.
- The excesses are six of 8 GiB and eight of 4 GiB. So `Σ X = 80` GiB, `‖X‖₂ = 22.6` GiB, and
  `E = 1.815 × 22.6 = 41.1` GiB.
- The new charge is 120 + 41.1 = 161.1 GiB. Against a 219 GiB limit, that leaves room for two to four
  more compiles of 10 to 16 GiB.

**What is not known.** How much of the 12-11 sum is excess, rather than margin, growth ahead,
reports and floors. Only the excess is given back. The refusal line does not split the sum
(section 2). So the gain is measured by build step 1's line and the replay, before any change places
a job. **DECIDES:** the go bar of section 6.

## 6. The replay: checking it against recorded windows before it ships

### What is replayed
- **Windows.**
  - 2026-12-11 19:29Z to 22:29Z (the refusals).
  - The window around 2026-12-05's over-admission, if its records are still held. If they are not,
    `memory_outgrown_tests.rs` stands for it, and the burst is also written as a trace.
  - Every window since build step 1a in which a host-memory kill was recorded.
  - Two ordinary working days.
- **Records.**
  - The usage records `GetUsage` returns for each window and the 48 h before it (to learn the
    curves). Each record holds the job's class, host, placement, start, end, booking, peak and
    memory series (`UsageRecord.memory_series`), on hosts whose agents run with `--memory-series`
    (memory-over-time.md, build step 0).
  - The job service's log over the window: its placement lines, its refusal lines with their terms,
    and the shadow's lines.
  - The node minutes, for each host's working set per minute, from js-usage's export
    (`crates/js-usage/src/x2_export.rs`).
- **The trace.** `js-cpu-replay convert` writes a trace that names no job, host or class
  (`crates/js-cpu-replay/src/trace.rs`).
  - Trace 3 adds each job's memory series as a seventeenth field. A trace any of whose jobs carries a
    memory series opens with the trace 3 header, and every line has 17 fields, `-` for an absent
    series of either kind.
  - It is additive. The reader reads traces 1, 2 and 3, as the trace 2 reader read trace 1.
  - `convert` gains the memory series' read, and a second input: the node minutes. Neither is
    there today.
  - The host's memory beside its jobs (the agent, the storage daemons, page tables) is each minute's
    working set less what the recorded jobs held. Where a window has no node minutes, the replay uses
    the jobs alone and prints that it did.

### Two ways of judging, both printed
1. **Pointwise, on what happened.**
   - The replay walks the window's refusal passes in order. At each, it rebuilds each host from the
     trace: its jobs, their ages, their classes' curves as learned up to then, their reports (each
     job's series at that second) and its reading.
   - It asks the new charge whether each refused candidate fits, in the pass's order.
   - Each candidate it admits is added to the host, with its own recorded series from wherever it
     really ran, started now. So the next candidate, in this pass and later ones, is judged with it
     there. Admissions compound, as they did on 2026-12-05.
   - Each admitted candidate is then classified against the host's recorded future: its jobs'
     recorded series, the series of the candidates admitted so far, and the host's memory beside its
     jobs.
     - **Refused-but-would-fit:** that sum stays at or below the thrash level at every second, to
       the candidate's recorded end.
     - **Would-have-thrashed:** it passes the thrash level at some second.
   - **The thrash level** is the smaller of `M` and the slice's cap. Where the window recorded the
     slice's memory pressure, a second in which `full` grew also counts as over.
   - Each case is counted per window, host and hour, with the first second over and by how much.
2. **Simulated, with the consequences.**
   - `js-cpu-replay run` places the trace's arrivals on five hosts of 88 threads, with the window's
     limit, under two memory arms: today's charge and this page's.
   - Each job's recorded series is its truth. Its CPU is shared as the CPU arms share it, so a job
     slowed by a fuller host holds its memory longer: its series is stretched by the slowdown the CPU
     arm gives it.
   - For each arm it prints:
     - the queue waits (p50 and p90) and the jobs finished per hour;
     - per host, the seconds at which the jobs' memory was over the thrash level, and the longest
       such run;
     - the placements made while a host was over it.

**Attribution.** Each would-have-thrashed placement is attributed to one of three causes:
- **one class that rose together**: that class's jobs all above their base;
- **classes rising together**: two or more classes above their base at the second over. These are
  the **co-movement count** of section 3.2;
- **a job above its class's 90th percentile**: the curve's own miss, which today's charge has too.

**The κ check.** At every host and slot of every pass, the replay compares `κ ‖X‖₂` with the 99th
percentile of the confirmed jobs' sum, computed without the normal approximation:
- each class draws one kept run, by decay weight, and every job of the class takes that run's value
  at its own age (a class moves together);
- classes draw independently;
- 10,000 draws.

It prints the share of host-slots where `κ ‖X‖₂` fell short, and by how much at the worst.

**The split.** At each refused pass, the replay prints the shares of `counted` that are margin,
excess, growth ahead (the slots ahead above the slot-0 row), held reports and floors. That is the
measurement section 2 lacks.

### The go bar (DECIDES, before build step 4)
1. **No pooled placement would have thrashed**, in any window replayed, either way. The 2026-12-05
   window, or the burst trace that stands for it, is one of them. One case is a stop: κ is raised
   (section 3.3) and the replay runs again.
2. **None came from classes rising together.** One case widens the group to the kind
   (section 3.2).
3. **`κ ‖X‖₂` is at or above the resampled 99th percentile at 99% of host-slots.** Otherwise κ is
   raised until it is.
4. **The 12-11 window places more.**
   - At the median refused pass, the pooled charge gives back at least 11,532 MiB, one compile's
     tail charge in the 2026-12-05 class.
   - The simulated p90 queue wait is lower.
   - Below that, pooling cannot place even one more compile per refusal, and is not worth the risk
     this page takes. The work then turns to the parts of the gap this page keeps: the reports, the
     floors and the margin, which the split will have measured.

### How the replay itself is tested (T11, T12)
In Rust, in `js-cpu-replay`, on hand-written traces of a few lines. The tests read no clock, and no
file outside the test's own scratch directory.
- Two classes whose peaks never meet: the pooled arm places both where the sum of their 90th
  percentiles refuses the second. The pointwise judge calls it refused-but-would-fit.
- Three confirmed jobs of one class that peak together: the pooled arm refuses the fourth as
  today's does.
- The 2026-12-05 burst as a trace: four placed and the fifth refused, in both walks. A fifth placed
  by hand is judged would-have-thrashed.
- Two candidates of one pass, each of which fits alone and does not fit together: the second is
  judged with the first, and is would-have-thrashed.
- A candidate whose recorded series passes the thrash level by one MiB at its last second:
  would-have-thrashed. One at exactly the level: refused-but-would-fit.
- A host-slot of three classes with skewed runs, where `κ ‖X‖₂` falls short of the resampled 99th
  percentile: the κ check reports it.
- A window with no node minutes: the replay says it used the jobs alone.
- Traces 1, 2 and 3, each read by the one reader. A trace 3 line with a memory series and no CPU
  series round-trips.

## 7. Order of work: each its own pull request, and each useful alone
1. **Measure; change nothing placed.**
   - `MemoryCurve::mean_ahead`, the base row.
   - The refusal line's four new fields, with the split by source.
   - The memory shadow computes this page's table beside today's. It counts the placements it would
     have made sooner, and its too-low readings (a reading above its projection), per host, on
     `/metrics`. These counters stay for the canary.
   - Then two working days of shadow on the farm.
2. **The replay** (section 6): trace 3, the memory arms, the pointwise judge, the κ check and the
   go bar's report.
   - It runs offline on exports, and can be built beside step 1.
   - Its report decides step 4.
3. **The slice's memory pressure in the heartbeat, and the stop on it** (section 3.6, defence 5).
   - New: the agent's and the heartbeat's optional fields, and the refusal `memory-pressure`.
   - It is useful alone: it stops adding to a thrashing host under today's charge too.
   - It lands before step 4.
4. **The pooled charge, enforced** on the hosts judged by curve.
   - When: once steps 1 to 3 are in, the go bar holds, and decision 5 is settled.
   - It adds the two tests of section 4, and keeps `memory_outgrown_tests.rs` as it is.
   - It amends [memory-over-time.md](memory-over-time.md), sections 2 and 3, to name the base and the
     pooled term, so the two pages do not disagree.
   - **Off:** the release before it. The stored booking is flat, so nothing stored needs undoing.
   - **Stop**, on any one of these, read on `/metrics` and in the agents' results:
     - any host-memory end on a judged host;
     - any `memory-pressure` refusal on a judged host;
     - the pooled too-low share above the share the shadow showed in step 1.

## 8. Considered and not chosen
- **Pooling within a class.** A class's jobs moved together on 2026-12-05. Summed within a class,
  the burst of one class is charged as today.
- **Pooling a job before it is seen running.** That would pool a burst against the classes already
  on the host, with nothing yet to correct it. The gain is in the many jobs already running.
- **Pooling by kind (all compiles of one toolchain) from the start.** The farm's work is mostly Mojo
  compiles, so one group would give nothing back. It is the fallback if the replay finds classes
  rising together (section 3.2).
- **κ = 1, the 90th percentile of the host's sum.** A host's OOM costs every job on it. Each job
  alone stays at the owner's 90th percentile, and the sum takes the 99th.
- **The host's 99th percentile by resampling, in the placer.** It is exact where the normal
  approximation is not. But it costs thousands of draws per host and slot at each pass, and its
  result moves from pass to pass. The replay runs it as the check on κ instead.
- **A learned correlation between classes.** It would be one more estimate that can be wrong, from
  data no host has: two classes share a host for minutes. The co-movement count measures whether
  correlation matters.
- **Weighting the live floor or the held report by the chance the job is still running.** It admits
  the 2026-12-05 burst's fifth compile (section 4).
- **Dropping the margin on the base.** Then the gain would come from the margin, which guards against
  a wrong estimate of one job, not from pooling. Kept on both rows, it also makes `b_j` plus its
  excess equal today's charge exactly.
- **Overcommitting by a fixed share** (φ times the sum of limits, as the borg-default predictor does,
  with φ = 0.9 in "Take it to the Limit"'s simulation). It is a fixed cap with no measurement behind
  it on these hosts. The owner's rule is that bounds come from the curves and the host's real memory.
- **A `MemoryHigh=` on the jobs' slice, or `earlyoom` or `systemd-oomd`.**
  - `MemoryHigh=` throttles every job, and Meta found it made thrashing worse.
  - `earlyoom` and `systemd-oomd` kill by their own rule.
  - Both act on running work, which the scheduler does not do. This page reads the pressure for
    admission alone (section 3.6).
- **A setting for κ, or for which hosts pool.** It would be a setting no measurement fixes (B20). κ is
  set in the code from the replay, and off is the release before.
- **Preempting or moving a job when the bet is lost.** These are the kill-based designs of
  appendix A. The farm has no preemption, and the scheduler kills nothing.

## 9. Decisions this page asks for
| # | Question | Recommend |
|---|---|---|
| 1 | What a host is charged | Section 1's formula. Each job's base: its mean row, with every live correction. Jobs not yet seen running are charged today's row. The excess of jobs seen running is summed within a class and pooled across classes at κ ≈ 1.815. Never above today's sum, but where a mean is above the 90th percentile |
| 2 | What is assumed to move together | A class. The kind instead, if the replay's co-movement count finds a case |
| 3 | The guard when jobs grow together | The live corrections first: they turn reserve into base. Then the stop level, then the slice's `full` memory stall stopping admission, then the kernel inside the slice. No per-job limit, and no kill by the scheduler |
| 4 | When it ships | After two working days of shadow (step 1), the replay's go bar (step 2) and the pressure stop (step 3) |
| 5 | The limit the refusals name is the slice's cap, with no room between them | Restore the runbook's room before step 4: the pools' `memory_schedulable_percent` of the cap, as the runbook intends. The operator confirms the pools' percent and the nodes' offered memory once (section 2). It costs 21.4 GiB of each node's limit |
| 6 | Reading B14 | B14 reserves the booking's level to `memory_schedulable_percent`. This page reads it as allowing a different formula for what a host's jobs are charged against that level, and an admission refusal on pressure, since neither adds a limit, a throttle or a setting. The owner confirms that reading |

## Appendix A. What others do, and what fits here

[cpu-over-time.md](cpu-over-time.md) ("What others do") covers Borg's reservations and Autopilot for
CPU. This appendix covers memory, and what each system does when memory runs out. Each figure comes
from the source named beside it. Slide decks and case studies are marked as such.

What this farm needs:
- batch build jobs, with curves learned per class from their first run;
- no preemption or eviction: the scheduler never kills, throttles or moves a running job, and rule
  B14 forbids a per-job memory limit;
- above all, no host thrashes.

| System | What a machine promises | Protection when overcommitted | A job past its share | Fits here? |
|---|---|---|---|---|
| Borg | Prod: limits. Non-prod: the reservations of the tasks there, about usage plus a margin | The Borglet kills tasks, lowest priority first | Killed first | The predictor of the sum's peak, yes. The kill, no |
| Kubernetes | Sum of requests at most allocatable. Limits may overcommit | The kubelet evicts; the kernel's OOM killer is last | Evicted first, or OOM-killed at its limit | Requests as a per-pod 90th percentile with a margin are today's design. Eviction, no |
| YARN | Sum of allocations at most the node's size. Opportunistic containers and utilization-based over-allocation above it | Preempt opportunistic containers; elastic control ends one container at the node limit | Killed at its own limit, or chosen at the node limit | The shape: overcommit shrinks as the node fills. The kill, no |
| Twine and Meta's host stack | No memory overcommit by default | PSI-based oomd kills a cgroup; `memory.min` and `memory.low` protect | Not described for Twine; oomd kills the hog | PSI as an admission signal, yes. The kill, no |

### Google Borg
- **What a machine promises.**
  - A task has a limit, and the Borgmaster keeps a reservation: an estimate of its use. The
    reservation starts at the limit, decays after 300 s towards usage plus a safety margin, and rises
    fast if usage passes it.
  - Prod tasks are admitted against limits. Non-prod tasks are admitted against the reservations of
    the tasks already there, so they run in reclaimed memory: about 20% of the workload in a median
    cell.
  - Source: Verma et al., EuroSys 2015, sections 5.5 and 6.2.
- **Sizing from history.** Autopilot sets memory limits from decayed histograms of per-window peaks,
  with a 48 h half-life for memory. It takes the 98th percentile for most large jobs and the recent
  peak for small ones. It adds a 10 to 15% margin, and holds the largest recommendation of the last
  hour (Rzadca et al., EuroSys 2020; cpu-over-time.md gives its CPU side).
- **Overcommit as peak prediction** (Bashir et al., EuroSys 2021, "Take it to the Limit").
  - It predicts a machine's future peak of the *sum* of its tasks' use.
  - *N-sigma* is the mean of the sum plus `N` standard deviations. *RC-like* is the sum of per-task
    percentiles, which is what the farm charges today. The *max* predictor takes the larger of the
    two.
  - Production uses max(N-sigma with N = 3, RC-like at the 80th percentile). Tasks with too few
    samples count at their full limit.
  - The paper evaluates CPU, and reports no memory violation rate.
- **When memory runs out, or a task outgrows its share.** Memory cannot be reclaimed without a kill.
  When a machine runs out, the Borglet ends tasks from the lowest priority up, and a task over its
  limit is the first to go (Verma et al., sections 5.5 and 6.2).

### Kubernetes
- **What a node promises.** Its allocatable memory: capacity less the kube and system reserves and
  the eviction threshold, `memory.available<100Mi` by default. The scheduler fits pods by the sum of
  their requests, not by usage. The only overcommit is limits above requests (kubernetes.io: reserve
  compute resources; resource management for pods and containers).
- **Sizing from history.** The Vertical Pod Autoscaler sets a container's memory request to the 90th
  percentile of its decayed peaks, plus a 15% margin. After an OOM kill it raises it by at least 20%
  or 100 MiB, whichever is more (`kubernetes/autoscaler`, `vertical-pod-autoscaler/docs/flags.md`).
  That is a per-container 90th percentile with a margin, summed per node by the scheduler: the shape
  of the farm's charge today, with no pooling.
- **Protection and growth.**
  - A pod may use more than its request while the node has memory.
  - Under pressure the kubelet evicts pods, first those above their requests, ranked by priority and
    by how far over they are.
  - The kernel's OOM killer is the last resort, ordered by QoS (`oom_score_adj`). A pod past its
    limit is OOM-killed.
  - Every layer is a kill or an eviction (kubernetes.io: node-pressure eviction; pod QoS classes).

### Apache Hadoop YARN
- **What a node promises.** The ResourceManager books each container's requested memory against the
  NodeManager's `yarn.nodemanager.resource.memory-mb`. It assumes that what is allocated is used.
- **Overcommit.**
  - Opportunistic containers (YARN-2877, YARN-5220) may queue on a full node. They are killed first
    when guaranteed work needs the memory.
  - YARN-1011, still open as an umbrella, schedules more containers from measured utilization. It
    has a ceiling on over-allocation (YARN-6750) and a threshold above which opportunistic containers
    are preempted (YARN-4512).
  - A prototype at Yahoo sized a node from heartbeat utilization: full overcommit below 60% use,
    none above 80%, at most 1.5x, and preemption from 95%. This is from a conference slide deck, not
    a paper.
- **Protection and growth.**
  - Memory is enforced by polling, by strict cgroups (the kernel kills a container at its own limit,
    exit 137), or by elastic control (YARN-4599).
  - Under elastic control only a node-wide limit binds. At that limit the NodeManager ends one
    container at a time, the most recently launched first (Hadoop docs: memory control in YARN).

### Meta Twine, Tupperware and the host memory stack
- **What a machine promises.** Twine "does not overcommit CPU or memory by default, although a job
  owner can explicitly configure their job to do so" (Tang et al., OSDI 2020). Machines are given to
  entitlements whole, and the allocator places a task where available memory covers it.
- **Protection.** The host stack does the rest.
  - `memory.low` and `memory.min` protect the workload and host-critical slices.
  - PSI (pressure stall information) measures memory stalls. `some` is the time in which some task
    stalled, and `full` the time in which all did (kernel docs).
  - oomd kills a whole cgroup on pressure, before the kernel's OOM killer. On the Sandcastle build
    hosts it cut unexpected reboots from about 5% to under 0.5% of hosts a day (oomd case study, a
    Meta web page).
  - Meta tried `memory.high` on the system slice and found it made hosts "more prone to thrashing
    and OOMs" (cgroup2 memory-controller page).
  - TMO reads large `full` pressure as a loss that needs immediate remediation (Weiner et al.,
    ASPLOS 2022).

### What fits
- **Not the kill-based overcommit.**
  - Borg's non-prod reservations, YARN's opportunistic containers, Kubernetes' eviction and Meta's
    oomd all overcommit because something ends the overcommitted work when the bet is lost.
  - The farm has no preemption, the scheduler kills nothing, and B14 forbids a per-job limit.
  - So a lost bet here is a thrashing host, and the bet must be sized at admission.
- **Borg's peak prediction fits, with two changes.** The right quantity is a prediction of the peak
  of the host's *sum*, not a sum of per-job peaks. This page's pooled term is N-sigma across classes,
  and its within-class sum is RC-like.
  - "Tasks with too few samples count at their limit" becomes "jobs not yet seen running count at
    their 90th percentile, and a class with one run has no excess".
  - The first change: Borg's N-sigma reads the machine's own history of its sum. These hosts' sums
    change every minute with their jobs, so the spread comes from each class's curve instead.
  - The second: the paper's evidence is for CPU. That it carries over to memory is reasoned here,
    not shown, so the replay carries the burden (section 6).
- **YARN's utilization bound fits in its shape, not its thresholds.** Overcommit shrinks as the node
  fills. Here that comes from the live corrections, not from water marks: a job's report raises its
  base, which takes its excess out of the pool.
- **Meta's PSI fits as a signal, not as a kill.** A host whose jobs stall on memory takes no more
  jobs. That is admission, not a watchdog (section 3.6). Meta's experience with `memory.high` agrees
  with B14's ban on throttling.
- **Kubernetes is today's design.** It sums a per-job 90th percentile with a margin. That is safe
  there only because pods can be evicted, and it books what the 12-11 refusals show.

## Sources
- Verma et al., "Large-scale cluster management at Google with Borg", EuroSys 2015.
  https://research.google/pubs/large-scale-cluster-management-at-google-with-borg/
- Rzadca et al., "Autopilot: workload autoscaling at Google", EuroSys 2020.
  https://research.google/pubs/autopilot-workload-autoscaling-at-google-scale/
- Bashir et al., "Take it to the Limit: Peak Prediction-driven Resource Overcommitment in
  Datacenters", EuroSys 2021.
  https://research.google/pubs/take-it-to-the-limit-peak-prediction-driven-resource-overcommitment-in-datacenters/
- Kubernetes documentation: node-pressure eviction; reserve compute resources for system daemons;
  pod quality of service classes; resource management for pods and containers.
  https://kubernetes.io/docs/concepts/scheduling-eviction/node-pressure-eviction/
  https://kubernetes.io/docs/tasks/administer-cluster/reserve-compute-resources/
  https://kubernetes.io/docs/concepts/workloads/pods/pod-qos/
  https://kubernetes.io/docs/concepts/configuration/manage-resources-containers/
- Vertical Pod Autoscaler recommender flags.
  https://github.com/kubernetes/autoscaler/blob/master/vertical-pod-autoscaler/docs/flags.md
- Apache Hadoop YARN: opportunistic containers; memory control (NodeManagerCGroupsMemory);
  YARN-1011, YARN-2877, YARN-4512, YARN-4599, YARN-5220 and YARN-6750.
  https://hadoop.apache.org/docs/stable/hadoop-yarn/hadoop-yarn-site/OpportunisticContainers.html
  https://hadoop.apache.org/docs/current/hadoop-yarn/hadoop-yarn-site/NodeManagerCGroupsMemory.html
  https://issues.apache.org/jira/browse/YARN-1011
- Lowe, "Investigating the Effects of Overcommitting YARN Resources", DataWorks Summit slides (the
  Yahoo prototype).
  https://www.slideshare.net/slideshow/investing-the-effects-of-overcommitting-yarn-resources/63887811
- Tang et al., "Twine: A Unified Cluster Management System for Shared Infrastructure", OSDI 2020.
  https://www.usenix.org/conference/osdi20/presentation/tang
- Weiner et al., "TMO: Transparent Memory Offloading in Datacenters", ASPLOS 2022.
  https://www.pdl.cmu.edu/PDL-FTP/NVM/tmo_asplos22.pdf
- The oomd case study, and the cgroup2 memory-controller page.
  https://facebookmicrosites.github.io/oomd/docs/oomd-casestudy.html
  https://facebookmicrosites.github.io/cgroup2/docs/memory-controller.html
- Linux kernel documentation: cgroup v2, and PSI.
  https://docs.kernel.org/admin-guide/cgroup-v2.html
  https://docs.kernel.org/accounting/psi.html
