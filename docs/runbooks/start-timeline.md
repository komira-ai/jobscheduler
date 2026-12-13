# Reading a job's start timeline

Every container the agent starts is logged with the steps of its start: where the time from the
start's arrival to its container went. The line is the `Started` line the agent already printed,
with the timeline added:

```text
js-agent: job: Started { run_id: "<run>", timeline: StartTimeline { received_ms: R,
  placed_at_ms: Some(P), received_at_ms: Some(A),
  steps: [("taken", a), ("admitted", b), ("ready", c), ("dirs", d), ("created", e)],
  runtime: [("begin", W1), ("recorded", W2), ("image", W3), ("dirs", W4), ("cgroup", W5),
  ("bundle", W6), ("supervised", W7), ("running", W8)],
  lookup: Some(LookupStamps { queued_at_ms: Q, started_at_ms: S, ended_at_ms: E,
  queue_ms: S-Q, open_ms: E-S }) }, booked: JobBooking { .. } }
```

`R` and the lowercase letters are milliseconds on the agent's clock, `P`, `A`, the `W`s, `Q`, `S` and
`E` wall clock times (below). On a node the line is in the agent's
journal: `journalctl -u <the agent's unit> | grep 'job: Started'`.

## Placement and arrival (`placed_at_ms`, `received_at_ms`)

Both are milliseconds since the Unix epoch.

- `placed_at_ms` (`P`) is the server's time at which it placed the job, as its start carried it
  (`placed_at_ms` of the start). It is `None` for a run start and when the server sent none.
- `received_at_ms` (`A`) is when the heartbeat reply that carried the start arrived, on the node's
  wall clock: the wall clock at the start's admission less the time since `received_ms`. It is
  `None` when the agent's clock has no wall clock time.

`A - P` is the time from placement to arrival. It spans the server's clock and the node's, so the
skew between the two hosts is in it, and it can come out negative. `W8 - A` (the runtime's `running`
step minus `received_at_ms`) is the time from arrival to running, on the node's wall clock alone.

## The lifecycle's steps (`steps`)

Each is the milliseconds after `received_ms`, the moment the heartbeat reply that carried the start
arrived, on the agent's own monotonic clock (milliseconds since the agent started). A start with
neither layers nor mounts logs `taken`, `admitted`, `ready`, `dirs`, `created`. A start with layers
or mounts runs its waits side by side: at its admission its providers are asked, the runtime
begins the lookups of the host paths that wait for no provider, and its directories are made. It
logs `taken`, `admitted`, `dirs`, `provided` (only when it has providers), `resolved`, `ready`,
`created`.

