# The placement replay gate: recorded farm runs placed again by the placer, measured both ways

Status: built. Three parts of a recorded day of the farm's runs, a part of each of two incidents' recorded runs, and a
part of the engine compiles that went to swap (section 6) are checked in with their baselines, and the gate runs in the
Buck2 test `//crates/js-cpu-replay:test`, which depends on `js-sched-placer` and `js-sizing` and so runs again whenever
either changes. The replay's tests on made-up runs also run in `ci.yml`'s test and coverage jobs; the recorded parts do
not (section 4, run time).

Code: `crates/js-cpu-replay/src/runs.rs` (the file of runs), `src/runs_rows.rs` and the `runs` command (an export of the
job store's rows into a file of runs), `tests/placement/` (the replay, the measure and the gate),
`tests/placement/recorded.rs` (the parts' windows, settings and baselines), `tests/placement_replay_evening.rs`,
`tests/placement_replay_night.rs`, `tests/placement_replay_cancelled.rs`, `tests/placement_replay_incident.rs`,
`tests/placement_replay_cpu_incident.rs` and `tests/placement_replay_engine.rs` (the gate's tests, one test binary for
each part), `tests/placement_replay.rs` (the tests on made-up runs), `tests/fixtures/placement.runs.gz`,
`tests/fixtures/placement.cpu-incident.runs.gz`, `tests/fixtures/placement.engine.runs.gz` and
`tests/fixtures/placement.incident.runs.gz` (the recorded runs), and `tests/fixtures/placement.cancelled.baseline`,
`tests/fixtures/placement.cpu-incident.baseline`, `tests/fixtures/placement.engine.baseline`,
`tests/fixtures/placement.evening.baseline`, `tests/fixtures/placement.incident.baseline` and
`tests/fixtures/placement.night.baseline` (the figures the gate holds them to).

## 1. Why

A change to how the placer charges or admits CPU or memory reaches the one job server of the farm when it merges. Over
five weeks such changes swung between two failures: packing hosts past the memory they hold (hosts swapping, their
runs slowed or killed) and refusing runs that fit while hosts sat idle. Each was found on the farm, after its deploy.
The placer's own tests build their job histories by hand and assert what the placer thinks it booked, not what the
runs really used, and none checks both directions on one realistic workload. `js-cpu-replay`'s CPU replay
([cpu-over-time.md](cpu-over-time.md)) replays recorded runs through a simulator of its own, for CPU only, and gates
nothing; `js-sim-cell` ([simulation.md](../simulation.md)) runs nightly and is no check of pull requests.

The gate places recorded farm runs again through the placer's own engine and measures what really happened: each
placed run uses the CPU and memory it really used, not what the placer predicted.

## 2. The replay

The runs (`runs.rs`) are the farm's ended jobs of a window, and of the day before it, with what the placer needs to
place them (their class keys: the action's own class, its target class `size-class` and its kind `size-fallback`; their
client; what they asked for; their wall limit and priority) and what they really did (their submit time, their wait,
start delay and wall time, their end, the host they ran on and what it was booked, the CPU and memory series their host
recorded over their life, and how long some task of each waited for a CPU over its life: the `some` total of its group's
`cpu.pressure`, which the store keeps in each job's usage as `cpu_pressure_some`; a file written before that field, or a
run whose usage has none, has no waiting). The file names no job, host, client, target or person: hosts are numbered, a
class is a dense index, and only a kind that is a generic word keeps its name (the farm's kinds are build paths, so the
file keeps none).

The replay (`tests/placement/replay.rs`) builds a `SchedPlacer` as the job server builds it from the farm's flags
(`--placement-curves on`, every host a curve host and a memory-curve host, kind curves on, a cold CPU of 4 cores and a
cold memory of 4 GiB, a CPU slack of 1.1), over the job tables on the in-memory store, on a clock it moves:

- **Hosts** are the farm's Linux x86-64 hosts as the job server's host rows record them: each host's cores, the memory
  it reports (the rows record it already cut to the pool's booked share, which is what the server's
  `js_host_memory_capacity_bytes` reports, so the replay books all of it) and its swap.
- **The class profiles** are bounded as the server bounds them: by the budget of a quarter of the memory limit of
  the server the runs were recorded on (its `MemTotal`, 30.4 GiB, with no container limit, so 7.6 GiB), kept for the
  history retention's 90 days, through `SchedPlacer::with_profile_budget`. Every part's baseline is written under the
  budget; the day's were first written on main, whose placer bounded them at a fixed 256 MiB (`PROFILE_BYTES`)
  whatever the replay built it with. The report prints what
  the profiles held against the budget and how many classes were let go, and the gate fails a part in which any class
  was let go or the profiles went over their budget (classes a job names are never let go, so over the budget means
  the classes the replay holds in use do not fit): a replay placer that bounds nothing could not show a class's curve
  dropped.
- **Before the opening** (an hour before the part measured), the farm's own placements run as they ran: each run is
  submitted and placed on its recorded host with its recorded booking at the step the farm placed it in, and runs and
  ends with its recorded usage and series. The placer's passes learn each as its allocation is freed, as the
  server's do. The replay moves a minute at a time here: nothing it measures happens before the opening.
- **From the opening, every 5 s** (the server's `--tick` and the agents' beat): the runs whose recorded run is over end
  with their recorded usage and series, and their allocations are freed; the runs that arrived are submitted at their
  recorded submit time (a run the farm had not placed by the opening, at the opening); placed runs start after their
  recorded start delay; each host reports what its running runs really hold (the sum, and each run's figure, as an
  agent's beat does), the CPU they used, and the time some task of the host waited for a CPU (its pressure counter, the
  `some` total of `/proc/pressure/cpu`, below); and the placer's pass (`place_jobs_with`, the pass the server's tick
  runs) places what it will. A placed run runs its recorded wall time on the host the placer chose, using its recorded
  series. A run that arrives after the part measured is left out: what follows the part is the drain of its own runs,
  for at most six hours.
- **A host's waiting.** The store keeps no host's pressure counter: an agent's beat carries it, and the job server
  reads it into its windows without writing it. What it keeps is each run's own waiting. A host's counter counts every
  moment in which any task of the host waited, so at each moment it is at least each of its runs' own. The replay
  spreads each run's waiting evenly over its run (its waited time over its wall time, at most all of it) and, at each
  step, adds to the host's counter the most of the shares of the runs running on it, times the step. The figure is a
  lower bound on the host's waiting: two runs that waited at different moments count as one, and the tasks outside the
  jobs (the agent, the storage service) count nothing. A host with no run that recorded waiting waits nothing, and its
  windows read their busy cores.
- The tables stay small: an ended job and a freed allocation are kept two minutes, the tables are swept and the store's
  change feed trimmed every minute, and the in-memory store acknowledges a write without copying every row for a
  durable sync (the replay never restarts it). Without these a day of runs costs time quadratic in its length.
- The replay is deterministic: it reads no clock, random source or environment variable, and mints allocation ids in
  order.

## 3. What it measures, in both directions on the same run

Sampled every 5 s from the part's start until its last run ends (`tests/placement/measure.rs`). A run's memory at an
age is its recorded series' point for that span, which is the most of the span, so a sample never reads less than the
run held.

**Over-booking**, per host and over time: the sum of the running runs' real memory, plus what the host holds outside
its jobs, against the memory the host offers for booking: its whole memory, its `MemTotal`, as every part replays at a
schedulable share of 100%. What a host holds outside its jobs is a setting of the part, the figure its agent reports
with every beat (`nonjob_memory_bytes`), which the placer hears as it hears the agents' readings: 0 but in the engine
compiles' part (section 6). The report gives the host-seconds above it and the most above, the host-seconds above it plus the host's
swap and the most above that, the stretches above it by host and time, and the real CPU sum against the host's cores
the same way.

**Under-booking**: the run-seconds a run of the part waited while, with hindsight from the recorded series, some host
could have taken it: its series, from the start it would have had, added to the real series of the runs already on
that host and to what the host holds outside its jobs stays within the host's memory and CPU capacity at every sampled second (a sample a beat, or for a run longer
than 64 beats, 64 samples over its life). Judged every 30 s, each judgement crediting 30 s.

