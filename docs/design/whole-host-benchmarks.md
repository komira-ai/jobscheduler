# Benchmarks through the job service: a whole host, its inputs, and a record of how quiet it was

Status: section 2 (a whole-host job that carries its layers and mounts) and the job-service tests of section 6 are
built. Sections 3 to 5 are Designed: section 3 needs no code beyond those tests; sections 4 and 5 are each a pull
request of another repository (section 7). No benchmark runs from any of this until the owner says so.

Companion to [whole-node.md](whole-node.md), which stays the authority for the whole-host class (exclusive, quiet,
reserved, capped) and its job path (section 5, item 7). This page adds what a benchmark needs on top of it and
restates nothing it already says. Labels: **READ**, read in the code on main; **INFERRED**, reasoned from the code,
not run; **ASSUMED**, a choice not yet tested.

## 1. What is asked, and what was missing

The owner's direction: build a way to run benchmarks through the job scheduler, which means reserving the whole
node. What is run there is komira's existing competitive benchmark runner, which will gain Python (pandas, polars)
and TypeScript (nodejs-polars) lanes. The Buck2 target that runs it reserves a whole host, so that no other job runs
beside it and the host's other activity is recorded, and the numbers carry no noise. Running benchmarks is not part
of it.

What existed (READ):

- **The whole-host job.** A job whose needs are `whole_host` books every dimension of one host
  (`Booked::WholeHost`). From its commit until the host is cleared nothing else is placed there, and its start is
  sent only after the agent reports the host quiet (`exclusive_ready`). See whole-node.md sections 1, 4 and 5.
- **The reservation.** A queued whole-host job marks the host with the least tail in the first pass that sees it.
  A marked host takes only backfill: a job whose wall limit ends, with the margin to spare, by the start the mark
  expects. The mark is a row of the job store (`mark/<job id>`) and survives a restart. See whole-node.md sections 3
  and 4, `crates/js-sched-placer/src/whole_jobs.rs` and `crates/js-sched/src/scheduler/whole.rs`.
