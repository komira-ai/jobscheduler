# The simulation cell: writing, running and reading a scenario

`js-sim-cell` tests the scheduler's behaviour without hosts: the real server, with its job
service, runs under a deterministic kernel beside many fake agents and a client driver, and a set of
invariants is checked after every step. A scenario is a short builder chain that reads top
to bottom. This page is for someone who has not seen the cell: what it is, how to run a
scenario, how to sweep it over many seeds, what keeps a seed replayable, how to write one,
what each invariant means, how to read a failure, when a golden hash may move, what the
cell does not model, and which rows of section 8 of `docs/design/jobscheduler-design.md` a
scenario covers today.

`crates/js-sim-cell/tests/docs.rs` holds this page to the crate: it fails when an
invariant, a test file of the crate, a scenario named in the section 8 table, or the
example below no longer matches the code.

## What it is

One run of the cell is one seed of one scenario. The pieces, and how they talk:

```text
  client driver (JobFront)
      |  calls at exact virtual times, never dropped
      v
  server node                  bus                    agent nodes
  (the real server  <-- drop, delay, partition -->    h000, h001, ...
   and its job service)                               (FakeAgent behind the real wire)

  kernel (js_sim::Sim): the virtual clock, the event queue and the bus, all from the seed
  checker: the step invariants after every step; the end invariants once the run is quiet
```

The kernel (`js_sim`) owns the only clock and the only random source, both from the seed.
Each event it takes (a message delivered, a timer, a partition) goes to one node. The
server node and the agent nodes exchange one HTTP call as a request and its answer
(`js_sim_cell::Msg`). The client driver is not a node: the cell's run loop polls it at the
virtual times it asks for, and its calls go straight to the server's job service router (a
path under `/v1/jobs`). After
every kernel step, every poll and every action, the cell gathers what changed into its
observations and the checker tests the step invariants over them; at the end of the
scenario it tests the end invariants.

What is real, the production code as it runs in the server:

- the server's request handlers: the agent router and the client router of
  `js-lease-server`, built with its `in-process` feature, configured by the server's own
  command-line parser from a `ServerSpec`;
- the registry (`js-registry`): registration through the real hello and its limiter, loss
  after the grace, forgetting after the lost retention;
- the store the server keeps its host bindings and scaler's records in
  (`--store`, `server.store` for an elastic pool's server): by default a SQLite file in
  the server's directory, with `--allow-sqlite-store`, or a Postgres database of its own
  for each server node with the crate's `postgres` feature (`Store`,
  `ServerSpec::store`, `Scenario::over_store`), opened by the server from the store file
  and nothing else. A restart opens the same store; the cell reads it only while the
  server is down (`ServerNode::stored`), to check what a stop left in it;
- the scaler and placement, as the server's tick runs them every 5 s of virtual time. The
  cell's pool is one whose hosts register themselves, unless it is an elastic pool
  (`ServerSpec::elastic_pool`): then the server reads a configuration file whose one pool
  launches its machines through the scaler, on an elastic fake cloud (below), with the
  scaler's acquire ids, and so its machines' names, drawn from the seed;
- the wire's types and their checks (`js-agent-wire`): each agent builds the hello and
  heartbeat bodies a real agent builds and checks every answer with the wire's own
  `validate()`;
- the job service: its HTTP/JSON gateway (`--job-listen`, reached in process, never
  bound), its job and allocation tables (`js-jobs`, the SQLite store beside the lease
  file), the per-job heartbeat and the job pass of the tick, placing as `js-sched`
  (the server's only placement, which takes a host by its `arch`; no `--placement` flag is
  passed). The tables stamp their rows with the
  cell's clock and mint their allocation ids from js-jobs's scripted source over ids drawn
  from the seed, both given through the server's in-process seam, so a job run replays
  from its seed too.

What is simulated:

- the wire: the kernel's bus carries each request and each answer as one message. A
  dropped message is a connection reset, a delay is a slow network and a partition is a
  cut link. Duplication and reordering are off unless a scenario turns them on.
- the agents: the conformance suite's in-process agent (`FakeAgent`) behind the real
  wire, the agent a cell runs by the hundred. A group of hosts can say the previous
  release's hello (`Scenario::hosts_as(pool, count, AgentProfile::PreviousRelease)`, `AgentProfile`: the wire is
  unchanged, so the hello's version and capabilities are what differ). It runs nothing; a run ends by itself after
  the time its `Work` names. A host can instead run the real agent lifecycle of
  `js-agent` (`Scenario::real_hosts`, `AgentKind::Real`) over an in-memory container
  runtime (`js_conformance::agent::memory`), behind the same wire and session code: its
  heartbeats are built by the lifecycle and every reply is handed to it, and its runs end
  the same way. It is for a handful of hosts, since it writes its held list to disk at
  every step, and the agreement family holds the fake to it. A real agent's hello reports
  `silence-bound`, a fake agent's does not: the real lifecycle counts the server's silence
  from its last 200 welcome or heartbeat answer, takes the limit each welcome carries, and
  stops every job it holds a stop grace and 70 s before that limit; a fake agent stops no job
  for silence, so a server ends none of its jobs for it.
- time: virtual. The server reads a manual clock that the node sets to the kernel's time
  before every input. Usage recording, whose store reads the system's clock, is off.
- the client: `JobFront` submits each unit of `Work` as a job (`SubmitJob` under an id of
  its own, `sim-job-<n>`, then `GetJob` until it is terminal, `GetResult`, and `CancelJob`
  for a cancel or a give-up) and reports what it hears as client events. Its calls are
  never dropped, delayed or reordered. A `JobFront` made with a `LostAnswer` switch
  (`JobFront::losing_answers`) loses the answer to its next submit once the action
  `lose_submit_answer` throws the switch, and submits again under the same job id: a lost
  answer is the client's own fault, not the bus's. A `JobFront` made by
  `JobFront::rerunning_lost` does what the build service does with a lost job: when a job
  reads lost (or unknown) it reports no end for the item and submits the work again under
  a new id, `sim-job-<n>-run-<k>`, at its next poll. A `Work` that asks for `.retry(n)` (or
  `.retry_with_backoff(n, initial, longest)`) submits `spec.retry`, and one that asks for
  `.callback()` (or `.callback_for(deadline)`) submits `spec.callback` with the URL
  `https://receiver.example/sim/<job id>` and a fixed 32-byte key; a work with neither is
  submitted as it always was. The cell's server takes both, as a shipped
  server does, and a job
  waiting for its next attempt reads `queued`, so the item keeps polling and ends only at the
  job's final state.
- the callback receiver: the cell's own, not a server. After each tick the server node has the
  server deliver every due callback to it (`InProcess::deliver_callback`, as the instance
  `sim-server`; no thread and no socket), and it answers 2xx unless the action
  `callback_receiver_down(lasting)` switched it down, when it answers a failed try until
  `lasting` has passed. It belongs to the node, so a restart of the server does not lose it.
  Each call is kept as an observation (`CallbackCall`: the job, the webhook id, when, the
  answer, whether the job's row had ended and the state it was in, read from the store at the
  call) and written into the trace as `callback <job> <answer> ended=<bool>`. The action
  `claim_callbacks_and_vanish()` has a second instance (`sim-server-2`) claim every due callback
  and never answer, as an instance that dies holding its claims: the claims lapse after 30 s and
  the cell's server delivers them then. Each job's attempt number is read with its state
  (`AttemptRead`: the job, when, the attempt and the most the job asked for, 1 without a
  policy), and written into the trace as `attempt <job> <n>` only for a job that asked for more
  than one.
- the per-job agents: each fake agent reports the per-job capability in its hello and speaks the per-job messages with a second `FakeAgent`, keyed
  by job id, as their engine: a start of a job it holds is a repeat, a stop of a job it
  does not hold retires the id, each result rides in every heartbeat until an answer
  acknowledges it, and each retired id until an answer acknowledges it. A real agent's
  node speaks them too, with the lifecycle of `js-agent` as the engine (`held_jobs`,
  `retired_jobs`, `JobStart`, `JobStop`), and writes the same ledger entries and counters.
- an elastic pool's cloud: the elastic fake (`js-elastic-fake`), its clock advanced to the
  virtual time of every input of the server, behind a recording wrapper the scaler is
  handed, which forwards every call and writes down each acquire, release and list with
  its arguments, its answer and the virtual time of its step (`CloudCall`). Each machine
  the scaler launches boots into a fake agent node (`m000`, `m001`, ... in launch order)
  the cloud's boot time later, its host id read from the launch payload
  (`ElasticFake::user_data`); a machine the cloud releases, preempts or drops has its
  agent killed in the same step. The wrapper sends no reclaim notices: the server reads
  such a stream on a thread of its own, which would act at a moment of real time.

The crate keeps the kernel's rules: no clock, no random source and no hashed collection,
so a run replays from its seed. The crate doc of `js-sim-cell` says the same at more
length; the kernel itself is described in the crate doc of `js-sim`, and
`crates/js-sim/tests/toy_counter.rs` is the smallest world it runs.

## Run one

