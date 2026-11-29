# The queue's order: priority classes and age, and requeue in place, copied from Slurm

Companion to [jobscheduler-design.md](jobscheduler-design.md), section 5.3 (submit, place, cancel),
[job-retry-and-completion-callback.md](job-retry-and-completion-callback.md) (a job's retry policy) and
[placement-profiles-live.md](placement-profiles-live.md), section 4 (the walk in queue order). Status: sections 2 to 4 and 6 are
Built; section 5 (the clients) is Designed; section 7 (backfill) is Designed in a page of its own.

We did not invent the work queue. This page copies the parts of Slurm's model that answer our two problems, names the Slurm
document each part comes from, and says where we differ and why.

## 1. What was wrong

- **Release work waited behind pull-request checks.** Every job arrived at priority 0 and waited in one line by submit time. On a
  busy day release builds' jobs waited 12 to 19 minutes behind checks, and a release went red twice.
- **Work the farm lost queued behind younger work.** kbf resubmits an action whose job the farm lost (host lost, start never
  ran) as a new job, which the queue puts behind everything submitted since. And in `js-sched`'s lease scheduler, a requeued
  operation kept its place but its queue age restarted at the give-up.

## 2. Priority: Slurm's multifactor priority, with the age and QOS factors

Copied from Slurm's multifactor priority plugin, <https://slurm.schedmd.com/priority_multifactor.html>. There a pending job's
priority is a weighted sum of factors, among them

```text
priority = PriorityWeightAge * age_factor + PriorityWeightQOS * qos_factor + ...
```

where the age factor grows with the time the job has waited and the QOS factor is the job's QOS's priority, normalised. A job of a
higher QOS goes first; a job of a lower QOS that has waited long enough overtakes it, because its age has grown more.

We keep the two factors and nothing else, and write their weights as a time:

- **The QOS is the job's class** (`js_jobs::JobClass`): `default`, `pr-check` or `release`, lowest first.
- **One class is worth `CLASS_STEP` = 600 seconds of age** (`PriorityWeightQOS` over `PriorityWeightAge`, as a time): a
  `pr-check` job is worth 600 s of waiting over a `default` one, a `release` job 600 s over a `pr-check` one.
- **The age factor is not capped.** Slurm caps it at `PriorityMaxAge` (7 days by default). We never reach that on this farm, and
  without the cap two jobs compare the same at every instant, so the order is a fixed key and the placer keeps its queue sorted by
  insertion (`jobs_seen`), as it does today.

So of two jobs of one priority, the one ahead is the one with the smaller key, `submit + CLASS_STEP * (classes below release)`
(`JobRecord::queue_key`, `js_jobs::queue_order`); then the lower job id. In words:

- a release job goes ahead of a pull-request check submitted less than ten minutes before it, and behind one submitted more than
  ten minutes before it;
- a check goes ahead of a default-class job likewise, and a release job ahead of a default-class job submitted less than twenty
  minutes before it;
- **no class waits for ever.** A check waits behind release work submitted at most ten minutes after it, however much release work
  there is. That is the bound on what release urgency costs the checks.
- Two jobs of one class are in submit order, as before.

The strict `priority` field stays what it was, above the class: it is ordered first. Nothing on the farm sets it today.

## 3. Who sets the class: Slurm's QOS by association

Copied from Slurm's QOS document, <https://slurm.schedmd.com/qos.html>: a job runs under a QOS, and a user may use only the QOSes
its association (user and account) grants; asking for another is refused. The administrator grants, the user does not choose.

Ours goes one step further: **no request names a class at all.** The class is the client's, from its `[[client]]` entry in the
configuration file (`class = "release"`, [configuration.md](configuration.md)). The server takes the caller's client from its
bearer token, as it does for the job's `client`, and records that client's class on the job's row once, at submit
(`JobStore::insert_queued_classed`). A label, a header or a priority in the request changes nothing. A client with no class, and
`default` (the token of `--token-file`), submits jobs of the `default` class. Release workflows get a client of their own: the
token is what makes their work release work.

The class is kept through everything that copies the job's row (a retry, a held host's refusal, a failed prepare). A same-id
resubmit answers the stored job, whatever class the caller now has, as for the priority.

## 4. Requeue in place: Slurm's requeue

Copied from Slurm's requeue (`JobRequeue` and `MaxBatchRequeue` in <https://slurm.schedmd.com/slurm.conf.html>, `--requeue` in
<https://slurm.schedmd.com/sbatch.html>): when a node fails, a batch job that may be requeued goes back to pending **under the same
job id**, with its submit time, so it keeps its place; `MaxBatchRequeue` bounds how often.

