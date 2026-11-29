# Where a job enters the queue: reruns keep their place, release work goes first

Companion to [jobscheduler-design.md](jobscheduler-design.md), section 5.3 (submit, place, cancel), and to
[placement-profiles-live.md](placement-profiles-live.md), section 4 (the walk in queue order). Status: sections 2 to 5 and 7 (the
job service) are Built; section 6 (the clients) is Designed.

## 1. What was wrong

On a busy farm, two kinds of work waited longer than they should:

- **Work the farm sent back.** When the farm loses a build action's job (its host lost or silent, an agent restarted, a
  start that never ran, a kill for the host's memory), kbf submits the action again as a new job, with a new id. The job
  service queued that job at the moment it was recorded, so the rerun went behind every job submitted while the first
  run was placed and lost. The work had already waited once. The farm's fault made it wait again, from the back.
- **Release work behind pull-request checks.** Every build action reaches the job service at priority 0, so the jobs of a
  release build wait in one line with the jobs of every pull-request check, by submit time. When many checks were queued, a
  release's jobs waited 12 to 19 minutes behind them, and the release went red.

`js-sched`'s own queue (the lease scheduler) already kept a requeued operation's place: it is ordered by urgency and then by
operation id, which a requeue keeps. Only its age was reset, so `queue_snapshot` showed a rerun as freshly arrived. It now
keeps the age from the submission too (section 5).

## 2. Two hints on a submit

`JobSpec` gains two fields (`crates/js-proto/proto/jobscheduler/v1/job.proto`). Both are additive (rule B8), and neither is
part of the job a same-id resubmit is compared on: like `priority`, they say where the job waits, not what it runs.

| Field | Number | Type | Meaning |
| --- | --- | --- | --- |
| `queue_lead_seconds` | 53 | `uint32` | Queue the job as though it had been submitted this many seconds earlier, at most 600. |
| `rerun_of` | 54 | `string` | The id of an earlier job of the same client, ended by the farm, whose work this job does again. It takes that job's place. |

The store decides the place once, when it records the job (`JobStore::insert_queued_hinted`, `crates/js-jobs/src/queue_place.rs`),
and keeps it in the job's row as `queue_from` (tag 78) with the lead (tag 79). Every later return to the queue (a retry, a
held host's refusal, a failed prepare) copies the row, so it keeps the place.

The queue order (`js_jobs::queue_order`) is: the higher priority first, then the earlier **queue time**, then the lower job id.
The queue time is `queue_from` when the job has one, else its submit (`JobRecord::queued_since`). With neither hint, the order is
the one before this page.

## 3. The bound on a lead

A lead is cut to `MAX_QUEUE_LEAD`, 600 seconds. So a job with a lead goes ahead of a job of its priority only if the other was
submitted less than ten minutes before it. A job without a lead goes ahead of every led job submitted more than ten minutes
after it, however many there are. A stream of release work can delay a pull-request check by at most the ten minutes of release
work submitted after it, never for ever, as a higher `priority` could. The cap is a constant, not a setting: it is part of what
the field means to every client.

Ten minutes was chosen from the wait that started this: release jobs waited 12 to 19 minutes, and the average wait over all
jobs was about 12 minutes. A ten-minute lead puts a release's jobs ahead of nearly all the checks queued before them on a busy
day, and costs a check at most ten minutes on top of its own wait.

## 4. Which earlier job hands over its place

A job that names `rerun_of` takes the earlier job's queue time only when all of these hold:

- the earlier job's row is in the store (it has not been deleted after its retention);
- it was submitted by the same client (`JobRecord::client`), so a client cannot jump the queue with another client's job.
  Every job the server records through `SubmitJob` names its client (the bearer token's); a job recorded with no client
  (a store's own tests, rows written before clients were named) hands its place only to another job with no client;
- it ended `LOST` or `FAILED_TO_START`: the farm ended it, not its own run (`SUCCEEDED`, `FAILED`) or a cancel. A job that
  has not ended does not hand over its place either.

Anything else is not refused, and neither is an earlier row the store cannot read (one a later build wrote, or a failed
read): it hands over nothing. The job is queued as though it named no earlier job (with its own lead, if it asked for one).
The hint only moves a job forward. A rerun that also asks for a lead gets the earlier of the two times. The earlier job's queue
time is its own `queue_from` when it has one, so a second rerun keeps the place of the first submit.

An id that is not a job id is refused, naming `spec.rerunOf`, as a bad `job_id` is refused naming `spec.jobId`.

## 5. The lease scheduler's queue time

`Scheduler::requeue` (`crates/js-sched/src/scheduler.rs`) no longer sets an operation's `queued_at` to the time of the give-up.
Every requeue reason is a give-up for the farm's fault: a lost lease (`RequeueReason::is_loss`), a rerun after a kill for memory,
a `Start` that never ran, a session switch, a run the farm lost or could not run. So the queue's age (`queue_snapshot`) counts
from the submission. The order did not change: it was already by urgency and then operation id. `Scheduler::unplace` still sets
the queue time to now (a lease put back because another frontend won the claim), and `unplace_keeping_queued_at` keeps it, as
before.

## 6. The clients (designed, not built)

The job service only honours the hints. Two clients have to send them, in their own repositories:

1. **kbf** (`crates/kbf-server/src/executor`): when it submits an action again after a farm fault (its next attempt, a new
   job id), it names the attempt it replaces in `rerun_of`. It turns the level its Execute call names in the request header
   `x-kbf-qos` into a lead: a new level `release` asks for `queue_lead_seconds = 600`; every other level, and no header, asks for
   none. kbf reads no header for urgency today (`--qos-allowed` is retired), and every job is submitted at priority 0.
2. **The workflows**: komira's `farm-connect` action writes `x-kbf-qos` into `[buck2_re_client] http_headers` from its
   `farm-qos` input. It accepts `ci` and `batch` only, and komira's `release.yml` sends `batch`, which asks for less urgency,
   not more. The action needs to accept `release`. Then each repository's release workflow (komira, buildrules, tierstore, and
   this repository's `release.yml`, through `farm.yml`) passes `farm-qos: release`, and pull-request workflows pass nothing.

Until both land, nothing a build sends asks for a lead or names a rerun, and the queue behaves as before.

## 7. What to watch after the roll

- `js_queue_wait_seconds` is every placed job's wait, from its submit. `js_queue_wait_led_seconds` (new) is the waits of the
  placed jobs that had a lead, a part of it. The waits of the jobs without a lead (the pull-request checks) are the
  difference of the two: subtract the `_sum` and `_count` of the led histogram from the whole one, and the buckets likewise.
- Once release workflows send the header, release jobs' average wait (`rate(js_queue_wait_led_seconds_sum[1h]) /
  rate(js_queue_wait_led_seconds_count[1h])`) should fall to well under the other jobs' average on a busy day: under 12 minutes
  less 10, about 2 minutes, where it was 12 to 19 minutes. The other jobs' average should rise by no more than the share of
  release work in the queue times ten minutes, a fraction of a minute at the release share of a normal day.
- A rerun's wait is still measured from its own submit, so `js_queue_wait_seconds` shows the effect of `rerun_of` as shorter
  waits for reruns, not as a separate series. kbf's attempt count per action (`RESUBMITS`) tells how many reruns there are.
