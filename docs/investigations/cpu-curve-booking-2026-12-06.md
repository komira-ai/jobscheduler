# CPU booking against CPU used on the Linux nodes, 2026-12-06 01:00–12:00Z

**Question.** From 01:00 to 12:00Z on 2026-12-06 the median kbf job waited 10 to 25 minutes to be placed. All five Linux nodes refused queued jobs at the `cpu-curve` and `memory-curve` limits while the hosts reported no memory pressure. Did the farm lack CPU for that load, or did the CPU curves book more CPU than the jobs used?

**Answer.** The farm did not lack CPU. The hosts were 66 of 88 threads busy on average (75%) while 680–1,830 jobs queued. The placer's CPU table read the nodes as full at that load, for three reasons of different sizes:

1. **The class curves book 13% more than the jobs use, about 8 cores per node (MEASURED).**
   - Over each job's run (from the agent's `start` line to its `result` line), the class levels the jobs booked came to 3,696 core-hours. The same 61,937 Linux jobs used 3,268 core-hours of CPU: **1.13×**.
   - The logged per-run means, which are what the classes learn from, carry the same factor: 1.12× the agent's CPU time over the run. It holds at 1.09–1.14 in every hour from 01:00 to 11:59.
   - Mojo compiles hold 94% of the booking, at 1.13×.
   - Two causes are known, but the log cannot split the factor between them (INFERRED):
     - the squeeze adjustment, which learns a run on a busy host at more than it used;
     - the curve charging a job from its start reading to its free, a longer span than the series its mean is taken over.
2. **One class learned a level from a short spell of heavier runs (MEASURED).** `//src/so:so` booked 1.77× its use. Its level rose from about 1.7 cores before 05:00 to 6.4 cores at 06:28, after a spell of heavier runs. Its later runs used 2.2–2.6 cores, and the 6-hour half-life kept the level high. This cost 18.5 core-hours.
3. **Most of the gap is outside the jobs' curves, and the log does not say which term it is.**
   - At each node's `cpu-curve` refusals, js-server counted a median of 98–111 cores against a limit of 96.8 (88 threads × 1.1).
   - Over the same hours the jobs' curves averaged 66.7 cores per node during their runs, the jobs used 59.0 and the hosts were 65.9 busy.
   - A refusing host counts at least the limit less the new job's booking by construction. So the point is not the size of the count but what fills the ~30 cores between it and the curves.
   - The candidates are the terms of the table besides the running jobs' curves: the reading of measured demand, the leases' and VMs' bookings, flat charges, and curves' burst slots lining up at one future slot.
   - Live (MEASURED, 10-second steps at about 17:07Z on 2026-12-06), the reading alone was enough. Nodes 4 and 6, at 76–83 busy cores with the host's CPU pressure `some` share at 26–37%, read a demand of 97–114 cores, which is over the limit with no job counted.
   - It is not the only term: node 2 counted ~101 cores at its refusals in hour 11 while 39 cores busy.

**Shortfall.** No shortfall in cores. The jobs used about 295 cores across the five nodes. The nodes had about 22 idle threads each (88 − 65.9), about 110 across the farm. The queue held 65–177 core-hours of work.

The follow-up below measures the unsplit terms first and then fixes what they show, tests first, in two pull requests. This page changes no code.

## Sources and how each number was read

Every number below is MEASURED from these sources, except where marked INFERRED.

