# The agent wire: stay on JSON polling, or move to the protobuf toolchain

Decision paper for step 20 of `jobscheduler-design.md` (section 12.1): "Decide whether `hello` and heartbeat move from JSON
polling to the protobuf toolchain of step 1". Section numbers refer to `jobscheduler-design.md`. This note changes no code. It
describes the wire as the code on main has it, gives the sizes, weighs three options and recommends one.

Every number is marked **measured** (read from a named file or golden text, with the command or count that produced it),
**derived** (computed here, with the arithmetic) or **chosen** (an assumption this note makes so that a number can be derived).
The durations quoted (intervals, timeouts, caps) are constants read from the code. No latency, CPU or deployment figure appears:
none was measured, and none is derived. The limits and constants in section 1 are read from the line that defines each, in the file
named beside it.

## 1. What the wire is today

**Routes and authentication.** The lease server's agent router (`crates/js-lease-server/src/agent_api.rs`, `router`) serves
`POST /v1/agent/hello`, `POST /v1/agent/heartbeat`, `POST /v1/agent/dispatch` (the dispatch poll, below), and `GET` and `POST /v1/hosts/{target}` (the routes a host calls about
itself: cordon, uncordon, show). Every request carries a verified host certificate. `authenticate` (the outermost layer of the router) admits only
a request whose connection carries one, and answers anything else 401 with the body `{"error":"host-certificate-required"}`; a bearer is not read. The hello is held to a per-credential
rate limit before its body is read (`limit_hello`: 429 `rate-limited` with `Retry-After`; `DEFAULT_HELLO_BURST` 60,
`DEFAULT_HELLO_INTERVAL` 1 s in `crates/js-agent-wire/src/lib.rs`). The session itself is proven in the body, not in a header:
a `Heartbeat` carries the `epoch` and the `session` secret the `Welcome` gave, and `Registry::heartbeat`
(`crates/js-registry/src/registry.rs`) refuses another as `stale-epoch` (409) or `session-mismatch` (403). A body that does not
decode is answered with the route's `invalid-*` code and never with the decoder's message (`decode`, `read`).

**Transport.** One HTTP/1.1 POST of a JSON body, one answer. The agent's `Transport::post` takes a `serde_json::Value`
(`crates/js-agent/src/transport.rs`). `js-client` sends `content_type("application/json")` and keeps one idle connection to the
server for the next request, for at most 8 s (`IDLE_LIMIT`, `crates/js-client/src/client.rs`), so a host's heartbeats ride one TCP
and TLS connection until the server ends it (its 10 s `header_timeout` on an idle connection, the `Connection: close` of its
`max_requests`th answer, a drain). The
server's TLS offers only `http/1.1` in ALPN (`crates/js-lease-server/src/tls.rs`). The server reads the body with
`serde_json::from_slice` whatever the content type says.

**Messages** (`crates/js-agent-wire`, protocol name `jobscheduler.agent.v1`, `PROTOCOL_MAJOR` 1):

