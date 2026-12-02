# A host that goes silent: one rule

**Tag: Accepted, partly built.** The owner accepted the rule. komira-ai/jobscheduler#1277, komira-ai/jobscheduler#1278 and komira-ai/jobscheduler#1280 merged as first written, and the change that follows them builds the rule: the server sends `L` and gates on it, and the agent counts the heard clock and stops every job at `A`. The last sections say what it builds and what is left for later. This note, `jobscheduler-design.md` and `crates/js-lease-server/src/job_loss.rs` state the same rule.

## Why one rule is needed

On 2026-11-27 two healthy build hosts lost their route to the server for over seven hours. Three pull requests each fixed part of what happened, and each relied on something another one removed. They merged as first written:

- **#1278.** The agent keeps its running jobs through any silence. Past `--silence-stop` (300 s) it only stops taking new work.
- **#1280.** The server ends the jobs of a host silent for `server.silence_limit` (10 minutes as it merged) as `LOST`, and the build service then runs them again. Its "why no job runs twice" relied on the agent stopping every job after 300 s of silence. #1278 removed that.
- **#1277.** The agent exits only on refusals an operator must fix, and hands its running jobs to the next process. It bounds a refusal that never clears by "`--silence-stop`, as for any unreachable server". #1278 removed that too.

Merged as they were, a host cut off for more than the limit went on running jobs that the server had ended and the build service has started elsewhere. That costs duplicate work, and a job with side effects (a deploy step) would run twice.

The rule below keeps what each pull request is for. It meets three principles set after that day's outages:

- **(a)** An answer the agent can parse proves the server alive, whatever its status.
- **(b)** Anything held while waiting has a limit that expires without the other side's help.
- **(c)** A layer that loses its neighbour keeps running work and stops taking new work.

It also carries out the owner's decision that **silence means lost**: the jobscheduler ends the jobs of a host that goes silent for good. That reverses question 25 of `jobscheduler-design.md` (option A, "silence ends nothing"); the question, section 6.3 and rows 5, 41 and 43 now point to this note.

## The rule