The report also gives the run-seconds the part's runs waited in all, the runs never placed, and the time from the
part's start until its last run ended.

**Backfill and aging** (`tests/placement/watch.rs`). After each pass from the opening, the replay reads what the
placer's walk held, placed behind a held job, and charged on each host's memory sum (`SchedPlacer::last_walk` and
`SchedPlacer::memory_terms`, of the placer's `test-support` feature). The report prints two lines of figures the gate
does not hold; they say how much two effects of the memory charge of a job read by its own class's curve weigh on
the recorded runs:

- **Backfill**: a run placed on a host held for a run ahead of it is counted by its memory curve, which ends where its
  class's runs end; it over-runs when its recorded run ends after that. A held run is delayed by it when it is placed
  after the start the walk told it while the run behind it ran past its curve's end: from the later of that start and
  the curve's end to the earlier of the held run's placement and the run behind's end, the most over the runs behind
  it. The line gives the runs held, those with runs placed behind them, the runs placed behind and how many over-ran,
  the held runs placed after a start told them, and the held runs delayed, their delays in all, the longest, and how
  many passed 60 s and 600 s.
- **Aging**: a pass that places a run on a host is an admission, and the host's sum then, each job's term from that
  walk on without the readings' correction, is the sum it admitted against. At each pass after it, up to the next
  admission there, the jobs of that sum still on the host are charged their terms now; the line gives the admissions
  whose later charged sum exceeded the admitted sum at the same time, the host-seconds it did, the most and the
  byte-seconds above, the host-seconds part of the excess was charged to runs whose admitted term had ended by then
  (an own class's run past its class's runs, charged its flat figure), and the host-seconds a host's whole charge now
  stood above the memory it books.

**By run** (`tests/placement/by_job.rs`). After each recorded part's gate passes, the test writes, past the test
harness's capture, a table the gate does not hold: every sample above capacity shares its 5 s among the runs on that
host by how far each held above the curve it was booked at placement (its term in `SchedPlacer::memory_terms`, read
by its age), a sample where none held above it counted apart. The rows are what the run's class, target and kind had
taught by its placement (finished runs that taught a memory series) and whether the sample fell within its booked
curve or after its end; then the runs with the most of it, with the class, how the run was sized, its placement, the
peak of its booked curve, what it held and how long. The table is the build action's output of
`//crates/js-cpu-replay:test`'s test of that part (`placement_replay_<part>`).

Measured at the placer before komira-ai/jobscheduler#1593 (the day's two parts of section 6; main's row of section 5): in the evening 6 of the 93 held runs with runs placed
behind them were delayed by a run behind that over-ran, 20 s in all and at most 8 s; at night 42 of 689, 112 s in all and
at most 9 s; none by more than 60 s. A host's later charged sum exceeded the sum it admitted against after 434 of 1,182
admissions in the evening (16,430 host-s, at most 30 GiB) and 731 of 2,824 at night (8,605 host-s, at most 228 GiB);
runs past their admitted term's end were charged in 2,395 and 2,595 of those host-seconds, at most 22 GiB at once. Most
of the excess is not the own class's end: charging such a run its flat figure past its curve's end from admission on
leaves 387 and 550 admissions exceeded, and at night costs 23 % more room-waiting (4,601,430 run-s against 3,753,210)
and 125 more host-seconds above capacity. The backfill's delay is accepted (`crates/js-sched-placer/src/jobs_backfill.rs`)
and the charge kept ([curve-sum.md](curve-sum.md)).

## 4. The gate and its thresholds

`gate::judge` holds a replay's report to its baseline and fails:

- when the hosts' real memory sums stand above their capacity plus their swap (the host thrashes) for longer, over every
  host, than the baseline's `over_swap_host_secs`. A part's baseline holds what the placer on main already does there
  as a debt no change may grow: none in any part now. The placer of #1578 packed host-1 past its capacity plus its
  swap at 20:19-20:24Z for 90 s, by up to 24.2 GiB (the farm itself stood above capacity on two of these hosts at
  20:17-20:23Z), which the young job's reading (#1593) and the lower bound of cancelled runs ([sizing.md](sizing.md),
  7.7, "A run cancelled or lost") each paid. On the day's runs with their waiting, the placer that charges a host's
  waiting only beyond its idle cores packed that host past its capacity plus its swap there for 145 host-seconds before
  those fixes, and with them packs none. Less than the baseline fails too, until the placer fix that pays the debt
  writes the new figure (section 8);