- `Hello`: `protocol` (a `ProtocolRange` of majors), `host_id`, `pool`, `agent_version`, `instance`, `shape` (`WireShape`),
  `capabilities`, `gpu_devices`, `labels`, `phase`, `held` (the runs held), `identity` (the cloud's
  signed identity of the machine, `{"document", "signature"}` as its metadata service served them, `js_elastic::SignedIdentity`;
  sent only by an agent started with `--identity-source aws` or `gce`, absent otherwise; no server reads it yet), and `agent_process` (the id of the agent process: 32 lowercase hex characters the agent draws when a process starts, or takes over from the process before it on the host when that one stopped at a stop request (a hand-over in an update, or a drain, as a restart for a new flags file does: it leaves its id and its session's grace in the state root, the file `handover-process`, which the next one reads once, removes, and uses only within that grace), and sends in every hello of it, in the id grammar; a server that holds the host live in a session whose hello named the same process takes the hello at once instead of refusing `host-live`, so a host is not seen lost while its agent is restarted; absent from an older agent, ignored by an older server), and `swap_bytes` (the host's swap size in bytes, `SwapTotal` of `/proc/meminfo` as the agent last read it (when it starts, then once a minute for the heartbeats), 0 for a host with no swap, at most `MAX_MEMORY_BYTES`; the server keeps it in the host's row and lists it in `js host list` and `GET /v1/hosts`; swap is never room, nothing books it; absent from an older agent, from one that could not read it and from a Mac's agent, ignored by an older server), and `zswap` (whether zswap is on, true when `/sys/module/zswap/parameters/enabled` read `Y` when the agent last read it, false when it read `N`; the server lists it with the swap size as the capabilities `swap-bytes` and `zswap` of the host's shape, which the placer reads, an agent's own `capabilities` entries of those names being dropped; absent from an older agent, from one that could not read it and from a Mac's agent, ignored by an older server), and `compressor` (whether macOS's memory compressor and its swap are active: true when `sysctl -n vm.compressor.config.compressor_active vm.compressor.config.swap_active` read `1` and `1` when the agent started, false when it read two figures and either was `0`; the server lists it as the capability `compressor` of the host's shape, `true` or `false`, which the placer reads, an agent's own `capabilities` entry of that name being dropped; absent from a Linux agent, from an older agent and from one that could not read it, ignored by an older server), and `agent_start_secs` (when the agent program started, in whole seconds since the Unix epoch, as the program read its wall clock once at its start; a hand-over in place runs the new program in the same process, which reads its own start, so the time follows the program and its `agent_version`; not checked; the server keeps it in the host's row and lists it in `js host list` and `GET /v1/hosts` and as `js_host_agent_start_seconds`; absent from an older agent, ignored by an older server).
- `Welcome`: `protocol`, `epoch`, `heartbeat_interval_ms`, `grace_ms`, `pool`, `session`, `dispatch_poll` (the server serves the dispatch poll to this host), and `silence_limit_ms` (optional, skipped when absent: the silence limit `L` the server will end this host's jobs at, in milliseconds, sent only to an agent that reported the hello capability `silence-bound`; `Welcome::validate` refuses a value below 10 minutes or above 7 days; an older agent ignores it, and a welcome without it clears the limit the agent holds). Over HTTP the welcome is
  bare (200) and a refusal is the API's `{"error", "supported", "field"}` body; `HelloReply` is the transport-neutral form.
  The names `Welcome.host_credential` and `Hello.accepts_host_credential` are retired (G3) and must not be reused: an old agent's extra field is ignored by a server of this release, and an older server reads their absence as false and none.
- `Heartbeat`: `host_id`, `epoch`, `session`, `phase`, `held` (`HeldRun`), `results` (`RunResult`), `taint`, `taint_cleared` (the taint the agent
  cleared itself, until `taint_ack`; `docs/design/taint-self-clearing.md`), `tainted` (whether the agent holds a taint as it sends the beat;
  absent from an agent that predates it and from a session that runs no jobs), `exclusive_ready`,
  `exclusive_refused`, `load` (`NodeLoad`, telemetry: a malformed one reads as absent; it may carry the per-second lists `second_cpu_millis` and `second_cpu_pressure_some_permille`, and `host_swap_used_bytes`, the host's swap in use, `SwapTotal - SwapFree` of the same `/proc/meminfo` reading as `host_nonfile_bytes`, which `/metrics` lists as `js_host_swap_used_bytes`; absent from an older agent and a Mac's, ignored by an older server), and `jobs_memory_bytes`, what the jobs hold: the actions cgroup (the parent of every lease's group) measured as a job's memory series is (its non-file memory less its `zswap` plus its swap in use), so a page in zswap counts once at its whole size and nothing outside the jobs counts; the placer's memory sum reads it as the host's reading when it is there, and from an agent that sends none reads the host's non-file memory with its swap in use ([curve-sum.md](curve-sum.md)); absent, never 0, from an older agent, one that could not read the group's files and a Mac's, ignored by an older server, `nonjob_memory_bytes`, what the host holds outside its jobs: the host's non-file memory (the figure sent as `host_nonfile_bytes`) less the actions cgroup's resident non-file memory (`memory.current` less `file` plus `shmem`, less `slab_reclaimable`, which holds the compressed copies of its pages in zswap) and less the group's swapcached, clamped at 0; it is the storage service, the agent, the system's services and the kernel, and job pages in swap are in neither figure, so nothing of them is subtracted; a reading, not a margin; at most `MAX_MEMORY_BYTES`, else 400 `invalid-heartbeat`; absent from an older agent, a Mac's and an agent that could not read the files, ignored by an older server; the placer's memory sum charges it as `N` when the reading carries it with `jobs_memory_bytes` ([curve-sum.md](curve-sum.md)), `agent_rss_bytes` (the agent process's own resident memory in bytes, `VmRSS` of `/proc/self/status`, at most `MAX_MEMORY_BYTES`, which `/metrics` lists as `js_host_agent_rss_bytes`; absent from an older agent, one that could not read it and a Mac's, ignored by an older server), `disk_gib`, and the per-job lists `jobs`
  (`HeldJob`, each with its `JobResult`) and `retired_jobs`, and `seq` (the beat's sequence in its session: raised for every heartbeat the agent sends, a retry included, starting at 1 after each welcome; a server applies a beat only when its `seq` is newer than the newest it applied; absent from an older agent, ignored by an older server), and `swap_bytes` and `zswap` (the hello's two swap facts as the agent reads them now, at most once a minute: each one that differs from what the session's hello said rides every heartbeat of the session, so whichever server takes a beat learns it, and the agent's next hello says it; a beat that is not late and changes the host's claim by them has them written over the claim, in the registry and in the host's row, as a hello's would be (`swap_claim`), so a host whose swap or zswap was set up after its agent started is placed by them without a new hello or a restart; `swap_bytes` at most `MAX_MEMORY_BYTES`, else 400 `invalid-heartbeat`; absent from an older agent, a Mac's and one that could not read them, ignored by an older server).
  - `providers_down`: the mount providers whose file system the agent finds gone (a lookup of a directory one answered failed
    `ENOTCONN`, `EIO` or `ESTALE` beneath its mount root, and no probe of the root has answered since), the whole list, replacing the one
    the server holds, empty once every provider serves again; at most 64 provider names, none twice. Absent means unchanged since the last
    list the server took (none, at a hello): the agent sends a list that names a provider in every beat, and the empty one until a beat that
    carried it is answered. The server places no job that names a provider of the list on the host; a server applies the list of a late beat (`seq`) not at all. Absent
    from an older agent, ignored by an older server.
- `HeartbeatReply`: `commands`, `result_acks` (`ResultAck`), `taint_ack`, `taint_cleared_ack`, `host_taint` (the taint the server holds for
  the host once it has taken the beat, informational, absent when it holds none), `exclusive`, and the per-job lists `job_acks`
  (`JobResultAck`), `retired_acks` and `unknown_jobs` (the listed jobs the server holds no record of, which it does not stop and the agent
  keeps running; absent means none, and an older agent ignores it).
- `Command`, tagged by `type`: `job_start` (`JobStartSpec`) and `job_stop` (by `job_id`, with the optional `reason`, `StopReason`:
  `cancelled`, `ended`, `replaced`, `orphan_expired` or `operator`, each a record the server holds; absent from an older server and from a
  stop the dispatch queue carries, ignored by an older agent, and a reason this version does not know reads as `unknown`, so the stop still
  stops). A tag this version does not know reads as `Command::Unknown`, and so do the `start`, `stop` and `cancel` an older server sends
  (they left the wire in komira-ai/jobscheduler#1156); the commands beside one that reads so still arrive. The `held`, `results` and
  `result_acks` fields stay on the wire, always empty from this release (an agent of this release sends `held` and `results` empty, and a
  server of this release sends `result_acks` empty), because every earlier release sends and reads them; they are still decoded and
  checked as before.
- The live-log fields ([live-logs.md](live-logs.md), section 7), in `js-agent-wire`; the lease server sends `log_sink` and `log_grant` and stores `logs`, and the `crun` and native agents read `log_sink` and `log_grant` and fill `log_grant_state` and `logs`: `JobStartSpec.log_sink` (where to upload one job's logs;
  no secret), `HeartbeatReply.log_grant` (the host's upload credential), the heartbeat's `log_grant_state` (`stale`, `until_ms`) and
  `JobResult.logs` (each stream's length and dropped bytes). An agent announces them with the hello capability `log-upload`, and a
  server sends `log_sink` and `log_grant` only to an agent that reported it. Each is decoded as `load` is: a malformed value reads as
  absent, so a log field never refuses a start or a heartbeat.
- `JobResult.usage` (`JobUsage`: `peak_memory_bytes` and `cpu_usage_usec`, and the optional `cpu_throttle` (`CpuThrottle`: `periods` and `throttled_periods`, the `nr_periods` and `nr_throttled` of `cpu.stat`; `periods` 0 means the group had no `cpu.max`) `cpu_pressure_some_usec` (the `some` total of `cpu.pressure`) and `cpu_peak` (`CpuPeak`: `millicores` and `window_usec`, the most CPU the job's group used over any window of `window_usec` of its run: the largest `(usage_usec[i+k] - usage_usec[i]) * 1000 / elapsed` over the agent's one-second samples of `cpu.stat` with a five-second window; a run shorter than the window reports its whole-run mean with the window its wall time) and `peak_swap_bytes` (`memory.swap.peak`, the most swap the group held at once, which `peak_memory_bytes` leaves out) and `peak_open_files` (a Mac's native job: the most open files its processes held together at one sample, which its class's open-file charge is learned from), absent for an agent from before them; a `cpu_throttle`, `cpu_peak`, `peak_swap_bytes` or `peak_open_files` that does not decode reads as absent and leaves the rest of the usage), what the job's control group counted, read by the agent
  from `memory.peak` and the `usage_usec` of `cpu.stat` of the job's lease group once the job ended and before the group is
  removed. It is absent, never zero, when either file cannot be read (cgroup version 1, a kernel without `memory.peak`) and for
  a result an agent read back from its state root after a restart. It is decoded as `logs` is: a malformed value reads as absent
  and is never part of a result's acceptance. A server from before the field ignores it, and a result from an agent from before it
  reads with no usage; the lease server stores it as the job's resource usage, which is what the placement history is taught from
  (`docs/design/sizing.md`, section 7.7).
- `JobResult.host_memory` (a boolean, left out when false), set beside a `failed` outcome by an agent that tells the kernel's OOM
  killer ending the job because its host ran short of memory from it ending the job for a memory limit inside its lease (on the
  `crun` runtime, `OomOutcome::BusyNode` from the lease cgroup's `memory.events` and the actions cgroup's
  `memory.events.local`); the exit status (137) is kept. The lease server then ends the attempt with reason `HOST_MEMORY` and runs
  the job again on another host, whatever its retry policy and however often
  ([job-retry-and-completion-callback.md](job-retry-and-completion-callback.md), section 3.3;
  [memory-over-time.md](memory-over-time.md), build step 1a). The flag beside any other outcome is not read. A value that is not a
  boolean reads as false and is never part of a result's acceptance. A server from before the field ignores it, and an agent from
  before it sends none, so its kill stays a plain failure. The agent keeps it with a held result across its restart.
- `JobResult.memory_series` (`MemorySeries`: `granularity_secs`, `points`, `run_usec`, `partial` and `counts_swap`), the job's non-file memory over
  its run, sent by an agent started with `--memory-series`: at most 128 points (`MEMORY_SERIES_MAX_POINTS`), each the most of
  `memory.current - (file - shmem) - slab_reclaimable` of the job's group the agent's about-once-a-second polls saw in `granularity_secs` seconds of
  the run, in MiB rounded up (`MEMORY_SERIES_BYTES_PER_POINT`), in order from its start; on a Mac, whose native runtime sends it too,
  the physical footprint of the run's processes together, which counts no file page either. The crun runtime adds the group's pages
  in swap to each sample and sends `"counts_swap":true` (left out when false): `memory.current` does not count a page in swap, which
  the job still holds. A page in zswap holds a swap slot, so `memory.swap.current` counts it at its whole size, and its compressed
  copy is charged to `memory.current` (`zswap` of `memory.stat`). A page in the swap cache is in memory and keeps its slot, so both
  count it, and the kernel counts the swap cache among the group's file pages (`file` holds `swapcached`), so `file - shmem` takes it
  off the memory side already. A sample is `memory.current - (file - shmem) - slab_reclaimable - zswap + memory.swap.current`,
  each subtraction stopping at 0, so each page counts once at its whole size; a group without `memory.swap.current` (a kernel that
  does not account a group's swap) samples as before, its compressed copies kept. A server takes the largest point of a whole series
  that counts swap as what the run held, and adds no swap peak to it. A series without the key (an agent from before it, a Mac's)
  counts no swap, and the server adds the run's swap peak to its largest point as before. A server from before the key ignores it
  and adds the swap peak to a series that counts swap already, so a run that swapped is taken as holding more than it did, by at
  most its swap peak; a series that did not swap is read the same by both. Pairs are combined by their maximum when a
  run outlasts its points, and a span with no sample holds the last sample before it. It is decoded as `cpu_series` is: only a
  power-of-two granularity and at most 128 points decode, anything else reads as absent, and a server from before it ignores it.
  The job service books a class's memory from its peak (`docs/design/sizing.md`, section 7.7).
- `JobResult.cpu_series` (`CpuSeries`: `granularity_secs`, `points`, `run_usec` and `partial`; the design of
  komira-ai/jobscheduler#1033, section 3), the job's CPU over its run: at most 128 points (`CPU_SERIES_MAX_POINTS`), each the mean CPU of the job's group over
  `granularity_secs` seconds of the run in sixteenths of a core, in order from its start. The series starts at one second a point;
  each time a run outlasts its points, neighbouring points are combined in pairs by their mean and the granularity doubles. The last
  point is the mean over what is left of the run after the others. `run_usec` is the run as the agent measured it on its monotonic
  clock, from the moment the container was started to the poll that saw it end (at most one worker step, a second, after the end);
  `partial` (left out when false) marks a run the agent adopted after a restart of its own, whose series starts at its first sample
  after the restart. The `crun` runtime of an agent started with `--cpu-series` sends it, and so does a Mac's native runtime (its
  points from the CPU time of the run's processes, sampled at each poll); other runtimes and agents send none. It
  decodes only when well formed (a power-of-two granularity, at most 128 points of 16 bits) and is decoded as `logs` is: anything
  else reads as absent and is never part of a result's acceptance. A server from before the field ignores it.
- `JobStartSpec.sizing` (`StartSizing`: the optional `class`, and `cpu` and `memory`, each `named`, `class`, `fallback`, `cold` or
  `over-cap`), what the job's booking came from: its size class, and for each of its CPU and memory whether the job named it or
  which history sized it. The lease server fills it from the job and its allocation's `sized_from`; the agent writes it in its
  journal at the job's start and its result, and decides nothing by it. A name the agent does not know reads as `unknown`, a class
  that is no history key (1 to 512 bytes of printable ASCII: a build target's full path with its action kind is one) is left out, and
  the field is decoded as `logs` is; an agent from before it ignores it, and an agent from before the 512-byte class leaves out a
  class outside the grammar of an id. The result's journal line writes the class as one word, or in double quotes (`"` and `\`
  escaped by a `\`) when it holds a space, a `"` or a `\` or is `-`.
- `JobStartSpec.egress_class` (`EgressClass`: `target`), which allow-list a job at the level `allow-list` reaches: absent for
  the host's (`--egress-allow`), `target` for the agent's `--egress-target-allow` (none when that flag is not given). The lease
  server sends it for a container job of the client class `target` at the level `allow-list`, and only to a host whose hello
  reports the capability `egress-target` with the value `yes`; to any other host the start is not sent (fail closed: an agent from
  before the field ignores it and would give the job the host's list). An unknown value fails to decode, as an unknown level does.
- `JobStartSpec.principal` (`PrincipalClass`: `trusted` or `untrusted`), whether the client that submitted the job is trusted
  (`[[client]] trusted`), read from the server's configuration at the start. The lease server sends it on every start; the agent
  names it in every call to the mount providers of the job's sources (`Source.principal_class` of `provider.proto`). An agent
  from before the field ignores it, and its providers then see no class, which a provider reads as untrusted.
  `crates/js-agent-wire/tests/previous_release.rs` decodes a start carrying both fields with the previous release's types.

**A job the server holds no record of is not stopped.** The server sends `job_stop` only for a record it holds of the job on the host:
its end (`ended`), its client's cancel (`cancelled`), or an attempt of it on this host that ended, after which the job was queued or
placed again (`replaced`); and, for a job it holds no record of, after the bound or an operator's end (`orphan_expired`, `operator`). A
listed job it holds no record of (a server on an empty, restored or older table, a wrong database, a replica behind) is named in
`unknown_jobs` and kept by the agent; the server keeps it as an orphan of the host and places nothing more there while it is listed
(`crates/js-lease-server/src/orphans.rs`). The agent reports a stop's reason and a change of `unknown_jobs` as lines of its own, and acts
on a stop the same whatever its reason. Both fields are additive: an agent from before them stops every job it is told to stop and
ignores the list, and a server from before them sends neither (`crates/js-agent-wire/tests/stop_reason.rs`).

The per-job messages are the only commands in major 1. An agent announces them with the hello capability
`per-job` (`PER_JOB_CAPABILITY`), and the wire crate's rule is that a server sends `job_start` and `job_stop` only to an agent that
reported it; an agent lists a job a job start began only under `jobs`, never in `held` or `results`
(`crates/js-agent-wire/src/per_job.rs`). The agent side is built: the agent reports `per-job` (`crates/js-agent/src/contract.rs`)
and carries out both commands. The server side is built too: the lease server adds `job_start`, `job_stop`, `job_acks` and
`retired_acks` to the reply of an agent that reported `per-job` (`add_jobs` in `crates/js-lease-server/src/agent_api.rs`). The server
has no run path: the registry never queues a command for a run, and the wire has no command or acknowledgement for one. It answers the
heartbeat of an agent that still keys its work by run, a previous release's, and nothing more (`answer` in
`crates/js-registry/src/registry/beat.rs`): no command and no `result_acks`; the `held` and `results` it lists are read and not answered. The
rest of the reply is empty apart from the taint acknowledgements and `host_taint`, and the job half is added as above. The registry still records `held` from a hello and a heartbeat. The capabilities
`one-job` (`ONE_JOB_CAPABILITY`) and `run-files` gate start fields an older agent would silently ignore.

**The dispatch poll.** An agent that runs jobs announces the hello capability `dispatch-poll` (`DISPATCH_CAPABILITY`, `crates/js-agent-wire/src/dispatch.rs`) and polls `POST /v1/agent/dispatch` (`DispatchPoll`: host, epoch, session, and the acknowledgements of what it took; answered with `DispatchReply`) only when its welcome says `dispatch_poll`. A server that serves the poll to a host leaves the starts and stops its dispatch queue carries out of that host's heartbeat reply; a host whose welcome lacks the flag gets them in the heartbeat reply as before. Every additive: an older server never sets the flag, an older agent never reports the capability. The poll's rules, the agent's backoff and the queue are in `multi-instance.md`, section 0.2.

The fence of a job start is the pair it already carries, `job_id` with `allocation_id`; no field is added for it, and no existing
body encodes differently (`crates/js-agent-wire/tests/start_fence.rs`). An agent that enforces it reports the hello capability
`start-fence` (`START_FENCE_CAPABILITY`), beside `per-job`: it skips a job start whose fence it retired (a job that ended, was
stopped or cancelled, or that it did not start for a silence of the server; a `job_stop` for a job it does not hold names no
allocation and retires every fence of the job, unless it is a `replaced` stop and the agent retired the fence of an ended attempt of
that job, when the stop is for that attempt and retires nothing more), keeps the retired fences in its state root across a restart, takes the same job
under a new allocation, and starts nothing once it has not heard the server for its intake bound (`--silence-stop`, 300 s by
default, at most one second below the job bound `A` below): each job that waits to start is not started, its fence is retired and it
is reported `failed_to_start` with the detail `silence-stop`, and so is every start that comes while the silence lasts. For this
bound any answer the server wrote to a hello or a heartbeat (a JSON body, whatever its status, a 503 with its `error` code
included) is hearing it; a transport error or a proxy's empty answer is not. Its running jobs run on to their own limits while the
silence is shorter than the job bound.

**The silence bound.** An agent also reports the hello capability `silence-bound` (`SILENCE_BOUND_CAPABILITY`) wherever it reports
`start-fence`, and the server puts its silence limit `L` (`server.silence_limit`, 30 minutes by default) in the `silence_limit_ms`
of that agent's welcome, and in no other's. The agent counts a second clock, restarted only by a 200 welcome or a 200 heartbeat (a
refused beat, a 503 or a 409 leaves it where it was, because the server writes the host's last-heard time only for a beat it
applies). At `A = L - S - 70 s` of that clock, where `S` is its stop grace (`--stop-grace`), it retires the fence of every job it
holds (running, waiting to start and creating) and stops them all at once: SIGTERM to each, one shared stop grace, then a kill of
the survivors in one sweep. A job that was running or being created is reported `killed` with the detail `silence-stop`, and one
that had not started `failed_to_start` with the same detail. It writes the heard time and `L` to its state root, so a restarted
process counts on from the same time. A welcome whose limit leaves `A` at zero or less (`S + 70 s >= L`) is refused naming
`--stop-grace`; a welcome without the field clears the limit, and then no running job is stopped for silence. The server ends a
silent host's jobs `lost` (cause `host-silent`) only at the limit it sent, counted from the host's last heard time, and only while
the epoch of that welcome is still the host's row's, so a host whose agent never reported the capability has its jobs ended by no
silence. The server never places a job again for its host's silence: it keeps their room booked, and tells the host to stop each
one when it is heard again; the start timeout of a placed or starting job may end that attempt sooner. The rule and its numbers
are in [silent-host.md](silent-host.md). A server that does not see the capability can expect none of this.
An agent also reports `killed` with the detail `host-stop` each job it stopped for its own end rather than at the server's word
(a drain past its wait, a wind-down after a refusal for good). The server ends a job reported `killed` with that detail (or with
`silence-stop`, as an earlier agent reports a job it stopped for a silence) as lost, the host's end, which its retry policy retries
on another host; a `killed` result without one is a stop the server asked for, or the job's own end: an agent on macOS reports
`killed` with the detail `open-files-over` a job it stopped because its processes together held more than its share of the
host's open-file table, which the server ends as the job's own failed exit, not as lost. A `failed_to_start` with `silence-stop` is a refusal
for a cause of the host's, which the retry policy retries too.
A run start is fenced by its run id alone, as before.

A job start carries the optional `placed_at_ms` (`JobStartSpec.placed_at_ms`): the server's Unix time in milliseconds at which it placed the
job. It is for the agent's start timeline alone (`docs/runbooks/start-timeline.md`), which reads from it the time from placement to the
start's arrival; the agent decides nothing by it and the start's checks do not look at it. It is left out when the server sends none, and a
reader that predates it ignores it (`crates/js-agent-wire/tests/previous_release_v0_1_208.rs`).

**Cadence.** The welcome sets the heartbeat interval and the grace; the defaults are `DEFAULT_HEARTBEAT_INTERVAL_MS` 5,000 and
`DEFAULT_GRACE_MS` 15,000, and a grace must exceed two intervals (`grace_covers_heartbeats`). `Welcome::validate` holds the interval
between `MIN_HEARTBEAT_INTERVAL_MS` 250 and `MAX_HEARTBEAT_INTERVAL_MS` 3,600,000 and the grace to at most `MAX_GRACE_MS`
86,400,000. A start rides on the reply to the host's next heartbeat and is resent on every reply until the host lists it (section
5.7, step 3). To an agent that reported `held-beat` the server holds a reply with nothing to send open for up to the interval (at
most 5 s; at most 200 ms when the beat lists a job `starting` that a hold first saw so less than 2 s ago) and answers it as soon as a job is placed on the host; such a reply says `beat_now`, and the agent sends its next
heartbeat at once ([held-beat.md](held-beat.md)). For a host that polls dispatch, a placement ends the hold and a beat with such a
start (one listed `starting`, however long) is answered at once (or, after another such answer less than 200 ms before, at the end
of those 200 ms), both without `beat_now`, so the agent's next heartbeat leaves when its worker has news. On any 409 to a heartbeat (the server sends `stale-epoch` or `unknown-host`) or a 403 `session-mismatch`, the agent
says hello again at once if its last heartbeat was accepted (`verdict` in `crates/js-agent/src/session/verdict.rs`). Only the refusals
an operator must resolve are fatal: 401, the 403s `unknown-pool`, `host-bound`, `host-listed`, `shape-not-accepted`, `host-contract`,
`execution-mismatch` and `certificate-host-mismatch` (a host certificate that names another host), and 400 `unsupported-protocol`. They end the session and the agent exits with status 2, leaving its running
jobs to its next process to adopt as at an update's stop (`crates/js-agent/src/run.rs`); the tests `refused_hello_is_fatal_per_code`
and `answers_no_operator_must_act_on_are_retried_and_keep_the_session` hold each code to its outcome. Every other answer is retried
and keeps the session: 404, 413 `body-too-large`, 422, 400 `invalid-hello` or `invalid-heartbeat`, any other 403, 403 `pool-full`,
408, 429 and every 5xx, since a server rolled back, misrouted or half deployed answers them for a while. The retried answers and a
server that cannot be reached wait a jittered time between half and all of a ceiling that doubles from 1 s (`BASE`) to 60 s (`CAP`),
raised to a server's `Retry-After` but never past `RETRY_AFTER_CAP` 120 s (`Backoff::next`, `crates/js-agent/src/backoff.rs`; the
constant is in `crates/js-agent-wire/src/lib.rs`).

**Limits** (`crates/js-agent-wire/src/limits.rs` unless named):

| Limit | Value | What it bounds |
|---|---|---|
| `MAX_HELD` | 4,096 | held runs, jobs, retired job ids, retired acks in one heartbeat or reply |
| `MAX_RESULTS` | 4,096 | results in a heartbeat; run and job acks in a reply |
| `MAX_COMMANDS` | 1,024 | commands in one reply |
| `MAX_ID_LEN` | 128 bytes | the ids of a message (run, lease, job, allocation, host, pool, instance); `session` has `MAX_SESSION_LEN` 128 and a lease id inside a load `MAX_LEASE_REF_LEN` 41 |
| `MAX_IDENTITY_DOCUMENT_LEN`, `MAX_IDENTITY_SIGNATURE_LEN` | 16 KiB; 4 KiB | a hello's `identity`: its `document` (at least 1 byte) and its `signature` (may be empty) |
| `MAX_DETAIL_LEN`, `MAX_LOG_STREAM_LEN` | 1,024 bytes; 8 KiB | a result's `detail` (and a job result's `input_failure`); each log stream of a result's tail |
| `MAX_LOAD_BYTES` | 28 KiB | a `NodeLoad` at every cap, serialised |
| `MAX_LOAD_SECONDS` | 16 | values in each of a load's `second_cpu_millis` and `second_cpu_pressure_some_permille` (three beats at the 5 s default) |
| `HEARTBEAT_BODY_BUDGET` | 65,536 bytes | the heartbeat body; "the server's own limit must equal it" |
| `BODY_LIMIT` (`js-lease-server/src/api.rs`) | 64 KiB | the request bodies of the agent routes; for hello and heartbeat `read` in `agent_api.rs` answers 413 `body-too-large` |
| `REPLY_LIMIT` (`js-client/src/client.rs`) | 1 MiB | the largest answer the client reads |
| `max_connections` (`js-lease-server/src/config.rs`) | 256 | connections the server holds at once (section 11) |

`MAX_HELD` and `MAX_RESULTS` allow far more than a 64 KiB body can carry; the doc of `HEARTBEAT_BODY_BUDGET` says so. The agent
holds what it lists to the body itself (`crates/js-agent/src/lifecycle/machine/listing.rs`). The body less a reserve of
`MAX_LOAD_BYTES` and a 4 KiB envelope (`ENVELOPE_MARGIN`) leaves 32,768 bytes for the lists. Of these the held entries (`held`, and
`jobs` without their results), each measured at its longest state, may take `LISTED_BUDGET` 24,576, which leaves `RESULT_RESERVE`
8 KiB, more than the largest result without a log tail weighs (a test builds one). A start that would take the entries past that is
skipped `Full` (`Lifecycle::listable`, in `may_start`) and the server sends it again; at 128-byte ids that is 147 entries. The same
bound holds a restart: a container to take over past it is stopped and removed, and a result file past it is removed, each with a
finding. The retired job ids, at most `RETIRED_LISTED` 96 (`crates/js-agent/src/lifecycle/machine/per_job.rs`), go out first, oldest
first, as far as the entries leave room (all 96 unless the entries are near their bound), because the first listing after a hello
loses a job it neither lists nor names retired. The results go out after them, oldest first, up to the first that does not fit; that
one and the ones after it wait for a later beat, a job's entry listed without its result meanwhile (the server leaves a listed job
that has no result as it is, so neither loses nor restarts it, and the first listing after a hello still names every job)
(`Lifecycle::fit`). With no retired id waiting for the server's record, the oldest result always fits. Before any result waits, the agent cuts log tails to fit all of them, by halving and then dropping them (`Lifecycle::fit_log_tails` in
`crates/js-agent/src/lifecycle/machine/tails.rs`), and notes a `log-tail-cut` and a `log-tail-shed` finding, once each for a run,
in its log. So a beat the agent builds stays within the body. The lease server counts each hello and heartbeat it refuses 413 `body-too-large` under `js_agent_bodies_too_large_total`, by
route (`crates/js-lease-server/src/metrics.rs`), since the agent only retries such a beat and cannot report it.

**The rule for change** (`crates/js-agent-wire/src/protocol.rs` and the crate's "Compatibility rule"): servers upgrade before
agents. Within a major, fields are only added; a receiver ignores fields it does not know; a field a sender may leave out has a
default on decode. An unknown value of `Outcome`, `Ack`, `HeldState` or `Command` reads as that enum's `Unknown` variant. The other
enums do not, each on purpose: an unknown `Phase` reads as `Quarantined` (it takes no work; test `unknown_phase_reads_quarantined`);
an unknown exclusive-refusal code reads as `RefusalReason::SetupFailed` (`refusal_codes_round_trip_and_unknown_reads_setup_failed`);
and an unknown `Isolation`, `os` or `arch`, and an unknown value of the run and native bodies' `NetworkLevel`, `Placement`,
`OutputKind`, `TreeUnavailable` or `InputRef` type (`crates/js-agent-wire/src/native.rs`, none of which has a catch-all variant),
and of a job start's `Layer` type, `MountSource` type, `MountMode`, `Propagation` or `PortProtocol`
(`crates/js-agent-wire/src/rootfs.rs`, none of which has one either), fails the decode of
that one start, which then reads as `Command::Unknown` while the commands beside it arrive
(`unknown_isolation_is_typed_error_not_contained` and `unknown_enum_values_leave_known_entries_intact` in `tests/decode.rs`,
`an_unknown_confinement_value_reads_as_an_unknown_command` in `tests/native_job.rs`, `an_unknown_platform_reads_as_an_unknown_command`
in `tests/one_job.rs`, `an_unknown_layer_kind_or_mount_mode_reads_as_an_unknown_command` in `tests/rootfs.rs`). A set of messages is added within a major by new `Command` variants, list fields absent when empty, and a hello
capability, not by a new major, because `ProtocolRange::negotiate` would drop every agent of the older major from a server that left
it. A change that cannot be made that way is a new major.

## 2. Sizes

### How the protobuf sizes are derived

No `.proto` file for the agent wire exists, so the protobuf sizes below rest on a schema this note **chooses**: proto3; each message's
fields numbered from 1 in the order the Rust struct declares them; each enum with `UNSPECIFIED = 0` and its values from 1 in the
order the Rust enum declares them (the convention of `crates/js-proto`); `map<string, string>` for the maps; `Command` a message
whose `oneof` holds one sub-message per variant; repeated integers packed; a zero, empty or absent field not written.

Encoding rules used: a field's tag is 1 byte for numbers 1 to 15 and 2 bytes for 16 to 2,047; a varint takes one byte per started 7
bits of its value (1 byte up to 127, 2 up to 16,383, 3 up to 2,097,151; 2^30 needs 5, 2^34 needs 5, 2^36 needs 6); a string or
sub-message is its tag, its length as a varint, and its bytes; a map entry is a sub-message with key 1 and value 2; a negative
`int32` is written as a 10-byte varint (a `sint32` is not).

JSON sizes are of the compact form `serde_json` writes. For the files under `crates/js-agent-wire/tests/fixtures/v0.1.135/` they are
**measured** with `jq -c . <file> | tr -d '\n' | wc -c` (the files themselves are indented: 568, 375 and 755 bytes by `wc -c`). For
golden text in a test they are **measured** by counting the characters of the literal, or of the compact form of a `json!` value.

### Worked example: the hello (`fixtures/v0.1.135/hello.json`)

| Field (number) | Content | Bytes, derived |
|---|---|---|
| `protocol` (1) | sub-message: `min` 1 (1+1), `max` 1 (1+1) = 4 | 1+1+4 = 6 |
| `host_id` (2) | 6-byte string | 1+1+6 = 8 |
| `pool` (3) | 8-byte string | 1+1+8 = 10 |
| `agent_version` (4) | 5-byte string | 1+1+5 = 7 |
| `instance` (5) | `provider` 3 bytes (5), `instance_id` 6 bytes (8) = 13 | 1+1+13 = 15 |
| `shape` (6) | `cpu_millis` 8,000 (1+2), `memory_bytes` 2^34 (1+5), `gpus` 1 (1+1), `gpu_class` 11 bytes (1+1+11), `max_leases` 4 (1+1) = 26 | 1+1+26 = 28 |
| `capabilities` (7) | one entry: key 2 bytes (4), value 5 bytes (7) = 11 | 1+1+11 = 13 |
| `gpu_devices` (8) | `index` 0 (not written), `uuid` 5 bytes (7), `model` 4 bytes (6), `memory_bytes` 2^36 (1+6) = 20 | 1+1+20 = 22 |
| `labels` (9) | one entry: key 4 bytes (6), value 2 bytes (4) = 10 | 1+1+10 = 12 |
| `phase` (10) | `SERVING` = 1 | 1+1 = 2 |
| `held` (11) | `run_id` 5 bytes (7), `state` `RUNNING` = 2 (2) = 9 | 1+1+9 = 11 |
| **Total** | 6+8+10+7+15+28+13+22+12+2+11 | **134** |

JSON: **451** bytes, measured.

### Worked example: the welcome (golden text in `welcome_and_hello_reply_wire_forms`, `tests/golden.rs`)

`protocol` 1 (1+1 = 2), `epoch` 9 (2), `heartbeat_interval_ms` 5,000 (1+2 = 3), `grace_ms` 15,000 (1+2 = 3), `pool` 8 bytes
(1+1+8 = 10), `session` 8 bytes (10): 2+2+3+3+10+10 = **30** bytes, derived. JSON: **109** bytes, measured (the compact form of
the `json!` value of the bare `Welcome`, which is what the hello route sends; the tagged `HelloReply` form, with `"type":"welcome"`,
is 126).

### Worked example: a heartbeat with a result and a taint (`fixtures/v0.1.135/heartbeat.json`)

| Field (number) | Content | Bytes, derived |
|---|---|---|
| `host_id` (1) | 6-byte string | 8 |
| `epoch` (2) | 3 | 2 |
| `session` (3) | 8-byte string | 10 |
| `phase` (4) | `DRAINING` = 5 | 2 |
| `held` (5) | `run_id` 5 bytes (7), `state` `EXITED_UNACKED` = 3 (2) = 9 | 1+1+9 = 11 |
| `results` (6) | `run_id` 5 bytes (7), `lease_id` 3 bytes (5), `outcome` `TIMED_OUT` = 4 (2), `exit_code` 137 (1+2), `detail` 10 bytes (12) = 29 | 1+1+29 = 31 |
| `taint` (7) | `reason` 14 bytes (16), `run_id` 5 bytes (7), `check` 9 bytes (11) = 34 | 1+1+34 = 36 |
| **Total** | 8+2+10+2+11+31+36 | **100** |

JSON: **304** bytes, measured.

### Worked example: an idle heartbeat and an idle reply

The golden text of `exclusive_wire_form` (`tests/golden.rs`) has a heartbeat with empty `held` and `results` and an
`exclusive_ready` of `"7-1"`: 117 bytes, measured. Without `,"exclusive_ready":"7-1"` (24 bytes) it is the idle heartbeat:
117 − 24 = **93** bytes JSON, derived. Its phase is `draining`; a serving host's is one byte shorter, 92. In protobuf only the first
four fields are written: 8+2+10+2 = **22** bytes, derived (the same for either phase).

The reply golden text of the same test, `{"commands":[],"result_acks":[],"taint_ack":false,"exclusive":"7-1"}`, is 68 bytes, measured;
without `,"exclusive":"7-1"` (18 bytes) the idle reply is 68 − 18 = **50** bytes JSON, derived. In protobuf every field of an idle
reply is empty or false and none is written: **0** bytes, derived (a `taint_ack` of true would be 2).

### Worked example: a reply with commands (`fixtures/v0.1.135/reply.json`)

This example is computed from the frozen fixture of that release, which carries the run commands (`start`, `stop`, `cancel`) and a
`result_acks` entry the current wire no longer has: this release reads those commands as `Command::Unknown` and sends no such reply.
The start, a `JobSpec` (`run_id` 1, `lease_id` 2, `image` 3, `run` 4, `os` 5, `arch` 6, `native` 7, `args` 8, `limits` 9,
`gpu_indices` 10, `mounts` 11, `files` 12, `isolation` 13, `labels` 14, `heartbeat_seq` 15, `valid_for_ms` 16, `bundle` 17):

| Field (number) | Content | Bytes, derived |
|---|---|---|
| `run_id` (1), `lease_id` (2) | 5 and 3 bytes | 7 + 5 = 12 |
| `image` (3) | 84 bytes (`ubuntu:24.04` 12, `@` 1, `sha256:` 7, 64 hex digits) | 1+1+84 = 86 |
| `args` (8) | two strings of 4 and 3 bytes | 6 + 5 = 11 |
| `limits` (9) | `cpu_millis` 2,000 (1+2), `memory_bytes` 2^30 (1+5), `pids` 512 (1+2), `wall_ms` 60,000 (1+3) = 16 | 1+1+16 = 18 |
| `gpu_indices` (10) | packed, one value 0 | 1+1+1 = 3 |
| `mounts` (11) | `root_name` 5 bytes (7), `rel` 8 bytes (10), `ro` true (2) = 19 | 1+1+19 = 21 |
| `isolation` (13) | `HOST` = 2 | 2 |
| `labels` (14) | key 4 bytes (6), value 5 bytes (7) = 13 | 1+1+13 = 15 |
| `heartbeat_seq` (15) | 7 | 1+1 = 2 |
| `valid_for_ms` (16) | 10,000; a 2-byte tag | 2+2 = 4 |
| **JobSpec** | 12+86+11+18+3+21+2+15+2+4 | **174** |

The `Command` around it: `start` (1) is 1+2+174 = 177 (the length 174 is a 2-byte varint), and the `commands` (1) entry of the reply
is 1+2+177 = 180. A `stop` with `run_id` `"r1"`: inner 1+1+2 = 4, in the `Command` 1+1+4 = 6, as a `commands` entry 1+1+6 = 8; a
`cancel` the same, 8. `result_acks` (2): `run_id` 2 bytes (4), `ack` `UNKNOWN_LEASE` = 4 (2) = 6, as an entry 1+1+6 = 8. `taint_ack`
(3) true: 2. Reply: 180+8+8+8+2 = **206** bytes, derived. JSON: **559** bytes, measured.

### A busy heartbeat

Two shapes, both with the envelope of the idle heartbeat (93 bytes JSON, 22 protobuf) and ids at `MAX_ID_LEN` (128 bytes):

- one held run, `{"run_id":"<128>","state":"exited_unacked"}`: JSON 11+128+11+14+2 = 166 bytes; protobuf `run_id` 1+2+128 = 131
  and `state` 2, so 133 inside and 1+2+133 = 136 as an entry. Derived.
- one result with no `exit_code`, `detail` or `log_tail`, `{"run_id":"<128>","lease_id":"<128>","outcome":"timed_out"}`: JSON
  11+128+14+128+13+9+2 = 305 bytes; protobuf 131+131+2 = 264 inside, 1+2+264 = 267 as an entry. Derived.

The shape `a_load_at_every_cap_with_96_held_and_8_results_stays_under_the_budget` (`tests/hostile_load.rs`) holds to 48 KiB, without
its load: 96 held runs and 8 results. JSON 93 + 96×166 + 95 commas + 8×305 + 7 commas = **18,571** bytes; protobuf
22 + 96×136 + 8×267 = 22 + 13,056 + 2,136 = **15,214** bytes. Derived. That test adds a `NodeLoad` at every cap, which
`MAX_LOAD_BYTES` bounds at 28 KiB of JSON; its protobuf size is not derived here (open point 5).

At the documented list maxima, `MAX_HELD` 4,096 held runs and `MAX_RESULTS` 4,096 results of the shapes above: JSON
93 + 4,096×166 + 4,095 + 4,096×305 + 4,095 = **1,937,499** bytes; protobuf 22 + 4,096×136 + 4,096×267 = **1,650,710** bytes.
Derived. They are 1,937,499 ÷ 65,536 = 29.6 and 1,650,710 ÷ 65,536 = 25.2 times the 65,536-byte body the server reads, so **the
body limit, not the list caps and not the encoding, is what bounds a heartbeat**. Within it, with the envelope, n held runs take
92 + 167n bytes of JSON (93 + 166n + n − 1 commas), so (65,536 − 92) ÷ 167 = 391 fit, and 22 + 136n of protobuf, so
(65,536 − 22) ÷ 136 = 481 fit (both rounded down): 481 ÷ 391 = 1.23 times as many. Derived. Past those counts the beat would be over
the limit with no tail left to cut, in either encoding; protobuf moves the point, it does not remove it. The agent stops well before
it: it takes a start only while its entries, at their longest state, stay within 24,576 bytes, 147 entries of 167 bytes at 128-byte
ids, and leaves the rest of the body to the load, the envelope and the results (section 1). The registry once sent a host at most 256 live runs (its run table is deleted), and 256 held runs at 128-byte ids are
92 + 167 × 256 = 42,844 bytes of JSON, inside the limit; a host that adds results, jobs and a load to that comes nearer. Derived.

Log tails are where the two differ most. JSON writes a control character that has no short escape (anything but `\b`, `\t`,
`\n`, `\f`, `\r`, which take 2 bytes) as `\u00XX`, six bytes for one, and `tails.rs` says so; a protobuf `string` holds the raw
byte. In the worst case two streams of 8 KiB of such characters are 2×8,192×6 = 98,304 bytes of JSON, more than the whole body (the
agent cuts them to fit, `results_room` in `listing.rs`), and 2×(1+2+8,192) = 16,390 bytes of protobuf for the two strings, 1+3+16,390 = 16,394 with
the `LogTail` sub-message around them. Derived.

### The live-log fields

The fields of [live-logs.md](live-logs.md), section 7, in the compact JSON `serde_json` writes, each at its bounds (a `u64` at its 20
digits), with the comma that joins it to the message. Derived, and measured by the wire's tests
(`a_reply_with_a_maximum_credential_fits_the_reply_bound`, `a_heartbeat_with_log_fields_stays_inside_the_totals_the_existing_test_fixes`).

- `logs` in a result, `,"logs":{"stdout_bytes":N,"stderr_bytes":N,"stdout_dropped":N,"stderr_dropped":N}`: 1 + 7 + 1 + (15 + 20) +
  1 + (15 + 20) + 1 + (17 + 20) + 1 + (17 + 20) + 1 = **157** bytes per result.
- `log_grant_state` in a heartbeat, `,"log_grant_state":{"stale":false,"until_ms":N}`: 1 + 18 + 1 + 13 + 1 + (11 + 20) + 1 = **66**
  bytes per beat.
- `log_grant` in a reply, with `access_key_id` and `secret_access_key` at 128 bytes and `session_token` at 4,096:
  1 + 12 + 1 + (16 + 130) + 1 + (20 + 130) + 1 + (16 + 4,098) + 1 + (16 + 20) + 1 = **4,464** bytes, under the 1 MiB `REPLY_LIMIT`.
- `log_sink` in a start, with `endpoint` at 512 bytes, `region` 64, `bucket` 63 and `prefix` 577:
  1 + 11 + 1 + (11 + 514) + 1 + (9 + 66) + 1 + (9 + 65) + 1 + (9 + 579) + 1 + (13 + 5) + 1 = **1,298** bytes.

- `usage` in a job's result, `,"usage":{"peak_memory_bytes":N,"cpu_usage_usec":N}`: 1 + 7 + 1 + 1 + (20 + 20) + 1 + (17 + 20) + 1 =
  **89** bytes per result. The three optional counters, `,"cpu_throttle":{"periods":N,"throttled_periods":N}`,
  `,"cpu_pressure_some_usec":N` and `,"cpu_peak":{"millicores":N,"window_usec":N}`, add 89 + 46 + 82 = 217 more at 20 digits each, so **306** bytes;
  the swap peak, `,"peak_swap_bytes":N`, adds 39 more, so **345** bytes in all (the three figures measured by
  `usage_at_its_widest_adds_its_documented_bytes_to_a_result`). The agent's `results_room` counts it with the rest of the result.
- `cpu_series` in a job's result, `,"cpu_series":{"granularity_secs":N,"points":[...],"run_usec":N,"partial":true}` with 128 points
  of 5 digits: 14 + (1 + 19 + 10) + 11 + (128 × 5 + 127) + 1 + (1 + 11 + 20) + 15 + 1 = **871** bytes per result (measured by
  `a_series_at_its_widest_adds_its_documented_bytes_to_a_result`). The agent's `results_room` counts it with the rest of the result.
- `memory_series` in a job's result, `,"memory_series":{"granularity_secs":N,"points":[...],"run_usec":N,"partial":true,"counts_swap":true}` with 128
  points of 10 digits: 17 + (1 + 19 + 10) + 11 + (128 × 10 + 127) + 1 + (1 + 11 + 20) + 15 + 19 + 1 = **1,533** bytes per result
  (measured by `a_series_at_its_widest_adds_its_bytes_to_a_result` in `tests/memory_series.rs`). The agent's
  `results_room` counts it with the rest of the result.
- `second_cpu_millis` and `second_cpu_pressure_some_permille` in a heartbeat's load (the per-second busy CPU and CPU pressure of the whole
  host, from `/proc/stat` and `/proc/pressure/cpu`, on a Mac from its CPU load ticks with no pressure list; the design of komira-ai/jobscheduler#1033, section 3; sent by an agent started with `--host-second-samples`), `,"second_cpu_millis":[...]`
  with 16 values of 10 digits: 22 + (16 × 10 + 15) + 1 = 198, and `,"second_cpu_pressure_some_permille":[...]` with 16 values of 4 digits: 38 + (16 × 4 + 15) + 1 = 118, so **316**
  bytes per heartbeat at the widest (measured by `the_lists_at_their_widest_add_their_documented_bytes_to_a_load`; the maximal load of
  `a_load_at_every_cap_with_96_held_and_8_results_stays_under_the_budget` carries both at their widest and stays inside `MAX_LOAD_BYTES`).
  Each decodes as the load's lists do (an element that is not a number of its type is dropped, counted as malformed; elements past 16 as over the cap); `vet` empties a pressure list with a value above 1000.

The heartbeat's 65,536-byte body is what these press on: 8 results with `logs` add 8 × 157 = 1,256 bytes, and a beat carries one
`log_grant_state`; the agent's `results_room` is to count both before it fits log tails (Planned, with the fields).

### Summary

| Message | JSON bytes | Protobuf bytes (derived) | Protobuf ÷ JSON |
|---|---|---|---|
| hello (`hello.json`) | 451 measured | 134 | 0.30 |
| welcome (golden text) | 109 measured | 30 | 0.28 |
| heartbeat with a result and a taint (`heartbeat.json`) | 304 measured | 100 | 0.33 |
| idle heartbeat | 93 derived from golden text | 22 | 0.24 |
| idle reply | 50 derived from golden text | 0 | 0 |
| reply with a start, a stop, a cancel, an ack, a taint ack (`reply.json`) | 559 measured | 206 | 0.37 |
| heartbeat, 96 held and 8 results, 128-byte ids, no load | 18,571 derived | 15,214 | 0.82 |
| heartbeat at `MAX_HELD` and `MAX_RESULTS`, 128-byte ids | 1,937,499 derived | 1,650,710 | 0.85 |

Small messages shrink to a third, because protobuf drops the field names and quotes; messages made of long ids shrink by a sixth,
because the ids are the same bytes in both.

### Traffic at 256 hosts

At the default interval of 5,000 ms a host makes 60 ÷ 5 = 12 exchanges a minute and 86,400 ÷ 5 = 17,280 a day. The fleet of 256
hosts is **chosen**: it is the connection limit of section 11, as the question for this note asks. Body bytes only (derived):

| Case | One exchange (beat + reply) | One host a day | 256 hosts, per second | 256 hosts a day |
|---|---|---|---|---|
| idle, JSON | 93 + 50 = 143 | 143 × 17,280 = 2,471,040 | 143 × 256 ÷ 5 = 7,321.6 | 632,586,240 |
| idle, protobuf | 22 + 0 = 22 | 380,160 | 1,126.4 | 97,320,960 |
| busy (96/8 beat and the `reply.json` reply), JSON | 18,571 + 559 = 19,130 | 330,566,400 | 979,456 | — |
| busy, protobuf | 15,214 + 206 = 15,420 | 266,457,600 | 789,504 | — |
| every beat at the 65,536-byte body limit, either encoding, beats only | 65,536 | 65,536 × 17,280 = 1,132,462,080 | 65,536 × 256 ÷ 5 = 3,355,443.2 | — |

At the shortest interval a welcome may set (250 ms) every per-second figure is 20 times larger. Not counted, and the same for
options A and B: HTTP request and response heads, TLS records, and the TCP and TLS handshake of each new connection (one in
`max_requests`, 100, exchanges since `js-client` keeps its connection; every exchange before). Their size is not derived here
(open point 1).

## 3. What a change would buy and cost

**(A) Stay JSON polling.** Nothing changes.

- *Correctness.* Both ends are Rust in this repository and link the same `js-agent-wire` types, so there is already one schema for
  both ends. What is hand-kept is each field's serde attributes (`default`, `skip_serializing_if`, `serde(other)`): a missing
  `default` on a new field would make every older peer's body unreadable. The goldens (`tests/golden.rs`, `tests/per_job.rs`) pin
  each name and tag. `tests/previous_release.rs` decodes the bodies kept in `tests/fixtures/v0.1.135` with the current types and
  the current types' bodies with a copy of that release's structs; `tests/one_job_previous_release.rs` does both ways for starts,
  from `tests/data/previous_release_starts.jsonl`; `tests/native_old_agent.rs` checks with a frozen copy that an agent from before
  the `native` body refuses a native start, that an agent from before the level `loopback_unix` reads a start at that level as an
  unknown command and runs nothing, and that the same agent ignores the field `local_mounts` (`the_previous_release_reads_and_is_read_as_before`),
  which is left out of every body that does not set it. A server sends the level only to a host that reports `unix-sockets` and the
  field only to one that reports `local-mounts`.
- *Compatibility.* The capability rule above, used for `run-files`, `one-job` and `per-job` within major 1. The per-job set is
  tested both ways against the previous release's bodies; the server side is built (section 1).
- *Size and CPU.* The JSON column of section 2. The busy case is 979,456 bytes a second, about 1 MB/s, for 256 hosts at the
  default interval, and the ceiling is set by the body limit in either encoding.
- *Tooling.* None added.
- *Debuggability.* A body is text, and the previous-release fixtures are readable in review. Production code does not print bodies:
  `Answer`'s `Debug` leaves the body out (`transport.rs`), the session secret goes into the heartbeat body and nothing else
  (`session.rs`), and the server never repeats a decode error (`agent_api.rs`). Readability helps in tests, fixtures and a debugging
  proxy, not in today's logs.
- *Live update.* Unchanged: servers first, then agents, each release additive.

**(B) Protobuf messages over the same HTTP polling routes.**

- *Correctness.* A `.proto` file becomes the schema and prost generates the structs. The trust-boundary checks do not go away:
  every `validate()` (`lib.rs`: "the server and the agent must call it on every message they receive") and every unknown-value rule
  of section 1 (`Unknown` variants; `Phase` to `Quarantined`; `RefusalReason` to `SetupFailed`; an unknown `Isolation`, `os`, `arch`,
  `NetworkLevel`, `Placement`, `OutputKind`, `TreeUnavailable`, `InputRef`, `Layer`, `MountSource`, `MountMode`, `Propagation` or `PortProtocol` refusing its one start) must be kept by hand over the generated types,
  because proto3 enums are open (an unknown value is kept as its number) and a field left at zero is indistinguishable from a field
  not sent. The decode tests named in section 1 and the previous-release tests would have to pass against the protobuf mapping too. `Option<i32>` (`exit_code`) and every `Option` field would need
  `optional`, and a negative `exit_code` costs 10 bytes as `int32` unless it is `sint32`. Either the domain code moves onto the
  generated types or a hand-written mapping layer joins them to today's types; both are new code to get wrong.
- *Compatibility.* The server reads every body as JSON today, so a new agent that sends protobuf to an older server is answered
  400 `invalid-hello` or `invalid-heartbeat`, which the agent retries for ever (`session.rs`). An agent must therefore
  not switch until it knows the server reads protobuf: a hello capability and a new optional welcome field, or a second route.
  JSON stays served for as long as any agent of an earlier release runs. Dropping JSON later removes a shipped encoding, which the
  rule of section 1 allows only as a new major, and `negotiate` then drops every major-1 agent from that server.
- *Size and CPU.* The protobuf column of section 2: a third of the bytes for small messages, five sixths for id-heavy lists, 1.23
  times as many held runs in the body limit, and log tails that are never inflated by escaping. Encode and decode work is not
  figured here.
- *Tooling.* The workspace already has prost 0.14, tonic-prost-build and protox, a compiler written in Rust that `crates/js-proto`
  runs from its build script, so no compiler binary is installed. `js-proto` cannot hold the agent messages: it depends on `tonic`,
  which a pure crate must not reach (`FORBIDDEN` in `crates/xtask/src/layering.rs`), and `js-agent-wire` is in the pure layer of
  `layers.toml`. prost is not in `FORBIDDEN`, and the closure check walks normal dependencies only ("not dev, not build"), so a
  second generated crate in the pure layer, or a build script in `js-agent-wire`, is allowed. It adds a `.proto` file, a build script,
  a schema test like `crates/js-proto/tests/schema.rs`, a second codec in `Transport` (which takes a `serde_json::Value` today) and in
  `js-client` (JSON only), and a content-type branch in both agent routes.
- *Debuggability.* A body needs the schema to read; fixtures become binary or protobuf text format.
- *Live update.* Server learns protobuf first and answers each request in the encoding it was sent in; agents switch only after the
  server says it reads protobuf; both encodings are served across every rolling update until the last JSON agent is gone. A server
  rolled back to a release without protobuf is the hard case: an agent that already switched sends its next heartbeat in protobuf,
  the older server reads it as JSON and answers 400 `invalid-heartbeat`, and the agent retries the same body before any welcome could renegotiate.
  So the choice of encoding would have to be per session (reset to JSON at every hello, chosen again from each welcome), and the
  agent would have to answer a 400 to a protobuf heartbeat by saying hello again in JSON instead of retrying it; or a server rollback
  across that release would be declared unsupported. The design does not decide this (open point 8).

**(C) A gRPC stream per agent (push instead of poll).**

- *Correctness.* As (B) for the messages, plus a second session model. An open stream is not proof that the agent's session loop
  runs: an HTTP/2 ping is answered by the HTTP/2 stack whether or not it does, while today a heartbeat is sent only by that loop,
  which ends the session when its worker has ended or stalled (`Worker::stalled`, `session.rs`). Presence must therefore still come
  from application heartbeats inside the stream.
- *Delivery.* Polling never relies on one reply arriving: the server resends a start on every reply until the host lists it and a
  stop until it stops listing it (section 5.7, step 3), and the agent may drop a whole reply when its worker's queue (`QUEUE` 16 in
  `crates/js-agent/src/worker.rs`) is full, noted as `Note::Busy`, because the next reply carries it again (`Session::accept`). A
  stream that sends each command once would lose this: a write that succeeded before the stream broke, or a command that met a full
  queue, does not show that the worker took it. A stream would have to keep the same rule, holding every start and stop until the
  host's listing shows it taken and sending it again after a reconnect, and the agent would still rely on starts being idempotent on
  the job id. Those are the compatibility cases a stream must be tested on: a break after a command is written, a command that meets
  a full queue, and a repeated start after a reconnect.
- *Compatibility.* A new service beside the polling routes. Old agents keep polling, so the server runs both session models for as
  long as old agents run.
- *Size and CPU.* Message bytes as (B). The handshake per exchange goes away: one connection per agent instead of one per beat.
- *Tooling.* tonic is already a dependency of `js-proto` (codegen only in its normal dependencies; its tests enable the transport
  feature). The server's TLS offers only `http/1.1` in
  ALPN, and the listener's limits are written for HTTP/1.1 requests (`listener.rs`: `header_timeout` 10 s, `read_timeout` 30 s,
  `max_requests` 100); they would need a rule for a stream that stays idle between beats, which may be up to an hour apart. The
  agent's `Session` is a synchronous state machine over a `Transport` (implemented with `ureq` in `js-client`) that "never sleeps
  and reads no clock"; a stream would need an async client in the agent (the agent already links tokio) and a new session loop.
- *Connections.* Section 11's limit is 256 connections and `max_connections` defaults to 256. With one standing stream per agent,
  256 hosts would take every slot, and clients, status pages and the hosts' own `/v1/hosts/{id}` calls queue in the kernel. Today an
  exchange holds a connection only while it runs.
- *Debuggability.* As (B), and a stream's history is not one request and one answer.
- *Latency.* Today a start or stop waits for the reply to the next beat. When exchanges succeed that wait is at most one interval
  plus the exchange (5 s at the default; derived from section 5.7, step 3, `DEFAULT_HEARTBEAT_INTERVAL_MS`, and `Session::beat_done`,
  which waits the interval after an exchange ends); a failed exchange adds its backoff and a request may take up to `REQUEST_LIMIT`
  10 s (`transport.rs`), so one interval is not a bound. A stream removes the polling wait; it does not promise delivery at once,
  since transport delay, a broken stream and a full worker queue remain. The design states no goal for this delay.

**What a stream would change about section 6.3 (presence and loss).** Section 6.3 makes a host lost when it misses the grace, and
says that no silence shorter than the server's `silence_limit` (30 minutes by default) ends a job. With a stream, a break would be a new, earlier signal, but it must not shorten
the grace: a break followed by a reconnect inside the grace is the equivalent of today's lost heartbeat that the next one repairs,
and treating the break as loss would make a network blip end a session that polling keeps. Whether a reconnect resumes the session
(same epoch and secret) or says hello again (new epoch) is a choice the design does not make (open point 6). The grace would have to
stay counted from the last application message heard, so `grace_covers_heartbeats` would still apply.

**What a stream would change about section 6.7 (restart).** Today agents learn of a restart at their next heartbeat (409
`unknown-host`) and say hello again, so the hellos of a fleet are spread over one interval by the phase of each agent's beat. With
streams every stream would break at the same moment, and a client that reconnects without jitter would say hello at once; the
backoff's jitter (`Backoff::next`) spreads only retries after a failure, not the first reconnect. The hello rate limit admits a burst
of 60 per credential and then one a second, answering the rest 429, so hosts that shared a pool join token (removed by G3) would have been admitted over
minutes (196 hosts past the burst at one a second, derived from 256 − 60), while hosts with their own credentials would all arrive at
once. The seating of hosts as `awaiting` until their hello (6.7, step 4) would be unchanged.

## 4. Recommendation

**Stay on JSON polling (A).** The reasons, from sections 2 and 3:

1. What bounds a heartbeat is the 65,536-byte body the server reads, in either encoding. Protobuf would fit 1.23 times as many
   id-keyed entries and whole log tails of binary output. In JSON, the beat of 96 held runs and 8 results is 18,571 bytes by
   derivation, and the test that adds a load at every cap holds the whole beat to 48 KiB, three quarters of the body; the agent
   already fits results to the body.
2. The traffic at 256 hosts is 7,321.6 bytes a second idle and 979,456 for every host busy at once, in body bytes; protobuf saves
   7,321.6 − 1,126.4 = 6,195.2 and 979,456 − 789,504 = 189,952 of those (derived). No limit has been measured that these figures
   press on.
3. Both ends are Rust and share one crate, so a `.proto` would add a second statement of a schema that is already single, while the
   validation layer, the enum exceptions and the compatibility tests stay hand-written in either case.
4. The live-update path of (B) and (C) serves two encodings, or two session models, for as long as older agents run, and ending JSON
   is a new major that drops every major-1 agent. (A) has a rule for adding message sets within major 1 that has been used for
   `run-files`, `one-job` and `per-job`, with the per-job set tested both ways against the previous release's bodies.

**The rule from here.** A new message set is added within major 1, not by a new major: new `Command` variants (an older agent reads
each as `Command::Unknown` and keeps the rest of the reply), new list fields absent when empty with a default on decode, and a hello
capability without which the server sends none of the set. A field an older receiver would silently ignore cannot carry something
the job needs; it is gated by a capability, as `run-files` and `one-job` are. The tests that guard it: the goldens in
`tests/golden.rs` and `tests/per_job.rs` (`job_messages_have_the_documented_wire_form`), both directions against the previous
release in `tests/previous_release.rs` (`previous_agent_wire_is_still_accepted_by_the_new_wire_types` and
`previous_agent_wire_reads_the_new_wire_types_without_error`), `tests/one_job_previous_release.rs`, `tests/native_old_agent.rs`,
`per_job_messages_ignore_what_they_do_not_know` in `tests/per_job.rs`, and the negotiation tests of `tests/protocol.rs`. The
previous-release side of those tests is a copy of that release's structs and its bodies kept as files, not the released binary.

**When the recommendation changes.**

- *A measured limit.* Real heartbeats refused 413 `body-too-large` (`js_agent_bodies_too_large_total`), or results whose tails the
  agent cuts to fit (its `log-tail-cut` and `log-tail-shed` findings), or starts it skips `Full`, at a rate that matters. The first answers are inside JSON (a larger body limit, fewer or shorter list entries per beat); protobuf buys 1.23 times
  for ids and more only for escaped tails.
- *A second implementation of the agent* in another language, or a third party writing one. Then a `.proto` with generated types
  is the cheapest way to hold two codebases to one schema, and (B) is the move.
- *A latency goal* for delivering a start or stop below one heartbeat interval. Such a goal came (a submit on an idle host
  starting within a fraction of a second); the answer taken is a held reply inside JSON polling, a long poll
  ([held-beat.md](held-beat.md)): no stream, no new encoding, one connection per agent held while its reply waits.
- *A measured cost of the per-exchange handshake.* The answer is connection reuse in `js-client` for the agent, not an encoding
  change. Built: `js-client` keeps its connection between requests for up to 8 s (`IDLE_LIMIT`), and the listener's 10 s
  `header_timeout` keeps it open across 5 s beats.

**The follow-up changes each outcome creates.**

If the decision is (A):

1. Record the decision in section 3.6 and step 20 of the design (the design's owner edits it; this note does not).
2. Build the server side of the per-job set (step 28) and decide how the run messages leave major 1. The server without a run path
   does not refuse a hello that lacks `per-job`: a refusal would raise the floor of what the wire accepts, and a format changes only
   by addition. It admits the agent and gives it no work: its held runs and results are read and not answered (open point 3), with a test of
   that reply against the previous release's heartbeat fixture. Built: the run commands and the `unknown-lease` acknowledgement left
   the wire in komira-ai/jobscheduler#1156; the `held`, `results` and `result_acks` fields stay, always empty, because every earlier
   release sends and reads them.
3. Move the previous-release fixtures to the first release whose agent sends the per-job lists, so the both-direction tests cover
   per-job bodies as a released agent wrote them (`tests/fixtures/v0.1.135` predate them; open point 7).
4. Bound what a heartbeat lists besides tails so that a beat whose non-tail content passes the body limit cannot be built, in
   whichever encoding is kept; open point 2 asks how near real beats come. Built for JSON (section 1, `listing.rs`).

If the decision is (B), in this order:

1. A `.proto` for the agent wire with its field numbers frozen, in the pure layer, with a schema test like
   `crates/js-proto/tests/schema.rs` and a decision on mapping versus moving the domain code onto generated types.
2. The server reads and answers protobuf on the same routes, chosen by `Content-Type`, beside JSON; a test that the previous
   release's JSON fixtures still decode and are answered in JSON.
3. A hello capability and an optional welcome field by which the server says it reads protobuf; the agent switches only after it.
   Tests: a new agent against a server of the previous release (stays on JSON, is not refused) and the previous release's agent
   against the new server.
4. When no agent of an earlier release remains, a major 2 without JSON; deleted then: the serde derives, the JSON fixtures and frozen
   copies, and the JSON branch of `Transport` and `js-client`.

If the decision is (C), in this order: (B) steps 1 and 3 for the messages; a gRPC agent service with HTTP/2 in ALPN and listener
limits for long-lived streams; `max_connections` set above hosts plus clients; a decision on session resume across a reconnect
(open point 6); application heartbeats kept in the stream for presence; commands held and resent until the host's listing shows
them, with the tests of the delivery cases above; the polling routes served beside the stream within major 1. Deleting the polling
routes removes the only transport of every released agent, so it is a major 2 like (B)'s step 4: the server then speaks major 2
only, and an older agent that returns later (a host restored from an old image, say) is refused `unsupported-protocol` at its
hello, a fatal answer, and exits 2 until it is updated. Deleted then: the polling routes, their session code in the agent and the
server, and the JSON fixtures and frozen copies.

## 5. Open points

1. **Header and handshake bytes per exchange.** How large are the HTTP heads and the TLS handshake that each exchange makes? Settled
   by an in-process test that counts the bytes `js-client` writes and reads against the lease server on a loopback listener
   (`crates/js-client/src/client.rs`, `build_agent`; `crates/js-lease-server/src/tls.rs`). Since `js-client` keeps its
   connection, the handshake is paid once a connection, not once an exchange.
2. **How near real beats come to the body limit.** The lease server counts the 413 `body-too-large` answers by route
   (`js_agent_bodies_too_large_total`), and the agent notes each run whose tail it cut (`log-tail-cut`) or left out
   (`log-tail-shed`) and each start it skipped `Full`. Settled by reading those over the farm, which this note does not do.
3. **How the run messages leave major 1 (steps 28 and 30).** Decided and built in komira-ai/jobscheduler#1156. The run commands
   (`start`, `stop`, `cancel`) and the `unknown-lease` verdict left the wire; an older server's commands read as `Command::Unknown`
   and the text `UNKNOWN_LEASE` reads as `Ack::Unknown`. The `held`, `results` and `result_acks` fields stay as always-empty fields,
   because every earlier release sends and reads them and a format changes only by addition. A server without the run path admits a
   hello without `per-job` and gives its heartbeats no work (section 1; `answer` in `crates/js-registry/src/registry/beat.rs`). It does
   not refuse the hello: refusing a hello without `per-job` would raise the floor and needs a protocol major
   (`ProtocolRange::negotiate`, `crates/js-agent-wire/src/protocol.rs`).
4. **Presence of zero values under (B).** Which fields need proto3 `optional` so that zero and absent stay distinct (`exit_code`,
   `disk_gib`, `epoch` 0, a GPU `index` 0)? Settled field by field against the `Option` fields and `serde(default)`s of
   `crates/js-agent-wire/src`.
5. **The protobuf size of a `NodeLoad` at every cap.** Not derived here. Settled by the same counting over
   `crates/js-agent-wire/src/load.rs` and the maximal load of `a_load_at_every_cap_with_96_held_and_8_results_stays_under_the_budget`.
6. **Session resume under (C).** Does a reconnect inside the grace keep the epoch and secret, or say hello again? Settled in the
   session rules of `Registry::heartbeat` and `Registry::hello` (`crates/js-registry/src/registry.rs`) and the hello-again rule of
   `crates/js-agent/src/session.rs`.
7. **Which release the previous-release fixtures should be.** `tests/fixtures/v0.1.135/README.md` names the release they were taken
   from; whether a release after it sends `per-job` is settled by that release's `crates/js-agent-wire/src/per_job.rs`.
8. **Server rollback under (B).** Is a server rollback across the release that adds protobuf supported, and if so does the agent reset
   its encoding at every hello and answer a 400 to a protobuf heartbeat by a JSON hello? Settled in `verdict` and the hello-again rule
   of `crates/js-agent/src/session.rs`, and by the project's rollback policy for the server (section 6.6 leaves the server's update
   path open).
