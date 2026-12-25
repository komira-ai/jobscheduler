# The usage store

The server keeps what it measured and what it learned in one `js-state` store: the state store when the server has one (`--store`: the usage rows are keys of that database, and no file is made), else the SQLite file `--usage-db` names (`usage.db` beside the state file unless given). `js-usage` owns the rows; the server opens the store and hands it to them. A server without agent registration, or with `--usage-off` (`server.usage_off`), runs without one. These key spaces live there:

| prefix | one row per | written | kept |
|---|---|---|---|
| `usage/node/<host>/<hour>` | node and hour: up to 60 minutes of the node's CPU, working set and lease count (always zero now: no lease is held) | by the flush, every five minutes | 14 days (`NODE_RETENTION_MINUTES`) |
| `usage/node/<host>/<hour>/<instance>` | node, hour and server instance (`<start ms>-<pid>-<n>`): the instance's own part of a minute the hour's row already held with other figures, from another instance (a host that moved between servers within the minute), in the same encoding. A read folds each minute of the hour's row and of these rows to the higher CPU, working set and lease count; a release before reads the hour's row alone | by the flush, in the transaction of the hour's row | with the hour's row |
| `usage/key/<profile key>` | profile key: the ring of its last runs that ended cleanly, from which its cost curve and its P90 wall time are fitted | when a clean run of the key ends (nothing ends one now: the server has no run, so it writes none) | under `--profile-store-bytes`, least recently used key first |
| `usage/ended/<ended-at>/<id>` | ended allocation: the record below | not by the server any more (a job's row is written by the job store, below); rows of the lease era stay until the prune | `--history-retention-days` (default 90) |
| `usage/ended-id/<id>` | ended allocation: the key of its record, so an allocation is recorded once | with its record, in one transaction | deleted with its record |
| `usage/tail/<counter>` | tail counter: the counter's total since the rows were first written (below) | not by the server any more (the tail counters are deleted); rows of the lease era stay | never reset by the server |

Every row starts with a version byte.

**The prune.** Once a day each server prunes. The deletes of rows past retention (the node rows, hour and instance rows alike, and the ended records) are claimed through the job store's `periodic/usage-prune` row when the usage rows are in the job store's database, so one of the servers sharing it deletes in a period (a day less an hour); a server with a usage file of its own deletes at each prune. The rest of the prune (the curves' day, the days profile keys were used) is each server's own and runs on every server.

**What the server writes now.** The flush writes the node rows. The registry's history of ended leases, the profile rings and the tail counters were deleted with the lease table (`--estimate-feed` is accepted and does nothing), so the server writes no `usage/key`, `usage/ended` or `usage/tail` row, and the usage hub has no run to learn a profile from. The sections below on the record of an ended allocation, queue wait, why a lease ended, the estimate and the tail counters describe those rows as the lease-era server wrote them: `js-usage` still reads them, the prune still deletes the ended records, and a job's record is written by the job store with the same fields.

## The record of an ended allocation

`<ended-at>` is the end in milliseconds since the Unix epoch, zero-padded to 20 digits, so a scan of the prefix is in time order; `<id>` names the allocation. The record is the first form of the allocation record of the design (section 10.1, "Usage history"): an allocation is a job's booking on a host, and `<id>` is the job id. Before the lease table was deleted it could also be a lease's booking, with the lease id's text (`<term>-<sequence>`) as `<id>`; such rows are still readable and are pruned like any other. A job's row is written, under the same key and with the same fields, in the transaction that frees the job's allocation, and it is in the job store beside the state file (`<state file>.jobs`), not in the usage store; `GetUsage` lists the rows of both stores (see below).

| field | what it holds |
|---|---|
| `id` | the allocation: the job id (or, in a lease-era row, the lease id's text) |
| `profile` | the profile key a run of the lease named, if one did (the first a run of the lease was queued with); for a job, the name of its class when that name is a profile key (1 to 128 bytes of `[a-z0-9._-]`), else absent (`docs/design/sizing.md` section 7.7) |
| `host` | the host it was booked on; absent for a request cancelled before it had one |
| `booked` | what it booked: whether the whole host, and the CPU (thousandths of a core) and memory (bytes); absent with no host |
| `queued_ms` | the queue wait, below; absent when not known |
| `run_ms` | from the lease's start to its end, on the registry's clock; zero for a request cancelled before it had a host; absent when the start is not known |
| `ended_reason` | why it ended: `released`, `expired`, `lost`, `cancelled-while-waiting`, `failed-to-start` or `stopped-at-wall-limit` |
| `drain_outcome` | what became of the host set aside for a whole-node request: `none` (an ordinary lease), `no-mark`, `mark-held`, `mark-dropped`, or `unknown` (put back after a restart) |
| `give_up_outcome` | always 0 for a whole-node request (a drain is never given up; the column is kept for the row's shape); absent for an ordinary lease |
| `estimated_end` | the end the estimate feed (`--estimate-feed`) gave the lease, if it had one |
| `actual_end` | when it ended: the key's time |
| `error_ms` | `actual_end` less `estimated_end`, positive for a lease that outlived its estimate; absent without an estimate. It is the error the tail counters bucket |
| `used` | over the minutes the host's heartbeats reported for the lease while the server held it: the highest minute of mean CPU (thousandths of a core), the highest minute of working set (bytes), and the CPU averaged over the minute indices (thousandths of a core, rounded down). The agent folds every minute from minute 63 of the lease on into that one index and sends it again as it grows; it counts as one minute of the average, at the highest CPU it was sent with. Absent when none was measured |
| `cpu_series` | the job's CPU second by second over its run, as its host's agent reported it with the job's result and the job store kept it: the granularity in seconds a point covers (a power of two that fits 16 bits), the run length in microseconds as the agent measured it, whether the series is partial (it misses the start of the run), and at most 128 points, each the mean CPU of a span in sixteenths of a core. Written by the job store whenever its result reported a well-formed one, whether or not it reported a usage, and as reported (its total is not compared with `used`); absent for a lease-era row, for a job whose agent reported none, and for a job whose row was already deleted. `GetUsage` lists it |
| `class` | for a job, the name of its class as it is: its history key as its client sent it (up to 512 bytes of printable ASCII, a build target's full path and action kind kept as sent), else its `size-class` label, else `run-` and 16 hex digits (`docs/design/sizing.md` section 7.7). Stored after `cpu_series` (a byte 0 there when the row has no series), so a build from before the field, which ignores the bytes after the fields it knows, reads the row as before. Absent for a lease-era row and for a job whose row was already deleted |
| `attempt` | for a job, the number of the attempt the allocation booked for, when it is not the first (`docs/design/job-retry-and-completion-callback.md`, section 3.7). Each placement of a job writes its own row at its own end, so a job retried writes one row per attempt, told apart by this field. Absent for a first attempt, so the row of a job without retries is the bytes it was before the field, and for a lease-era row. Stored after `class` (a byte 0 there, and in `cpu_series`, when the row has none), so a build from before the field reads the row as before. `GetUsage` lists it |
| `memory_series` | the job's non-file memory second by second over its run, as its host's agent reported it with the job's result (an agent started with `--memory-series`) and the job store kept it: what the job's control group held that the kernel cannot drop to make room (its anonymous memory, the kernel memory the kernel cannot free, its shared memory and tmpfs pages: `memory.current` less the file pages that are not shared memory and less the reclaimable slab, from `memory.stat`, plus on Linux its pages in swap from an agent that counts them, which this row does not mark (the job store's mark, which sizing reads, is not kept here); on a Mac the physical footprint of its processes), and none of the page cache of the files it read, which the kernel can drop. The granularity in seconds a point covers (a power of two that fits 16 bits), the run length in microseconds as the agent measured it, whether the series is partial, and at most 128 points, each the most the job held over a span, in MiB rounded up (32 bits each). Written whenever its result reported a well-formed one, whatever `used` says (its peak is not compared with the series'), and absent for a lease-era row, for a job whose agent reported none, and for a job whose row was already deleted. Stored after `attempt`, laid out as `cpu_series` is (a byte 0 in each of `cpu_series`, `class` and `attempt` the row does not have), so a build from before the field reads the row as before. `GetUsage` lists it |
| `started_ms` | when the attempt started, in milliseconds since the epoch, when the freeing of the allocation knew it. Stored after `memory_series` (a byte 0 in each earlier slot the row does not have), so a build from before the field reads the row as before. `GetUsage` lists it as `started_at_ms` |
| `prediction` | what the placer predicted when it placed the allocation, under `--placement-curves shadow` or `on`: the job's own CPU and memory (its class's curve, or its flat number and why, and the curve of its kind when neither the class nor its target class has a curve and the kind has one: it booked the job when the basis is a curve, and is only recorded otherwise) and its host's projected CPU and memory over the next 128 seconds and the rest of the sum's horizon, as `js_types::Prediction` encodes them. Stored after `started_ms` as a length and that many bytes; bytes this build cannot read as a prediction read as none and the rest of the row still reads. Absent when the placement kept none. `GetUsage` lists it as `prediction` |
| `end` | for a job, how the attempt the allocation booked for ended, as the job's record said when the allocation was freed: the state (`succeeded`, `failed`, `cancelled`, `lost` or `failed-to-start`) and the reason its result gives (`exit`, `wall-limit`, `memory`, `cancelled`, `input-failed` or `host-memory`; none for an attempt without a result). An allocation freed because its start failed (a whole-host prepare that failed, a start that timed out or was refused) is `failed-to-start` whatever the job does next; otherwise the attempt's own end, from the job's history or its result; otherwise what the free's reason says (a wall limit, a memory stop, a cancel, a host absent). Absent when none of these tells (an exit of a job whose row was already deleted) and for a row from before the field. Stored after `prediction` as a byte 1 and the two names as text (the reason empty for none), with a byte 0 in each earlier slot the row does not have, so a build from before the field reads the row as before; a state name this build does not know reads as no end, and a reason name it does not know as no reason. `GetUsage` lists it as `end_state` and `ended_reason`; for a row without it, `GetUsage` tells what `ended_reason` alone gives: `lost` for `lost` and `expired`, `cancelled` for `cancelled-while-waiting`, failed at the wall limit for `stopped-at-wall-limit`, `failed-to-start` for `failed-to-start`, and unspecified for `released`, which does not tell success from failure |

**Queue wait.** For a whole-node request it is the time from the request's first presentation to the start of its lease (the commit on its host), across every presentation and every host it gave up. An ordinary lease is placed when it is asked for or refused, never queued, so its wait is zero. A request whose lease is stopped while it still waits gets a record with no host, a run time of zero and the wait it had. A lease put back from the lease file after a restart has a known wait only if it is an ordinary one.

**Why it ended, as the registry tells it today.** A stop does not say whether the client released the lease or its time ran out, so both are `released`; the registry tells `lost` (the host was silent past the grace when the lease ended), `stopped-at-wall-limit` (the lease ended at or after the latest end its wall time allows) and `cancelled-while-waiting`. A whole-node prepare that fails (the agent refuses it, or it is not ready within `prepare_timeout`) frees its booking without a stop; the registry records it then, as `failed-to-start`, with the whole host booked and the time from the commit to the failure as its run time, and a later stop of that lease records nothing more. `expired` is kept for the writer that can tell it. A whole-node request that the wait list dropped because its consumer stopped presenting it has no record: it booked nothing and was not cancelled. One put back from the lease file and cancelled before it was presented again is recorded, waiting from its first presentation as the lease file kept it.

**One estimate, one profile.** The estimated end of a stopped lease is read once, and the same value goes into its record and into the tail counters. The profile is the first a run of the lease was queued with, kept until the lease stops however soon the run itself is forgotten.

**How it is written.** The registry reads the record before the end changes anything (in its stop, or as a failed prepare frees the booking), and hands it to the usage side after its own lock is released. The usage side adds what it measured of the lease and queues the record in memory; it never waits on the store there, so a stop or a heartbeat never does either. The next tick writes the queue, oldest first; one write runs at a time, and a record leaves the queue only once the store has taken it. A record and its `usage/ended-id/` entry are written together, and only if the allocation has no record yet under any end: a record written twice, a second stop of a lease, and a lease put back after a restart and stopped again all keep the first. A write that fails (or panics) leaves that record and the ones after it queued for the next tick; at most 4096 records wait, and past that the oldest is dropped. Written, failed and dropped records are counted in the usage counters, and a run of failed writes is logged once when it begins and once when a write succeeds again.

**Retention.** The daily prune deletes the records that ended more than `--history-retention-days` days ago, each with its `usage/ended-id/` entry (`history_retention_days` in the configuration file, default 90, at least 1); one that ended exactly that long ago is kept. The job store's records are deleted on the same rule by the job pass of the server that serves `--job-listen`, after each pass that ran, at most eight pages of 256 records a pass, oldest first, each page one transaction, whether usage is on or off and wherever the usage store is: the job store writes them in every free, and the daily prune reaches them only when the usage rows are in the job store's database. The setting bounds how long records are kept, not how many tenants or how much work they may describe.

**Reading.** `UsageSink::ended_rows(from_ms, to_ms, limit)` returns the records that ended in a range, oldest first. `UsageSink::ended_rows_after(query)` (`EndedHistory::page`) reads one page of a listing that comes back for the next: the records after a cursor (the `EndedKey`, end and id, of the last record of the previous page), that ended from `from_ms` to before `before_ms`, of one host or one allocation when asked (the filters apply before the limit counts), with the cursor of the next page when a matching record follows. A record whose key is not the one its own end and id give is skipped and counted, as an unreadable one is.

`GetUsage` of the job service (`GET /v1/usage`, and `js usage`) pages through the records of both stores as one listing: it reads one page of the usage store's records and one of the job store's with the same query, merges the two in key order (end, then id; a lease's record before a job's with the same key) and cuts the result to the page's size. The page token says which store the page's last record came from (`<end>/<id>` for the usage store, `<end>/<id>/job` for the job store), so the next page starts right after that record in both. With `--usage-off` it lists the job store's records alone. A store that cannot be read fails the call (`UNAVAILABLE` `usage-unavailable`); it is never answered from the other store alone.

**Stored form.** A version byte (1), then each field in the order of the table: text as a varint length and UTF-8 bytes, a number as a varint, the error as a zigzag varint, and an optional field as a byte 0 (absent) or 1 followed by the field. The CPU series is the exception: it follows `used`, and a row without one ends after `used` (the bytes it was before the field); a series is a byte 1, the granularity and the run length (varints), the partial flag (a byte 0 or 1), the number of points (a varint) and each point (a varint), and a reader that finds bytes after `used` reads a series from them (a byte 0 there is an absent one). A field is added at the end under the same version, and a reader ignores the bytes after the fields it knows, so an older build reads a newer record; the version changes only if a field already written changes meaning. A record this build does not read (another version, a reason or outcome name it does not know, bytes that do not decode) is left in place, and a read skips and counts it rather than failing.

## Tail counters

The registry counts what the tail rule of whole-node placement is measured by: leases
started on a host a whole-node request marked, how many of those were backfill, and how
far each ended lease's end was from its estimated end (a count with an estimate, a count
without, a signed sum in milliseconds and eight signed buckets).

**Rows.** One row per counter, named by its field:

- `usage/tail/started_on_marked`, `usage/tail/backfilled`, `usage/tail/ended_estimated`,
  `usage/tail/ended_unestimated`: a count;
- `usage/tail/error_sum_ms`: the signed sum of the errors (actual end minus estimated end);
- `usage/tail/error_bucket_0` to `usage/tail/error_bucket_7`: the errors by bucket;
- `usage/tail/error_edges_ms`: the bucket edges the counts were made with.

A counter row is a version byte (1) and the value as 8 little-endian bytes, unsigned for a
count and two's complement for the sum. The edges row is a version byte (1), the number of
edges and each edge as 8 little-endian bytes.

**Writing.** The registry hands each change to the sink once its lock is released; the
sink joins it to the counts waiting to be written, and the usage flush (every five minutes,
and at shutdown) adds them to the rows in one transaction conditional on the version of
every row it read. A row that changed in between is read again and the write tried again,
so two writers, or two boots, each add their own counts and neither loses nor doubles the
other's. Flushes run one after another, so the final flush at shutdown also writes what an
earlier flush still under way put back. A write that fails keeps its counts for the next
flush, is counted (`UsageCounters::tail.writes_failed`) and is logged once per run of
failures, with one more line when a write lands again; a flush with nothing waiting asks
the store nothing and neither ends nor starts a run. The counts not yet written when a
server stops without its final flush are lost from the store; what earlier flushes wrote
stays.

**Restart.** At start the registry reads the rows and counts on from them, so its
counters are the stored totals plus every count since, written or not. The totals are
exact while they stay within their ranges; a total that reaches the end of its range stops
there, and only then may the order in which counts were grouped change it. The rows are
additive: the server never resets them; only a person deleting them does.

**Refusals.** Rows bucketed by other edges than the build's, rows whose edges row does not
read, and counter rows with no edges row at all are refused: the counters start at zero,
nothing is added to those rows (the counts that would have been are dropped and counted),
and they are left as they are. A counter row of a newer version is skipped, read as zero, counted
(`UsageCounters::tail.rows_skipped`) and never overwritten. A store that cannot be read at
start leaves the counters at zero and is logged once.

**Without a usage store** the counters are in the registry's memory only and start at
zero at every start.