- **js-server's log for the window, across its three containers.** The store loads after the restarts were logged at 01:18:15Z and 01:26:38Z, both as `the job sizes were loaded from the store: the first pass sizes every job as the last server did`. The curves were therefore not cold after either restart. The deployed flags include `--placement-curves on` and `--cold-cpu-millis 4000`, with the CPU slack at its default of 1.1×. The lines used:
  - `a host refused queued jobs in this pass ... cpu-curve xN (latest job ...: counted Cm + new Nm > limit Lm)`:
    - `counted` is the host's CPU table at the first 2-second slot where the table plus the new job's booking passes the limit (`HostTable::first_over`, `crates/js-sched-placer/src/curve_room.rs`).
    - The table is the sum of the running jobs' charges plus a residual. Each job is charged its class curve at its age plus the slot. The residual is the larger of two terms:
      - what the scheduler books beyond the jobs, for leases and VMs, applied at every slot and not faded;
      - the measured demand above the charges of the jobs the reading covers, faded to nothing by about 60 s.
    - The measured demand is busy × (1 + the share of the window in which some task waited for a CPU, from `/proc/pressure/cpu`) (`NodeLoad::demand_millicores_since`, `crates/js-types/src/sched/usage.rs`).
    - A pass logs only its latest refusal. Each node refused on 1,789–6,431 passes an hour.
  - `a job the history sized was placed`: the job, host, class and time placed.
  - `a run was checked against its class's profile`: the class's booked level `cpu_level_millicores` and the run's learned mean `cpu_mean_millicores`.
  - `node minute host=... cpu_millis=...`, logged by `js_lease_server::usage_hub` and built in `Recorder::node_minutes_due` (`crates/js-usage/src/recorder.rs`): the host's whole busy CPU from `/proc/stat`, as a mean in millicores over the minute.
  - In 01:00–11:59Z: 67,629 placements on all hosts; 250 sized from a fallback; 2,207 placements that booked their kind's curve.
- **The agents' logs on the five Linux nodes.**
  - `job: start run=...` gives each job's start.
  - `job: result run=... cpu_usage_usec=...` gives its end and the CPU time read from its own control group: 72,985 result lines.
  - 61,937 jobs join a placement whose class has a level. The totals in the answer cover these jobs' whole runs. Clipped to the window they are 3,669 against 3,246 core-hours, the same 1.13×.
- **Live reads on the nodes at about 17:06–17:08Z on 2026-12-06, read-only:**
  - `jobscheduler.slice` `cpu.stat`, `/proc/stat` and `/proc/pressure/cpu`, read over 120 s and then in 10-second steps.
  - Over the 120 s, js-server's node minutes for the same minutes matched `/proc/stat` within 2 cores on every node: node 2 23.8 against 25.9, node 3 50.1 against 49.1, node 4 67.5 against 67.7, node 5 43.8 against 42.5, node 6 74.5 against 74.4.
  - The jobs' slice ran 5.5–8.3 cores below the host.
  - In the 10-second steps:
    - node 4 read 79.9 busy at 33% pressure (106.0 cores of demand) and 83.4 at 37% (113.9);
    - node 6 read 75.7 at 28% (96.6) and 79.1 at 26% (99.9);
    - nodes 2 and 5, at 11–33 busy, read 0–4%.
- **Placement waits**, from SubmitJob to placed, by the hour the job was submitted, for jobs placed on the Linux nodes: hourly medians of 622, 693, 738, 920, 816, 934, 1,481, 1,147, 1,365 and 844 s from 01:00 to 10:59Z, and 457 s in 11:00–11:59Z.

**How "booked" is estimated (INFERRED).** A job's booking is its class's level, the age-weighted flat mean of the class's kept runs, times its run. The curve's per-slot means are taken from those same runs. The log does not print the slots, so the level stands in for them.

Two pieces of booking are left out, both MEASURED:
- the time from placement to start, charged at the job's flat booking: 158 core-hours in all, a mean of 5.1 s per job;
- the time from the result to the server's check line: 115 core-hours.

The queue's core-hours count only jobs that later ran on a Linux node and ended in the window.

## Booked against used, per node and hour

Columns:
- **Refusal passes**: passes in which the node refused any queued job.
- **Of them cpu-curve**: passes whose refusals included `cpu-curve`.
- **Counted**: the median `counted` over those passes.
- **Jobs' curves booked**: each running job's class level, over its run.
- **Jobs used, raw**: each job's CPU time spread evenly over its run.
- **Host busy**: the mean of the hour's node minutes.

All CPU figures are in cores. The limit is 96.8 cores on every node.