CI runs every test binary of the cell on each pull request, under coverage in the
`coverage-shard` jobs, every store scenario over SQLite. The `test` job, in five shards
(`cargo nextest run --workspace --locked --no-fail-fast --cargo-profile dev --partition slice:<k>/5`),
leaves out the four longest binaries
(`faults`, `smoke`, `replay` and `whole_host_prepare`), which
`required-features = ["slow-families"]` in the crate's `Cargo.toml` gates; the runs that start
after a merge to main (the release's `unit-tests`, and the beta stage), the `coverage-shard`
jobs and the `coverage` job (which rebuilds the instrumented test binaries for its
report) build them with `--features js-sim-cell/slow-families`, so a red result there fails the
release run and `release-red` reports it. The Postgres cases are built only with the crate's `postgres`
feature, and the `state-postgres` job runs them against its Postgres service
(`cargo test -p js-sim-cell --features js-sim-cell/postgres --locked --test store --test server`);
they need the server `KBF_TEST_POSTGRES_URL` names and fail, never skip, without it. Where
you build, one family runs with:

```sh ignore (runs a cargo test of this workspace; cargo is not on the docs tool path)
cargo test -p js-sim-cell --features slow-families --test smoke
```

and one scenario of it by its test name:

```sh ignore (runs one cargo test of this workspace; cargo is not on the docs tool path)
cargo test -p js-sim-cell --features slow-families --test smoke -- a_partition_of_ten_agents_that_heals_settles_every_run --exact
```

A run is a function of (scenario, seed). A scenario runs seeds `0..n` in order
(`Scenario::run_seeds`), each in a cell of its own, and stops at the first failure, so the
same command on the same code fails at the same seed with the same trace hash. The pull
request tests run a few seeds of each scenario; [Sweep many seeds](#sweep-many-seeds) runs
the smoke family over thousands more.

The largest scenarios run their seeds on several threads of the test's own:
`run_seed_range_on_threads(build, seeds, threads)` takes a function that builds the
scenario (a scenario holds `Rc`s, so it is built and run on one thread, and each thread
calls `build` for itself) and answers what `build().run_seed_range(seeds)` answers: the
runs in seed order, the failure of the lowest failing seed, and the witnesses judged over
every seed of the range, not over a thread's share. The threads take seeds from one
counter, lowest first, so one slow seed does not hold up a thread's share; a thread count
of none is one, more than the seeds is as many as the seeds, and one thread runs the seeds
on the calling thread. Unlike the sequential run, it does not stop at the first failure:
every seed of the range runs. `try_run_seed_range_on_threads` returns the failure instead
of panicking. A test that runs its seeds this way is named in `.config/nextest.toml`
with `threads-required = 4`, so that nextest gives it four of a shard's slots and starts no
other test beside it that would crowd them out.

Each file directly under `crates/js-sim-cell/tests/` is one test binary. Files in the
subdirectories (`cell/`, `agent/`, `invariants/`) are shared code that a binary includes
with `#[path = ...]`; they are not binaries of their own.

| binary | file | what it holds |
|---|---|---|
| `smoke` | `tests/smoke.rs` | The smoke family: a hundred hosts settling four hundred runs, a lossy agent wire, and a partition of ten agents that heals; and the two negative cases of the per-job agents: agents that drop an unacknowledged result fail `result-kept-until-acknowledged`, and agents that relaunch a repeated job start fail `at-most-one-launch`, each with its correct twin. The scenarios are in `tests/cell/burst.rs`, `tests/cell/lossy_wire.rs` and `tests/cell/partition.rs`. |
| `sweep` | `tests/sweep.rs` | The smoke family over the seeds its flags name, one shard of a sweep; it has no harness, and a plain `cargo test` runs it with no flag, so it runs no seed ([Sweep many seeds](#sweep-many-seeds)). |
| `seed_range` | `tests/seed_range.rs` | `Scenario::run_seed_range` and the sweep, each shown to fail when it should: the seeds a range runs, a failing seed and its report in the panic, the shards of a sweep, flags that do not fit together, a run that is not a sweep, and each kind of failure printed with the command that replays it. |
| `job_front` | `tests/job_front.rs` | The job front, driven through a scripted client port: each answer of the job service mapped to its event, the submit's body (a whole host, or the work's own cpu and memory and wall limit), and what a cancel and a give-up do at each stage; and the front that runs a lost job again under a new job id, and the item a job id names. |
| `jobs` | `tests/jobs.rs` | The job scenario family, each over sixteen seeds over the job front: a submit whose answer the client lost, sent again under the same job id (row 1); a host silent before it lists a job's start, which the start timeout ends (rows 35 and 43); a job cancelled before its host lists the start (row 38); the headline over jobs (twenty hosts, forty jobs, four agents cut off and two killed mid-job and replaced: the two-hundred-host headline at a tenth of its size, since every pull request runs it); a restart of the server with jobs in flight (rows 3 and 36); and a host cut off from the server for one second more than the silence limit (ten minutes) while it runs a job, whose agent stops the job before the server ends it lost and the client runs it again under a new job id, with `one-running-job-per-item` holding at every step (no row). The headline is in `tests/cell/jobs_headline.rs`. |
| `job_retry` | `tests/job_retry.rs` | Retry and completion callbacks in the cell, on the real server: a job whose first attempt is lost is retried with its item still waiting and succeeds, its callback made once after the last attempt; a job whose attempts run out ends lost; a job without a policy is requeued as the same job when its attempt is lost, at once, and its callback comes once (the farm's requeue, [design/queue-place.md](design/queue-place.md), section 4); a start the agent refuses with a code of the host's is retried on another host, one refused on every attempt ends failed to start after its last, and one refused with a code of the job's (`invalid-job`) ends at its first; a receiver switched down is tried again with one webhook id until it answers, across a restart of the server; and a second instance that claims the due callbacks and vanishes, after which the cell's server delivers them once the claims lapse. |
| `retry` | `tests/retry.rs` | The retry family, each over eight seeds over the job front, on the real server: a crash between an attempt's end and its retry (`restart_between_attempts`: the server stopped while an agent holds the result of a refused start, one retry after the restart, witness `result_resent`); a whole-host attempt lost while it runs and tried again with its failed prepares counted again from zero (`whole_host_retry`); a retried job's callback once, after its last attempt, at each final state (`one_callback_after_retries_are_exhausted`); callbacks due while the server is down, delivered after it restarts (`restart_with_due_callbacks`); a cancel racing a retry (`a_cancel_racing_a_retry_starts_no_attempt_after_it`); a late result of an earlier attempt, answered stale (`a_late_result_of_an_earlier_attempt_is_stale`); and a callback claimed by a second instance that vanished, delivered once the claim lapsed (`a_lapsed_callback_claim_is_delivered_by_another_instance`). Two negative cases: agents that forget an unacknowledged result fail the restart between attempts, and the run of a retried job, changed in one place, is flagged by each of `attempts-bounded`, `one-attempt-at-a-time` and `callback-after-the-final-end`. The scenarios are in `tests/cell/retry.rs`. |
| `job_actions` | `tests/job_actions.rs` | The machinery the job scenario family added, on the real server: the job front's lost-answer switch and the action that throws it, and the action that kills agents running listed jobs and replaces them. |
| `broken_agent` | `tests/broken_agent.rs` | The negative cases of the harness: agents that lack a behaviour the server relies on must fail a named invariant, and correct agents must pass with the witness held. |
| `faults` | `tests/faults.rs` | The fault family: agents that die and return, agents killed for good, a 30 s partition that heals, a lossy wire, a silent host holding a job it never listed, a start after its stop, a restart of the server, and a forgotten host seated again, each over sixteen seeds; three negative cases with defective agents. |
| `scale` | `tests/scale.rs` | The scale family: one scenario, `cpu_host` hosts beating every 30 s and jobs of a quarter of a host, at two sizes. Fifty hosts and five hundred jobs run in every pull request; two thousand hosts and twenty thousand jobs (about 100 minutes of CPU in a release build, `#[ignore]`) run nightly in `sim-sweep.yml`. Each states upper bounds, derived from the algorithm, on what the run asked of the server (`Load`: heartbeats and hellos answered, client reads, changes read in the job tables), that every job holds one allocation with an id of its own, and that none failed to start; a client that reads each job once per host is shown to fail the read bound. The store commits and engine passes themselves are not counted: the server exposes no count of either. |
| `fault_actions` | `tests/fault_actions.rs` | The machinery the fault family added: a restart of the server (refused, down, and up again), an agent killed for good, the count of a cut agent's unlisted run, and `Expect::launched_on`. |
| `builder` | `tests/builder.rs` | The scenario builder, shown to fail when it should: a witness no seed satisfies, an expectation not met, a violation and its report, an action at its virtual time, the seeds in order, a fault that never ends, hosts of an unknown pool, and a client call the bus's faults never reach. |
| `server` | `tests/server.rs` | The real server with fake agents in the cell, driven through the `Cell` API directly: registration, loss and forgetting, a job made through the job service's router on the real wire; and the store: the `--store` file the cell writes and the server takes, a host joined by its certificate, a read of the store while the server is down, a second server refused on the store of a running one, and, with the `postgres` feature, a run's database dropped when the run ends. |
| `agent` | `tests/agent.rs` | The agent node against a scripted stand-in for the server, its side of the whole-host handshake included. |
| `real_agent` | `tests/real_agent.rs` | The real agent node (the lifecycle of `js-agent` over the in-memory runtime) against the same scripted stand-in. |
| `agreement` | `tests/agreement.rs` | The agreement family: each scenario run with every agent fake and again with every agent real, and the client's outcome of every item compared seed by seed. |
| `invariants` | `tests/invariants.rs` | Each invariant over hand-built observations, with negative cases it must flag and correct siblings it must not. |
| `whole_host` | `tests/whole_host.rs` | The whole-host family: fifty whole-host jobs over twenty hosts, and the negative cases of `held-means-ready` (an agent that reports ready for another allocation) and `drain-kills-nothing` (a stop of a job on a host the listing sets aside) on a history the real cell made. The scenario is in `tests/cell/whole_host.rs`. |
| `whole_host_faults` | `tests/whole_host_faults.rs` | The whole-host fault family: a drain behind busy hosts, a cancelled whole-host job (queued, and marked), and a placed job whose agent restarts, each over sixteen seeds. The scenarios are in `tests/cell/whole_host_faults.rs` and `tests/cell/whole_host_cancel.rs`. |
| `whole_host_prepare` | `tests/whole_host_prepare.rs` | The whole-host prepare family, each over sixteen seeds: a silent host that fails the prepare at the server's deadline and the job that goes to another host, a silent host left out of the retry for the back-off, a job that fails to start after three silent prepares, a refusal for each reason of the wire (a `host-unsafe` refusal taints the host, and the job still goes to another host), a job refused `host-unsafe` on the first of two hosts that is placed on the second, a ready report racing the deadline's sweep across thirteen preparation times, an agent that restarts while its host is committed, a restart that moves the prepare deadline, and a cancel while the host prepares or is silent. The scenarios are in `tests/cell/whole_host_prepare.rs`. |
| `whole_host_parts` | `tests/whole_host_parts.rs` | The parts of the whole-host machinery, each shown to work and to fail: whole-host jobs placed in turn on one host, the record of a client cancel, the whole-host expectations (at the end and at a virtual time), the expectations over a job's placements and launches (`jobs_placed_again`, `kept_off_a_failed_host`, `no_job_launched`) and `marks_held`, the action that cancels a job when it is placed, a host that refuses as unsafe and is not serving at the end, and the server spec's class, job service address and architecture, and that no placement flag is passed. |
| `usage` | `tests/usage.rs` | The usage history family: the usage rows the server writes for the allocations it freed, read through `GET /v1/usage` once a scenario has settled, against what the cell read freed. A clean scenario (twenty-two ordinary and whole-host jobs, two cancelled, a restart of the server between) holds both usage invariants, and the same scenario with `UsageReadFault` applied to the rows the cell read (a lost, a doubled and a mis-written row) fails exactly the invariant that names it; a server that is down at the end has no usage read and no violation. |
| `cordon` | `tests/cordon.rs` | The cordon family: an operator cordons the host of a running job (`POST /v1/hosts/{id}:cordon`, through the job service's router); the job runs to its end there, twelve more jobs are all placed on the other host, a cancel the client asks for ends its job cancelled, and a restart of the server keeps the cordon until the uncordon. The calls the cell makes, and what it writes down of them, are shown on a cell of its own. |
| `skew` | `tests/skew.rs` | The version-skew family: a fleet of hosts whose agents say the previous release's (v0.1.213) hello beside hosts of this release (`Scenario::hosts_as(pool, count, AgentProfile::PreviousRelease)`, `AgentProfile`) runs ordinary and whole-host jobs to the end; every previous-release agent is upgraded one by one (`upgrade_agents`) while jobs run; a hello the server refuses (protocol majors 2 to 3) fails the same kind of scenario; and the profile's hello is held to the recording of the previous release field by field. |
| `elastic` | `tests/elastic.rs` | The elastic family: the demand of a hundred queued whole-host jobs scales an empty pool of at most forty machines up and back to none, billed as EC2 bills and as Lambda bills, each over two seeds; and cells driven by hand: a machine that boots from its launch payload, the recording wrapper's times, a pool that does not join, machines the cloud drops or preempts, a foreign machine, the operator's brake reset, and an acquire armed to crash the server (down from the tick of that acquire until a restart, after which no second acquire is made). The scenarios are in `tests/cell/elastic.rs`. |
| `elastic_faults` | `tests/elastic_faults.rs` | The elastic fault family: the cloud loses the first acquire's answer (the call landed, or did not), denies launches, refuses them for capacity, answers 429 for five minutes, holds two machines that are not the scheduler's under a quota, preempts a machine mid-run, lags 60 s in its list, and boots machines that never join until three boot failures trip the brake and the operator resets it through the server's route, each over sixteen seeds; and two negative cases, a cloud that refuses every release (`launched-machines-settle` names the machine) and a hand-built record of a pool that ignores its brake (`no-acquire-while-plan-only`). The scenarios are in `tests/cell/elastic_faults.rs`. |
| `elastic_fault_actions` | `tests/elastic_fault_actions.rs` | The machinery the elastic fault family added: each action that scripts the cloud, sets its knobs, preempts, drops or adds a machine, switches whether machines join or resets the brake by the route, shown to change what it says; `Expect::pool_tripped` and `Expect::machines_launched`; and the cloud's counts in the cell's total. |
| `failover` | `tests/failover.rs` | The failover family: a pool that places over an ordered list of machine providers (`ServerSpec::ordered`: a `static` provider of registered hosts, then an EC2-like cloud, then a Lambda-like one, each its own elastic fake behind a recording wrapper), each scenario over sixteen seeds: the headline (the design's 200 hosts at a tenth: 6 registered hosts, clouds of at most 7 machines each, 40 jobs of 300 s, one agent killed mid-job at 90 s and two cut off for 30 s), demand below the registered hosts asking no cloud, a `capacity` refusal falling through to the next provider, a `quota` refusal passing over one instance type in one zone, an unknown answer from the first cloud trying no other, a cloud that recovers asked again on `acquire_retry`, and a preempted machine of the second cloud replaced; and the negative cases of `provider-order` and `no-second-launch-for-one-acquire` over a hand-built record. It covers section 8 row 34 (an unknown answer that landed: one machine for the acquire id, which joins), and sections 5.6 and 7 ("Provider says unknown", "Scaler double launch"); rows 16 (a scaler tick skipped while busy: the in-process server never skips one) and 21 (the scheduler's cost at a thousand jobs: a benchmark) are not covered. The scenarios are in `tests/cell/failover.rs`. |
| `failover_parts` | `tests/failover_parts.rs` | The machinery the failover family added: a server of `ServerSpec::ordered` with a named cloud for each launching provider, numbering its own machines; what the wrapper sees at each acquire (`AcquireSeen`: the registry's open hosts and how each earlier cloud stood); `exhaust_provider`, `quota_refuse`, `script_provider_by_name` and `preempt_machine_of`, on a cloud the cell has and on one it has not; and `Expect::acquires`, `Expect::acquires_at_most` and `Expect::machines_joined`. |
| `store` | `tests/store.rs` | The store family: a restart over the store, a stop of the server in a burst of certificate hellos, a second server on the store of a running one, and a crash of the server at the scaler's acquire, each over sixteen seeds over SQLite and, with the `postgres` feature, over eight seeds over Postgres; and with the feature, the same seeds' trace hashes compared between the two stores. The scenarios are in `tests/cell/store.rs`. |
| `replay` | `tests/replay.rs` | Whether a seed replays, the failure report, and the golden trace hashes. |
| `docs` | `tests/docs.rs` | The check that holds this page to the crate. |

## Sweep many seeds

A few fixed seeds find only the races those seeds hit. The test binary `sweep`
(`tests/sweep.rs`, over `js_sim_cell::sweep`) runs the smoke family over a range of seeds
split into shards, one shard a run:

```sh ignore (runs a sharded cargo release test sweep of this workspace)
cargo test --release --locked -p js-sim-cell --test sweep -- --start 0 --count 400 --shards 4 --shard 1
```

The flags, all the binary's own (it has no harness, so libtest never reads them):

- `--count <n>`: how many seeds the sweep runs over all its shards (required);
- `--start <seed>`: the first of them (default 0);
- `--shards <n>` and `--shard <i>`: split the seeds into `n` contiguous shards, whose sizes
  differ by at most one, and run shard `i`, from 0 (default: one shard, all the seeds);
- `--scenario <name>`: run only that scenario of the family;
- `--help`: print the flags.

This is the one way to run a scenario over seeds other than the first few; there is no
environment variable. A run with none of these flags runs no seed and passes, saying so
on stderr: that is how the `test` job's `cargo nextest run --workspace` runs the binary in
every shard of every pull request, so the pull request tests keep their few seeds. Flags that do not fit together (no shard, a
shard past the last, fewer seeds than shards, a range past the last seed, a scenario the
family does not have) are refused with exit status 2.

Each scenario runs over the shard's seeds with `Scenario::try_run_seed_range` and prints
`scenario <name>: <n> seeds passed`, or its failure as text (for a violation the whole
report of [Read a failure](#read-a-failure)) and under it the command that replays it:

```text
replay: cargo test --release --locked -p js-sim-cell --test sweep -- --scenario <name> --start <seed> --count 1
```

That is the failing seed alone; for a witness no seed of the shard satisfied, it is the
shard's whole range. A witness is judged over one shard's seeds, so a witness of a swept
family must hold in nearly every shard-sized range, not only somewhere in the sweep. The
binary goes on to the next scenario after a failure and exits 1 if any failed.

The workflow `.github/workflows/sim-sweep.yml` runs the sweep every night, and by hand
from the Actions tab (`workflow_dispatch`, with the first seed, the seed count and the
shard count as inputs). Each shard is a job of its own on a GitHub-hosted runner, and a
red job's log holds each failure and its `replay:` line. A nightly run starts at the run's
id (`github.run_id`), so each night sweeps seeds no night swept before; the binary's first
line of output (`sweep: seeds <a>..<b>, shard <i> of <n> of seeds ...`) names them. Its job
`scale` runs the scale family's full-size scenario (two thousand hosts and twenty thousand
jobs on one seed), which `tests/scale.rs` ignores in a pull request's run. It is not a check of pull requests.

## The determinism lint

A sweep's failure is worth having only if its seed replays, and a seed replays only while
nothing outside it decides anything. `cargo xtask determinism`
(`crates/xtask/src/determinism.rs`) reads the source of `js-sim-cell` and of every
workspace crate it links, listed by hand in that file's `CRATES`, and fails on each of
these that its allow-list does not name: `SystemTime::now`, `Instant::now`, `getrandom`,
`thread_rng` and `Uuid::new_v4`. It reads code, not text: a path (qualified ones too, such
as `<Instant>::now`), a type, an import or a macro call's tokens, but not a comment or a
string; and it leaves out what only a test
build compiles (`#[cfg(test)]` items and test module files). The test
`cargo test -p xtask --test determinism` runs it on the tree on every pull request, beside
the layering test, and fails when `CRATES` is not exactly the crates the cell links.

Each entry of the allow-list, `ALLOWED` (`crates/xtask/src/determinism/allowed.rs`), names a file, the item the site
is inside (`SystemClock::now`: an `impl` block's type, then the function), the token and
how many sites (lines) of that item it allows, with a reason: the production clock or random source behind a port the cell fills with
its own, or code a cell run never reaches. A failure names each site no entry allows, as
`file:line: token in item`, each entry that matches no site (remove it: the call moved
or went), each entry whose count is not its number of sites (so a second read added to an
allowed function needs its own reason), and each entry with no reason. A new site gets an entry only when the cell
cannot reach it or reaching it decides nothing; otherwise the code takes its clock or its
random source from the cell, as the server's clock does. The lint looks for a name as it
is written: `use std::time::Instant as Clock;` then `Clock::now()` is not found, nor is a
clock or random source other than the five (`rand::random`, `Utc::now`), nor the code of a
crate outside the workspace.

## Write one

A scenario is data plus one call. This one is the lossy agent wire of the smoke family,
copied from the crate (`docs.rs` fails when the copy and the file differ, so it is the
code as it is):

```rust
// Copied from crates/js-sim-cell/tests/cell/lossy_wire.rs
use std::time::Duration;

use js_sim::{Chance, Faults};
use js_sim_cell::actions::set_bus_faults;
use js_sim_cell::{Counter, Expect, Scenario, ServerSpec, Shape, Work};

/// How many hosts, and so how many runs at once.
pub const HOSTS: usize = 20;

/// How many runs the client submits at time zero, and how long each lasts.
pub const RUNS: u32 = 60;
pub const RUN: Duration = Duration::from_secs(120);

/// When the client gives an item up.
pub const GIVE_UP: Duration = Duration::from_secs(1_800);

/// The share of the agent wire's messages lost, and for how long from the start.
pub const DROP_PERCENT: u32 = 10;
pub const LOSSY_FOR: Duration = Duration::from_secs(900);

/// How long the cell runs after the loss ends, before the end check.
pub const SETTLE: Duration = Duration::from_secs(1_200);

/// Proves that the client's work settles while one message in ten between the agents and
/// the server is lost: every item ends exactly once, no run is launched twice, no host
/// runs more than it holds, and once the loss has ended nothing is left booked or held.
/// The witness shows that loss reached a result: some result was sent again because the
/// answer that acknowledged it was lost. It turns red for a server that relaunches a run
/// whose start or result it hears again (`at-most-one-launch`), one that books a host
/// twice when an answer is lost (`no-double-booking`), and one that keeps a booking after
/// its release (`bookings-match-agents`, `settles-when-quiet`).
pub fn a_lossy_agent_wire_settles_every_run() -> Scenario {
    let lossy = Faults {
        drop: Chance::percent(DROP_PERCENT),
        ..Faults::default()
    };
    Scenario::new("a_lossy_agent_wire_settles_every_run")
        .scratch(env!("CARGO_TARGET_TMPDIR"))
        .server(ServerSpec::registered_pool(
            "burst",
            Shape::gpu_host(),
            HOSTS,
        ))
        .hosts("burst", HOSTS)
        .bus(lossy)
        .work(RUNS, Work::run_for(RUN).give_up_after(GIVE_UP))
        .at(LOSSY_FOR, set_bus_faults(Faults::default()))
        .expect(Expect::all_items_terminal())
        .witness("result_resent", |c| c.get(Counter::ResultResent) >= 1)
        .settle_within(SETTLE)
}
// End of the copy.
```

Read it top to bottom: a server with one pool of twenty registered GPU hosts (the
heartbeat interval and grace are the server's defaults, 5 s and 15 s, unless
`ServerSpec::heartbeat` says otherwise), twenty correct agents, one message in ten on the
agent wire dropped from the start, sixty runs of 120 s submitted at time zero, the loss
ended at 900 s by an action, and then what the scenario expects: every item terminal, and
at least one seed in which some agent sent a result again (the witness). `settle_within`
is how long the cell runs after the last action before the end check.

The smoke family runs it over eight seeds, on four threads:

```rust
// Copied from crates/js-sim-cell/tests/smoke.rs
#[test]
fn a_lossy_agent_wire_settles_every_run() {
    let build = lossy_wire::a_lossy_agent_wire_settles_every_run;
    run_seed_range_on_threads(build, 0..LOSSY_SEEDS, THREADS);
}
// End of the copy.
```

What a scenario can say, all of it in `crates/js-sim-cell/src/scenario/`,
`crates/js-sim-cell/src/actions/`, `crates/js-sim-cell/src/work.rs` and
`crates/js-sim-cell/src/server/spec.rs`:

- the world: `.server(ServerSpec::registered_pool(pool, Shape::gpu_host(), count))`,
  `.hosts(pool, count)` for correct agents, `.broken_hosts(pool, count, defect)` for
  agents that lack a behaviour (a `js_conformance::agent::Defect`), `.real_hosts(pool,
  count)` for hosts running the real agent lifecycle, `.bus(faults)` for the
  bus's faults at the start, and
  `.scratch(env!("CARGO_TARGET_TMPDIR"))` for the server's files. For whole hosts,
  `ServerSpec::whole_node_pool(pool, shape, count)` with `Shape::cpu_host()`, the host with no
  GPU (a whole-host job is started only on a host with none); `.over_store(store)` after `.server(...)` to keep
  the server's state in `Store::Sqlite` (the default) or, with the `postgres` feature,
  `Store::Postgres` (the scenario's name gains the store);
- the work: `.work(count, Work::run_for(d))`, with `.give_up_after(d)` and `.needs(r)`;
  a whole host with `Work::whole_host(d)`, submitted as a job whose needs are
  `wholeHost`;
- the actions, at a virtual time after the start, with `.at(after, action)`:
  `submit_work`, `cancel_work(items(range))`, `kill_agents`, `replace_agents`, `upgrade_agents`,
  for the whole-host prepare `agent_silent_on_prepare(agents)`,
  `agent_refuses_prepare(agents, reason)` (each of `REFUSAL_REASONS`),
  `agent_prepare_delay(agents, delay)` and `cancel_when_preparing(item, within)`, for a
  job's start `agent_refuses_starts(agents, code)` (the fake per-job agent launches nothing and
  keeps a `failed_to_start` result with the code, resent until acknowledged; `HOST_REFUSAL`,
  `host-tainted`, is a code of the host's, which a retry policy retries on another host) and
  `agent_takes_starts(agents)` (back to taking them), for a host's
  cordon `cordon_host(agent, secs)` and `uncordon_host(agent)` (through
  `POST /v1/hosts/{id}:cordon` and `:uncordon`), `set_usage_fault(fault)` (a
  `UsageReadFault` applied to the usage rows the cell reads at the end),
  `kill_agents_for_good` (a host gone, not a fault), `partition_agents(agents, lasting)`,
  `callback_receiver_down(lasting)` and `claim_callbacks_and_vanish()` (see the callback
  receiver above), `set_bus_faults(faults)` and `restart_server()` (the server started again over its
  files and store with `--boot resume`); for the store, `stop_server()` (the server
  stopped between two inputs, its store read while it is down, until a `restart_server`),
  `start_second_server()` (a second server on the store, stopped again at once if it
  starts) and
  `join_agents(hosts)` (a host for each id, saying hello with its host certificate); for an
  elastic pool, `crash_at_next_acquire()` (the server stopped at the end of the tick in
  which the scaler's next acquire reached the cloud, answered as for a lost answer),
  `script_provider(call, &steps)` and `script_provider_forever(call, step)` (steps of the
  elastic fake, `Step::Pass`, `Refuse(code)`, `Lost { landed }` or `Throttled`, queued for
  its `acquire`, `list`, `release` or `is_gone`, or repeated for good), `set_knobs(knobs)`
  (its quota, room and lags), `preempt_machine(n)`, `drop_machine(n)`,
  `add_foreign_machine(name)` (a machine of the account the scheduler did not launch),
  `machines_never_join(pool, never)` (machines that boot from then on say no hello, or
  say it again) and `reset_brake(pool)` (the operator's reset through
  `POST /v1/pools/{pool}/brake/reset`), and for one named cloud of a server of
  `ServerSpec::ordered` `script_provider_by_name(provider, call, &steps)`,
  `exhaust_provider(provider)` (every acquire refused for `capacity`),
  `quota_refuse(provider, instance_type, region)` (every acquire of that instance type in
  that zone refused for `quota`, by the fake) and `preempt_machine_of(provider, n)`.
  Agents are named by
  the index they were added at (`agents(0..10)`), or drawn from the seed when the action
  runs (`drawn_agents(10)`);
- what is expected beyond the invariants: `Expect::all_items_terminal()`,
  `Expect::terminal_count(n, how)`, `Expect::host_state(index, state)` and
  `Expect::launched_on(&agents, after)` (each of those hosts launched a run at or after
  `after`, by the launch ledger), `Expect::held_and_released(n)` (n items were placed on a
  host and heard done with the job's result), and for whole hosts
  `Expect::every_host_serving()`, `Expect::serving_but(&agents)` and
  `Expect::held_after_the_runs_on_its_host(item)` (the item was placed only after every job
  launched on its host had made its result), and for the prepare handshake
  `Expect::jobs_placed_again(n)`, `Expect::kept_off_a_failed_host(span)`,
  `Expect::no_job_launched()` and `Expect::marks_held(n)` (the engine's marks in the job
  store, when judged), and for retry and callbacks `Expect::attempts_of(item, n)` (the last
  attempt number the cell read), `Expect::callbacks_delivered(item, n)` (calls the receiver
  answered 2xx) and `Expect::callback_calls(item, n)` (calls made, whatever the answer), and for an elastic pool
  `Expect::pool_tripped(pool, tripped)` (the scaler's brake, when judged) and
  `Expect::machines_launched(pool, n)` (the machines the fake launched for the
  scheduler, foreign ones left out), and for a named cloud `Expect::acquires(pool, n)`,
  `Expect::acquires_at_most(pool, n)` (the acquires its wrapper recorded) and
  `Expect::machines_joined(pool, n)`, judged once per
  seed after the end check with `.expect(e)`, or at a virtual time with
  `.expect_at(after, e)` (after the kernel's events and the actions of that time, before
  the client's calls of it);
- witnesses: `.witness(name, |counters| ...)`, a predicate over the agents' counters
  (`start_repeated`, `start_after_stop`, `stop_before_start` (the first stop of a job no answer handed the agent a start of), `result_resent`,
  `reply_invalid`, `cut_with_unlisted_run` (an agent that was cut off ran a job that none of its heartbeats had listed), `unknown_host`) and the elastic pool's
  cloud's (`acquire_lost`, `acquire_throttled`, `acquire_refused`, `machine_preempted`)
  added over one seed, which at least one seed must satisfy. A witness
  shows that the situation the scenario is about happened, so a scenario that passes
  because nothing happened fails instead;
- `.settle_within(d)`: the virtual time the cell runs after the last action before the
  end check (600 s unless the scenario says otherwise);
- `.run_seeds(n)`: run seeds `0..n`, and fail the test with the failure as text;
  `.run_seed_range(a..b)` does the same for the seeds of any range (`run_seeds(n)` is
  `run_seed_range(0..n)`), and `.try_run_seeds(n)` and `.try_run_seed_range(a..b)` return
  the failure instead; `run_seed_range_on_threads(build, a..b, threads)` runs the seeds of a
  range on several threads, as [Run one](#run-one) says.

The rules:

- Expect only what the server as built and the design both promise. Where they differ,
  the scenario states what both promise and leaves the rest to the invariants (the
  partition scenario of `tests/cell/partition.rs` does this for rows 4 and 35 of section 8).
- Never pin a behaviour that a row of section 8 marks Open.
- Time is virtual. Every duration in a scenario is virtual time; nothing in a scenario
  measures or waits for real time.
- No assertion of your own beyond `Expect`, the witnesses and the invariants. The
  negative cases of `tests/broken_agent.rs`, which check that a scenario fails and how,
  are the exception.
- One family is one test binary: a new family is a new file `tests/<family>.rs`, and it
  is named on this page as `` `tests/<family>.rs` `` (add a row to the table under "Run
  one"), or `docs.rs` fails. Code two binaries
  share goes in a subdirectory and is included with `#[path = ...]`, as
  `tests/cell/lossy_wire.rs` is.
- One action is one file: a new action is a file in `src/actions/` and one `pub use` line
  in `src/actions/mod.rs`. A choice it makes (which agents) is a literal or is drawn from
  the cell's random source, so it follows the seed.

## The invariants

Every scenario checks every invariant of `Invariant::ALL`. A violation is written as one
line, `<name> at <virtual ms>: <detail>`; hosts are `h000`, `h001`, ...; a lease is
`<term>.<sequence>`; a run is `run "<id>"`; an item is `item<n>`, numbered from zero in
submission order; a job is its id (`sim-job-<n>` for item `n` of the job front), and an
allocation its 32 hex digits (`<a>` below). The capacity check of `no-double-booking`
counts the jobs an agent runs beside its runs.

The job front hears no lease, and no whole-node lease is asked for: the server has no lease
table, so no scenario of the cell has one. The checks over leases, runs and
ready reports (the rows from `no-lease-on-a-lost-host` through `marked-hosts-serve-no-ordinary-start`,
and the lease parts of the others) therefore find nothing to flag in a scenario, and
`tests/invariants.rs` runs them over hand-built observations. Two of them also read a job's
history: `held-means-ready` reads the job and allocation tables against the agents' ready
reports, so a scenario of the whole-host path does hold the placement to it; and
`drain-kills-nothing` reads the stops sent to a host the listing sets aside, but the listing sets
no host aside for a job (the engine's marks are in the job store, which `Expect::marks_held`
reads), so its job part is held only over hand-built histories and the hand-edited history of
the `whole_host` family's negative case. `whole-host-is-exclusive`
and `marked-hosts-serve-no-ordinary-start` read nothing of a job. A whole-host item holds its host
from its `placed` to its `released`, as the job front hears them.

| invariant | the property | what a violation says | checked |
|---|---|---|---|
| `no-double-booking` | By the agents' own truth, no agent runs more than its capacity, no run is run by two agents at once, and no host runs a run of another lease while a whole-host item holds a lease on it. By the server's listing, a lease is booked on one host only, the host it was first booked on (across a restart too), and no host is listed twice. | `host h003 runs [run "a"; run "b"] needing res(cpu=2000 mem=2048 gpus=2) beyond its capacity res(cpu=8000 mem=17179869184 gpus=1) (over on gpus)`, or `run "a" runs on host h001 and on host h004`, or `host h002 runs run "a" of lease 1.7 while whole-host item3 holds lease 1.5 there`, or `lease 1.7 is booked on host h004, and was booked on host h001 first`, or `host h001 is listed twice` | every step |
| `at-most-one-launch` | Summed over the cell's launch ledger, each run is launched at most once, across agent deaths and replacements. | `run "a" launched on host h001 at 64010, already launched on host h001 at 12010` | every step |
| `one-terminal-answer` | Once the client has heard a terminal answer for an item, it hears no other terminal answer and no start for it. | `item3 heard terminal(failed) at 70000 after terminal(succeeded) at 65000` | every step |
| `settles-when-quiet` | Once no fault has been active for the scenario's settle time, every item is terminal (giving up counts), the client holds no lease, and no host's listing books a lease whose run still runs. | `item3 is not terminal`, `item3 still holds lease 1.7` or `host h002 still books lease 1.7` | at the end |
| `no-lease-on-a-lost-host` | A host the server lists as lost takes no new lease: no client is told an item was placed on it, and the listing never shows a lease booked on it for the first time. | `item3 was placed on host h002 at 64000 while the server lists it lost` or `lease 1.7 is booked on host h002 while the server lists it lost` | every step |
| `bookings-match-agents` | At the end, the server's listing books nothing on a host that its agent does not run, and no agent runs a run that the listing does not book: the leak detector. | `host h002 books lease 1.7 and its agent runs no run of it` or `host h002 runs run "a" of lease 1.7 and the server books no such lease there` | at the end |
| `no-result-lost` | From the cell's own ledger of completions and the verdicts the agents read, never the server's record: no run's result is accepted twice; every run an agent completed ends `succeeded` for its client, unless the client had its answer before the completion or the agent was killed between the completion and the first verdict on it; and no client hears `succeeded` for a run no agent completed. | `run "a" was accepted twice: on host h001 at 64010 and on host h001 at 69010`, `run "a" completed on host h001 at 64010 and item3 ended lost`, or `item3 succeeded and no agent completed its run "a"` | at the end |
| `whole-host-is-exclusive` | While a whole-host item holds its host (as the client asked for it, from its grant to its release), no other whole-host item holds the same host, and the server's listing books no other lease there. That the host runs only that lease's runs is `no-double-booking`. | `host h002 is held by whole-host item3 with lease 1.5 and by whole-host item4 with lease 1.6` or `host h002 books lease 1.7 while whole-host item3 holds lease 1.5 there` | every step |
| `held-means-ready` | A whole-host item is granted its lease on a host only after that host's agent sent a ready report naming exactly that lease (what the agent sent, not what the server took). A whole-host job is read starting or running on an allocation only after its host's agent sent a ready report naming exactly that allocation. | `whole-host item3 was granted lease 1.5 on host h002 at 41000 before the host's agent reported ready for that lease` | every step |
| `drain-kills-nothing` | No run on a host the server sets aside for a whole-host request is sent a stop or a cancel unless its own client asked first (it cancelled the item or sent its release), or the run's own wall limit had run out. A stop of a job (the job front makes no request) sent to a host the server's listing sets aside is read the same way, by the job's client having asked to cancel it. Over lease runs the check is exercised over a view built by hand, since the job front makes no reservation. | `host h002, set aside for request sim-item-7, was sent a cancel of run "a" of lease 1.4 at 52000 that its client did not ask for` | every step |
| `marked-hosts-serve-no-ordinary-start` | A host the server sets aside for a whole-host request is sent no start of a lease of an item that did not ask for a whole host, unless it is backfill that ends inside the host's tail. The job front makes no reservation, so the cell's server lists none and this check is exercised over a view built by hand. | `host h002, set aside for request sim-item-7 with its tail ending at 90000, was sent a start of run "a" of ordinary lease 1.4 at 52000 that may run until 120000` | every step |
| `one-allocation-per-job` | By the server's allocation table, a job has at most one allocation booked at a time, and an allocation id names one placement: never read for a second job or host, never read live again once read freed. By the agents' own truth, no job runs on two hosts at once. | `job sim-job-3 has allocations <a> and <b> booked at once`, or `allocation <a> of job sim-job-3 on host h001 was read at 64000 for job sim-job-4 on host h001`, or `allocation <a> of job sim-job-3 was read booked at 64000 after it was read freed`, or `job sim-job-3 runs on host h001 and on host h004` | every step |
| `lost-is-terminal` | A job the server's table read lost is never read in another state after, and an answer to a per-job heartbeat that listed it running, sent after it read lost, carries a stop of it. | `job sim-job-3 read running at 70000 after it read lost at 65000`, or `host h002 listed job sim-job-3 at 70000, after it read lost at 65000, and the answer carried no stop of it` | every step |
| `freed-only-when-confirmed` | An allocation is freed only on the host's word (a heartbeat whose listing left the job out, or named it retired, sent after the allocation was committed, after the host read the job's start (unless it refused it, as a start after its stop) and after it read the verdict on its result), when the server no longer lists the host, for a whole-host prepare that failed before any launch, or for a start the host refused because it is held (`host-held`, after the placement, launching nothing of it; the placement ended refused, or a new one took its row): never on silence, never on an unknown. | `allocation <a> of job sim-job-3 on host h002 was read freed at 70000 with no listing of the host since 12000 that left the job out, while the server lists the host` | every step |
| `no-start-without-allocation` | Every job start an agent read names an allocation of that job on that host that the server committed no later than the agent read the start. | `host h002 was sent a start of job sim-job-3 under allocation <a> at 12000 that no allocation committed before it names` | every step |
| `result-kept-until-acknowledged` | A per-job agent sends a result it made in every heartbeat until it reads an answer that acknowledges it (unless its process was killed), and no job's result is accepted twice (a start refused `host-held` whose host launched nothing of the job, after which the job was sent a start under another allocation, is not the job's result). | `host h002 sent a heartbeat at 70000 without the result of job sim-job-3 it made at 64000, before any answer acknowledged it`, or `the result of job sim-job-3 was accepted twice: on host h001 at 64010 and on host h001 at 69010` | every step |
| `instances-within-limits` | By the elastic fake itself, never the scheduler's records, the cloud runs no more of the scheduler's machines (launched by an acquire, not foreign) than the pool's `max_instances`. | `the cloud of pool burst runs 41 of this scheduler's machines, past its max_instances of 40` | every step |
| `only-own-machines-released` | Every release in the recording wrapper's calls names a machine the scheduler launched: one an acquire was answered with, or a list showed. | `a release of machine fake-0009 at 64000, which this scheduler never launched` | every step |
| `no-acquire-while-plan-only` | Once the pool's brake reads tripped (the scaler's state, read after every tick), the wrapper's calls gain no acquire until the operator resets the brake (`Cell::reset_brake`) or it no longer reads tripped. | `an acquire of offer sim_1x_a100 in zone zone-a at 64000, while the brake of pool burst has read tripped since 60000 with no reset` | every step |
| `throttle-honoured` | After the cloud answered an acquire with a 429 (a deferral of `THROTTLE_WAIT`, 30 s), the wrapper's calls show no acquire of the pool inside that wait. | `an acquire of offer sim_1x_a100 in zone zone-a at 70000, inside the 30s throttle wait of the 429 answered at 64000` | every step |
| `launched-machines-settle` | Once quiet, every machine the scheduler launched has joined and been released, is gone, or was preempted: none the cloud still runs has no work (its agent runs no run and no job) and no drain (its host is neither drained nor being released). | `machine m003 (fake-0004, host js-<12 hex>-<12 hex>) still runs with no work and no drain once the cell is quiet (it joined)` | at the end |
| `usage-row-per-ended-allocation` | Every allocation the cell last read freed has exactly one row in the usage history the server tells (`GET /v1/usage`, read once the scenario has settled), named by the job and the host and ending when the allocation was freed; no row is lost or doubled. An allocation the cell saw replaced by its job's next placement is read freed with no free time, and its row is the one row of its job and host that ended between its creation and that read. No row names an allocation that has not ended, unless it ended no later than the last allocation the cell read of its job was created (the cell reads one allocation row per job, so a placement the job left for a new one between two reads is not seen freed). Skipped for a run whose cell read no usage history. | `job sim-job-3 freed on host h002 at 64000 has 0 usage rows, not one`, or `a usage row says job sim-job-3 ended on host h002 at 64000, and no allocation of it was read freed then` | at the end |
| `usage-totals-match-terminal-jobs` | For each job whose usage rows are as many as its ended allocations, the rows add up to what the allocations booked: the number, the CPU and the memory (a whole host books neither, as its row shows it) and the set of hosts. The queue wait and the run time of a row are not compared: they come from the job's timestamps, which the cell does not read. A job whose rows are lost or doubled is `usage-row-per-ended-allocation`'s. | `the usage rows of job sim-job-3 add up to 1 allocations, cpu 1001 millis, memory 1024 bytes, on [h002], and its allocations freed to 1 allocations, cpu 1000 millis, memory 1024 bytes, on [h002]` | at the end |
| `cordon-never-kills-running-job` | After the operator cordons a host (`Cell::cordon_host`, through the job service's route; each cordon the server answered 200, and each uncordon, is written down), and while the cordon holds (to its length, or the first uncordon of the host), (a) no allocation is created on the host; (b) no allocation that was running there when the cordon was set (its job read running by then) ends for a reason other than its job's own, an exit, the wall limit, the memory limit, or a cancel the client had asked for by the end (`Observations::cancels`); (c) no agent of the host reads a stop of such a job, unless the job ended for its own reason or the client had cancelled it before the stop. A stop the job outlived is not flagged. | `job sim-job-1 was given an allocation on host h002 at 64000, while the host was cordoned from 60000 until 360000`, or `job sim-job-3 was running on host h002 when it was cordoned at 60000 and ended at 64000 as host-absent while the cordon held until 360000`, or `host h002 was sent a stop of job sim-job-3 at 64000, which was running there when the host was cordoned at 60000, and the job ended as refused with no cancel of the client's before the stop` | every step |
| `provider-order` | An acquire of a machine provider is made only when every provider before it in the pool's order could not serve, as the recording wrapper saw each earlier cloud at the moment of the call: it held its share of the pool's machines, or the latest answer to each of its offers was a definite refusal (`capacity`, or `quota` within its `quota_backoff`). An earlier provider that gave no answer, deferred, or was never asked could still serve. | `provider-order at 300: an acquire of offer lambda_cpu in zone zone-l at 200 from provider lambda, while provider ec2 before it held 0 of its 2 machines and its offer sim_small in zone zone-a had no definite refusal` | every step |
| `no-second-launch-for-one-acquire` | No acquire id has two machines over every cloud of the pool, as the cell read the clouds themselves; and an acquire id a cloud answered with no answer or a deferral is never presented to another cloud. | `no-second-launch-for-one-acquire at 300: the acquire id burst-1 has 2 machines: m000 of provider ec2, m001 of provider ec2` | every step |
| `quota-pass-over-honoured` | After a cloud refused an acquire of an offer in a zone for `quota`, no acquire of that offer in that zone (a zone is its own region, as the server reads them) is made of it within its `quota_backoff`, from the step after the answer. | `quota-pass-over-honoured at 300: an acquire of offer sim_small in zone zone-a at 200, inside the 600s quota backoff of provider ec2 after its quota refusal at 100` | every step |
| `free-host-beats-acquire` | No acquire is made at an instant when a registered host was open to a new job, as the wrapper read the server's registry inside the input that made the call (live, serving, heard since its hello, not tainted, cordoned or set aside), and held no job, as the job tables, once read past that instant, say. | `free-host-beats-acquire at 300: an acquire of offer sim_small in zone zone-a at 200 from provider ec2, while 1 registered hosts were open and held no job, host-2 first` | every step |
| `attempts-bounded` | No job is launched under more allocations than its retry policy allows, and no attempt number the cell read of its row exceeds it. A launch is the ledger's run `<job>/<allocation>`, counted by allocation, so a requeue before any launch is not an attempt; a job whose row was read with no policy allows `1 + FARM_REQUEUES` (4), the farm's requeue (`JobSpec::requeue_policy`), and one with a policy of 0 or 1 attempts allows one. A job whose row was never read has no known limit and is not judged. | `attempts-bounded at 1000: job sim-job-0 was launched under 3 allocations, the last at 300, its policy allows 2`, or `job sim-job-0 read attempt 3 at 500, its policy allows 2` | every step |
| `one-attempt-at-a-time` | No two attempts of a job hold an allocation at once: no agent reads the start of a job under an allocation (one it did not refuse as coming after a stop) while an agent, the same or another, still holds the job under another allocation, by the agents' own truth. Two hosts holding the job with no start read are `one-allocation-per-job`'s. | `one-attempt-at-a-time at 1000: host h002 read a start of job sim-job-0 under allocation 0202... at 500 while host h001 still holds the job under allocation 0101...` | every step |
| `one-running-job-per-item` | No two jobs of one item run at once, by the agents' own truth: the jobs the agents of all hosts run name at most one job id for each item, `sim-job-<n>` or a run again of it, `sim-job-<n>-run-<k>`, being item `n`'s (the job front of `JobFront::rerunning_lost` runs a job again under a new id when it reads lost, as the build service does). One job held by two hosts is `one-allocation-per-job`'s. | `one-running-job-per-item at 4000: item0 runs 2 jobs at once: sim-job-0 on h000, sim-job-0-run-1 on h001` | every step |
| `callback-after-the-final-end` | Every call the cell's callback receiver got for a job was made after the job's row ended, as the store read it at the call (never while the job waits for or runs another attempt, or when it holds no row), and every call of one job carries one webhook id, so a retry of a failed try is the same delivery. | `callback-after-the-final-end at 1000: the callback of job sim-job-0 was called at 500 while its row read queued, not ended`, or `the callback of job sim-job-0 was called at 600 with webhook id w-2, after webhook id w-1 at 500` | every step |

The step invariants are checked after every kernel step, every poll of the client and
every client call; the end invariants once, after the scenario has been quiet (no partition, no
killed agent, no drop, duplicate or reorder chance on the bus) for its `settle_within`.
The numbers and ids in the examples above show the shape of a message, not a recorded
run. The full statement of each invariant is its doc comment in
`crates/js-sim-cell/src/invariant.rs`.

## Read a failure

A seed that breaks an invariant fails the test with a report like this:

```text
scenario <name> seed <n> failed at check <k>: <invariant> at <virtual ms>: <detail>
trace hash <64 hex> (replayed: <64 hex>)
last 40 trace lines:
  <line>
  ...
```

It holds the scenario's name, the seed, the number of the check that failed (from 1), the
violation, the trace hash of the run, and the last forty trace lines. The run loop stops at
the first violation, so the last trace line is `<virtual ms> cell violation <invariant>`.
To get the lines, the cell runs the same seed a second time with its trace kept as text;
the hash of that second run is the one in brackets. The two are equal unless something
outside the seed (a clock, a thread, the order of a hashed collection, a random value)
reached a decision: a report whose two hashes differ has found nondeterminism, and that
is the bug to fix first.

The other ways a scenario fails are one line each:

- `scenario <name> seed <n> did not start: <error>`: the server refused its configuration,
  or the hosts name a pool the server does not have;
- `scenario <name> seed <n> failed expect <statement>: wanted <w>, got <g>`, for example
  `failed expect all-items-terminal: wanted 60, got 59`;
- `scenario <name>: witness <witness> held in none of <n> seeds; counted over them [...]`,
  with every counter added over all the seeds.

To replay a seed a test reported, run the same test again: seeds run from 0 in order, so it
fails at the same seed with the same hash. A seed a sweep reported is replayed by the
`replay:` line printed under its failure, which runs that scenario at that seed alone
([Sweep many seeds](#sweep-many-seeds)).

### Trace lines

Each trace line starts with the virtual time in milliseconds, except the first line of a
kept trace, `kbf-trace-format 1 sim`, the kernel's format line. The kernel writes these lines (`js_sim`; the values in
them are spelled as `js_sim::text` fixes):

| line | means |
|---|---|
| `<t> start <node>` | a node started |
| `<t> timer <node> tag=<n>` | a timer the node set fired |
| `<t> partition <groups>` | a partition took effect: groups of nodes joined by `,` and separated by `\|`, or `none` when healed |
| `<t> send #<m> <from>-><to> at=<t>` | message `m` was put on the bus, to arrive at `at`; `reordered` and `duplicate` follow when those faults hit it |
| `<t> deliver #<m> <from>-><to> <msg>` | message `m` arrived |
| `<t> lost #<m> <from>-><to> <why>` | message `m` was lost: `dropped`, `partitioned` or `unknown receiver` |

In the cell, `<msg>` is `call #<c> <path>` for a request (`/v1/agent/hello` or
`/v1/agent/heartbeat`) and `answer #<c> <status>` for its answer. `#<m>` is the kernel's
number of the message on the bus; `#<c>` is the agent's number of the call, repeated in
its answer. Neither the body nor the bearer is ever written.

The cell writes its own lines, `<t> cell ...`, for what the kernel does not see:

| line | means |
|---|---|
| `<t> cell client item<n> <event>` | the client heard `submitted`, `placed <host>`, `started`, `terminal <how>` or `released` for an item (the checker's events also include `pending`, `queued` and `release-sent`, which the job front never reports) |
| `<t> cell client item<n> cancel` | the scenario asked the client to cancel an item |
| `<t> cell client <METHOD> <status>` | a client call to the server and its status |
| `<t> cell kill <host>`, `<t> cell replace <host>` | an agent's process was killed, or a new one started |
| `<t> cell gone <host>` | the agent killed just before was killed for good: its host is gone, not a fault |
| `<t> cell restart server`, `<t> cell restart refused <flag>` | the server was stopped and started again over its files (`--boot resume`), or it refused to start again, naming the flag at fault |
| `<t> cell faults delay=<min>..<max>ms [<kinds>]` | the bus's faults changed; the kinds are among `drop`, `duplicate` and `reorder` |
| `<t> cell listing <host> live\|lost leases=<n> aside=<bool>` | the server's listing of a host changed |
| `<t> cell listing <host> forgotten` | the server no longer lists the host |
| `<t> cell launch <host>` | an agent launched a run or a job (an entry of the launch ledger) |
| `<t> cell cloud launch m<n>` | the cell first saw the elastic pool's cloud run the scheduler's machine number `n` (in launch order) |
| `<t> cell cloud boot m<n>`, `<t> cell cloud boot m<n> silent` | machine `n`'s agent started, its boot time after its launch; or, for a pool whose machines do not join, the boot that starts no agent |
| `<t> cell cloud release m<n>`, `<t> cell cloud preempt m<n>`, `<t> cell cloud drop m<n>` | the cloud stopped running machine `n`: released by the scheduler, preempted, or gone outside it; its agent is killed in this step |
| `<t> cell cloud script <call> <steps>`, `<t> cell cloud script <call> forever <step>` | a scenario queued steps for a call of the elastic fake (`acquire`, `list`, `release`, `is-gone`), or set the step it repeats; a step is `pass`, `refuse-<code>`, `lost-landed`, `lost-not-landed` or `throttled` |
| `<t> cell cloud knobs quota=<n> capacity=<n> boot=<ms> list-lag=<ms> remove-lag=<ms> unknown-hold=<ms>` | a scenario replaced the fake's knobs (`-` for no limit) |
| `<t> cell cloud foreign named\|unnamed <bool>` | a scenario added a machine the scheduler did not launch, and whether the cell has a pool to add it to |
| `<t> cell cloud never-join <pool> <bool> <bool>` | a scenario made the machines that boot from now on never say hello (or say it again), and whether `pool` is the cell's |
| `<t> cell cloud brake reset route <status>` | the operator's reset of the brake through the server's route, after its `client POST` line; a 202 is recorded with the cloud's calls |
| `<t> cell cloud brake reset <bool>` | the operator asked the scaler to reset the pool's brake, and whether the scaler took the pool's name |
| `<t> cell job <job> <state>` | the server's job table showed the job in a new state |
| `<t> cell allocation <job> <step> <host>` | the server's allocation table showed the job's allocation `booked`, `releasing` or `freed` on the host (never its id) |
| `<t> cell violation <invariant>` | the violation that stopped the run |

A worked example, three lines of the shape a lossy run writes (the numbers are
illustrative):

```text
65000 send #2911 h007->server at=65004
65004 deliver #2911 h007->server call #13 /v1/agent/heartbeat
65004 lost #2912 server->h007 dropped
```

At 65,000 ms agent `h007` puts its call 13, a heartbeat, on the bus as message 2911, due
at 65,004 ms. It arrives at 65,004 ms and the server handles it at once; the server's
answer, message 2912, is dropped as it is sent, so `h007` never hears it. Its next
heartbeat carries again what this one carried, and if this one carried a result, the
agent counts it as `result_resent`, the counter the lossy scenario's witness reads.

## Golden hashes

`crates/js-sim-cell/tests/golden/trace-hashes.txt` pins the trace hash of seeded runs:
family `js-sim-cell` holds the sixteen seeds of the replay scenario of `tests/replay.rs`,
family `smoke` the first four seeds of the lossy agent wire, family `real_agent` the
first two seeds of the agreement family's world without faults, run with real agents,
family `faults` the first four seeds of the restart of the server with runs in flight
(`tests/cell/server_restart.rs`), family `whole_host` the first two seeds of the fifty
whole-host jobs, and family `whole_host_faults` the
first two seeds of the cancelled whole-host job (`tests/cell/whole_host_cancel.rs`),
family `jobs` the first seed of jobs on a lossy agent wire (`tests/cell/jobs.rs`, eight
hosts), family
`jobs_scenarios` the first seed of the headline over jobs (`tests/cell/jobs_headline.rs`,
twenty hosts), family
`elastic` the first seed of the EC2-like elastic pool scaled up to forty machines and back
to none (`tests/cell/elastic.rs`), family `elastic_faults` the first seed of the acquire
whose answer is lost though it landed (`tests/cell/elastic_faults.rs`), and family `store`
the first two seeds of the restart
over a SQLite store (`tests/cell/store.rs`). With the `postgres` feature,
`tests/store.rs` holds the same seeds over Postgres to the `store` lines, so one file pins
both stores. A trace hash covers the
cell's trace and the kernel's, so it moves when a decision of the server, the agents, the
client driver or the scenario builder changes, or when the text of a trace line changes.
It must not move for a change that only moves code. (The kernel has a golden file of its
own, `crates/js-sim/tests/golden/trace-hashes.txt`.)

`replay`'s tests `pinned_seeds_match_the_golden_file`,
`the_smoke_scenario_matches_the_golden_file`,
`the_real_agent_scenario_matches_the_golden_file`,
`the_whole_host_scenario_matches_the_golden_file`,
`the_cancelled_whole_host_scenario_matches_the_golden_file`,
`the_job_scenario_matches_the_golden_file`,
`the_headline_over_jobs_matches_the_golden_file`,
`the_elastic_scenario_matches_the_golden_file`,
`the_elastic_fault_scenario_matches_the_golden_file` and
`the_store_scenario_matches_the_golden_file` fail on a moved
hash and print the command
that regenerates the lines:

```sh ignore (runs a cargo test that rewrites golden files in this workspace)
cargo test -p js-sim-cell --features slow-families --test replay -- --ignored regenerate_golden_hashes
```

It rewrites the lines of every family and leaves the rest of the file alone. Regenerate
only on purpose, and say in the pull request why each moved line moved: which decision
changed, or which trace text.

## What the cell does not model

The cell answers questions about scheduling decisions over the agent wire. It does not
model:

- **Duplicated or reordered HTTP messages.** HTTP carries a request and its answer once
  each, in order, on one connection, so the default bus (`Faults::default()`) never
  duplicates or reorders. A scenario that models a request retried over a second
  connection could turn `reorder` or `duplicate` on for itself, with `.bus(...)` or
  `set_bus_faults`. Today one scenario does:
  `a_cancel_before_the_host_lists_the_start_ends_cancelled_and_frees_the_allocation` in
  `tests/jobs.rs` turns `reorder` on for every message from 2 s to 30 s. None turns
  `duplicate` on. A result or a stop sent again is not modelled by the cell.
- **Heartbeats in flight together, and answers read after their request timed out.** The
  real agent has one call in flight at a time: it sends its next heartbeat an interval after
  it read the answer to the last (at once after a reply that says `beat_now`, which the cell's
  server never sends: its agent does not report `held-beat`), gives a call `REQUEST_LIMIT` (10 s), and drops the answer
  to a call it gave up. The cell's agent does the same (`agent/process.rs`): after a call
  with no answer in 10 s it waits the shortest backoff (1 s) and sends the next, and an
  answer that comes later is ignored. A hello is sent the same way: one in flight, the next
  after the answer (an interval after it, or the `Retry-After` of a 429) or, with no answer in
  10 s, after the shortest backoff; a server keyed per host certificate therefore never
  holds two hellos of one process at once. A heartbeat is therefore never sent before the reply
  to the last was read. What the cell leaves out is a heartbeat request that the server
  processes after a newer one, which needs a request delayed past the limit; the server's
  step 3 of the per-job heartbeat would take such a stale omission as the host's word (an
  open issue, not asserted).
- **A start that arrives after the stop of its job.** With one call in flight and the reply
  to a timed-out call dropped, the replies an agent reads reach it in the order the server
  built them, and the server sends a start only for a placed job with no cancel intent. No
  path delivers a start after a stop (`stops_for` and `starts_for` in
  `crates/js-lease-server/src/per_job.rs`), so no scenario produces one; the agent's
  retired-id fence is covered by the lifecycle's tests (`crates/js-agent`), the stand-in
  tests of `tests/agent.rs` and the unit tests of `agent/real_jobs.rs` and `agent/per_job.rs`.
  A start sent again to a host that already holds the job is reachable: the worker of the
  real agent acts on a reply through a queue, and a worker held in a runtime call has not yet
  acted on a start when the next heartbeat leaves. `AgentSpec::worker_lag` models it, and the
  scenarios that need a repeated start set it.
- **Lost client answers on the wire.** The client's calls are never dropped, delayed or
  reordered; only the agent wire is faulty. The job front loses an answer itself when a
  scenario throws its `LostAnswer` switch (row 1,
  `a_resubmitted_job_id_after_a_lost_answer_is_one_job`); a submit sent again is the
  same job (the job front's id is its own).
- **A host the provider reads absent while it still runs.** A registered pool's host is
  never read absent while it holds an allocation (it is not forgotten for silence), and a
  machine an elastic pool's cloud drops has its agent killed in the same step. So no
  scenario has a host that the provider read absent come back still running a job: row
  37 of section 8 (a returning host lists a job whose allocation was freed meanwhile) has
  no scenario. The stop of a listed job that no allocation books is covered by the
  server's tests (`a_listed_unknown_job_is_told_to_stop` in
  `crates/js-lease-server/src/agent_api_job_cases.rs`).
- **TLS and authentication failures.** Every agent says hello with a host certificate and
  the client sends the one client token. Covered by the server's tests
  (`crates/js-lease-server/tests/server/tls.rs`, `tls_reload.rs`, `auth.rs`,
  `host_certs_agent.rs`).
- **Connection limits.** There are no sockets. Covered by
  `crates/js-lease-server/tests/server/limits.rs`.
- **Disk and quota.** Covered by the server's disk tests
  (`crates/js-lease-server/tests/server/disk.rs`) and the agent's own tests
  (`crates/js-agent/tests/agent/disk.rs`, `crates/js-agent/tests/agent/quota/`).
- **Containers and the host operating system.** The agents run nothing; a run ends by
  itself after the time its `Work` names. Covered by the agent's own tests
  (`crates/js-agent/tests/`) and the conformance suite
  (`crates/js-conformance/tests/agent_suite.rs`).
- **Real clouds.** An elastic pool launches its machines on the elastic fake, never a
  real cloud; what the fake models and does not (its bill, its scripts, its lags) is in its
  crate doc. The cell scripts none of the fake's faults yet (refusals, lost calls, 429s,
  failed lists) and sends no reclaim notice.
  The fake itself is covered by its conformance suite
  (`crates/js-elastic-fake/tests/conformance.rs`) and the server's end-to-end test over it
  (`crates/js-lease-server/tests/server/elastic_fake_e2e.rs`).
- **Usage recording.** Its store reads the system's clock, so the cell turns it off.
- **A failed commit of the server's store.** The server opens its store from the store
  file and takes no store from its caller, so the cell cannot make one of its commits
  fail (design section 7, "State write fails when a job is placed", and section 8, row
  27, have no scenario). The server's own tests fail a commit through a wrapper over the
  in-memory fake (`crates/js-lease-server/src/agent_api_store_tests.rs`). A stop of the
  server falls between two inputs, never inside one, so a commit cut in half is not
  modelled either.
- **The store's clock.** The server opens a SQLite store on the system's clock, which it
  takes from no seam here. The job tables' deadlines (queue wait, start and prepare
  deadlines, retention), the periodic duties' due times and a stored cordon end are
  stamped and judged by that clock, not by the cell's, so no scenario moves them by the
  cell's clock; the server's own tests drive them on an injected store clock
  (`crates/js-lease-server/src/job_pass_clock_tests.rs`). The cell's own read of the
  store, while the server is down, uses the cell's clock.
- **Jobs that book GPUs, and whole-host jobs on a host with GPUs.** The server sends no
  start for a job that books GPUs (it records no device indices), so the job front asks for a
  work's cpu and memory only, and a whole-host job (which books the whole host) is started
  only on a host with no GPU: the whole-host scenarios use `Shape::cpu_host()`. The job
  service's gRPC transport is covered where it lives (`crates/js-lease-server`); the cell
  reaches the HTTP/JSON gateway.
- **The whole-host handshake of a lease.** A whole-host job is prepared by its host's agent
  as a whole-node lease is (the agent goes `preparing` and reports ready), and the cell
  scripts a slow, silent or refusing prepare (`agent_prepare_delay`,
  `agent_silent_on_prepare`, `agent_refuses_prepare`), but not a request id, a wait list or
  a mark: those belong to the lease routes. The server's prepare deadline, 600 s, its
  back-off, 300 s, and its limit of three failed prepares are the dedicated pool's
  defaults, which the pool file no longer sets, so the cell cannot shorten them: the
  prepare scenarios run for virtual time of that order.

## Which section 8 rows have a scenario

Rows of section 8 of `docs/design/jobscheduler-design.md` that a merged scenario covers,
and how much of each. A row not listed has no scenario. The technical report,
`docs/report/jobscheduler.html`, links to this table and copies none of it.

| row | scenario | family file | what the scenario shows |
|---|---|---|---|
| 1 | `a_resubmitted_job_id_after_a_lost_answer_is_one_job` | `tests/jobs.rs` | The client loses the answer to its first submit of a job (the job front's `LostAnswer` switch) and submits again under the same job id: both submits are answered 201, the server's table holds one job with one allocation, launched once, and it succeeds. |
| 3 | `a_server_restart_with_jobs_in_flight_loses_no_job` | `tests/jobs.rs` | The server is stopped for 30 s with 32 jobs running on four hosts and four queued, and started again over its own directory and store; the hosts say hello again and list their jobs. Thirty seconds after the restart every job is still in the table and none has ended; at the end every job succeeded, for the client and in the table, none was launched twice under any allocation, and no allocation is left booked or releasing. |
| 3 | `a_restart_of_the_server_with_runs_in_flight_double_books_nothing` | `tests/cell/server_restart.rs` | The server is stopped and started again over its files (`--boot resume`) with jobs in flight; nothing is launched twice, no job moves host, no host takes a new job while it runs a job of before the restart, and everything settles. What becomes of the jobs in flight (the row's subject) is not asserted. |
| 4 | `ten_of_two_hundred_agents_die_mid_run` | `tests/faults.rs` | Ten of two hundred agents die with their state, after the heartbeat that first listed their jobs, and new processes say hello holding nothing; every item is terminal, nothing runs twice, and the replaced hosts take work again (`launched_on`). That the jobs become lost with no result is not asserted. |
| 15 | `an_agent_that_restarts_while_the_host_is_committed_does_not_double_book` | `tests/cell/whole_host_prepare.rs` | Three hosts, the first slow to prepare (200 s), three whole-host jobs; the first agent is started again with empty state at 20 s, 60 s and 100 s while its job is placed. Each hello restarts the prepare; the agent is told again and the job starts when it reports ready, every job succeeds on its one allocation, nothing is double-booked, and every host serves. |
| 25 | `a_whole_host_job_whose_agent_restarts_after_it_is_placed` | `tests/cell/whole_host_faults.rs` | A placed whole-host job's agent is started again with empty state and says hello once its host reads lost; the hello ends the job's run, and a waiting job is then placed on the host and launches its run there. The scenario shows no double booking along this path; the first job's end state is not pinned, the other two succeed and all three are placed and released. |
| 26 | `an_agent_restart_moves_the_prepare_deadline_of_its_job` | `tests/cell/whole_host_prepare.rs` | One host whose agent takes 400 s to prepare, one whole-host job; the agent is started again at 300 s, when the placement's deadline is 300 s away and the agent, told again, would report ready only after it. The deadline moves to 600 s after the hello, so the job starts on its one allocation and succeeds. The row's second half, a hello under a running whole-host job, is the scenario of row 25 above. |
| 31 | `a_lossy_wire_launches_every_run_once` | `tests/faults.rs` | A fifth of the agent wire's messages lost and the rest delayed up to 3 s each way, with workers that take 7 s to act on a reply and runs shorter than the heartbeat interval; the server sends starts again (witness `start_repeated`) and every run is launched once. Agents that run a repeated start fail `at-most-one-launch`. |
| 31 | `an_agent_that_relaunches_a_repeated_start` | `tests/broken_agent.rs` | The server sends a start again (runs shorter than the heartbeat interval, workers slower than it); agents that run the repeated start fail `at-most-one-launch`, correct agents pass with the witness `start_repeated` held. The other half of the row, an agent restart that empties the retired list, has no scenario. |
| 33 | `a_certificate_hello_commits_the_binding` | `tests/cell/store.rs` | Twelve hosts with host certificates of their own say hello at once and the server is stopped between two of their hellos; the store, read while the server is down, holds a binding for every host the server had seated, and after the restart every host is seated and serving, over SQLite and Postgres. The row's failed bindings save is not run: the cell cannot fail a commit. |
| 34 | `the_scaler_records_survive_a_restart_and_launch_nothing_twice` | `tests/cell/store.rs` | The server crashes at the scaler's first acquire, after the call reached the cloud and before its answer was read; the restarted scaler finds the machine its stored record names, makes no second acquire, and the machine's agent joins, over SQLite and Postgres. The scaler mints no token for a launched machine, so no token is asserted: the scaler retries nothing here. |
| 34 | `an_acquire_whose_answer_is_lost_and_did_not_land_is_retried_once` | `tests/cell/elastic_faults.rs` | The first acquire's answer is lost and the call did not land; the scaler holds the unresolved record for the unknown hold (30 minutes), then gives it up and launches once more: two acquires, one machine, which joins and runs the waiting run. As built the lost acquire is never sent again under its own id, so the row's retry (the same instance) does not happen here. |
| 34 | `an_unknown_answer_from_the_first_cloud_does_not_try_the_second` | `tests/cell/failover.rs` | The first of two clouds in the pool's order loses the answer to the first acquire, though the call landed; exactly one machine exists for the acquire id, it joins and runs the job, and the second cloud is never asked. The payload carries no token, so what the row asked of a token is not asserted; it is shown only in that the machine joins. |
| 35 | `a_silent_host_is_never_given_a_second_copy_of_its_run` | `tests/faults.rs` | Agents are cut off longer than the grace while they run a job no heartbeat of theirs had listed (witness `cut_with_unlisted_run`); the job is never run on another host. The start timeout is asserted by the next scenario. |
| 35 | `a_silent_host_never_requeues_a_placed_job_and_start_timeout_ends_it` | `tests/jobs.rs` | A host is cut off after a job's start reached it and before any heartbeat listed the job (witness `cut_with_unlisted_run`), for longer than the start timeout: while it is still cut off the job reads failed to start, `start-timeout`, and its allocation releasing; once the host returns, still running the job, it is told to stop, and the allocation is freed. The job has one allocation and one launch. What a cancel of such a job does is not run. |
| 36 | `a_server_restart_with_jobs_in_flight_loses_no_job` | `tests/jobs.rs` | The restart of row 3 over jobs, with four jobs queued: no running job ends and the queued ones wait and then run. The outage is 30 s, not longer than `max_queue_wait` or the retention window, so the raised deadlines are not asserted (the cell cannot set either, and an outage of an hour is past its budget). |
| 38 | `a_cancel_before_the_host_lists_the_start_ends_cancelled_and_frees_the_allocation` | `tests/jobs.rs` | Every job is cancelled while its start is on a bus that delays past the heartbeat interval and reorders, so the cancel races the start, and in some seed an agent is sent the stop of a job that no answer it read carried the start of: on this bus, which delays an answer by less than the agent's 10 s limit and drops none, the server committed the cancel before it sent the start (witness `stop_before_start`). Every job ends cancelled, for the client and in the table, no job is launched twice, and no allocation is left booked or releasing. A late start after the stop is not reachable: the agent keeps one heartbeat in flight and the server sends no start for a job with cancel intent (see "What the cell does not model" in `docs/simulation.md`); the agent's own fence against one is covered by `agent/per_job_tests.rs` and `agent/real_jobs_tests.rs`. That the allocation is freed in the same commit as the end is not asserted: a job whose start was listed before the cancel ends the same way, its allocation freed a heartbeat later. |
| 39 | `a_cancelled_whole_host_request_drops_its_place_and_the_host_serves_again` | `tests/cell/whole_host_cancel.rs` | Queued: one whole-host job cancelled while queued behind a held host ends cancelled, and a later whole-host job is placed on the host and launches its run. A cancel while marked, and one while preparing, are the next three rows. |
| 39 | `a_cancelled_whole_host_job_drops_its_mark_and_the_host_serves_again` | `tests/cell/whole_host_faults.rs` | Marked: one host runs an ordinary job for 300 s, a whole-host job waits for it with the engine's mark on the host (read from the job store at 25 s), and is cancelled at 30 s; the mark is gone, the ordinary jobs behind it are placed on the host and launch there, the first run is not cut, and the host serves. |
| 39 | `a_job_cancelled_while_its_host_prepares_is_cancelled_and_starts_nothing` | `tests/cell/whole_host_prepare.rs` | Preparing: one host whose agent takes 60 s to prepare, one whole-host job cancelled as soon as it is read placed. The server stops naming the allocation, the agent leaves `preparing`, and the job is cancelled and its allocation freed before 50 s, with no container launched, and the host serves. |
| 39 | `a_job_cancelled_while_its_host_is_silent_is_cancelled_before_the_deadline` | `tests/cell/whole_host_prepare.rs` | Preparing, silent host: the job is cancelled and its allocation freed a hundred seconds before the deadline, not tried a second time, no container launched. |
| 41 | `agents_killed_for_good_leave_no_booking_once_clients_release` | `tests/faults.rs` | Five of fifty agents die for good; their hosts read lost and take no new job, and once the clients give up and cancel, nothing stays booked on them. |
| 43 | `a_silent_host_never_requeues_a_placed_job_and_start_timeout_ends_it` | `tests/jobs.rs` | The start never completes because the host is silent, not because an image fetch sticks: after the start timeout the job fails to start, `start-timeout`; its allocation is kept, releasing, while the host is silent, and freed once the host confirms the container gone. |
The job scenario family (`tests/jobs.rs`) runs every invariant of `Invariant::ALL`, the
five job invariants among them, and states the rest with the job `Expect`s
(`Expect::jobs_read` and the thirteen after it), which read the server's job and allocation
tables as the cell read them and the cell's launch ledger. Beside rows 1, 3, 35, 36, 38
and 43 above it runs the headline over jobs (`the_headline_over_jobs`, no row: twenty
hosts, forty jobs, four agents cut off for 30 s and two killed mid-job and replaced, a
tenth of a two-hundred-host headline so that every pull request can run it; every job reaches one terminal state, none is launched twice, nothing is
double-booked and no allocation is left booked or releasing), and a host cut off for the silence limit while it runs a job (`a_host_cut_for_the_silence_limit_stops_its_job_before_the_client_runs_it_again`, no row: its real agent stops the job before the server ends it lost, and the client's run again under a new job id starts after that). Two rows the job design
closes have no scenario: row 37 needs a host the provider read absent that comes back
still running its job, which the cell cannot bring about (see [What the cell does not
model](#what-the-cell-does-not-model)), and row 42 (a cancel, then the provider reads the
host absent) is not run.

The retry family (`tests/retry.rs`, its scenarios in `tests/cell/retry.rs`) runs every
invariant of `Invariant::ALL`, the three of retry and the callback among them, over the
cell's server, which takes retry and callbacks as a shipped server does,
and its callback receiver. It covers no row of section 8 of the jobscheduler design: its
rows are those of section 8 of `docs/design/job-retry-and-completion-callback.md`. A job
that is refused or lost waits its first backoff (10 s and the job's own jitter) and then
needs another host, since the host that failed it is out of its next placement for 15
minutes and the cell's agents do not report `start-fence`; every scenario is built so that
a host is left. `a_cancel_racing_a_retry_starts_no_attempt_after_it` states the server as built: a job
whose cancel is asked while it runs on a host that is then read lost ends lost (a job with
a cancel intent is lost, not cancelled, and is not tried again), and a cancel that meets
the queued retry ends the job cancelled at once.

The partition scenario of `tests/cell/partition.rs` cuts agents off while they run, but asserts only
what the server as built and the design both promise (the invariants and every item
terminal). `a_thirty_second_partition_of_twenty_agents_loses_no_result` and
`a_forgotten_host_that_comes_back_is_seated_once` in `tests/faults.rs` cover section 7's
"Result lost" and section 6.3's retention, which are not rows of section 8.

The agreement family (`tests/agreement.rs`, its world in `tests/cell/real_agents.rs`)
checks every invariant of `Invariant::ALL` on both sides of each comparison, and beyond
them that each item's terminal is the same with fake and with real agents. It runs five
situations over eight seeds: no fault, a lossy wire (15% of messages dropped for 300 s,
witness `result_resent`), two of six agents cut off for 30 s, two agents killed and
replaced mid-run, and a start sent again to a slow worker (witness `start_repeated`). It covers no row by itself: it shows that the fake answers as the
real agent does in the situations of section 7 ("Result lost", "Duplicate start", "Stop
of an unknown job"), and its replacement is that of rows 4 and 31 (a host whose
containers and retired list died with the agent), so a scenario that pins either row
with fake agents is held to the real one there.

The real side runs the job front: the cell's real agent node (`js_sim_cell::agent::real`)
reports the per-job capability and speaks the per-job messages of the lifecycle of
`js-agent` (`agent/real_jobs.rs`).

The store family (`tests/store.rs`, its scenarios in `tests/cell/store.rs`) runs every
invariant of `Invariant::ALL` over SQLite and, with the `postgres` feature, over
Postgres. Beside rows 33 and 34 above it covers section 6.7's restart recovery over the
store (`a_restart_over_the_store_keeps_every_host_binding`: every host seated
once again under its id, nothing launched twice) and its first step, the
second server
(`a_second_server_is_refused_over_sqlite_and_starts_beside_the_first_over_postgres`: over
SQLite a second server refused with the line that names the file lock while the first runs
undisturbed, over Postgres, which has no lock, started beside it, and over both started once
the first is stopped). What becomes of the runs in flight
at the restart is not asserted (row 3 is Open). With the feature it also holds the stand-in
to Postgres: `the_sqlite_and_postgres_stores_give_the_same_trace_hash` compares the trace
hashes of a fixed list of scenarios and seeds over the two stores (the second server's
scenario is not in the list: the two stores differ there by design).

The elastic family (`tests/elastic.rs`) covers no row of section 8 yet: row 16 (a scaler
tick skipped while the last is busy) needs a slow provider; the crash after a launch of row
34 is the store family's (above), not this family's. It covers section
7's "Scaler double launch" (each acquire id launched one machine, and the cloud never ran
more of the scheduler's machines than `max_instances`) and section 6.5's idle release (every
machine released once quiet), under every invariant of `Invariant::ALL`; its bill check
holds the cloud's clock to the server's, and says nothing of the scheduler's cost.

The elastic fault family (`tests/elastic_faults.rs`, its scenarios in
`tests/cell/elastic_faults.rs`) runs every invariant of `Invariant::ALL`, the five of an
elastic pool's cloud included. Beside row 34 above it covers section 7's "Scaler double
launch" when the cloud loses the first answer and the call landed (one machine at every
step, found by the next list under the record's acquire id, and it joins) and when a list
lags 60 s (one machine, taken from the acquire's answer), and section 6.5's brake: three
boot failures in a row (machines that never say hello, given up at the boot timeout) trip
the pool after cooldowns of 10 and 20 minutes, `denied` refusals do the same by the other
route, `capacity` refusals trip nothing, `no-acquire-while-plan-only` holds until the
operator's reset through the server's route and the pool launches after it. A 429 storm
holds `throttle-honoured`; machines of the account that are not the scheduler's are never
released (`only-own-machines-released`) and count toward the quota; a machine preempted
mid-run double-books nothing and new demand gets a new machine. Row 16 (a scaler tick
skipped while the last is busy) needs a provider call that takes time, which the fake's
calls never do, so it has no scenario. Its witnesses read the cloud's counts:
`acquire_lost`, `acquire_throttled`, `acquire_refused` and `machine_preempted`.

The whole-host family covers no row. Its fifty whole-host jobs wait in the queue and
are placed as hosts become quiet, but it pins neither the order the queue serves (row 11,
advisory as built) nor what happens when a request is not presented within `regain_grace`
(row 12); it has no failed prepare and no hello under a placed job, so it does not reach row
15, 25 or 26 (the prepare family does). It holds the placement to the whole-host invariants
above, and shows `held-means-ready` and `drain-kills-nothing` failing on a history the real
cell made with one fact written in by hand.

The whole-host fault family (`tests/whole_host_faults.rs`) runs every invariant of
`Invariant::ALL`. Beside rows 25 and 39 above it covers section 6.4's "drain never cuts
work" (a job behind busy hosts placed only after the jobs on its host ended, every run
succeeding). It pins neither the order the queue serves (row 11) nor which job takes which
host. The failed prepare, the refusal, the ready report racing the deadline and the agent that
restarts while its host is committed are the prepare family's
(`tests/whole_host_prepare.rs`).

The whole-host prepare family runs every invariant of `Invariant::ALL`. Beside rows 15, 26
and 39 above it states the server's handling of a host that does not become ready:
the server's own deadline (600 s from the placement), the back-off of the failed host
(300 s) and the limit of three failed prepares are the dedicated pool's defaults, so a
silent host takes the job's try for 600 s, goes out of the job's next placement for 300 s,
and a job fails to start with `exclusive-not-ready` at its third failure. It pins neither
which host the queue offers a job first nor, for a ready report within seconds of the
deadline's sweep, which of the two wins: the sweep over thirteen preparation times shows
both outcomes (`the_race_sweep_runs_the_race_both_ways`) and holds the invariants and the
end state in each. After a `host-unsafe` refusal the job is put back in the queue and the
host is tainted, and the job is placed on another host in a later pass, as after the other
reasons: on the idle second host of two
(`a_whole_host_job_refused_host_unsafe_is_placed_on_the_other_host`), and among four busy
hosts on the first to free; the tainted host stays out of service.
