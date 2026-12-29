# The placement replay gate: recorded farm runs placed again by the placer, measured both ways

Status: the replay, the measure, the gate's judgement and the export of the job store's rows are built; the recorded
day of farm runs and its baseline are not checked in yet (section 6), so the gate holds the replay's made-up cases
only. `crates/js-cpu-replay/tests/placement_replay.rs` runs in every pull request's tests (`ci.yml`'s `test` and
coverage jobs run the whole workspace) and in the Buck2 target `//crates/js-cpu-replay:test`, which depends on
`js-sched-placer` and `js-sizing` and so runs again whenever either changes.

Code: `crates/js-cpu-replay/src/runs.rs` (the file of runs), `src/runs_rows.rs` and the `runs` command (an export of the
job store's rows into a file of runs), `tests/placement/` (the replay, the measure and the gate),
and, once recorded, `tests/fixtures/placement.runs.gz` (the recorded runs) and `tests/fixtures/placement.baseline` (the
figures the gate holds them to).

## 1. Why

A change to how the placer charges or admits CPU or memory reaches the one job server of the farm when it merges. Over
five weeks such changes swung between two failures: packing hosts past the memory they hold (hosts swapping, their
runs slowed or killed) and refusing runs that fit while hosts sat idle. Each was found on the farm, after its deploy.
The placer's own tests build their job histories by hand and assert what the placer thinks it booked, not what the
runs really used, and none checks both directions on one realistic workload. `js-cpu-replay`'s CPU replay
([cpu-over-time.md](cpu-over-time.md)) replays recorded runs through a simulator of its own, for CPU only, and gates
nothing; `js-sim-cell` ([simulation.md](../simulation.md)) runs nightly and is no check of pull requests.

The gate places a recorded day of the farm's runs again through the placer's own engine and measures what really
happened: each placed run uses the CPU and memory it really used, not what the placer predicted.

## 2. The replay

The runs (`runs.rs`) are the farm's ended jobs of a window, and of the days before it, with what the placer needs to
place them (their class keys: the action's own class, its target class `size-class` and its kind `size-fallback`; their
client; what they asked for; their wall limit and priority) and what they really did (their submit time, their wait,
start delay and wall time, their end, and the CPU and memory series their host recorded over their life). The file names
no job, host, client or person: hosts are numbered, a class is a dense index, and only a kind that is a generic word
(such as `mojo_compile`) keeps its name.

The replay (`tests/placement/replay.rs`) builds a `SchedPlacer` as the job server builds it from the farm's flags
(`--placement-curves on`, every host a curve host and a memory-curve host, kind curves on, a cold CPU of 4 cores and a
cold memory of 4 GiB, the default CPU slack of 1.1), over the job tables on the in-memory store, on a clock it moves:

- **Hosts** are the farm's Linux x86-64 pool as the job server's host rows record it: each host's cores and whole
  memory, the memory cap and swap its agent reports, and zswap. The pool books a set share of each host's memory (`memory_schedulable_percent`, a setting of
  the replay), chosen so the capacities match what the server's own `js_host_memory_capacity_bytes` reports (section 6).
- **Teaching at the start.** The runs that ended before the replay opens (a set lead before the window) are written to the tables as they
  ran (on their recorded host, with their recorded booking, usage and series), and the placer learns them as the server
  does when it starts (`learn_ended`).
- **Every 5 s** (the server's tick and the agents' beat): the runs whose recorded run is over end with their recorded
  usage and series, and their allocations are freed (the next pass teaches them, as the server's passes do); the runs
  that arrived are submitted, at their recorded submit time; placed runs start after their recorded start delay; each
  host reports what its running runs really hold (the sum, and each run's figure, as an agent's beat does); and the
  placer's pass (`place_jobs_with`) places what it will. A placed run runs its recorded wall time on the host the placer
  chose, using its recorded series.
- The replay is deterministic: it reads no clock, random source or environment variable, and mints allocation ids in
  order.

## 3. What it measures, in both directions on the same run

Sampled every 5 s from the window's start until its last run ends (`tests/placement/measure.rs`). A run's memory at an
age is its recorded series' point for that span, which is the most of the span, so a sample never reads less than the
run held.

**Over-booking**, per host and over time: the sum of the running runs' real memory against the memory the host offers
for booking. The report gives the host-seconds above it and the most above, the host-seconds above it plus the host's
swap and the most above that, the stretches above it by host and time, and the real CPU sum against the host's cores
the same way.

**Under-booking**: the run-seconds a run of the window waited while, with hindsight from the recorded series, some
host could have taken it: its series, from the start it would have had, added to the real series of the runs already
on that host stays within the host's memory and CPU capacity at every sampled second (a sample a beat, or for a run
longer than 64 beats, 64 samples over its life). Judged every few beats (a setting of the replay), each judgement
crediting that many beats.
The report also gives the run-seconds the window's runs waited in all, the runs never placed, and the time from the
window's start until its last run ended.