- when more than 4,000 runs wait at once: the replay stops there, as each pass walks the whole queue and a placer that
  keeps runs waiting would make the replay run for hours, slower the worse it places. The bound is over three times the
  most the farm had waiting for these hosts at the start of any hour of the recorded day (1,238); the report gives the
  most that waited at once;
- when the hosts' real memory sums stand above their capacity (the memory the host offers, its `MemTotal` when no cap
  is set; swap is not room) for longer, over every host, than the baseline's `over_memory_host_secs`, with no tolerance:
  a single host-second above the baseline fails, naming each host above its capacity, for how long and by how much.
  Less than the baseline fails too, until the change writes the new figure. A part whose baseline is 0 fails any
  host-second above capacity at all. The swap is the host's emergency fallback, never planned on, so a placer that
  stands above capacity is wrong there however briefly;
- when the under-booking run-seconds (`room_job_secs`) move from the baseline by more than their tolerance: 5 % of the
  baseline or a floor of 3,600 run-seconds, whichever is larger. Worse fails. Better by more than the tolerance fails
  too, as the coverage ratchet does: the change that improves them writes its figures into the baseline, so the next
  change is held to them.

Why these tolerances: the replay is deterministic, so a figure moves only when the placer places differently. A change
that only reorders ties (two hosts with equal room) moves runs between hosts and shifts the waiting by a little; 5 %
lets such a change through without a baseline edit, and the floor of 3,600 run-seconds, one run waiting an hour, keeps
the gate from failing on a few samples when the figure is small. The time above capacity has no tolerance: it held one
of 5 % or 60 host-seconds (600 until the runs of section 5, which let the placer of #1567 stand 35 % longer above
capacity at night without failing), and a host-second above capacity is a host whose jobs went to swap, which the
placer does not plan on.

A pull request that knowingly changes the figures writes the report's figures into the part's baseline (the test
prints them, in that file's format, when it fails) and says in its body why they moved.

**Run time.** Each part is a test binary of its own, so each is a Buck2 test action of its own and the parts run in
parallel on the build farm. Built with Cargo's `test` profile (the
placer and the replay optimised), on main at the merge of komira-ai/jobscheduler#1617 each part's action ran on the
farm for (the `execution_time_us` of its action in the `--event-log` of `buck2 build //crates/js-cpu-replay:test`; measured
on three runs): the evening 295, 335 and 270 s, the night 905, 929 and 867 s, the cancelled coverage compiles 286, 315
and 255 s, the engine compiles 253, 315 and 257 s, the coverage compiles' incident 2,709 and 3,442 s (it did not run on the second); the
made-up cases take a few seconds. The CPU incident's part, added after those runs, ran for 2,373 s on one run of the same
build on this branch's merge of main at komira-ai/jobscheduler#1621 (the coverage compiles' incident ran 3,408 s on that run). Every part but the two incidents stays under half the farm's limit of 3,000 s on an
action; those two do not, and the coverage compiles' incident took longer than the limit itself on two runs. Of that incident's time, reading its file takes 9 s; teaching the placer from 02:00Z to the opening 784 s,
most of it the placer's pass; the hour from the opening at 20:00Z to the window, where each pass walks the runs the
farm had waiting, 1,652 s; the window and its drain the rest. The part cut by time does not run faster: cut at
21:45Z, its first half (opening at 20:00Z) ran 2,975 s and its second (opening at 20:45Z) 2,668 s, each teaching
and opening as a part does (the second taught for 913 s, and its hour before its window took 922 s), so no cut by
time brings a piece of it under half the farm's limit (those figures are from runs with timings printed, not
committed). Most of it is the placer's own pass, which costs more the more runs wait: at most 849 waited at once in the
night part at the baseline's commit (100 in the evening), where the farm had 1,238 waiting at 02:00Z. A placer that
keeps runs waiting takes longer, until the queue's bound stops it. Unoptimised, as `ci.yml`'s test and coverage jobs
build, it would take hours, so their nextest runs leave the parts out (`.config/nextest.toml`'s default filter, by the
`placement_replay_` names of their test binaries)
and the farm's Buck2 test runs them. A pull request that touches neither the placer, `js-sizing` nor this crate takes the test's result from the
farm's cache.