| Step | Done when |
|---|---|
| `taken` | the worker began on the start (the time before it is the reply waiting in the worker's queue) |
| `admitted` | its admission passed (its body, network ceiling, host ports and mounts, and the firewall for a wired job) and its slot is booked |
| `dirs` | its scratch directory, and the runtime's directory of the lease beside it, are made and under the run's quota (a start with layers or mounts: at its admission) |
| `provided` | a start with providers only: the last directory a provider answered for its sources is in (its time after `admitted` is the providers' wait; on the tier store that is the tree attach, `Mount`) |
| `resolved` | a start with layers or mounts only: its providers have answered, its images are on the node and its host paths, the providers' directories among them, were found |
| `ready` | everything it waited for is here (its images, its providers' answers, its assembled file system), and the agent goes on to make what is left and create the container |
| `created` | the runtime's create returned; for `crun`, which creates off the worker, the step at which the worker took its answer (the time between `ready` or `dirs` and `created` is the create pool's: the runtime's steps below say where it went) |

A start whose image is still being pulled, or whose providers or file system are being prepared,
waits between `admitted` and `ready` (`provided` and `resolved` fall in between). The work it waits on wakes the agent's worker
when it is done, so the wait is the work's own time, not the worker's step interval. An assembly
the runtime answers at once is taken in the step that asked for it: on a Mac, whose native runtime
assembles nothing, `resolved`, `ready` and `created` fall in the same step, and `resolved` to
`ready` is the time it took to ask.

## The runtime's steps (`runtime`)

The `crun` runtime gives the steps of its create, each the wall clock time (milliseconds since the
Unix epoch) it was done at; another runtime gives none. In order: `begin` (the lease is named and
labelled), `recorded` (its sidecar is written, with no sync: see the module `crun::ledger`),
`image` (its image is pinned, made sure of, and its config read), `dirs` (its directories made and
given to the job's users), `cgroup` (its cgroup made, limited and given to the job user), `bundle`
(its bundle written), `supervised` (the supervisor made its files and said it is ready) and
`running` (its sidecar says it runs and its network is wired).

## The lookup it waited on (`lookup`)

A start with layers or mounts opens each of its host paths beneath its root on the `crun` runtime's
pool of lookups (`js-lookups`, 80 threads: one for each host path a start may name, 16 layers and
64 mounts). On a FUSE file system, such as a tier store's tree, the
open is the file system's own lookup of the tree. Each lookup is stamped with the runtime's wall
clock (milliseconds since the Unix epoch) three times: `queued_at_ms` when the worker asked the pool
for it, `started_at_ms` when a thread of the pool began it and `ended_at_ms` when the open returned.
The line gives the stamps of the lookup that ended last (the one the start waited on; of two that
ended at once, the one listed first), with the two spans they give:

- `queue_ms`: `started_at_ms - queued_at_ms`, the time it waited for a thread of the pool;
- `open_ms`: `ended_at_ms - started_at_ms`, the time the open took.

A span is 0, not negative, when the wall clock stepped back between its stamps. `lookup` is `None`
for a start with no host path and on a runtime other than `crun`. A lookup that failed or did not
answer in time refuses the start, which then has no `Started` line.

For a job start the line's `run_id` is the job's id, so the line joins by that id with the server's
line of the same job. The stamps are on the node's wall clock: a difference with a time the server
logged spans two hosts' clocks.

## The line of step durations (`job: start`)

Right after each `Started` line the agent logs one more line for the same start, of `key=value`
words, with `-` for a figure it does not have:

```text
js-agent: job: start run=<run> placed_to_received_ms=A-P taken_ms=a admitted_ms=b-a ... created_ms=e-d start_ms=e
```

- `placed_to_received_ms` is `A - P` (above): two hosts' clocks, so it holds their skew, and it is
  negative when the node's clock is that far behind the server's.
- Each `<step>_ms` is how long the step took: from the step before it (from the arrival, for
  `taken`) to the step, on the agent's clock alone, in the order the steps were done; a step marked
  before the one before it gives 0.
- `start_ms` is from the arrival to the last step (`created`).

`grep 'job: start run='` picks these lines out of the journal.

## The server's series (`js_job_start_seconds`)

The server keeps a histogram of each job's start, `js_job_start_seconds{os}`, on its metrics port
([configuration.md](../design/configuration.md)): from the commit of the job's placement to the
commit of the heartbeat that first listed it running. Both are stamps of the server's store, so no
skew between the server and a node is in it; it also holds the time the start took to reach the
node and the time the running listing took to come back, which no node's line has. A job that ran
and ended between two heartbeats is never listed running, and is not in it. Its quantiles over a
window come from the difference of two scrapes, for example
`histogram_quantile(0.5, sum by (le, os) (increase(js_job_start_seconds_bucket[5m])))`.

## The cleanup's line (`Cleaned`)

When a run's cleanup has passed (its container and directories are gone, its post-job checks
passed and its slot is free), the agent logs one more line for it:

```text
js-agent: job: Cleaned { run_id: "<run>", timeline: CleanupTimeline { steps: [("removed", <ms>), ("scratch", <ms>), ("checks", <ms>)], worker_ms: <ms> } }
```

`steps` are the milliseconds, on the agent's monotonic clock, after the step that took the run into
its cleanup (the step after its container ended) at which the step that did each was done:
`removed` (the container and its lease are gone), `scratch` (the run's scratch directory and the
directories beside it are gone) and `checks` (the post-job checks passed and the slot is free).
`worker_ms` is the time the job worker itself spent on the run's cleanup, summed over the steps.
`crun` removes the container off the worker and the agent removes the directories off it, so their
time is in `steps` and not in `worker_ms`, and so are the checks' settle wait (the job waits it out
in its cleanup while the worker goes on) and the checks' reads of the host (the process table, the
mounts, the users, the groups, the modules and the watched directories, read on the checks' own
thread, `js-checks`); what is left in `worker_ms` (the record of the owed checks, the quota and the
comparison of each reading with the baseline) is time every reply waiting in the worker's queue
waited too.

## What the line does not hold

`crun run` starts after `supervised`: it makes the container's namespaces and mounts (the overlay
over the image's tree among them), loads the seccomp filter, joins the lease's cgroup and starts the
container's init, which starts the job's command. None of that reports back to the agent, so the
command's exec is not on the line. To measure it on a node, run a job whose command prints the wall
clock as its first act (for example `date +%s%3N` in an image that has `date`) and compare:

- `crun run` and the init: the printed time minus the `supervised` time of the same run;
- arrival to exec: `created` plus the printed time minus the `running` time (the two clocks differ
  in origin, and `running` is the moment the create returned, give or take the clock's millisecond).

## The percentiles of many starts (`js-start-timeline`)

`js-start-timeline` reads the `Started` lines of the agent's journal and prints, for every segment
of a start, how many starts had it and its p50, p90, p99 and maximum in milliseconds. It reads the
files named on its command line, or standard input when it is given none. A line that is not a
`Started` line is skipped, whatever prefix the journal put before it. A `Started` line that does
not parse is counted in the header as malformed and left out of the table.

To collect, run it on each node over the window of the measurement, or on the concatenation of the
nodes' lines:

```text
journalctl -u js-agent-crun --since '2026-11-18 14:00' --until '2026-11-18 14:30' -o short-iso \
  | js-start-timeline
```

Each row is one segment, in the order the segments first appear in the input:

| Row | Value |
|---|---|
| `placed->received` | the agent's `received_at_ms` minus the server's `placed_at_ms`; the two are on two hosts' clocks, so a skew between the hosts is in it |
| `received->X` | the lifecycle step `X`, the time after the reply arrived (the cumulative time) |
| `A->B` (lifecycle) | the time between two consecutive lifecycle steps of the line |
| `A->B` (runtime) | the time between two consecutive runtime steps of the line, one agent's clock |
| `received->running` | the runtime's `running` step minus `received_at_ms`, one agent's clock |
| `placed->running` | the runtime's `running` step minus `placed_at_ms`, two hosts' clocks |

The percentile is the nearest-rank one: the p-th percentile of `n` samples is the sample at rank
`ceil(p / 100 * n)` of the sorted samples, counting from 1; so the p99 of fewer than 100 starts is
the largest. A difference keeps its sign, so a negative value in a row that spans two hosts shows
the clocks disagree by at least that much. The lines of an older server have no `placed_at_ms`, and
those of an older agent have neither it nor `received_at_ms`; they give the rows that do not need the
missing field, and the count column says how many starts each row has. A row's count is lower than
the number of starts when some starts do not have the step (`provided` and `resolved` only appear in
starts with layers or mounts).