## 4. The gate and its thresholds

`gate::judge` holds a replay's report to a baseline and fails:

- when at any sample a host's real memory sum stands above its capacity plus its swap: the host thrashes, whatever the
  baseline says;
- when the over-booking host-seconds (`over_memory_host_secs`) or the under-booking run-seconds (`room_job_secs`) move
  from the baseline by more than their tolerance: 5 % of the baseline or a floor of 600 host-seconds and 3,600
  run-seconds, whichever is larger. Worse fails. Better by more than the tolerance fails too, as the coverage ratchet
  does: the change that improves them writes its figures into the baseline, so the next change is held to them.

Why these tolerances: the replay is deterministic, so a figure moves only when the placer places differently. A change
that only reorders ties (two hosts with equal room) moves runs between hosts and shifts the figures by a little; 5 %
lets such a change through without a baseline edit. The floors keep the gate from failing on a few samples when a figure
is near zero: 600 host-seconds is one host over its capacity for ten minutes, 3,600 run-seconds one run waiting an hour
in a day of tens of thousands. Every defect this page was written for moved its figure by far more (section 5).

A pull request that knowingly changes the figures writes the report's figures into `tests/fixtures/placement.baseline`
(the test prints them, in that file's format, when it fails) and says in its body why they moved.

Run time: the made-up cases replay in about two seconds on the farm's test runners. The recorded day's run time is
measured when it is checked in, and the day is sampled (a share of its classes, by class index) if it runs over the
pull request test budget.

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

On the recorded day, the replay is to be run on the placer just before the rule of #1578 (its job read by its own
class's memory curve was charged its kin's memory past its class's runs: expected to fail on under-booking), on #1567
(expected to fail on over-booking), and on main. The figures go here when the day is recorded.

## 6. The trace: its source, and how to refresh it

The day is to be the farm's Linux x86-64 pool from 2026-12-28 03:00Z to 2026-12-29 03:00Z, with the two days before
it to teach the placer. It holds the two memory bursts this gate was written for: at 19:20-19:31Z on 2026-12-28 about
forty new `sql_shell` test targets were sized from the `mojo_compile` kind's curve (5.49 GB at 174 s) and really held
6-22 GB for 7-17 minutes, two hosts filling their swap; and at 01:50-02:20Z on 2026-12-29 coverage compiles of the
same targets were booked 3-4 GB and held 15-21 GB.

To refresh it:

1. Export the job store's rows read-only (a `READ ONLY` transaction of `SELECT`s, nothing written): the `job/` and
   `alloc/` rows of every allocation freed from two days before the window to four hours after it (by the freed index
   `idx/alloc/freed/<store-clock nanoseconds>/<id>`), and every `node/` row, each as `key<TAB>base64(value)`.
2. `js-cpu-replay runs --rows <rows file> --scratch <directory> --from-ms <teaching start> --window-ms <window start>
   --to-ms <window end> --out crates/js-cpu-replay/tests/fixtures/placement.runs.gz` (times in milliseconds since the
   Unix epoch).
3. Run the test, and write the figures it prints into the baseline, with the window in its comment.
4. Check the hosts' capacities in its report against the server's `js_host_memory_capacity_bytes` and
   `js_host_cpu_capacity_millicores`, and set the replay's memory share to match when the pool's changed.

## 7. Limits

- The replay places only runs that ran: a job cancelled or refused before it ran has no series and is left out, and a
  retried job is its last attempt.
- A run whose host recorded no memory series is charged its recorded peak for its whole run; one with no CPU series its
  mean CPU.
- Runs keep their recorded wall time wherever they are placed: a run slowed by a full host in the replay does not run
  longer, and one killed for memory on the farm is not killed in the replay (and one killed on the farm is replayed as
  killed). The replay's over-booking is therefore what the placement would have caused, not what the hosts would then
  have done.
- The hindsight judgement counts the runs already on a host, not those the placer would place after: a run counted as
  fitting might have pushed out a later one. It is an upper bound on the room the placer left unused.
- Readings are exact: each host reports what its runs hold at each beat, with no delay, no non-job memory beyond a
  constant, and no swap behaviour.
- Passes run on the tick alone; the server also runs one soon after a submit or a beat, so the replay's runs wait up to
  a tick longer.
- Whole-host jobs and hosts outside the Linux x86-64 pool are left out.