| Node | Hour (Z) | Refusal passes | Of them cpu-curve | Counted at cpu-curve refusal, median (cores) | Jobs' curves booked (cores) | Jobs used, raw (cores) | Host busy, node minutes (cores) | Counted / jobs used |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| node 2 | 01 | 2162 | 1699 | 106.9 | 68.8 | 60.0 | 66.4 | 1.78 |
| node 2 | 02 | 1936 | 1006 | 99.8 | 38.9 | 34.6 | 39.2 | 2.88 |
| node 2 | 03 | 2297 | 1413 | 111.0 | 52.8 | 53.5 | 59.8 | 2.07 |
| node 2 | 04 | 1927 | 1062 | 104.8 | 50.2 | 44.8 | 51.4 | 2.34 |
| node 2 | 05 | 1893 | 1593 | 105.2 | 65.8 | 59.0 | 66.2 | 1.78 |
| node 2 | 06 | 2512 | 1551 | 106.8 | 61.9 | 52.9 | 58.8 | 2.02 |
| node 2 | 07 | 1789 | 1211 | 104.5 | 62.6 | 62.4 | 65.1 | 1.67 |
| node 2 | 08 | 2191 | 864 | 101.4 | 42.1 | 45.6 | 52.7 | 2.22 |
| node 2 | 09 | 2143 | 1215 | 103.7 | 57.0 | 51.1 | 57.1 | 2.03 |
| node 2 | 10 | 3789 | 1443 | 103.1 | 51.4 | 48.3 | 54.2 | 2.13 |
| node 2 | 11 | 6431 | 1231 | 101.2 | 39.6 | 34.8 | 38.8 | 2.91 |
| node 3 | 01 | 2159 | 1549 | 105.9 | 67.6 | 54.3 | 64.1 | 1.95 |
| node 3 | 02 | 1917 | 1388 | 99.7 | 49.8 | 48.3 | 55.1 | 2.06 |
| node 3 | 03 | 2286 | 1872 | 103.8 | 63.8 | 58.5 | 65.3 | 1.78 |
| node 3 | 04 | 1927 | 1619 | 103.5 | 68.5 | 60.4 | 68.9 | 1.71 |
| node 3 | 05 | 1892 | 1782 | 104.7 | 67.6 | 61.3 | 69.4 | 1.71 |
| node 3 | 06 | 2512 | 2110 | 102.7 | 68.0 | 59.7 | 66.9 | 1.72 |
| node 3 | 07 | 1789 | 1557 | 103.7 | 67.9 | 64.5 | 69.9 | 1.61 |
| node 3 | 08 | 2191 | 1267 | 102.9 | 60.8 | 58.6 | 66.3 | 1.76 |
| node 3 | 09 | 2148 | 1756 | 104.3 | 67.5 | 61.8 | 69.0 | 1.69 |
| node 3 | 10 | 3789 | 2751 | 104.1 | 73.6 | 62.5 | 69.9 | 1.67 |
| node 3 | 11 | 6431 | 5258 | 104.0 | 73.3 | 63.9 | 71.2 | 1.63 |
| node 4 | 01 | 2163 | 1679 | 109.7 | 68.6 | 58.7 | 66.9 | 1.87 |
| node 4 | 02 | 1916 | 1623 | 98.4 | 58.7 | 46.6 | 49.3 | 2.11 |
| node 4 | 03 | 2297 | 1936 | 108.0 | 69.1 | 64.5 | 73.9 | 1.68 |
| node 4 | 04 | 1927 | 1721 | 103.6 | 69.7 | 61.7 | 70.2 | 1.68 |
| node 4 | 05 | 1893 | 1705 | 106.9 | 71.8 | 63.6 | 71.4 | 1.68 |
| node 4 | 06 | 2512 | 2055 | 105.9 | 74.7 | 64.7 | 71.5 | 1.64 |
| node 4 | 07 | 1789 | 1587 | 105.5 | 73.2 | 66.7 | 71.8 | 1.58 |
| node 4 | 08 | 2191 | 1550 | 107.0 | 69.2 | 63.7 | 71.1 | 1.68 |
| node 4 | 09 | 2144 | 1746 | 103.8 | 69.7 | 58.4 | 65.9 | 1.78 |
| node 4 | 10 | 3789 | 2882 | 108.1 | 76.3 | 66.0 | 73.2 | 1.64 |
| node 4 | 11 | 6431 | 5226 | 110.3 | 81.7 | 68.1 | 75.2 | 1.62 |
| node 5 | 01 | 2171 | 1541 | 106.7 | 66.9 | 58.4 | 68.0 | 1.83 |
| node 5 | 02 | 1933 | 1470 | 99.1 | 62.4 | 48.2 | 52.2 | 2.06 |
| node 5 | 03 | 2297 | 1697 | 106.3 | 67.0 | 59.2 | 68.1 | 1.80 |
| node 5 | 04 | 1927 | 1783 | 104.5 | 70.7 | 62.6 | 70.4 | 1.67 |
| node 5 | 05 | 1893 | 1796 | 105.5 | 73.8 | 64.5 | 72.2 | 1.64 |
| node 5 | 06 | 2512 | 2190 | 106.5 | 74.6 | 65.5 | 72.3 | 1.63 |
| node 5 | 07 | 1789 | 1341 | 105.0 | 68.7 | 62.4 | 68.7 | 1.68 |
| node 5 | 08 | 2191 | 1468 | 106.4 | 66.9 | 63.8 | 68.8 | 1.67 |
| node 5 | 09 | 2148 | 1554 | 107.9 | 72.7 | 63.6 | 70.8 | 1.70 |
| node 5 | 10 | 3789 | 2936 | 107.2 | 76.5 | 65.2 | 72.9 | 1.64 |
| node 5 | 11 | 6431 | 4560 | 107.8 | 82.0 | 68.0 | 74.7 | 1.59 |
| node 6 | 01 | 2122 | 1558 | 108.5 | 64.6 | 58.2 | 68.7 | 1.86 |
| node 6 | 02 | 1917 | 1486 | 98.4 | 52.0 | 38.9 | 41.9 | 2.53 |
| node 6 | 03 | 2297 | 1756 | 105.6 | 68.3 | 61.6 | 70.8 | 1.71 |
| node 6 | 04 | 1927 | 1608 | 103.7 | 70.2 | 62.1 | 70.2 | 1.67 |
| node 6 | 05 | 1893 | 1813 | 107.2 | 75.3 | 65.5 | 73.0 | 1.64 |
| node 6 | 06 | 2512 | 2179 | 107.3 | 78.0 | 65.7 | 72.7 | 1.63 |
| node 6 | 07 | 1789 | 1411 | 103.8 | 70.5 | 65.0 | 70.6 | 1.60 |
| node 6 | 08 | 2191 | 1666 | 107.4 | 71.8 | 65.3 | 72.8 | 1.64 |
| node 6 | 09 | 2148 | 1830 | 107.6 | 76.7 | 65.9 | 73.1 | 1.63 |
| node 6 | 10 | 3789 | 2855 | 104.8 | 76.6 | 65.6 | 72.7 | 1.60 |
| node 6 | 11 | 6431 | 4992 | 109.6 | 80.5 | 67.5 | 74.6 | 1.62 |