**Sampled, and how.** A whole day did not fit that time: replayed whole and optimised, the first 23.5 hours of the
recorded day took 15 minutes, with its busiest hours still to come.
So the gate measures two parts of the recorded day, each opening where the farm had next to no run waiting, so that a
part starts as the farm stood (section 6), and they sample the hosts: three of the pool's ten busy hosts, with the runs
they ran (each host carries the load it really carried, so a sampled host is as full as the farm's were). The two
incidents' parts are cut otherwise, for the reasons section 6 gives: the CPU incident's two hours on its ten 112-core
hosts and the coverage compiles' ninety minutes on every host of the pool, each opening with the runs the farm had
waiting.

## 5. What it catches

The replay's own tests (`placement_replay.rs`) show each direction on made-up runs, on two hosts of 16 cores and
64 GiB with 16 GiB of swap:

- `a_placer_that_books_far_below_what_runs_hold_packs_hosts_past_their_memory`: a class taught by thirty runs of 1 GiB,
  then twenty runs of it that hold 20 GiB for ten minutes. The placer books each at 1 GiB and places all twenty at
  once: both hosts stand far above their memory and their swap, and the gate fails on both.
- `a_placer_that_books_far_above_what_runs_hold_keeps_them_waiting_while_hosts_have_room`: forty runs that ask for
  60 GiB and hold 1 GiB run one a host at a time, and the hindsight counts over 100,000 run-seconds of waiting with room;
  the gate fails on `room_job_secs` alone.
- `runs_that_ask_for_what_they_hold_and_fit_neither_wait_nor_overfill`: nothing waits and nothing overfills; the gate
  passes.
- `a_young_job_of_a_mixed_class_waits_for_a_job_that_ends_within_its_first_seconds`: on one host of 64 GiB, a class of
  nine runs of 20 s at 512 MiB and one of 40 s at 30 GiB, whose job arrives 40 s after an older job of another class,
  of 60 s at 40 GiB, started. Booked at the long run's 30 GiB from its first second, it waits the 20 s the older job
  has left (`wait_job_secs` 20), and the host is never above its memory; booked at the ten runs' mean (3.45 GiB) for
  its first 20 s, it was placed beside the older job at once, and the host stood 15 host-seconds above its memory.

On the recorded parts, with the placer (`crates/js-sched-placer`) of each commit and everything else as on this page's
commit:

| Placer | Part | Over capacity (host-s) | Above swap (host-s) | Waited with room (run-s) | Waited in all (run-s) | Gate |
|---|---|---:|---:|---:|---:|---|
| a young job's memory read by the runs that go on (komira-ai/jobscheduler#1593) | evening | 1,215 | 0 | 60,450 | 74,547 | passed: the baseline before the day's file carried its waiting |
| | night | 1,190 | 0 | 3,820,590 | 4,235,307 | passed: the baseline before the day's file carried its waiting |
| | incident | 185 | 0 | 2,071,470 | 2,119,748 | passed: the baseline before the day's file carried its waiting |
| the same, with CPU points read by the runs that go on too (not taken) | evening | 10 | 0 | 526,290 | 538,217 | fails: under-booking (+465,840, tolerance 3,600); over-booking better than the baseline |
| | night | 10 | 0 | 19,649,070 | 19,791,012 | fails: under-booking (+15,828,480, tolerance 191,029); over-booking better than the baseline |
| main at 166fec1aa (as at 0655e4736, #1578) | evening | 1,210 | 90 | 60,450 | 74,737 | passed: the baseline before komira-ai/jobscheduler#1593 |
| | night | 785 | 0 | 3,753,210 | 4,148,977 | passed: the baseline before komira-ai/jobscheduler#1593 |
| main at 1607e46b3 (#1598) | incident | 350 | 0 | 2,172,630 | 2,217,058 | passed: the baseline before komira-ai/jobscheduler#1593 |
| 5cc556061 (#1567) | evening | 1,210 | 90 | 60,450 | 74,737 | passes: the same placements as main |
| | night | 1,060 | 0 | 4,117,230 | 4,508,937 | fails: over-booking (+275, tolerance 60) and under-booking (+364,020, tolerance 187,660) |
| e15345c1b (before #1578) | evening | 1,130 | 0 | 84,420 | 102,037 | fails: under-booking (+23,970, tolerance 3,600); over-booking and above swap better than the baseline |
| | night | 900 | 0 | 6,652,260 | 7,176,992 | fails: under-booking (+2,899,050) and over-booking (+115) |

The placer before #1578 keeps runs waiting with room for 40 % longer in the evening and 77 % longer at night, the
under-booking #1578 fixed; it also packs no host past its swap in the evening, where the placer of #1578 does for 90 s
(section 4). The placer of #1567 books the night's runs too little and too much at once: its hosts stand above capacity
35 % longer and its runs wait with room 10 % longer. Each figure comes from one run of the test binary on the build farm
with that commit's `crates/js-sched-placer/src` and this page's commit otherwise (the test binary took 1,121 s at main,
956 s on 5cc556061 and 2,220 s on e15345c1b); the verdicts are the gate's thresholds of section 4 applied to them.
These runs read the day's file before its runs carried their waiting (section 6), so their hosts waited nothing.

On the day's file with its waiting and the CPU incident's runs, at this page's commit, with that placer's
`crates/js-sched-placer`, `crates/js-sched` and `crates/js-lease-server` and this page's commit otherwise:

| Placer | Part | Over capacity (host-s) | Above swap (host-s) | Waited with room (run-s) | Waited in all (run-s) | Gate |
|---|---|---:|---:|---:|---:|---|
| main before this change (charges the waiting in full) | evening | 0 | 0 | 70,650 | 82,082 | fails: under-booking (+5,700, tolerance 3,600) |
| | night | 140 | 0 | 4,603,020 | 4,971,382 | fails: under-booking (+492,720, tolerance 205,515); over-booking better than the baseline |
| | CPU incident | 10 | 0 | 3,051,480 | 3,108,890 | fails: over-booking (+10, no tolerance) and under-booking (+319,140, tolerance 136,617) |
| this page's commit (charges the waiting only beyond the idle cores) | evening | 0 | 0 | 64,950 | 78,422 | passes: the baseline |
| | night | 190 | 0 | 4,110,300 | 4,575,452 | passes: the baseline |
| | CPU incident | 0 | 0 | 2,732,340 | 2,798,630 | passes: the baseline |

Charging the waiting only beyond the idle cores keeps runs waiting with room 8 % less in the evening, 11 % less at
night and 10 % less in the CPU incident's hours, and no host passes its capacity plus its swap in any part. At night
its hosts stand above capacity 50 host-seconds longer than main's (190 against 140, at most 11,203 MiB against 7,422),
on two hosts from 02:21Z to 02:25Z; before a running job was charged at least its own memory report the two stood at
600 and 455, 574 of the 600 on twelve runs whose own class and target had no run, read by their kind's curve, the new
target that section 9 of [curve-sum.md](curve-sum.md) leaves to the owner. The coverage compiles' incident and the
engine compiles give the same figures under both placers, and the cancelled coverage compiles the same memory figures.

The young job's memory reading (`docs/design/curve-sum.md`, section 8) books a young job of a class whose runs mix short
small runs and long large ones at the long runs from its first second. In the evening no host passes its swap any more
(90 host-seconds before), and the most a host stands above capacity falls from 88.2 to 62.7 GiB; time above capacity is
flat (1,215 host-seconds against 1,210). At night hosts stand above capacity 52 % longer (1,190 against 785) and at
most 35.9 GiB above, against 24.0. The by-run table (section 3) puts that time on runs whose own class and target had
no run: its row of runs only their kind had taught, past their booked curve, holds 710 host-seconds on main and 1,117
with the reading, and every other row together 2 fewer. That row is twelve compiles of one new target, sized from the
fallback by their kind's curve (booked 3.1 to 4.6 GiB at their peaks, to at most 210 s; held 30 to 42 GiB for 35 to
51 minutes), placed at the same second on the same host with the reading and without it. Inferred, not measured:
placing the young jobs later moves what is placed beside those compiles, not the compiles themselves. Neither the
profiles that keep every class a job names (komira-ai/jobscheduler#1597) nor the charge of a class's own largest peak
when it kept no curve (#1598) pays that time: the night measured with both gives the same 1,190 host-seconds and the
same row, since those compiles' own classes and target had no finished run, so there was no class to keep and no peak
to charge. No curve read from recent runs foresees them; whether such jobs are spread across hosts, limited per pass
before a reading, or charged otherwise is the owner's choice that section 9 of `curve-sum.md` names (a job whose own
class has no run is read by its kin). The table is printed by `buck2 build //crates/js-cpu-replay:test`, as the
output of the `placement_replay_night` test's action, under `the night:`. To keep that output, build the action
`//crates/js-cpu-replay:js-cpu-replay-0.1.0_0ded396824` with `--out` and a file name (the action that
`buck2 uquery 'deps(//crates/js-cpu-replay:test, 1)'` names). Over its cores a host stands
1,345 host-seconds in the evening (1,245 before) and 4,675 at night (4,645). Read the same way for CPU as well, the replay
keeps hosts above capacity 10 host-seconds in each part and over their cores 880 and 1,550 host-seconds, but runs wait
with room 8.7 times as long in the evening and 5.1 times at night, and the night's last run ends 3,755 s later (18,796 s
against 15,041): CPU keeps the survivor mean.

The lower bound of cancelled runs ([sizing.md](sizing.md), 7.7, "A run cancelled or lost"), which ends the memory chain
at a class whose only runs were cancelled and raises a term below its own class's bound, against main at 639eb3275
(#1593), from one run of the test binary on the build farm: in the evening no host stands above capacity (1,215
host-seconds before, at most 64.2 GiB), and runs wait with room 14 % longer (68,910 run-seconds against 60,450); at
night hosts stand above capacity 310 host-seconds (1,190 before), at most 11.7 GiB (35.9 before), and runs wait with
room 1 % less (3,799,590 against 3,837,990); in the incident 110 host-seconds above capacity (185 before) and
2,034,750 run-seconds waited with room (2,071,470 before); in the cancelled coverage compiles' part no host above
capacity (675 host-seconds before, at most 62.7 GiB on host-1). No part's last run ends later by more than its
tolerance.

A running job charged at least its own fresh memory report until its predicted end ([memory-host-charge.md](memory-host-charge.md),
section 5, "The engine compiles that went to swap"), against the placer that charged the report now and faded it to the
curve over 62 s, from one run of the test binary on the build farm (the PR check of the commit that made the change):
at night no host stands above capacity (310 host-seconds before, at most 12,027 MiB), and runs wait with room 5 %
longer (4,001,640 run-seconds against 3,799,590); in the incident no host above capacity (110 host-seconds before, at
most 15,566 MiB), and runs wait with room 21 % longer (2,464,680 against 2,034,750); in the evening, the cancelled
coverage compiles' part and the engine compiles' part no host above capacity before or after, and the waits with room
within their tolerance (70,560, 0 and 651,300 run-seconds). The waiting with room is the price of charging what the
jobs hold: the hindsight counts a host as having room by what the runs on it will really hold, while the placer
charges each run its report to its class's predicted end, which a run that lets memory go before then holds less than.

## 6. The trace: its source, and how to refresh it

The runs are the farm's Linux x86-64 pool from 2026-12-27 16:00Z to 2026-12-29 03:00Z: the day before 2026-12-28
16:00Z teaches the placer, and the gate measures three parts of what follows. Two incidents' parts and the engine
compiles' part have runs of their own (below).

- **The evening**, 2026-12-28 17:00Z to 21:00Z (opening at 16:00Z): the burst of 19:20-19:31Z, when about forty new test
  targets with no runs of their own were sized from their kind's curve (5.49 GB at 174 s) and really held 6-22 GB for
  7-17 minutes. The farm had 13 runs waiting at 16:00Z and none from 17:00Z to 19:00Z.
- **The night**, 2026-12-28 23:00Z to 2026-12-29 03:00Z (opening at 22:00Z): the busiest hours of the day (about 5,000
  runs an hour on the three hosts kept), with the burst of 01:50-02:20Z, coverage compiles of the same
  targets booked 3-4 GB that held 15-21 GB. The farm had no run waiting from 21:00Z to 00:00Z.
- **The cancelled coverage compiles**, 2026-12-28 20:19Z to 20:24Z (opening at 16:00Z, as the evening does, so its hosts
  hold at 20:19Z what they hold in the evening's replay), held to `placement.cancelled.baseline`: the minutes when
  coverage compiles whose classes had ended only cancelled runs, at about 24 GB each, were charged as if they had never
  run, and the placer of #1578 packed host-1 past its capacity plus its swap for 90 s (88.2 GiB above its capacity at
  most). With the lower bound no host stands above its capacity there.

As the farm placed them (the recorded placement, measured the same way in 10 s buckets), the evening's three hosts stood
above their capacity for 1,440 host-seconds and its runs waited 49,008 run-seconds; the night's, 2,130 host-seconds and
9,330,200 run-seconds. No host stood above its capacity plus its swap.

Each run carries how long its tasks waited for a CPU (section 2). The file was first written without that field; the
same export converted again gave the same runs line for line, each with its waiting, and the evening's and the night's
baselines are written from it (section 4; the figures of section 5 are of the file without it).

What the file keeps, to stay small (14 MB compressed; 105,451 runs):

- **Hosts 2, 8 and 9** of the pool's ten busy hosts, numbered 1-3 in the file, and the runs they ran: the hosts the
  farm packed past their capacity in the bursts (all three in the evening's, 8 and 9 in the night's; host 2 was the one
  host of the pool above its capacity plus its swap on the recorded day). The pool's hosts that ran nothing are left
  out by the conversion. Every host kept has the same cores, memory and swap.
- Of the runs that ended before the evening's opening, only the last 288 to end of each class, target class and kind
  that runs again after it. The placer's history of a class reaches no further back: its heavy mode comes back over the
  last 256 to 288 runs, and a kind's kill floor counts kills within 256 runs of the kind (`js-sched-placer`'s `sizes`).
  The rest teach nothing the placer still holds, but a class's failed runs count among its 288 though they teach
  nothing, so a class with many recent failures keeps less of its history than the farm's placer had.

### The CPU incident's hours: CPU refused on hosts with idle cores

`placement.cpu-incident.runs.gz` holds the farm's runs of 2026-12-29 13:00Z to 16:00Z on its ten 112-core hosts,
and the runs of the day before that teach the placer, each with how long its tasks waited for a CPU. From 14:00Z to
about 15:45Z the job server refused jobs for CPU on hosts about half busy (a mean of 56 % of their cores, p90 97 %): the
curve sum read each host's newest window as its busy cores times one plus the share of the window some task waited for a
CPU, so a host 60 cores busy whose tasks waited 90 % of the window read 114 cores, above its 112. The gate measures
**the CPU incident's hours**, 14:00Z to 16:00Z (opening at 13:00Z), where the farm's runs on the ten hosts waited
4,754,648 run-seconds in all (13,074 of the hours' 27,605 runs waited over a minute; the runs file's own wait times).

- **Hosts 1 to 10** of the conversion, numbered by their names: every host of the pool whose host row records 112
  cores. The pool's other hosts, of 88 cores, ran nothing in the export and are left out by the conversion. The file is
  not sampled: the incident was on all ten, which refused for CPU at about the same rate.
- Of the runs that ended before the opening, only the last 288 of each class, target class and kind, as for the day's
  file. 33 MB compressed; 245,541 runs.
- Converted from a read-only export of the store's rows of every allocation freed from 2026-12-28 13:00Z to 2026-12-29
  18:00Z (step 1 below), with `--from-ms 1798462800000 --window-ms 1798552800000 --to-ms 1798560000000 --keep-taught
  288 --keep-before-ms 1798549200000` (no `--hosts`: every host that ran).

Its baseline holds the figures of the placer that charges a host's waiting only beyond its idle cores; the placer before
it, which charged the waiting in full, fails it (section 8).

**The coverage compiles' incident** has a file of its own (`placement.incident.runs.gz`, 39 MB compressed; 278,020 runs)
and a part of its own, 2026-12-29 21:00Z to 22:30Z (opening at 20:00Z), held to `placement.incident.baseline`. A build
host took coverage compiles whose own classes and target classes the profiles' bound (`PROFILE_BYTES`, 256 MiB) had
dropped while their summaries kept them, so they were charged their target kind class's curve, the target's test
compiles' (4.3 GB to their 400th second, nothing after), while each held 13 to 20 GB
([memory-host-charge.md](memory-host-charge.md), section 6, step G). The file is cut
differently from the day's, because the incident needs the bound to drop those classes in the replay as it did on the
farm:

- **Every host of the pool that ran work** (ten), not a sample. The profiles hold every class the pool's runs teach,
  whatever host ran them; with three hosts' runs the replay teaches too few classes to fill the bound, and the
  incident does not happen: on hosts 2, 6 and 10 alone (those the farm packed past their capacity, or capacity plus
  swap, in the incident) the placer on main stood above no host's capacity.
- **The runs from 2026-12-29 02:00Z** teach the placer, thinned as the day's are (the last 288 runs of each class,
  target class and kind before the opening). The coverage compiles last ran at about 14:20Z, and what the pool ran in
  the hours after them fills the bound. Taught from 10:00Z instead, the replay's profiles keep those classes, and the
  placer on main and one that charges a measured class its own runs stand above capacity alike (260 and 265
  host-seconds).
- **The farm had runs waiting at the opening**, 1,372 at 20:00Z and 1,526 at 21:00Z: it was this busy all evening, so
  no opening near the incident has next to none. The replay submits them at the opening, as it does any run the farm
  had not placed by then.
- **Its cost**: the replay of the part takes about 12 minutes on one core, against a few minutes for each part of the
  day, and its file is the larger.

As the farm placed them (its runs' recorded memory series summed per host in 10 s buckets), host 10 stood above its
capacity plus its swap at 21:29Z, and hosts 2 and 6 above their capacity for 750 and 3,620 host-seconds from 20:00Z to
02:00Z. In the replay the placer on main stands above capacity for 920 host-seconds, at most 30.6 GB, 560 of them on host 10 at 21:22-21:33Z; no host stands
above its capacity plus its swap, as the replay counts no memory outside the jobs (section 7). That was under the
256 MiB bound. The placer that charges a job whose memory chain ends at a class that kept no run but measured its
memory the most that class's runs measured ([memory-host-charge.md](memory-host-charge.md), section 6, step G) stood
above capacity there for 170 host-seconds, at most 16.1 GB, all on host 9 at 21:37-21:43Z, and kept runs waiting for
less (2,958,600 run-seconds for room, from 4,601,640).

Under the budget (above), the profiles hold every class the part's runs teach (300 MiB of 7,782 MiB, none let go), so
the coverage compiles keep their own curves and the incident does not happen: the placer stands above capacity for 330
host-seconds without that charge and 350 with it (it never applies, and the two are within the gate's tolerance), at
most 10.5 GB, on host 1 in the part's first minutes (21:00-21:07Z), none above capacity plus swap. The placer that
also reads a young job's memory by the runs that go on past its age (komira-ai/jobscheduler#1593) stands above
capacity for 185 host-seconds, at most 10.9 GiB, on hosts 7 and 8 (21:17-21:39Z), none above capacity plus swap, and
keeps runs waiting with room for less (2,071,470 run-seconds, from 2,172,630).
The placer that also charges a job at least its own class's lower bound from cancelled runs, and ends the memory
chain at a class whose only runs were cancelled, stands above capacity for 110 host-seconds, at most 15.2 GiB, all on
host 1, none above capacity plus swap, and keeps runs waiting with room for less again (2,034,750 run-seconds).
The placer that also charges a running job at least its own fresh report until its predicted end stands above
capacity for none of it, and keeps runs waiting with room for 2,464,680 run-seconds. `placement.incident.baseline`
holds the figures of the placer with all five. The part holds the placer to the farm's load
of the incident's hours, and a change that let those classes go again would fail it (a class let go fails any part).

**The engine compiles that went to swap** have a file of their own (`placement.engine.runs.gz`, 7.1 MB compressed;
55,518 runs on 3 hosts) and a part of their own, 2026-12-30 20:00Z to 21:30Z (opening at 19:00Z), held to
`placement.engine.baseline`. On the farm, eight engine compiles were placed on one host at 20:35-20:36Z, each charged its
class's curve, and each then held far more than it (one 27 GiB against a 10 GiB curve); at 20:52Z the host had 176 GiB
resident and 57 GiB in swap. The placer charged a running job its own report only at the present and faded it to its
curve over 62 s, so its walk went on placing onto the memory the compiles already held.

- The file holds three of the pool's fourteen Linux x86-64 hosts that ran work in the window, each of 250.5 GiB and
  64 GiB of swap, and the runs they ran from 19:00Z to 21:30Z; of those that ended from 03:00Z to 19:00Z, the last 288
  to end of each class, target class and kind, which teach the placer. They are the three whose recorded runs held the
  most memory together in the window, the compiles' host among them: at most 234.8 GiB on it (at 20:52:46Z), 224.7 and
  207.3 GiB on the others, swap counted. Replayed on all fourteen, the placer before the fix gave the same figures with
  26 GiB outside the jobs as with none, and no host above its capacity (the PR check of the commit that added the
  part): spread over fourteen hosts, the window's runs never brought its walk near a host's memory. On these three,
  each carries the load it really carried, as the day's sampled hosts do. It is converted from the rows of allocations freed until 22:00Z: a run of the window still running then is left
  out, so the part's drain is lighter than the farm's was.
- The jobs' own memory never stood above a host's memory: what sent the compiles' host to swap was its jobs' memory
  and what it held outside its jobs. So the part's hosts hold 26 GiB outside their jobs (`ENGINE_NONJOB` in
  `tests/placement/recorded.rs`), which the placer hears with every beat and charges, and the measure adds to each
  host's real memory. That figure is a stand-in, as no record keeps the reading of 20:52Z: the reading of a host of 250.5 GiB in
  swap, taken on 2026-12-30 at 23:15Z as the agent measures it (the host's non-file memory less what its jobs' group
  holds of it). That evening the hosts of 250.5 GiB read 18.0 to 20.4 GiB with nothing in swap and 25.3 to 35.1 GiB
  in swap.
- On these three hosts the placer before the engine compiles' fix stood above no host's capacity either, and kept runs
  waiting with room for 652,590 run-seconds; the placer with it, 651,300 (`placement.engine.baseline`). The replay
  does not pack the compiles together as the farm's placer did, so the part does not show the swap. It holds the placer to that
  window's load on the hosts the farm filled most, so a change that packs them past their memory fails it.

To refresh it:

1. Export the job store's rows read-only (a `READ ONLY` transaction of `SELECT`s, nothing written): the `job/` and
   `alloc/` rows of every allocation freed from the teaching start to a few hours after the window (by the freed index
   `idx/alloc/freed/<store-clock nanoseconds>/<id>`), and every `node/` row, each as `key<TAB>base64(value)`. The
   export names hosts, targets and paths: keep it out of the repository.
2. Convert it (times in milliseconds since the Unix epoch; hosts by their number in the conversion, from 1, in the order
   of their names):

   ```sh ignore (reads a store export kept outside the repository; js-cpu-replay is not on the docs tool path)
   js-cpu-replay runs --rows ROWS_FILE --scratch SCRATCH_DIR --from-ms TEACHING_START \
     --window-ms WINDOW_START --to-ms WINDOW_END --keep-taught 288 --keep-before-ms FIRST_OPENING \
     --hosts SAMPLED_HOSTS --out crates/js-cpu-replay/tests/fixtures/placement.runs.gz
   ```

   The file it writes holds numbers and the words of its format only; check it with `zcat` before committing it.
3. Set the parts (`EVENING`, `NIGHT` in `tests/placement/recorded.rs`) to windows that open where the farm had next
   to no run waiting, run the test, and write the figures it prints into each part's baseline.
4. Check the hosts' capacities in its report against the server's `js_host_memory_capacity_bytes` and
   `js_host_cpu_capacity_millicores`.

## 7. Limits

- Three of ten hosts for two parts of a day, the ten 112-core hosts for two hours of the CPU incident and every host of
  the pool for the coverage compiles' ninety minutes: a defect that shows only on other hosts' mixes, or at other hours,
  is not seen.
- The replay places only runs that ran: a job cancelled or refused before it ran has no series and is left out, and a
  retried job is its last attempt. Whole-host jobs and hosts outside the Linux x86-64 pool are left out.
- A run whose host recorded no memory series is charged its recorded peak for its whole run; one with no CPU series its
  mean CPU.
- Runs keep their recorded wall time wherever they are placed: a run slowed by a full host in the replay does not run
  longer, and one killed for memory on the farm is not killed in the replay (and one killed on the farm is replayed as
  killed). The replay's over-booking is therefore what the placement would have caused, not what the hosts would then
  have done.
- The hindsight judgement counts the runs already on a host, not those the placer would place after: a run counted as
  fitting might have pushed out a later one. It is an upper bound on the room the placer left unused.
- Readings are exact: each host reports what its runs hold at each beat, with no delay and no swap behaviour. What a
  host holds outside its jobs is one figure for every host of a part and all its hours: none but in the engine
  compiles' part, which holds a stand-in read after its window (section 6). Its waiting is a lower bound (section 2), so
  a placer that charges waiting is replayed charging less than it would on the farm.
- Passes run on the tick alone; the server also runs one soon after a submit or a beat, so the replay's runs wait up to
  a tick longer. Runs that arrive after a part are left out, so its drain is lighter than the farm's was.

## 8. The rule for placement fixes

A pull request that changes how the placer books or admits CPU or memory to fix an incident adds that incident as a
replay case of this harness, in a commit of its own that comes first, so that its failing run shows; the fix follows in
a later commit. There is no waiver. The gate is what checks it: the case fails on the placer before the fix and passes
after it.
