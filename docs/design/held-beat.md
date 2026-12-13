# Poke the poller on submit, start on the held heartbeat

Design issue: komira-ai/jobscheduler#903. Goal: a job submitted while a host has room starts on that
host without waiting for a server tick or a heartbeat interval.

The first version of this design placed the job inside the submit call (item 1 below, as it was). It now
commits the job, pokes a placement poller and answers `queued`, always: the submit has one answer, the
placement has one place where an event asks for it, and a start an agent refuses is a job that is still
queued, never a submit that answered `placed` for a job that then did not start.

## Before

A submit committed the job as queued and answered. The tick's pass (`Shared::tick`, then
`Agents::place_jobs`) or a heartbeat's pass placed it, and the host learned of the start in the reply to
its next heartbeat (`starts_for`, `per_job.rs`). Submit to start took up to one tick plus one heartbeat
interval: up to 10 s with the defaults (`--tick 5s`, interval 5 s), up to 2 s at 1 s each.

## After

1. **Poke the poller.** `SubmitJob` commits the job as queued, pokes the server's placement poller
   (`poller::Poller::poke`) and answers the job as committed: `queued`, with no host, always. It reads
   no queue and runs no pass. The poller is a task the server starts with its tick loop and ends with
   it (`server::poll_loop`, `poller::poll`): it waits for a poke and runs the server's pass over the
   queued jobs (`Agents::place_jobs_if_changed`, below). The pass places as the tick's does: it claims the host's room
   in the store's own transaction (`place_claimed`), so it stays right with several servers, and one
   pass of a server runs at a time (`Agents::placing`), whoever runs it. A poke is one permit
   (`tokio::sync::Notify`): pokes that come while a pass runs, or before the poller first waits, are
   kept as one, and the pass after the last poke reads every commit made before it. Before the poke
   the submit tells the placer of its commit (`Agents::note_inserted`), so when nothing else wrote the
   job store since the last pass, the poked pass adds the job to the tables it read then instead of
   reading the four tables again. The submit never waits for that: while a pass holds those tables
   (it is reading them again), the submit tells the placer nothing and answers, and that pass or the
   next reads the job from the store. A retry of a job already recorded is answered with the job as it now
   is, in whatever state, and pokes too; its pass finds nothing new. The server in process
   (`in_process`, the simulation and test seam) spawns no task: its caller runs the poller's turn
   (`InProcess::poll`) after each request, and a poke it leaves waits for the next tick.

   A heartbeat that lists its jobs pokes the poller too (`Poller::poke_after_beat`), after the
   listing's commit, and runs no pass itself. Either poke brings the same pass
   (`Agents::place_jobs_if_changed`): skipped when nothing it depends on changed since the last pass,
   so a quiet fleet's beats cost no pass; and when all that changed is jobs queued since, which queue
   behind every job the last pass walked, a walk of those jobs alone, from where the last pass's walk
   ended (the hosts it held for the jobs that wait held still), so a submit behind a queue whose head
   waits costs a walk of its own job, not of the queue. A walk resumes so only within the 2 s slot of the
   last walk of the whole queue, the unit the held hosts' starts are counted in; past it the whole queue
   is walked again. A queued job's queue status, which the passes write, is no change: no
   placement reads it. The passes heartbeats bring are spaced, one at least 250 ms after the last began
   on the server's clock; a heartbeat's poke that comes sooner is answered when the 250 ms are over on that clock (the poller's real-time wait only says when to read the clock again, so a server whose clock a test moves by hand runs no further heartbeat pass until the test moves it, a submit pokes it or its tick runs)
   (the server in process, whose caller decides when a turn comes, runs it at its next turn). A
   submit's pass is not spaced. So
   placement has one place where an event asks for it, the poller. The tick keeps its own pass
   (`Agents::place_jobs`), a walk of the whole queue whatever changed, beside it: it is the only thing
   that notices what the clock alone changes (a refusal bar or a whole-host mark that ends, a retry's
   backoff, a cordon that lapses, the room a running job's curve leaves as it ages, the regain grace)
   and it covers a poller task that died. A placement a heartbeat made room for no longer
   rides on that heartbeat's own reply: it wakes the host's held heartbeat, or, for a host without
   held heartbeats, rides on its next one.
2. **Hold the heartbeat.** An agent that reports the hello capability `held-beat` is one whose session
   sends its next heartbeat at once after a reply that says `beat_now`. The server watches such a host's
   heartbeat from before it reads the store for the reply (`held_beat::Wakes::watch`), when the heartbeat's
   phase is `serving`: a draining, preparing or tainted host takes no new start, and a draining agent
   counts its drain in the waits it asks for, which a held reply would stretch. When the reply has
   nothing to send (no command, acknowledgement, taint acknowledgement or log credential), the route holds
   it open for the pool's heartbeat interval, at most 5 s, and answers it with `beat_now`; a beat that lists
   a job `starting` that a hold first saw so less than 2 s ago is held at most 200 ms instead
   (`held_beat::STARTING_HOLD`, `STARTING_WINDOW_MS`), so that start's `running` is not kept a whole hold.
   A host that polls dispatch takes its starts from the poll, never from this reply, so holding its
   beat delivers nothing and only keeps the agent's one heartbeat thread from reporting a start's
   `running`: such a beat that lists a job `starting` (however long it has been so) is paced instead
   (`held_beat::Starts::paced`), answered at once when no such beat of the host was answered in the
   last `STARTING_HOLD` (200 ms) and held for the rest of those 200 ms otherwise, and, answered at
   once or at the end of its spacing, its reply does not say `beat_now`, so the agent's next
   heartbeat leaves when its worker has news (the container runs, or the start ends).
   A reply that is
   not held but carries no command (only acknowledgements, which are answered once) says `beat_now` too,
   so the heartbeat after a job's end is held at once; a reply with a command, which is sent again until
   the agent acts on it, waits the interval, so a slow agent is not asked in a loop. Everything the
   beat reported was committed and counted before the hold.
3. **Wake on placement.** Every placement a pass commits wakes the watched heartbeat of its host
   (`JobStarts::placed`). The held reply's stops and starts are built again from the store over the
   listing the beat brought (`per_job::commands_now`) and the reply is answered at once with the start (or,
   for a job that books the whole host, with the allocation to prepare for). A wake that comes between the
   store read and the hold is kept, so none is lost. A wake that brings nothing to send holds on, except
   for a host that polls dispatch: its start went out on the poll, so the wake ends the hold, and the reply
   does not say `beat_now` (the agent beats again when its worker has news of the start).

Submit to start on an idle host is then one poke, one pass, one store read and one reply, with no tick
and no interval in it. What the poke adds to the time from the submit's commit to the placement is the
poller's wake: the poke, the poller task's turn on the runtime and its hop to the pool for blocking calls
(measured in the pull request that made the change, on a development machine, with the pass itself
unchanged). The submit's answer comes sooner, since the call no longer waits for a pass; a client that
wants to know where and when its job starts reads the job (`GetJob`) until it has left `queued`. The agent beats again as soon as a reply without a command reaches it, so while the host is
idle a heartbeat of it is waiting at the server nearly all the time. After a start (a reply with a command)
it waits the interval, so a job submitted to the same host within one interval of the last start waits for
that beat; an agent whose worker rings its bell ends that wait when the worker has taken the start
(`docs/design/start-latency.md`, third part; in the second part, when the start's container ran): its
heartbeat lists the start `starting`, is held for the short bound above, and a placement meanwhile is
answered on it at once. The start's `running` rides on the heartbeat after it.

## Compatibility

- The submit's answer is `queued` for every new job. A client that read `placed` and the host from the
  answer now reads the job afterwards. `SubmitJob`'s message is unchanged (`job`), and `queued` was
  already one of its answers (a job with another ahead of it, or no host with room), so a client of any
  release reads it; the clients in this repository and kbf's executor read the job after the submit
  whatever the answer said. A cancel that comes while the poller places the job is decided again on the
  placed row (`job_api::cancel::until_landed`), so a cancel right after a submit is never answered
  `state-write-failed` for that race.

- `beat_now` is an optional reply field, absent when false; an agent from before it ignores it. A server
  sends it, and holds a reply, only to an agent that reported `held-beat`, so an older agent, which waits
  the interval after every reply, never has its interval stretched. A newer agent with an older server
  never sees `beat_now` and waits the interval as before. Tested both ways in
  `crates/js-agent-wire/tests/previous_release_v0_1_208.rs`
  (`a_held_reply_reads_in_the_v0_1_208_structs_and_an_old_reply_is_not_held`).
- Servers upgrade before agents (the wire's rule); the order does not matter here.

## Failure modes

- **Several servers.** The wakes are the process's own. A placement made by another server than the one
  holding the host's heartbeat is delivered on the host's next heartbeat, at most one hold later.
- **Silence.** A held heartbeat is recorded when it arrives, and the next is sent as soon as its reply
  returns, so beats arrive at most one interval apart, as before; the grace is unchanged.
- **Connections.** A held heartbeat keeps its connection for up to the hold, so each host holds about
  one connection of `max_connections` (256 by default) at all times. A fleet that nears it raises
  `--max-connections` or gives agents their own port (`server.agent_listen`).
- **Stop.** A held reply ends within the hold (at most 5 s), inside the default `--drain-timeout` of
  10 s.
- **Store read fails while held.** The reply is answered as it was (empty, `beat_now`); the agent's next
  heartbeat, sent at once, is served in full and answers `state-write-failed` if the store still fails.
- **Reports during a hold.** A job's state change on the host reaches the server in the agent's next
  heartbeat, which leaves when the held reply returns: at most one hold later (200 ms for a beat that lists
  a young start), as it was at most one interval later before. For a host that polls dispatch, a beat with
  a start under way is answered at once unless another was answered less than 200 ms before.
