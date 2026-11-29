# Retry policy and run records

Companion to [docs/design.md](../design.md), sections 8.1 and 8.3. Section numbers refer to design.md.

The job API's retry policy (`JobSpec.retry`) is specified in [job-retry-and-completion-callback.md](job-retry-and-completion-callback.md),
which supersedes section 8.1 for jobs (that page, section 2.1). It is opt-in, retries only a start failure or a lost host, and keeps an
attempt history and each attempt's logs. Outside it, an attempt the kernel ended for its host's memory is retried whatever the policy,
at most 3 times, and does not count against `max_attempts`. The text of 8.1 below is the generic core's `RetryPolicy` from the lease design. None of its
budgets is in the job API. Only two axes have a counterpart there: not started is a start failure, and loss is a lost host. Task
failure stays with the client. The own-limit ladder is the service's, outside the policy: a job whose memory it sizes and that is
killed at its own limit runs again with twice the memory (that page, section 3.3). Eviction is not built.

## 8.1 Retry policy
Four budgets exist (4.1). The generic core gets `RetryPolicy` with those four axes by name: *own-limit* (sizing ladder, spends nothing
shared), *platform fault* (shared budget, which also takes instance reclaim, that is preempted capacity), *not started*, and *loss*. It adds a fifth,
*task failure*: the attempt ran and the work failed (a non-zero exit). kbf's budget for it is zero, because a failed action is a result and not a retry. For ucdk classes the portable
`max_retries` (UJ1) is one budget that counts every failed attempt on the platform-fault, not-started and task-failure axes together,
so a Job whose container exits non-zero is retried exactly as under the cloud's native batch engines; timeout (UJ2) applies per attempt.
The ladder and loss axes are extra capabilities, not part of the portable contract. The ucdk conformance kit this paragraph used to
cite, with its UJ1/UJ2 case, went with ucdk's `Provider` crate in komira-ai/ucdk#28 ([ucdk.md](ucdk.md)); step 24b adds the axis.

An attempt can also end `evicted`: the scheduler retired its machine on purpose, because the pool was at its machine cap with a growing
queue (D62, hosts.md section 11), and the attempt was still running when the drain grace ended; it is never reported failed. It is requeued as a new attempt and **charges no budget**: not platform fault, not loss, not task failure
(D63). The attempt record keeps the outcome, so a request evicted `max_evictions` times can be counted and its host passed over.

## 8.3 Run records
A submit returns only after a durable run record exists. kbf's store retention is short (a 60 s default in the scheduler, at least 600 s for done rows).
Jobs need a configurable floor, with a default of days, and the state store holds it. Record fields: request id, definition reference,
phase, tenant, labels, the resolved fence, attempts (provider, lease, start, end, outcome, usage), final
outcome, log cursor. Log text itself is not in the record; the record holds a cursor and a `complete` flag. The record is written with
additive fields (step 6). A job's attempts are `Job.attempt_history`, one `attempt/<job id>/<n>` row each and
`UsageRecord.attempt` ([job-retry-and-completion-callback.md](job-retry-and-completion-callback.md), section 3.7).

## Log tail of a contained run
A contained run that exited returns the end of what it wrote: the agent reads the last 8 KiB of the job's standard output and of its standard
error, apart, with the runtime's `logs` call, before it removes the container, and the result carries them as `log_tail {stdout, stderr,
truncated}` (`truncated`: the job printed more than is kept). The container's log on the host is bounded at creation (1 MiB, Podman `k8s-file`,
Docker `json-file` with two files), so a tail read soon after a rotation can be short. A log that cannot be read (the call is held to 30 s) leaves the result without a tail
and notes a `logs-failed` finding; it never changes the outcome. The server keeps the tail with the run's result (in memory, so bounded) and
`GET /v1/leases/{id}/runs/{run_id}` returned it (a route since removed with the lease API); the list of runs left it out. Runs with host isolation have no tail: the agent does not
collect their output.

**The tail is the job's own text, returned as written to whoever can read the run. A task must not print secrets.** It is also untrusted bytes (it may hold ANSI escapes, U+202E or NUL): a consumer that prints it to a terminal must strip control characters.

The agent keeps the held results within the heartbeat body (a job that prints control characters serialises six times as large): it halves the largest tails again and again, keeping the end and setting `truncated`, and the run notes a `log-tail-cut` finding; a tail that is empty and still does not fit is left out and the run notes a `log-tail-shed` finding. Results that still do not fit wait for a later heartbeat, oldest first out, the job listed without its result meanwhile.