The job service already does this, and this page keeps it so:

- **A job's retry policy is its `--requeue`** ([job-retry-and-completion-callback.md](job-retry-and-completion-callback.md),
  section 3). A start failure of the host's or a lost host requeues the same job, same id, in one commit
  (`JobStore::retry_txn`), up to the policy's `max_attempts` (the `MaxBatchRequeue`). The row is copied, so the job keeps its
  submit, its class and so its place (section 3.5 there: "a retried job keeps its priority and its original queue time"). A kill
  for the host's memory, and one at the job's own memory limit, are requeued so whatever the policy.
- **Slurm requeues by default (`JobRequeue=1`); we do not.** The API owner decided that the service retries only as a job's
  policy asks, never by default (section 0, decision 1, of the retry page). A lost job a client resubmits as a new job is a new
  job: it is queued at its own submit. The fix for kbf is to stop doing that: set `retry` and drop its own `LOSS_REQUEUES` and
  `NOT_STARTED_RERUNS` budgets (that page's section 3.9 says how), so a farm fault requeues the same job in its place.
- **The lease scheduler keeps the age too.** `Scheduler::requeue` (`crates/js-sched/src/scheduler.rs`) no longer sets an
  operation's `queued_at` to the give-up: every requeue reason is a give-up for the farm's fault (a lost lease,
  `RequeueReason::is_loss`; a rerun after a kill for memory; a `Start` that never ran; a session switch), and none is the work's.
  The queue was already keyed by urgency and operation id, so the order was kept; now the age that `queue_snapshot` reports counts
  from the submission too, as Slurm's age factor counts from the submit.

An earlier draft let a client name the lost job a new job reruns (`rerun_of`) and take its place. It is not built: a client
could name a job lost long ago, or many jobs could name one; Slurm's requeue of the same job has neither problem.

## 5. What the clients do (Designed)

- **The farm's configuration** gives the release workflows' client `class = "release"` and the pull-request checks' client
  `class = "pr-check"`. Until then every job is of the `default` class and the order is the one before this page.
- **kbf** sends release work with the release client's token and pull-request work with the checks', and sets `retry` on its jobs
  (section 4).
- **komira's `release.yml`** and buildrules' release jobs pass the release credential to the farm steps.

## 6. Compatibility

- **Rows (B8).** The class is tag 81 of a job row, one byte, written only for a class above `default`
  (`crates/js-jobs/src/codec/class_fields.rs`). Every other row is the bytes it was. A row without the tag reads as `default`. A
  value this build does not read (no byte, two bytes, a byte no class has, the default's own byte) reads as `default` and is kept
  for the build that wrote it. An older build carries the tag and orders the job by its submit. Tags 78 to 80 were only written by
  drafts of this page that never reached `main`; no build writes them, and a row holding one reads and carries it.
- **Wire.** Nothing changes: no field is added to the API. A read shows no class.
- **Configuration.** `class` is a new optional key of `[[client]]`; a file without it means what it did.
- **Rolling deploy.** An older server orders every job by its submit; a newer one orders by class and age. While both place, the
  order is each server's own; neither misplaces a job, they only disagree on who goes first.

## 7. Not in this page: backfill

Slurm's EASY backfill (`sched/backfill`, <https://slurm.schedmd.com/sched_config.html>) gives the highest-priority job that does
not fit a reservation at the earliest time it can start, and lets lower jobs start only where they do not delay it. It is the next
change, on a page of its own. Until it lands the walk keeps its rule: a job that fits no host closes the hosts it could use to the
jobs behind it (`js_sched::walk_in_order`).

## 8. What to watch after it rolls

- `js_queue_wait_seconds` is every placed job's wait from its submit. `js_queue_wait_release_seconds` and
  `js_queue_wait_pr_check_seconds` (new) are the waits of the placed jobs of the classes `release` and `pr-check`, each a part of
  it.
- Once the clients have classes (section 5), on a busy day the release jobs' mean wait
  (`rate(js_queue_wait_release_seconds_sum[1h]) / rate(js_queue_wait_release_seconds_count[1h])`) should be under the checks'
  (the same over `js_queue_wait_pr_check_seconds`) by up to ten minutes, where it was 12 to 19 minutes behind them. The checks' mean
  should rise by no more than the release share of the queue times ten minutes. These are inferred, not measured; until the
  configuration gives classes both new families stay at 0.
