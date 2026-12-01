# Backfill in the queue's walk, copied from Slurm

Companion to [queue-place.md](queue-place.md) (the queue's order; its section 7 named this page) and
[placement-profiles-live.md](placement-profiles-live.md), section 4 (the walk in queue order, by CPU curve). Status: Built
(`crates/js-sched/src/queue.rs`, `js_sched::walk_in_order`; `crates/js-sched-placer/src/jobs_backfill.rs`).

## 1. What was wrong

The walk placed the queue in its order, and a job it placed nowhere closed every host it could ever use (by platform and size,
not by room) to every job behind it. One large compile that fit no host now therefore held every Linux host closed to the small
jobs behind it until it placed. The farm showed the shape: over a hundred jobs queued, most of them small, as "no open host that
can run the job has room for it now", while the hosts swung between nearly idle and two to three times their cores, about every
ten to fifteen minutes. The hosts drained toward room for the compile while the queue waited, and once it placed, the queue
behind it drained in one burst.

## 2. What we copy: Slurm's backfill

Slurm's backfill scheduler (`sched/backfill`, <https://slurm.schedmd.com/sched_config.html> and
<https://slurm.schedmd.com/slurm.conf.html#OPT_bf_max_job_test>) walks the pending jobs in priority order. A job that cannot
start now gets a reservation: the resources where it can start earliest, at that time, computed from the running jobs' ends. A job
lower in the order starts now only if it does not delay any reservation: on resources no reservation holds, or on held resources
if it ends before the reservation starts. The highest-priority job that waits therefore starts no later than without backfill,
and the resources it does not hold are used meanwhile.

## 3. The rule

`js_sched::walk_in_order` walks the queue in its order over the open hosts, with the caller's answers
(`js_sched::QueueBackfill`) for what only the placer knows.

- **What a job is offered.** Every host no job ahead of it holds, and each held host whose start the job's use ends by.
- **What a job that waits holds.** On the hosts it could run on that no job ahead of it holds, the start the walk can tell on
  each: on a host that books by curve under `--placement-curves on` and has room for the job now on every axis but its CPU (its
  memory, disk and GPUs, and no host port it declares held there), the first slot from now at which its CPU curve fits at every
  slot of its booking against the running jobs' curves as the host's table charges them (`HostTable::earliest`). The job holds the
  host with the earliest start, at that start (the first host in the walk's order on a tie).
  - When no host has a start but some curve host could run it (its memory or a port keeps it off every one now), it holds the
    first of those alone, at start 0, which takes no job behind it: the host drains for it.
  - When no curve host could run it, it holds every host it could run on at start 0: the order before backfill. Under
    `--placement-curves off` and `shadow` no host has a table, so the walk places the same jobs on the same hosts as it
    did before backfill; only the same-size rule below spares it rounds.
- **Which jobs hold.** A job with a start holds only when no host it could use is held yet for a job ahead of it; behind one it
  waits its turn and holds nothing. So a few large jobs that wait hold a few hosts, and the small jobs behind them still find the
  others. A job with no start holds what it could use, behind another or not, as before.
- **When a job ends.** The first slot from its start from which both its CPU charge (its class's curve weighted by how many runs
  lasted to each slot, as a placement charges it) and its memory charge (its class's remaining maximum's curve from its first kept
  run) are 0 at every slot: every kept run of its class had ended by then. A job that named its CPU or memory, whose class kept no
  run of either, or some of whose runs lasted past 128 s, has no end the walk can tell, and never uses a held host.
- **Equal sizes keep their order.** A job the same size as one that waited before it in the walk (the same request but for its
  key, booking, network, host ports, isolation, bars, wall limit, CPU curve and end) waits without a round: it would fit nowhere
  the other did not. This bounds the look-ahead by construction: a walk runs at most one round per job it places and one per size
  that waits, however long the queue, and holds at most as many hosts as it walks.

Both placement checks still run for every job a walk offers a host, held or not: the CPU curve at every slot and the memory
(`Engine::try_job`). Nothing about how many threads a job runs changes.

## 4. Where we differ from Slurm, and why

- **Starts and ends come from curves, not time limits.** Slurm reads a running job's end as its time limit. The placer has each
  class's CPU and memory curves, which say when the class's runs ended, so a start is the slot the curves free room and an end is
  the slot every run had ended. A curve covers 128 s, then a tail slot that never ends: a start the table cannot tell within 128 s
  is read as 128 s from now, which is no later than the true start by the curves, so a job that ends by it delays nothing the
  curves foresee. A start is estimated again at every pass, from the hosts as they are then.
- **A memory start is not estimated.** The walk cannot tell when a host's memory frees, so a host the job does not fit by memory
  now has no start (it is held closed when it is the only kind of host left).
- **One reservation per set of hosts, not one per job.** Slurm reserves for every pending job it tests, up to
  `bf_max_job_test`. Here a job with a start holds only when nothing it could use is held for a job ahead of it: were every large
  job to hold a host, a few compiles would hold every host again and the small jobs behind them would wait as before. A large job
  behind another large job is placed when the one ahead of it places and it is first to wait for its hosts.
- **No reservation outlives the walk.** Nothing is stored, marked or drained: each pass holds again (section 8 row 17 of
  [jobscheduler-design.md](jobscheduler-design.md) holds). Whole-host jobs keep their marks and their own backfill
  ([whole-node.md](whole-node.md), section 4).

## 5. Compatibility

Nothing stored or sent changes: the holds live for one walk. A server updated beside an older one places the same jobs by the same
two checks; it only offers more of the queue a host. A job the same size as one that waited is offered nothing, in every mode, so
it books no refusal: `js_placement_refusals_total` and the pass's refusal lines count a refusal for the first job of each size
that waits, where they counted one for every such job a host was open to.

## 6. What to watch after it rolls

Every 5 minutes for an hour: each host's load over its cores and its CPU and memory pressure;
`js_placement_refusals_total{host,reason}`; the queue wait at the 50th and 99th percentiles. The aim: hosts near their cores, not
over, while work waits, and no idle host while the queue holds a job it could run.