1. **The server ends the jobs of a silent host at one time: the silence limit `L`.** `L` defaults to 30 minutes and is counted from the host's last applied beat (`heard_at`). At `L`, every placed, starting and running job of the host ends `LOST` with cause `HOST_SILENT`. No job of a silent host ends earlier for its silence. The start timeout of a placed or starting job still ends it sooner (see "What this change builds and what is left": deferring that timeout is left).
2. **The agent stops every job it holds before `L`, so a job is never ended while its old copy can still run.** The agent counts from the same beat. At `A = L − S − 70 s` (`S` is the stop grace), it sends SIGTERM to every job at once. After one shared stop grace it kills all survivors in one sweep. The last container is gone 70 s before `L` by the agent's count, and at least 60 s before `L` by the server's.
3. **Until `A` the agent keeps running work. Past `--silence-stop` it takes no new work** (#1278 as written).
4. **A job the server has ended `LOST` is never run again by the server.** The build service starts it again under a new job id once it reads `LOST`. When the host comes back, every lost job it lists is told to stop, and its fence on disk is retired, so its start can never run again.

**Why the agent goes first.** In the other order the agent stops after `L`, so the build service starts a second copy while the first still runs. That order would be safe only if the re-run waited for the agent's bound, and the server cannot know that bound: it is a per-host flag that hosts run as high as two hours. With the agent first, the server's `L` is the only number, and the agent derives its own bound from it.

**Why (c) does not mean "keep running work for ever".** A running job is worth keeping only while its result can still be accepted. After `L` the server has ended the job and drops any result the host sends for it, so going on is waste and races the re-run. The agent therefore keeps running work through every silence the server will forgive, and stops it just before the server gives the job away. This is the limit (b) asks for.

### Two clocks in the agent

| Clock | Restarted by | Governs |
|---|---|---|
| **Alive** | Any answer whose body is a JSON object, whatever its status (#1278) | Only the intake bound `--silence-stop` |
| **Heard** | A 200 welcome or a 200 heartbeat | The job bound `A` |

The heard clock needs the stricter event because the server's `L` counts from `heard_at`, and only an applied hello or beat writes it. A refused beat (413, 422, 401, 503 `state-write-failed`) leaves `heard_at` where it was, so the server keeps counting. If the agent counted such answers, it would keep a job past the server's end.

Two details keep the clocks close:

- The server writes `heard_at` while it processes the beat, before the reply (held for at most 5 s), and the agent's request limit is 10 s. So the agent's count runs at most 10 s behind the server's. The margin covers this.
- A 200 for a beat whose sequence number is not newer (`Beat::Superseded`) writes nothing. The agent's beats carry increasing sequence numbers, so this happens only for a retried beat that another server already applied. Its `heard_at` is at most one request limit older, which the margin also covers.

The heard clock survives a restart of the agent process. The agent writes to its state root, at each heard beat:

- the wall-clock time;
- the last `L` it was told.

Within a process the age of the silence is the larger of the monotonic age and the wall-clock age; across a restart it is the wall-clock age. A suspended VM, a sleeping Mac or a clock set forward can only make the agent stop early, never late. A new process reads this record and applies the bound before its first hello, so a run it adopts past `A` is stopped. After a reboot the containers are already gone. A clock set back across a restart is not covered; the boot-time clock and boot id that would cover it are left (see "What this change builds and what is left").

### Where `L` comes from

- **The welcome carries `L`.** It goes in a new optional field, `silence_limit_ms`. The agent reports a new capability, `silence-bound`, in its hello, beside `start-fence`.
- **The server records what it promised.** It stores on the host's row the limit it sent and the epoch of that welcome. It ends a host's jobs for silence only at that stored limit, and only while that epoch is still the row's. So:
  - A host with an older agent, which never advertised the capability, keeps today's rule: nothing ends. That agent's own stop is a flag the server cannot read.
  - A later hello answered by an older server instance, whose welcome has no field, replaces the epoch. The gate is then off.
  - A changed `server.silence_limit` takes effect for a host at its next hello.
- **A welcome without the field** clears the agent's stored `L`. The agent then stops no running job for silence, and the server will end none.
- **A welcome whose limit leaves no positive `A`** (`S + 70 s ≥ L`) is refused, naming `--stop-grace`, the same way the agent refuses a grace that does not fit today. With `L` = 30 minutes this means a stop grace of 1730 s or more. Such hosts must lower the flag before the server sets a limit.
- **`--silence-stop` is never refused for this.** The agent uses `min(--silence-stop, A − 1 s)` as its intake bound and logs once if that clamps it. Hosts that run `--silence-stop` at 7200 s go on registering.

## Timeline: a host cut off at t = 0

`t = 0` is the host's last applied beat. The numbers are the defaults:

- grace 15 s;
- request limit 10 s;
- `--silence-stop` 300 s;
- `L` 30 min;
- the packaged crun unit's stop grace, 120 s, which gives `A = 1800 − 120 − 70 = 1610 s`.

Starts reach the agent on heartbeat replies and through the dispatch poll, and the cut-off cuts both.

### While the host is cut off

| Time | Agent: running jobs | Agent: new work | Server | Build service |
|---|---|---|---|---|
| 0 to 15 s | Run | Taken; none arrives | Nothing | Waits |
| 15 s (grace) | Run | Taken; none arrives | **The host is lost** in the design's sense: `GetJob` shows `host_silent_since_ms`, and placement skips the host. This ends no running job. A placed or starting job still ends at its start timeout | Waits. It can read that the job's host is silent |
| 300 s (`--silence-stop`) | Run. A create already under way finishes and runs | Refused `silence-stop`. Waiting starts end `failed_to_start` / `silence-stop` | Nothing | Waits |
| 26 min 50 s (`A`) | Fences retired on disk, then SIGTERM to every job at once. A create still under way is stopped as soon as it answers. Results (`killed` / `silence-stop`) are held in the state root | Refused | Nothing | Waits |
| 28 min 50 s (`A` + `S`) | Every survivor killed in one sweep. Nothing of the host's jobs runs. By the server's clock this is at most 29 min 00 s | Refused | Nothing | Waits |
| 30 min (`L`) | (none) | Refused | Each placed, starting and running job ends `LOST`, `lost_cause = HOST_SILENT`. The attempt is unchanged and the server does not retry it. Its allocation moves to releasing, not freed, so the host's room stays booked | Reads `LOST` (`js job wait` exits 13). Starts the job again under a new id on another host. Anything waiting on it (a CI step, a rollout place) is released |

### When the host returns

| Returns at | Agent | Server | Build service | Two copies? |
|---|---|---|---|---|
| **20 s** | A retry in its backoff is answered 200, and both clocks restart. Nothing was stopped or refused | Applies the beat. Starts and stops held for the host ride on this reply | Notices nothing but a short `host_silent_since_ms` | No |
| **10 minutes** | Running jobs still run. Results of jobs that ended during the silence go on this beat. Starts are taken again | Accepts the results. Waiting starts the agent ended arrive as `failed_to_start` / `silence-stop`: a host cause, retried by policy. A job whose start never reached the host ended at its start timeout (`start-timeout`) while the host was silent, and its stop rides on this reply | Gets real results, up to ten minutes late | No |
| **2 hours** | Its jobs were stopped at 26 min 50 s. On the first 200 it lists their held results | The jobs have been `LOST` since 30 min. Each held result is acknowledged and dropped. The listing confirms the containers gone, so the allocations are freed and the host takes work again. A lost job still listed as running gets a stop on every reply until it is gone, and its start is never sent again | Has run the jobs again since 30 min | No: the old copies ended by 29 min, the new ones started at 30 min |
| **Never** | (gone) | The jobs have been `LOST` since 30 min. The room stays booked until the provider reads the host absent or an operator retires it. `RetireHost` accepts a host whose only allocations are releasing under ended jobs (#1280) | Has run the jobs again since 30 min | No, while the agent was running (see below) |

**A return between `A` and `L`** (say at 28 minutes). The agent has stopped its jobs and reports `killed` / `silence-stop`, but the server has not ended them yet. The server reads a `killed` result with that detail as the host's end, not the job's own exit: the job ends `LOST` and the retry policy decides, as for any stop the agent made for its host's sake (`job-retry-and-completion-callback.md`). The listing confirms the containers gone, so a retry is placed only after the old copy has ended. The same happens when the agent's count started earlier than the server's: the agent missed the reply to a beat the server applied, and stopped its jobs while the server still counted the host as heard. A separate cause for this end, `AGENT_SILENCE_STOP`, is left (see below), so readers cannot yet tell it from other host-side ends.

So a job with a retry policy is retried by the server if its host returns at 28 minutes, and not if it returns at 31 minutes. In both cases the old copy has ended. Decision 3 below is about this difference.

## The one case with two copies

The agent counts the wall limit, and the agent stops jobs at `A`. If the agent process cannot run at all for longer than `A`, nothing on the host stops its containers. The containers outlive the agent (crun `KillMode=process`), and there is then **no bound from the scheduler**: not `A` and not the wall limit. A process that starts at all, even one in a crash loop, stops what is past `A` as soon as it reads its state root. So this case needs an agent that cannot start for 27 minutes or more on a host whose containers keep running.

For a build job the cost is duplicate work: the re-run has a new job id and a new upload key. A job with side effects needs the next section.

## A job with side effects

A deploy step, a publish, or anything else that changes the world outside its own outputs needs:

1. **The scheduler's order: the old copy ends before the job is reported lost.** The rule above gives this whenever the agent can run.
2. **No automatic re-run on `LOST` / `HOST_SILENT`.** Its client does not start such a job again by itself after a silence loss. It runs an observe job first, which reads what the old copy may already have done, as the build service already does for its appliers.
3. **A fence at the target.** The step writes under a token that only grows: the job id with its attempt, or a generation the client takes from the target before it submits. The target refuses a write with an older token. This is the only protection in the case above.

## The numbers and why they fit

| Number | Value | Set by | Must be | Why |
|---|---|---|---|---|
| Heartbeat interval | 5 s | Server (welcome) | Below the grace | Existing |
| Grace `G` | 15 s per pool (placement reads the longest of any pool) | Server | Below `--silence-stop` | Existing. The host reads lost for `GetJob` and placement. Ends nothing |
| Request limit | 10 s | Agent | Below the margin | Existing. The agent hears an applied beat at most 10 s after the server writes `heard_at` |
| `--silence-stop` `I` | 300 s, range 1 to 7200 s | Agent flag | Above `G` + `S` (checked today). Used as `min(I, A − 1 s)` | Existing value with #1278's meaning: intake only. A server restart costs a well agent 140 s plus the downtime (`lifecycle/silence.rs`) |
| Stop grace `S` | 10 s; 120 s in the packaged crun unit; flag allows up to 3600 s | Agent flag | `S < L − 70 s` | Existing. One shared grace for all jobs at `A`, not one grace per job |
| Margin | 70 s (`SILENCE_MARGIN`) | Constant | Above request limit + kill sweep | 10 s for the request limit and 60 s to kill and reap the survivors. Within a process the heard age is the larger of the monotonic age and the wall-clock age, so a pause or a clock jump forward only shortens it |
| Agent job bound `A` | `L − S − 70 s`: 1610 s with crun, 1720 s with the default `S` | Derived from the welcome | `0 < A < L` | Not a flag, so it cannot be set past `L` |
| Silence limit `L` | 30 min, config `server.silence_limit` | Server config file | 10 min to 7 days (refused at load, naming the key) | Six times `I` and twice the start timeout. Long enough that the outages of a normal week end nothing: a server restart, a deploy, a store failover, a lost switch port. Short enough that a client waiting on a dead host is released within half an hour, not never. The 7 day maximum is the wire's own range check. The 10 minute minimum keeps `A` above the default `I` at the packaged stop grace (600 − 120 − 70 = 410 s) |
| Start timeout | 900 s | Pool | Any | Existing. It still ends a placed or starting job of a silent host. Deferring it to `L` is left. A pool whose start timeout is above `L` ends its silent host's jobs at `L` |

`L` is the only new setting. `A` is derived from it.

#1280's hold-off after a boot (the server's count does not start before its own first pass after a boot or a failed pass) only moves the server's end later, so it keeps the order of rule 2. Its cost is the other way: a server or store outage longer than `A` stops running jobs that the server would still have taken back. They come back as `killed` / `silence-stop` and are retried as a host cause.

## What the owner decided

The owner accepted each recommendation below.

1. **Reverse question 25: silence ends a host's jobs, at `L` = 30 minutes.** Recommended: yes, as #1280 builds it, with the gate on the welcome's limit.
2. **The agent stops running jobs just before `L`, instead of never.** The cost: a cut-off, or a control-plane outage, longer than 27 minutes loses up to 27 minutes of each running job. A host whose agent missed the reply to its last applied beat may lose them a little earlier. The gain: no job runs twice while the agent can run. The alternative, never stopping while the server ends jobs anyway, runs two copies of every job of every host cut off for more than 30 minutes. Recommended: yes.
3. **Who runs a lost job again.** Under #1280 it is the client. The owner's earlier answer was "the retry policy then runs a job again". The server's retry places the next attempt only after the old allocation is freed (`js-sched-placer/src/jobs_retry.rs`). #1280 keeps that allocation releasing until the host returns, so a server retry would wait for the host. A client re-run gets a new job id, and with it a new fence. Recommended: the client, for jobs lost at `L`. The server's retry policy applies when the host returns before `L` (the 28-minute case above), through the `killed` / `silence-stop` result. Opening the server's retry at `L` would need a second live allocation per job, which is a separate design.
4. **Accept the one case with two copies**: an agent that cannot start for 27 minutes or more while its containers live on. Side-effect jobs rely on the client rule and the target fence above. Recommended: accept. File, as a separate change to the public interface, a fencing token a job can read: its job id and attempt as environment variables.
5. **A beat the server refuses does not count as heard.** A host that gets 413 or 401 for half an hour needs an operator or a deploy, and the server cannot tell it from a dead host without trusting a body it refused. Recommended: it does not count.

## What this change builds and what is left

komira-ai/jobscheduler#1277, #1278 and #1280 merged as first written. #1278 made the agent keep its running jobs and refuse new work past `--silence-stop`. #1280 made the server end a silent host's jobs `LOST` at `server.silence_limit`. #1277 made the agent end only on refusals an operator must fix. This change makes the rule above true.

### Built

**The wire** (`js-agent-wire`).
- The optional welcome field `silence_limit_ms`, skipped when absent and range-checked by `Welcome::validate` (10 minutes to 7 days).
- The capability constant `silence-bound` (`SILENCE_BOUND_CAPABILITY`).
- Tests that each side reads the other's body: the previous agent reads a welcome that has the field, and this agent reads one without it.

**The server** (`js-lease-server`, `js-registry`).
- The welcome carries `server.silence_limit` to an agent that reported `silence-bound`, and to no other.
- The host's row stores the limit sent and the epoch of that welcome. The job pass ends a host's jobs for silence only at that limit, and only while that epoch is still the row's. A host whose agent never reported the capability keeps today's rule: nothing ends.
- `server.silence_limit` defaults to 30 minutes. A value below 10 minutes or above 7 days is refused at load, naming the key.

**The agent** (`js-agent`).
- The heard clock, restarted only by a 200 welcome or a 200 heartbeat. The alive clock keeps restarting on any JSON answer and governs only intake.
- At `A = L − S − 70 s` the agent retires the fence of, and stops, every job it holds (running, waiting to start and creating) at once: SIGTERM to all, one shared stop grace, then a kill sweep of the survivors. Results are `killed` with the detail `silence-stop`, or `failed_to_start` for a job that had not started.
- A create under way at `A` is stopped as soon as it answers.
- The intake bound is `min(--silence-stop, A − 1 s)`, logged once when it clamps.
- A welcome whose limit leaves no positive `A` is refused, naming `--stop-grace`. A welcome without the field clears the limit, and no running job is stopped for silence.
- The heard time and the last `L` are persisted in the state root and applied before the first hello of a new process.
- The hello reports `silence-bound` wherever it reports `start-fence`.

### Left for later

- **The boot-time clock and boot id** in the heard record. This change uses the wall clock: within a process the larger of the monotonic and wall-clock age, across a restart the wall-clock age.
- **Tearing a creating container down before its process starts.** This change stops it as soon as its create answers.
- **Deferring the start timeout of a silent host's jobs** to `L`. Today `job_expiry` still ends a placed or starting job at its start timeout, whether or not its host is silent. Section 3.2 and row 43 of the design say so.
- **The cause `AGENT_SILENCE_STOP`.** A `killed` / `silence-stop` result still ends the job `LOST` through the retry policy, as it does today.
- **The conformance scenario `SilenceKeepsRunningLeases` bounds.** The scenario still asserts that a running lease runs through the silence; the new assertions (running at `A − 1 ms`, gone by `A + S + 60 s`) are not written.
- **#1277's restart-loop tests**: a 401 to every hello across several restarts with a running job, and a `--drain-wait` shorter than the stop grace.

## Merge order

| | Server before this change | Server with this change |
|---|---|---|
| **Agent before this change** | Two copies: the server ends the jobs at its limit with no gate, and the agent keeps them running | No capability, so nothing ends for silence; the agent keeps its own 300 s intake bound and its running jobs |
| **Agent with this change** | Two copies, as in the cell to its left: the welcome carries no limit, so the agent stops no running job, and the server still ends the jobs at its limit | The rule of this note |

Main before this change was the top left cell: #1280 ended jobs at `L` with no capability gate, and #1278 kept them running. Only the bottom right cell is safe, and no mixed cell is worse than that main. So the server rolls first: the gate makes its side safe beside any agent, and each agent that then rolls gets the limit at its next hello.

This change edits `jobscheduler-design.md`, `agent-wire.md`, `configuration.md`, `multi-instance.md` and the generated `docs/report/jobscheduler.html`. A pull request that merges later resolves those files and regenerates the report.
