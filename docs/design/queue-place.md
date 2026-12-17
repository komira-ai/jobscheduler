# The queue's order: priority classes and age, and requeue in place, copied from Slurm

Companion to [jobscheduler-design.md](jobscheduler-design.md), section 5.3 (submit, place, cancel),
[job-retry-and-completion-callback.md](job-retry-and-completion-callback.md) (a job's retry policy) and
[placement-profiles-live.md](placement-profiles-live.md), section 4 (the walk in queue order). Status: sections 2 to 4 and 6 are
Built; section 5 (the clients) is Designed; section 7 (backfill) is Built, on a page of its own ([queue-backfill.md](queue-backfill.md)).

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

- **The QOS is the job's class** (`js_jobs::JobClass`): `default`, `pr-check`, `target`, `release` or `merge-queue`, by rank:
  `pr-check` and `target` share a rank. `target` is the work of one build target; it orders the queue as `pr-check` does and
  differs from it only in what a start of it may reach ([agent-egress.md](agent-egress.md)). `merge-queue` is the work of a merge
  queue's runs, which hold every pull request queued behind them: it ranks highest.
- **One class is worth `CLASS_STEP` = 30 minutes of age** (`PriorityWeightQOS` over `PriorityWeightAge`, as a time): a
  `pr-check` or `target` job is worth 30 minutes of waiting over a `default` one, a `release` job 30 minutes over either, and a
  `merge-queue` job 30 minutes over `release`. Thirty minutes is above the 12 to 19 minutes release jobs waited behind checks on
  the busy day that started this, so a release job goes ahead of every check queued in that time.

| class | rank | worth over `default` | row byte |
|---|---|---|---|
| `default` | 0 | 0 | none (0 is never written) |
| `pr-check` | 1 | 30 min | 1 |
| `target` | 1 | 30 min | 3 |
| `release` | 2 | 60 min | 2 |
| `merge-queue` | 3 | 90 min | 4 |

- **The age is capped at `MAX_AGE` = 60 minutes** (Slurm's `PriorityMaxAge`): a job that has waited longer ranks as one that
  waited an hour. The cap is twice the step, so a check that has waited the whole hour still ranks ahead of release work
  submitted now (60 minutes of age against 30 of class), and among jobs that have all waited the hour the class decides.

So a job's priority at a time is `CLASS_STEP * (classes above default) + min(age, MAX_AGE)` (`JobRecord::rank_at`), the higher
first, then the earlier submit, then the lower job id (`js_jobs::queue_order_at`). While no job in the queue has waited an hour,
that order is the same at every instant and equals a fixed key, `submit + CLASS_STEP * (MAX_RANK - rank)`, the steps the job's
class is below the highest rank (`MAX_RANK` = 3, `merge-queue`'s), so no class's key is taken off its submit and none underflows
(`JobRecord::queue_key`, `js_jobs::queue_order`): the placer keeps its queue sorted by that key by insertion (`jobs_seen`), and a
pass whose queue holds a job older than the cap orders it again at the pass's time (`jobs_retry::placeable`). In words:

- a release job goes ahead of a pull-request check submitted less than 30 minutes before it, and behind one submitted more than
  30 minutes before it;
- a check goes ahead of a default-class job likewise, and a release job ahead of a default-class job submitted less than an hour
  before it;
- a fresh `merge-queue` job (90 minutes of rank) goes ahead of every `default` job, however long it has waited (it counts at most
  60), and of every `pr-check` or `target` job that has waited less than an hour; a check that has waited an hour or more ties
  with it at 90 and goes first by its earlier submit; release work that has waited more than 30 minutes goes ahead of it, and
  release work that has waited less goes behind it;
- **no class but `default` waits for ever.** A check waits behind release work submitted at most 30 minutes after it, however much release work
  there is, and once both have waited the hour the class alone decides. That is the bound on what release urgency costs the
  checks. Release work waits behind merge-queue work submitted at most 30 minutes after it, and a check behind merge-queue work
  submitted at most an hour after it. `default` work is the one exception: its age counts at most the hour, 60 minutes against a
  merge-queue job's 90, so it waits behind every merge-queue job, and while merge-queue work never stops arriving it does not
  start. That is the price of putting the merge queue first; the farm's `default` work is what no client has classed.
- Two jobs of one class are in submit order, as before.

**The strict `priority` field is an operator's.** It orders before the class. A request of a `client` (every named client but an
`operator`, [configuration.md](configuration.md)) is recorded at priority 0 whatever it asks, so no bearer can put its job ahead
of the class the configuration gives it; an `operator` (and `default`, the token of `--token-file`) keeps the priority it sets.
Nothing on the farm sets it today. So the clients that carry a class (the release workflows' and the checks') have
`role = "client"`: an operator's priority would still sort before every class.

**Whole-host jobs** are placed by the whole-host engine (`js_sched_placer::whole_jobs`), which takes them in the order of their
submits and does not read the class yet. Benchmark jobs on whole hosts are the next user of that path; ordering them by class is
taken up there.

## 3. Who sets the class: Slurm's QOS by association

Copied from Slurm's QOS document, <https://slurm.schedmd.com/qos.html>: a job runs under a QOS, and a user may use only the QOSes
its association (user and account) grants; asking for another is refused. The administrator grants, the user does not choose.

Ours goes one step further: **no request names a class at all.** The class is the client's, from its `[[client]]` entry in the
configuration file (`class = "release"`), or, for a server configured by flags, from `--client-class NAME=CLASS` beside the
client's `--client-token NAME=PATH` (`--client-class kbf-mq=merge-queue`), refused at start for a class that is none, a name no
`--client-token` gives and a client given twice ([configuration.md](configuration.md)). The server takes the caller's client from its
bearer token, as it does for the job's `client`, and records that client's class on the job's row once, at submit
(`JobStore::insert_queued_classed`). A label, a header or a priority in the request changes nothing. A client with no class, and
`default` (the token of `--token-file`), submits jobs of the `default` class. Release workflows get a client of their own: the
token is what makes their work release work.

The class is kept through everything that copies the job's row (a retry, a held host's refusal, a failed prepare). A same-id
resubmit answers the stored job, whatever class the caller now has, as for the priority.

## 4. Requeue in place: Slurm's requeue

Copied from Slurm's requeue (`JobRequeue` and `MaxBatchRequeue` in <https://slurm.schedmd.com/slurm.conf.html>, `--requeue` in
<https://slurm.schedmd.com/sbatch.html>): when a node fails, a batch job goes back to pending **under the same job id**, with its
submit time, so it keeps its place. Slurm does it by default (`JobRequeue=1`), and `MaxBatchRequeue` bounds how often.

The job service does the same, whether or not the job has a retry policy:

- **A farm fault requeues the same job, at once.** A lost host and a start failure of the host's cause end the attempt, and the
  server queues the next attempt of the same job, same id, in one commit (`JobStore::retry_txn`). The row is copied, so the job
  keeps its submit, its class and so its place.
- **Bounded by `FARM_REQUEUES` = 3** (`MaxBatchRequeue`): a job with no policy of its own is requeued under
  `JobSpec::requeue_policy`, four attempts with no wait; the fourth farm fault ends it, lost or failed to start. A job whose
  submitter set a retry policy is requeued as that policy says, and `max_attempts = 1` is Slurm's `--no-requeue`: the job ends at
  its first farm fault.
- **A kill for the host's memory, and one at the job's own memory limit**, are requeued as before, outside the bound.
- **A requeued job keeps its age.** Its submit is unchanged, so a job lost after running for an hour or more ranks as a job
  that waited past `MAX_AGE` and goes ahead of release work submitted since, as Slurm's requeued job keeps its priority; the
  bound of 3 limits how often that happens.
- **Never requeued:** a silent host's loss (the job may still be running there), and every end that is the job's own (an exit, a
  wall limit, an input failure, a cancel).

This amends decision 1 of [job-retry-and-completion-callback.md](job-retry-and-completion-callback.md) (section 0): the service
now retries a farm fault by default, as Slurm does. A client that resubmitted such work as a new job (kbf's `LOSS_REQUEUES` and
`NOT_STARTED_RERUNS`) no longer sees it end until the fourth fault. The requeue runs under the same job id, so a later attempt
writes its outputs into the same put directory under the same upload key. Until kbf allows that overwrite, it sets
`max_attempts = 1`, which keeps its own budgets and the old behaviour exactly. If it sets neither, the two stack: the server
requeues up to 3 times, and kbf's budget resubmits the work as a new job after the fourth fault, each new job with 3 requeues of
its own. Once kbf allows the overwrite it drops both budgets and sets no policy. The memory reruns were already the server's.

**The lease scheduler keeps the age too.** `Scheduler::requeue` (`crates/js-sched/src/scheduler.rs`) no longer sets an
operation's `queued_at` to the give-up: every requeue reason is a give-up for the farm's fault (a lost lease,
`RequeueReason::is_loss`; a rerun after a kill for memory; a `Start` that never ran; a session switch), and none is the work's. The
queue was already keyed by urgency and operation id, so the order was kept; now the age that `queue_snapshot` reports counts from
the submission too, as Slurm's age factor counts from the submit.

An earlier draft let a client name the lost job a new job reruns (`rerun_of`) and take its place. It is not built: a client
could name a job lost long ago, or many jobs could name one; Slurm's requeue of the same job has neither problem.

## 5. What the clients do (Designed)

- **The farm's configuration** gives the release workflows' client `class = "release"` and the pull-request checks' client
  `class = "pr-check"`. Until then every job is of the `default` class and the order is the one before this page.
- **The release credential** (next): a client of its own for release work, with `class = "release"`, whose token only release
  workflows hold. kbf sends release work with it and pull-request work with the checks' token, and drops its own loss and
  not-started rerun budgets (section 4).
- **komira's `release.yml`** and buildrules' release jobs pass the release credential to the farm steps.
- **The merge queue's client** (next): kbf recognises a merge-queue run from the CI's signed token and submits its work with a
  client of its own, which the farm's flags give `--client-class NAME=merge-queue`; komira sends the token on its merge-queue
  runs. The farm's configuration names the class only once every server of the farm runs a release that has it (section 6).

## 6. Compatibility

- **Rows (B8).** The class is tag 81 of a job row, one byte, written only for a class above `default` (1 `pr-check`, 2 `release`,
  3 `target` and 4 `merge-queue`, each added after the ones before it; a byte is never renumbered)
  (`crates/js-jobs/src/codec/class_fields.rs`). A row of class `target` or `merge-queue` read by a build from before the class has
  a byte it does not know, so the job reads as `default` there (and is ordered by its submit) and the byte is kept for the build
  that wrote it. Every other row is the bytes it was. A row without the tag reads as `default`. A
  value this build does not read (no byte, two bytes, a byte no class has, the default's own byte) reads as `default` and is kept
  for the build that wrote it. An older build carries the tag and orders the job by its submit. Tags 78 to 80 were only written by
  drafts of this page that never reached `main`; no build writes them, and a row holding one reads and carries it.
- **Wire.** Nothing changes: no field is added to the API. A read shows no class.
- **Configuration.** `class` is a new optional key of `[[client]]`, and `--client-class` a new optional flag; a configuration
  without them means what it did. The values `target` and `merge-queue` are accepted only by a build that has the class, and
  `--client-class` only by a build that has the flag: an older server refuses a configuration that holds them at start. So the
  farm's configuration names `merge-queue` only after every server that may start with it runs a release that has the class.
- **Rolling deploy.** An older server orders every job by its submit; a newer one orders by class and age. While both place, the
  order is each server's own; neither misplaces a job, they only disagree on who goes first.

## 7. Not in this page: backfill

Slurm's backfill (`sched/backfill`, <https://slurm.schedmd.com/sched_config.html>) gives the highest-priority job that does not
fit a reservation at the earliest time it can start, and lets lower jobs start only where they do not delay it. The walk does the
same (`js_sched::walk_in_order`), on a page of its own: [queue-backfill.md](queue-backfill.md).

## 8. What to watch after it rolls

- `js_queue_wait_seconds` is every placed job's wait from its submit. `js_queue_wait_release_seconds`,
  `js_queue_wait_pr_check_seconds` and `js_queue_wait_merge_queue_seconds` are the waits of the placed jobs of the classes
  `release`, `pr-check` and `merge-queue`, each a part of it. The classes `default` and `target` have no family of their own:
  their waits are in `js_queue_wait_seconds` alone.
- Once the clients have classes (section 5), on a busy day the release jobs' mean wait
  (`rate(js_queue_wait_release_seconds_sum[1h]) / rate(js_queue_wait_release_seconds_count[1h])`) should be under the checks'
  (the same over `js_queue_wait_pr_check_seconds`), where it was 12 to 19 minutes behind them: release work goes ahead of every
  check queued less than 30 minutes before it. The checks' mean should rise by no more than the release share of the queue times
  30 minutes. These are inferred, not measured; until the
  configuration gives classes both new families stay at 0.
