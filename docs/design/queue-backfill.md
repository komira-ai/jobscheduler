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

- **What a job is offered.** Every host no job ahead of it holds, and each held host it can take without delaying the job held
  there (`QueueBackfill::takes_held`). On a held host whose CPU the walk judges by its sum under `--placement-curves on`, and
  whose memory it judges by its sum too (or holds to no memory capacity), the held job's CPU curve, held to the host's cores, is
  in the host's CPU sum from its start, and its memory curve in the host's memory sum from its start (`Engine::hold_for`), for the
  rest of the walk: a job behind it is offered the host, and the placement's own fit decides, beside the running jobs and the
  held job at once. It takes the host when its curves fit those sums at every point above 0, whether it ends before the start or
  runs past it and leaves the held job room, and whether or not the walk can tell its end; one whose curve meets the held job's
  over the cores or the memory is refused there as `cpu-curve` or `memory-curve`. On any other held host (one whose memory the
  room judges by the flat bookings, and the start-0 holds of a walk that cannot tell starts) a job is offered the host only when
  all it uses ends by the start held there.
- **What a job that waits holds.** On the hosts it could run on that no job ahead of it holds, the start the walk can tell on
  each: on a host that books by curve under `--placement-curves on` and has room for the job now on every axis but its CPU and its
  memory curve (its disk and GPUs, and no host port it declares held there), the first moment from now, to the millisecond and
  with no cap of 128 s, at which its CPU curve fits at every point of it above 0 against the host's sum of the running jobs' curves
  at their own ages (`HostTable::earliest`) and, on a host whose memory the walk judges by curve, its memory curve fits the host's
  memory sum the same way (`HostCharge::earliest`), both at that moment (`Engine::start_on`): the first start the fit test would
  accept, not the later of the two earliest starts, since one sum can fit again only after the other has stopped fitting. A job
  that fits from no start, even with every job ended, has none. The job holds the
  host with the earliest start, at that start (the first host in the walk's order on a tie).
  - When no host has a start but some curve host could run it (its memory or a port keeps it off every one now), it holds the
    first of those alone, at start 0, which takes no job behind it: the host drains for it.
  - When no curve host could run it, it holds every host it could run on at start 0: the order before backfill. Under
    `--placement-curves off` and `shadow` no host has a table, so the walk decides exactly as it did before backfill.
- **Which jobs hold.** A job with a start holds only when no host it could use is held yet for a job ahead of it; behind one it
  waits its turn and holds nothing. So a few large jobs that wait hold a few hosts, and the small jobs behind them still find the
  others. A job with no start holds what it could use, behind another or not, as before.
- **When a job ends,** for a held host the walk does not judge by its sums. The end, in milliseconds from its start, of the last
  point above 0 of its CPU curve and of its memory curve, whichever is later; the curves are its class's at age 0, the same a
  placement adds to the host's sums, and so are read as the fit test reads them. Every kept run of its class had ended by then,
  however long the runs lasted. A job that named its CPU or memory, or whose class kept no run for its CPU curve or none for its
  memory curve (or whose memory chain ends at a class that kept no run but measured a memory figure,
  [curve-sum.md](curve-sum.md), section 3), has no end the walk can tell, and never uses such a held host.
- **A resumed walk holds again.** A pass that resumes the last walk (`jobs_resume`) builds its hosts' sums again at its own time,
  so it holds each host the last walk held again for the same job, from the start those sums tell for it there (start 0 on a
  curve host where they tell none), with its terms in them (`Engine::hold_again`): a job behind is judged beside the held job
  where it is expected to start now, not where it was expected to start when the last walk ran.
- **Equal sizes keep their order.** A job the same size as one that waited before it in the walk (the same request but for its
  key, booking, network, host ports, isolation, bars, wall limit, CPU curve and end) is offered no host, so it waits without a
  round: it would fit nowhere the other did not. This bounds the look-ahead by construction: a walk runs at most one round per job it places and one per size
  that waits, however long the queue, and holds at most as many hosts as it walks.

Both placement checks still run for every job a walk offers a host, held or not: the CPU curve at every point of it above 0 and the memory
(`Engine::try_job`). Nothing about how many threads a job runs changes.

## 4. Where we differ from Slurm, and why

- **A job behind a reservation is judged by the sum, not by its end.** Slurm starts a job on held resources only if it ends
  before the reservation starts. Here the held job's curves are in the host's sums from its start, and a job behind it is placed
  there when it fits them, as any placement fits a host: one that runs past the start and leaves the held job room at every moment
  both run takes the host too, so the start held is kept and the room beside it is used.
- **Starts and ends come from curves, not time limits.** Slurm reads a running job's end as its time limit. The placer has each
  class's CPU and memory curves, which say when the class's runs ended, so a start is the moment the curves free room and an end is
  the moment every run had ended, each to the millisecond and however far ahead. A start is estimated again at every pass, from the
  hosts as they are then.
- **A memory start is estimated like a CPU start,** on a host whose memory the walk judges by curve. A job whose memory fits no
  start has none (it is held closed when it is the only kind of host left).
- **One reservation per set of hosts, not one per job.** Slurm reserves for every pending job it tests, up to
  `bf_max_job_test`. Here a job with a start holds only when nothing it could use is held for a job ahead of it: were every large
  job to hold a host, a few compiles would hold every host again and the small jobs behind them would wait as before. A large job
  behind another large job is placed when the one ahead of it places and it is first to wait for its hosts.
- **No reservation outlives the walk.** Nothing is stored, marked or drained: each pass holds again (section 8 row 17 of
  [jobscheduler-design.md](jobscheduler-design.md) holds). Whole-host jobs keep their marks and their own backfill
  ([whole-node.md](whole-node.md), section 4).

## 5. Compatibility

Nothing stored or sent changes: the holds live for one walk. A server updated beside an older one places the same jobs by the same
two checks; it only offers more of the queue a host. A held job's terms are in the sums a walk judges by, not in those `/metrics`
and the stored predictions read. A job the same size as one that waited is offered no host, as before
backfill, when the waiting job closed every host it could use: it books no refusal, and its operation is numbered as before.

## 6. What to watch after it rolls

Every 5 minutes for an hour: each host's load over its cores and its CPU and memory pressure;
`js_placement_refusals_total{host,reason}`; the queue wait at the 50th and 99th percentiles. The aim: hosts near their cores, not
over, while work waits, and no idle host while the queue holds a job it could run.