- **kbf's side.** kbf maps an action whose platform asks `kbf-lease=whole_machine` to a job with
  `needs.whole_host` (`Booking::WholeHost` in kbf's `crates/kbf-server/src/executor/submit.rs`).

What was missing: a whole-host job could carry no input and no output. The job service refused a whole-host job with
any layer, mount or host port at submit (`field: spec.needs`). Independently, the whole-host pass left such a job
queued (the filter on `uses_layered_rootfs` in `crates/js-sched-placer/src/jobs.rs`), because it was not known to
hold the job to the hosts that report `layered-rootfs`. kbf therefore refuses a `whole_machine` action as the
caller's on Linux and on Mac, "the job service gives a whole-host job no layer and no mount". No Buck2 target could
run on a reserved host.

## 2. A whole-host job that carries its inputs (built)

**The change.** A whole-host job may now carry layers and mounts exactly as a share job does. At submit it records
the same capabilities as a share job: `layered-rootfs=true` for any layer or mount, `mount-provider.<name>=true` for
each provider, and `exec=container` for a layer: the capabilities admission (`can_ever_serve`) asks a host for, and
by which the whole-host pass marks and commits it only on a host that reports every one of them.

The pass needed no new matching code. Its request is built by `map::needs_of` over the job's capabilities
(`whole_jobs.rs`, `queue_jobs`), and the scheduler marks and grants only a worker whose capabilities match
(`Servable::reserve` and `capable`). The two gates are removed:

- the refusal in `crates/js-lease-server/src/job_api/validate.rs`;
- the filter in `crates/js-sched-placer/src/jobs.rs`.

The start was already generic. `start_of` (`crates/js-lease-server/src/job_start.rs`) copies the layers, mounts and
host ports for either booking, and refuses a host without `layered-rootfs` or a named provider as a backstop.

**What stays refused.**

- **Host ports, at submit (`field: spec.needs`), and in the pass.** The whole-host pass does not weigh a host's port
  ceiling or network ceiling, and a benchmark needs no port.
- **Host isolation.** A whole-host job with host isolation is left queued by the pass, as before. It has no inputs to
  carry in any case: host isolation with a layer or mount is refused at submit.

**Linux: the job shape.** The job is a container job under crun, as every Linux job is. Its root is the action's tree:

- either kbf's put-directory form, with the tree as the job's one layer and the put directory mounted read-write at
  `/out`;
- or a provider layer from tierstore.

It runs with no network, as a dedicated non-root user, in a cgroup of its own. Its booking is the whole host's CPU,
memory and disk (`whole_host` in `job_start.rs`). The cgroup has a `cpu.weight` and no `memory.max` and no `cpu.max`
(B14), so the run may use every core and all the memory. The isolation kept is the container's. The fairness of the
measurement comes from exclusivity (W1 of whole-node.md section 11): from the commit until the host is cleared, no
other job, allocation or start lands on the host.

**Mac: the job shape.** A Mac has no root to replace, so a layer is refused (`rootfs-unsupported-here`), and a layer
would make the job a container job that no Mac runs. A Mac benchmark is a native job of mounts only, the shape kbf's
`mac_spec` already builds:

- the action's tree as a read-only tierstore provider mount below `/work`;
- the results as a read-write host-path mount below `/work` (the put target, which the agent commits after the run).

Mounts alone leave `exec` unspecified, so the job runs natively. It runs as a slot account made for the run and
deleted after it, under a Seatbelt profile of its own, and with no memory or CPU limit (mac-runtime.md, section 3).
Exclusivity is the same as on Linux. The Mac agent always reports `layered-rootfs` (meaning mounts below `/work`,
`contract::report_native_jobs`) and `mount-provider.tierstore` where tierstore is configured (READ).

**What happens before the run.** The order on the host is fixed, and none of it is new:

1. The lease is prepared: the host is confirmed empty, the post-job checks run, and any readiness hook runs.
2. The agent reports `exclusive_ready`.
3. The start arrives.
4. The agent assembles the run's inputs. On Linux that is the overlay, the clones and any provider's `Prepare` and
   `Mount`. On a Mac it is the provider's mount and the links.
5. The run starts.

Step 4 is work on the reserved host, and so is a provider that serves reads lazily during the run (tierstore's
mount). The record of section 4 starts after step 4, and it counts what other processes used while the run ran,
so that work is visible and not hidden.

**Compatibility.** The change only accepts more at submit (B8: additive), and the record's format does not change.
Two cases can meet:

- An older job service with a newer kbf refuses the job with `spec.needs`, which kbf already shows its caller as
  INVALID_ARGUMENT.
- A store rolled back to a server older than this change, while such a job is queued: the job stays queued and holds
  nothing, and it ends `no-capacity` at the pool's `max_queue_wait`.

The kbf pull request that drops its two refusals lands after this one (section 7).

## 3. Placement: the reservation a benchmark gets (no new code)

**The reservation is the existing mark.** A whole-host benchmark gets the Slurm-style reservation already built for
whole-host jobs:

- The mark is made in the first pass, on the capable host with the least tail. The tail is the latest end of the work
  on the host, each job's estimate cut to its wall limit, else its wall limit.
- A marked host takes new work only when that work's wall limit ends, with the backfill margin (a minute unless set),
  by the start the mark expects. Short jobs backfill the drain and nothing outlives it.
- Nothing is stopped for the mark (W7).

This is EASY backfill with a reservation, for whole-host jobs only. The backfill planned for share-job heads, after
komira-ai/jobscheduler#1333, is a separate change that this design does not wait for. Section 2 adds one property:
the mark is now held to the capable hosts. A busy host with a shorter tail that cannot serve the tree is not
marked (tested, section 6).

**How long a reservation may wait, and how it is reported.**

- **Reported from the first pass.** The job's queue status is `WAITING_FOR_WHOLE_HOST`. Its detail names the host
  being emptied and its time is when the wait began (queue-status.md). The host listing carries `reserved_for` and
  `drain_deadline_ms`, and the gauge `js_host_whole_mark{host,state}` counts the marks.
- **Bounded by the drain.** A mark is kept until its host empties: within the longest remaining wall limit of the
  work on that host, which is at most `server.max_job_wall`. Then come at most `max_replace` prepares of
  `prepare_timeout` each (whole-node.md section 6, "Starvation bounds").
- **Ended at the pool's `max_queue_wait`**, counted from submit (one hour unless set). A whole-host job still queued
  then ends `no-capacity`, and its mark is deleted in the same commit (READ, `crates/js-lease-server/src/job_expiry.rs`).
  This is the one report that asks the caller to act.

A pool that serves benchmarks sets `max_queue_wait` to at least the longest wall limit its ordinary jobs are given,
plus `max_replace` times `prepare_timeout`, so that a drain is not cut short. A dedicated pool (`class = "whole-node"`)
has no ordinary work to drain, and waits only for the benchmarks ahead of it. No alert or new counter is added: a
wait that is too short is fixed in the pool's file (B20).

## 4. Quiet host: what else runs, and the record the run writes (Designed)

**What else runs on a reserved host.** Nothing in this design stops or pauses any of these. The record counts them.

| Process | Where | What it does while a benchmark runs |
|---|---|---|
| `js-agent` | every host | heartbeats, the usage sampler, the post-job checks, the run's supervision |
| hostkeeper | every host | its update runs. A `js-agent` update during the run hands the run over on a crun host and restarts the agent beside it (jobscheduler-design.md, "Host-driven agent update"). |
| tierstore | the storage nodes, and on a Mac its node and its one NFS mount | serves the run's tree on reads, and on a Mac commits the put target after the run |
| a kbf frontend | some nodes | serves other builds' requests |
| the kernel | every host | page cache, writeback, interrupts |

**The record.** The run itself writes `quiet.json` beside its results. The scheduler reads, stores and judges none of
it (whole-node.md section 5, item 5, and section 9: measurement is the consumer's). A recorder program runs the
benchmark's runs as its children, one after another (section 5), and samples the host in three windows:

- **before**: the ten seconds before the first run starts, one sample a second;
- **during**: one sample a second while the runs run, each sample naming the run it fell in;
- **after**: the ten seconds after the last run ends, one sample a second.

Each sample holds the following:

| Field | Linux source | Mac source |
|---|---|---|
| host CPU busy, in thousandths of a core | `/proc/stat` | `host_statistics(HOST_CPU_LOAD_INFO)` |
| CPU of everything else: host busy less the run's own | the run's own from its cgroup's `cpu.stat` (cgroup namespace) | the run's own from its process tree (`proc_pid_rusage`) |
| host memory in use (non-file) and swap in use | `/proc/meminfo` | `host_statistics64(HOST_VM_INFO64)` and `vm.swapusage` |
| load average over 1, 5 and 15 minutes | `/proc/loadavg` | `vm.loadavg` |
| CPU pressure (`some`) | `/proc/pressure/cpu` | none (absent) |

The file is one JSON object of the form `bench-quiet/1`. It holds the platform, the host's core count and memory, the
three windows' samples, a summary per window (mean and maximum of each field), and a verdict. There is one verdict for the
whole action and one for each run. A verdict is quiet when each of these is within the bounds the target gives:

- the mean and maximum of other CPU during the run;
- the 1-minute load average before the run less the run's own cores;
- the change of swap in use over the run.

When it is not quiet, the verdict names each bound broken. The harness refuses a result whose verdict is not quiet.
It never averages that result in, and it reports the run as not measured.

**Why in the run, and why these sources.**

- One program serves Linux and Mac.
- It needs no wire field, store row or server code, which a benchmark-only number would be (B20, and whole-node.md's
  rule that the scheduler judges no measured value).
- It measures the same window as the benchmark, not the job's allocation, which also holds the input assembly.

Inside the crun container, `/proc/stat`, `/proc/meminfo`, `/proc/loadavg` and `/proc/pressure/cpu` show the whole
host: the job sees the host's procfs, with only `/proc/acpi`, `/proc/kcore` and the like masked, and no lxcfs
(INFERRED from `crates/js-contain/src/oci/hardening.rs`). The section 5 pull request checks this on a farm host before
it relies on it. On a Mac, the Mach host statistics and `sysctl` are readable by any user, and the Seatbelt profile
allows the host statistics call (ASSUMED, checked the same way). The bounds' defaults are ASSUMED: other CPU at most
0.25 of a core on average and one core at peak, load before the run at most 0.5 above the run's own, and no swap
growth. A target sets its own.

## 5. The Buck2 side, around komira's benchmark runner (Designed)

**What it runs.** The target reserves a whole host for komira's competitive benchmark runner,
`komira_bench_runner_main` (komira `src/bench_runner`, with `src/bench_duckdb`, `src/bench_data` and
`src/bench_corpus`). Its Python lanes (pandas, polars) and its TypeScript lane (nodejs-polars) are arms of that
runner. These facts about the runner shape the rule (READ, komira `src/bench_runner/README.md`):

- **One query per process.** Each process checks the query's answer against the pinned DuckDB before it times
  anything, and exits 0 only when the values match. A suite is many processes. One reservation serves them all: the
  action runs every query of the target, in order, on the one reserved host. It never drains a host per query.
- **Every value is a flag; nothing is read from the environment.**
  - The runner does not detect `--cores`, `--mem-bytes`, `--cpu-model` and `--os`; the caller asserts them. On a
    whole host the recorder (section 4) reads them from the host it is on and passes them, so they describe the
    host that ran the query. `--hostclass` is the target's attribute, a label and never a host name.
  - `--threads` defaults to the core count, which on a whole host is all of them.
- **Its inputs are files.**
  - The pinned DuckDB binary, which the runner checks against its pin before it starts it.
  - The query texts, the corpus's files.
  - The dataset directory, which the runner verifies against its manifest. If the directory holds no lock, the
    runner writes one into `<cache-dir>/locks/`.
  - Each lane's runtime: the Python environment with pandas and polars, Node with nodejs-polars. Each is a pinned
    build output.

  All of them are inputs of the action, so they become the job's tree: a provider layer from tierstore on Linux, a
  read-only provider mount on a Mac.
- **The dataset is staged in an action of its own.** `komira-bench-stage` generates TPC-H, and ClickBench's file is
  fetched at build time pinned by URL and sha256 (B23: never shipped). Both run in an ordinary, cacheable action on
  an ordinary host. Staging is not the measurement, and its output is checked against the manifest. The staging
  action also writes the dataset's lock, so the reserved run only reads the tree, which is read-only there.
- **Its outputs.** `warm/result.json` (`komira-bench-result/2`, every run with its page faults), `cold/result.json`
  when cold was measured, `comparison.txt`, `queries.sha256`, and the `js-measure-result` line on standard output.
  The action keeps them under `out/<suite>/<query>/`, beside one `quiet.json` for the whole run (section 4).
- **Cold runs need a cache drop the job cannot make.** The runner drops the file cache by writing to
  `--drop-caches-file`, which needs root. A whole-host job runs as an unprivileged user in its container (Linux) or
  slot account (Mac). The runner then measures no cold result and says why. Warm is unaffected and is what this
  design delivers. A sanctioned drop (an operator-allowed command the agent runs for the exclusive allocation) is
  left to its own design. Running the job with host isolation is not that drop: it taints a registered host
  (whole-node.md section 8).

`js-measure`'s plan `plans/whole-host-noise` (this repository) runs the same runner cell on a shared node and on a
whole host, to measure the noise the reservation removes. It is the paper's experiment, submitted straight to the job
service. This target is the way the benchmark itself is run.

**The rule.** `whole_host_benchmark`, in buildrules (`rules/bench/`). buildrules is generic and names no product
(B19), so it knows nothing of the runner; komira wraps it in a macro of its own. The rule's attributes:

- `platform`: `linux-x86_64` or `darwin-arm64`; any other value fails at load.
- `runs`: the list of runs, each an executable with its arguments and a directory name for its outputs. The runs
  happen one after another in one action.
- `facts`: the flags through which the recorder passes the host's core count, memory, CPU model and operating
  system. For the runner these are `--cores`, `--mem-bytes`, `--cpu-model` and `--os`.
- `srcs` and `data`: the inputs, which become the action's tree.
- `quiet`: the bounds of section 4.
- `timeout`: the wall limit of the whole action, every run included.

The action runs the recorder, and the recorder runs each run in turn. Its outputs are the runs' output directories
and `quiet.json`.

**komira's macro.** `bench_runner_benchmark` (komira `src/bench_runner/defs.bzl`) builds the `runs` from a suite of
`bench_corpus` (one run of `komira_bench_runner_main` per query, with `--sql-file`, `--order-key`, `--suite` and
`--query` from the corpus), the dataset from a staging target, `--duckdb` from the pin, the lanes' runtimes, and
`--hostclass`. It passes `--js-measure-result` so each run's summary line lands in the recorder's log, and it gives no
`--drop-caches-file`. A run that exits 1 (a refused or wrong answer) is recorded and the next run goes on. Exit 2 (a
fault) ends the action, keeping what was written.

**The whole host.** Each named platform gets a second execution platform: its worker properties plus
`kbf-lease=whole_machine`. On Linux the properties are `[buildrules_re] linux_x86_64_properties`; on a Mac they are
the darwin property set. The second platform is selected by a constraint of the rule's own
(`buildrules//rules/bench:whole_host`) through the action's `exec_compatible_with`. Only the benchmark's action asks
for that constraint, so no compile, staging or test action is ever sent to a whole host. kbf already parses the
property and sends `needs.whole_host`.

**Never cached as a pass.** A benchmark result is data, not a cache hit:

- The whole-host platform's executor has `remote_cache_enabled = False` and `allow_cache_uploads = False`, so no
  lookup is made and nothing is uploaded.
- The action takes the run id (below) as an input, so its key differs on every run even if a cache were consulted.
- The target returns the results as its default outputs. It returns no `ExternalRunnerTestInfo`, so `buck2 test`
  never runs it and it never shows as a test that passed.

**Started on purpose, never by a check.**

- A run is `buck2 build <the named target> -c bench.run_id=<id>`, with an id of letters, digits, `.`, `_` and `-`.
- Without `bench.run_id` the target is incompatible (`target_compatible_with` an unsatisfiable constraint). Buck2
  skips it in every pattern, and refuses it by name when it is named.
- The pull request check builds `//:ci` and named targets only. It sets no run id, and so it never builds a
  benchmark.
- The id goes into `quiet.json` and beside every run's results, so a result names its run.

**What reads the results** (komira, not designed here). The board reads each `warm/result.json`, and keeps a run's
numbers only when the run's `quiet.json` verdict is quiet.

## 6. Tests

Built with section 2.

| Test | What it asserts |
|---|---|
| `a_whole_host_job_takes_layers_and_mounts_and_no_host_port` (`js-lease-server`, `job_api/validate_whole_tests.rs`) | a whole-host job with a layer is taken, recording `layered-rootfs` and `exec=container`; with a mount it is taken with no `exec` forced; with a host port it is refused `spec.needs`; with none it records no capability |
| `a_mac_whole_host_job_with_a_provider_tree_and_a_results_mount_stays_native` (same file) | a Mac whole-host job shaped as kbf's Mac run is taken with no `exec`, so it runs natively, and records `layered-rootfs` and `mount-provider.tierstore` |
| `a_provider_source_is_held_to_the_rules_of_any_rootfs_field` (`job_api/validate_tests.rs`, changed) | a provider layer or mount with a whole-host need is taken and records the provider; host isolation is still refused |
| `a_whole_host_job_with_inputs_is_committed_only_on_a_host_that_reports_them` (`js-sched-placer`, `jobs_whole_inputs_tests.rs`) | for a layer, a host mount and a provider mount: committed with the whole host booked on the one host that reports what it needs; left queued with no mark and nothing started when no host does, including a host with `layered-rootfs` but not the provider |
| `a_whole_host_job_with_a_host_port_stays_queued` (same file) | the pass leaves a whole-host job with a host port queued, with no mark, while one without it is committed |
| `a_whole_host_job_with_its_tree_is_marked_and_started_through_a_stream_of_small_jobs` (same file) | the mark goes to the busy host that serves the tree, not to the one that would drain sooner; through a stream of hour-long and one-minute jobs every hour-long job is placed on the other host and the whole-host job stays queued; a one-minute job is backfilled there and an hour-long one waits; when the host empties the whole-host job is committed on it whole and the queued hour-long jobs go to the other host |

The section 5 pull request brings the rule's own tests: an incompatible target without a run id, the whole-host
property on the action's platform, no cache lookup or upload, and the verdict of the recorder over recorded samples
(quiet, each bound broken, a Mac sample with no pressure).

## 7. Slices, in order

1. **This repository (built here).** Section 2, the tests of section 6, and this page.
2. **kbf.** Drop the two refusals of a `whole_machine` action in `submit.rs` (`prepare` and `prepare_mac`), which
   lets a whole-host job carry the put-directory job's layer and mount on Linux, and `mac_spec`'s two mounts on a
   Mac. Change the integration test `a_whole_machine_action_is_refused_and_no_job_is_made` to submit the job, and the
   docs that state the refusal (`docs/platform-properties.md`, `docs/deploy/kbf-modes.md`,
   `docs/design/actions-as-jobs.md`). It lands after slice 1 is released.
3. **buildrules.** The rule, the whole-host execution platforms and the recorder (sections 4 and 5), with their tests.
4. **komira.** `bench_runner_benchmark` over `komira_bench_runner_main`: the staging target, the runs of a suite, the
   lanes' runtimes as inputs (section 5). The pandas, polars and nodejs-polars lanes are the runner's own work. None
   of it runs until the owner says so.

## 8. Decisions

- **The reservation is the existing mark, not new code.** The mark with backfill by wall limit already is the
  reservation the brief asks for, for whole-host jobs. The backfill planned for share-job heads is a separate
  change, and a benchmark does not need it.
- **Host ports stay refused.** The whole-host pass does not weigh a host's port ceiling. A benchmark needs no port,
  and allowing one would let a job drain a host it could not start on.
- **The quiet record is the run's.** whole-node.md already rules that the scheduler judges no measured value. A
  record in the run costs no wire field and covers Linux and Mac with one program.
- **No new alert for a long wait.** The queue status reports the wait from the first pass, and `max_queue_wait` ends
  it with a refusal. Too short a wait is a pool's configuration (B20).
- **One rule in buildrules, two platforms.** buildrules already owns execution platforms and their properties.
  Putting the rule there keeps komira's harness a user of it.
- **One reservation per target run, not per query.** The runner is one query per process. Draining a host for each
  query would cost a drain each time and let other work in between, so the action runs the whole suite on the one
  host.
- **The dataset is staged outside the reservation.** Generating or fetching data is not the measurement and is
  deterministic, so it is a cacheable action on an ordinary host. The reserved run only reads and verifies it.
- **Warm only.** The runner's cold result needs a cache drop that only root can make, and the job is unprivileged.
  Cold waits for a design of a sanctioned drop, and host isolation is not used to get one.