Per node, the mean over the hours. The count column is a mean of hourly medians.

| Node | Counted at cpu-curve refusal | Jobs' curves booked | Jobs used, raw | Host busy |
|---|---:|---:|---:|---:|
| node 2 | 104.4 | 53.7 | 49.7 | 55.4 |
| node 3 | 103.6 | 66.2 | 59.4 | 66.9 |
| node 4 | 106.1 | 71.2 | 62.1 | 69.1 |
| node 5 | 105.7 | 71.1 | 61.9 | 69.0 |
| node 6 | 105.8 | 71.3 | 61.9 | 69.2 |

Node 2 also refused on `memory-curve` in about half of its passes, so it ran fewer jobs. Its count at a `cpu-curve` refusal stayed near 104 cores while it was 39–66 cores busy.

The same picture held after the window. In the hour to 01:44Z on 2026-12-07, js-server logged `cpu-curve` refusal passes per node of 5,873 (node 6), 5,487 (node 3), 5,122 (node 5), 5,109 (node 4) and 3,779 (node 2), plus 4,508 `memory-curve` passes on node 2. It placed about 1,200 jobs per node in that hour.

## Which classes over-predict, and why

**Over-prediction by class.** The top 15 classes by booked minus used over their runs, all Mojo compiles of komira targets:

| Class | Runs | Booked (core-h) | Used, raw (core-h) | Booked / used | Placement to start, at flat (core-h) |
|---|---:|---:|---:|---:|---:|
| `//src/sdk_exec:sdk_exec` | 501 | 384.9 | 350.8 | 1.10 | 1.3 |
| `//src/sql:sql` | 1,557 | 244.9 | 213.5 | 1.15 | 4.2 |
| `//src/batch_eval:batch_eval` | 1,254 | 196.3 | 172.8 | 1.14 | 3.8 |
| `//src/so:so` | 84 | 42.7 | 24.2 | 1.77 | 0.1 |
| `//src/pipeline_exec:pipeline_exec` | 806 | 197.4 | 180.7 | 1.09 | 2.2 |
| `//src/optimizer:optimizer` | 1,196 | 116.0 | 101.7 | 1.14 | 2.9 |
| `//src/plan_wire:plan_wire` | 568 | 110.5 | 99.2 | 1.11 | 1.4 |
| `//src/tests/conformance/komira_decimal_compare_conformance:komira_decimal_compare_conformance` | 114 | 57.1 | 48.7 | 1.17 | 0.1 |
| `//src/async_rt:async_rt` | 1,736 | 99.3 | 91.4 | 1.09 | 3.6 |
| `//src/parquet:parquet` | 954 | 66.0 | 59.0 | 1.12 | 2.1 |
| `//src/eval:eval` | 912 | 61.8 | 55.4 | 1.12 | 2.5 |
| `//src/lowering:lowering` | 369 | 45.9 | 39.9 | 1.15 | 1.0 |
| `//src/http_client:http_client` | 923 | 59.2 | 53.4 | 1.11 | 1.8 |
| `//src/engine_runtime:engine_runtime` | 702 | 48.4 | 42.7 | 1.13 | 1.6 |
| `//src/op_sort:op_sort` | 573 | 41.5 | 35.9 | 1.15 | 1.6 |

By kind of job, over their runs:

| Kind | Booked (core-h) | Used (core-h) | Ratio |
|---|---:|---:|---:|
| Mojo compile | 3,469 | 3,078 | 1.13 |
| Other | 198 | 169 | 1.17 |
| Python tests | 20 | 16 | 1.29 |
| Rust | 8 | 5 | 1.55 |

**The hypotheses checked:**

- **A cold default after a restart: no.** Both starts loaded every class's sizes and profiles from the store. In the window, 250 of 67,629 placements were sized from a fallback, and 2,207 booked their kind's curve.
- **A percentile choice: no.** Each slot books the decayed mean of the class's kept runs, not a percentile (`crates/js-sizing/src/curve.rs`).
- **A curve learned from a burst: in one class.** `//src/so:so` is the case described in the answer above. The other classes are within 1.09–1.17×.
- **The demand a run is learned at: a candidate for part of the 13%, not measured.**
  - `Squeeze::demand` (`crates/js-sched-placer/src/sizes_profile_demand.rs`) reads each point of a run's series at its host's squeeze. The squeeze is the demand over the host's cores, at least 1 and at most 2, and a point is never raised above the host's cores.
  - It multiplies the point's value and divides its time by the squeeze, so the CPU time stays the run's.
  - The squeeze is above 1 only in windows where the host's demand exceeds its 88 cores, as it did on nodes 4 and 6 in the live steps (squeeze 1.10–1.29).
  - When the class books the raised level, the next run on a busy host runs its full length and is charged that level throughout.
  - The logged mean is the adjusted one, and the log does not print the recorded mean beside it. So the squeeze's share of the 1.12× cannot be told apart from the second cause: the charge's span (start reading to free) is longer than the series. The ratio is lowest in the quietest hours (1.03 at 12:00, 1.08–1.09 at 00:00 and 02:00) and 1.10–1.14 in the busy ones. That fits a part of each, but it is not a measurement.
- **The table's residual and flat charges: the largest part, not split by the log.** See the answer, item 3. On nodes 4 and 6, the measured-demand term alone passed the limit at 76–83 busy cores. A node over the limit refuses even a job that books nothing: the test is `load + new > limit`, in `HostTable::first_slot_over`. So the 1.1× slack is never reached on these nodes.

**How exact these figures are.** The exact per-placement comparison is the prediction each placement records (`AllocationRecord.prediction`), served by `GetUsage` and read by `js-cpu-replay predicted`. It needs a job-service client token, which this read-only investigation did not use. The follow-up runs it.

## Follow-up: two pull requests, tests first

Constraints: book from curves; never cap Mojo compile cores; no cordons; no pool minimums; the 1.1× CPU slack stays the setting that nothing deliberately exceeds.

### 1. The log says what fills the CPU table (measurement only, additive log text)

**Why:** on 2026-12-06 the nodes' CPU table read full at 66 of 88 busy threads. The jobs' curves explain about 67 cores of it, and the log cannot say what holds the remaining ~30, nor how much of the curves' 13% is the squeeze.

Do, with each test written first and failing on main before its change:

1. **Test** in `crates/js-sched-placer/src/curve_room_tests.rs`, `cpu_curve_refusal_names_its_slot_and_terms`. Set up a host table with one running job's charges, a lease booking beyond the jobs, and a reading above the charges. Assert that the `cpu-curve` refusal carries the first over slot and the three terms (the jobs' charges, the scheduler's bookings beyond them, and what the reading added at that slot), and that they sum to `counted`.
2. **Change:**
   - add the fields to `Refusal` (`crates/js-sched/src/refusal.rs`), set them in `HostTable::first_over`;
   - print them in the `cpu-curve` figures in `crates/js-sched-placer/src/refusals.rs` as `slot=`, `charges=`, `booked=` and `reading=`, after the existing text. The change is additive: the existing text is unchanged.
3. **Test** next to the tests of `crates/js-sched-placer/src/sizes_profile_demand.rs`, `check_line_logs_recorded_mean_beside_learned`. A run of 600 s at 8 cores on a host whose windows read a squeeze of 1.25 is learned. Assert that the check line carries `cpu_recorded_mean_millicores=8000` and `cpu_squeeze_permille=1250` beside the adjusted `cpu_mean_millicores`. A run on an unsqueezed host carries 1000.
4. **Change:** log those two fields in the check line (`crates/js-sched-placer/src/sizes_profile.rs`, `feed`). The change is additive.
5. **After it is deployed,** for one busy hour, read:
   - the refusal terms per node;
   - the recorded/learned means per class;
   - `js usage --json` → `js-cpu-replay predicted`, per class and per host.

   Record the result on this page.

### 2. Book what the measurement names (after pull request 1's hour)

- **If the squeeze is most of the curves' excess:**
  - **Test**, `squeezed_run_books_its_recorded_cpu`. One 600 s run at 8 cores, learned at a squeeze of 1.25. Assert that `Curve::charge`, summed over ages 0 to 600 s in 2-second steps with the class's `flat_millis`, books 4,800 core-seconds to rounding. Today it books about 6,000: the run is learned as 480 s at 10 cores, and the tail charges 10 cores for its whole life.
  - **Change:** learn the recorded series in `Squeeze::demand`. Update the module header and `docs/design/placement-profiles-live.md` section 2, "What a run demanded", in the same pull request.
- **If the measured-demand term is most of the remainder:** this is a design question. Should the reading of busy × (1 + pressure share) be judged against the 1.1× limit, when on these nodes it passes the limit at about 80 of 88 busy threads? Write it up on the placement design page with that hour's terms, before any change.
- **If flat charges or the leases' bookings are most of the remainder:** take the largest of them by class or lease, test that it books its recorded use, and fix it at its source.

**Expected effect (INFERRED):** the curves' share alone is about 8 cores per node, about 40 across the farm: 13% more jobs placed at the same booked limit. The share outside the curves, ~30 cores per node, is the larger lever. Pull request 1 measures it.
