//! The job scheduler's server: the hosts that register with it, the pools that launch
//! more, the job service that places work on them, and the routes that list the hosts and
//! pools, answer the agents, reset a pool's brake and read usage. The
//! lease file of an earlier release, at the path `--state-file` names, is never opened,
//! locked, read, written or deleted: a rollback to that release reads it as it was left.
//!
//! The library is the program: [`run`] takes the arguments and the streams to report
//! to, and `main` calls it. The pieces:
//!
//! - [`Config`] and [`Cli`]: the flags or the configuration file, and the checks that
//!   refuse a start (a token file anyone can read, a listen address off the loopback
//!   without TLS).
//! - [`Kinds`]: the provider kinds a `[[pool]]` of the configuration file may name,
//!   compiled in (`lambdalabs`, `ec2` and `gce`).
//! - [`network`]: how a machine the service launches reaches it (the `default` and
//!   `tailscale` modes), and [`bootstrap`]: the script such a machine boots with, rendered
//!   from a plan with its secrets masked or filled. A provider receives the rendered
//!   payload and no network type. The scaler's launch step ([`Launcher`]) is the one place
//!   that holds both a mode and a provider.
//! - [`Scaler`]: the shell that runs [`js_scaler::step`] on the server's tick for an
//!   elastic pool: it reads the registry and the provider, runs the step's actions in
//!   order, and keeps the pool's records in `<state file>.scaler` ([`RecordsFile`]), owner
//!   only and written whole before the call a record describes, and the hosts the registry
//!   refused to remove in `<state file>.scaler.unremoved` ([`UnremovedFile`]), written the
//!   same way before the registry is asked to remove a host; with `--store`, in two keys of
//!   the store instead (see "The store"). A restart reads them back and tries the hosts.
//! - [`start`] and [`Running`]: the server, with time and ticks injected ([`SharedClock`], [`Ticker`]) so a test steps both.
//!
//! # Flags
//!
//! Configuration is these flags, or one file (`--config`, below), never both: every flag
//! below has a key in the file, and a flag given beside `--config` is refused. The secrets, the bearer tokens, are read from files that only their owner can use.
//!
//! | flag | meaning |
//! |---|---|
//! | `--listen <addr>` | default `127.0.0.1:7300`; off the loopback it needs both TLS flags |
//! | `--job-listen <addr>` | off unless given: serves the job service on this address, gRPC and its HTTP/JSON gateway on one port (see "The job service" below); off the loopback it needs both TLS flags, and with them the port speaks TLS over the same reloaded pair. Turning it on opens the job store, `<state file>.jobs`, which the heartbeats of agents that report the `per-job` capability then read and update; an address in use, or a store file that cannot be made owner-only and opened, is refused at start naming the flag. Needs `--agent-pool-config` |
//! | `--metrics-listen <addr>` | off unless given: serves `GET /metrics`, the operator's metrics in the Prometheus text format (the jobs by state, the oldest queued job's age, the queue wait, the placements, the start failures by code, the lost jobs, the failed writes of the job tables, the job pass's duration, the launches and failovers by pool, the agents' hellos and heartbeats refused for a body over the cap, each host's CPU and memory booked and free and its whole-host mark, and the placement by load: admission and the score's decisions, how each host is charged, each host's CPU pressure and OOM events, the ratios of the runs freed while serving against their bookings, the checks of those runs against their classes' profiles, what those profiles hold against their budget and whether they are over it, and under `--placement-curves shadow` and `on` the memory shadow's placements by verdict and each host's projected memory against its readings), on a listener of its own, plain HTTP with no token, to private peers only. It names no job, lease or token. An address that is not a private one, or one in use, is refused at start naming the flag |
//! | `--ready-listen <addr>` | off unless given: serves `GET /readyz` and `GET /readyz/sizes` (see "The readiness route" below) on a listener of its own, plain HTTP with no token, on a loopback address only; and, with a SQLite store, a held file lock is waited for instead of refusing the start (see "The store" below). The listener is bound before the lock is tried. An address that is not a loopback one, or one in use, is refused at start naming the flag |
//! | `--state-file <path>` | the base path of the server's state files: `<path>.agents`, `<path>.scaler`, `<path>.jobs` and the default place of `usage.db`; a lease file of an earlier release at the path is left as it is |
//! | `--store <path>` | none unless given: an owner-only file (as `--token-file`'s is) holding the store's connection on one line, `postgres://...` or `postgresql://...`, or `sqlite:<absolute path>`; a SQLite store's file lock is taken before anything else (see "The store" below). Its content is never printed |
//! | `--allow-sqlite-store` | off by default: accepts a `sqlite:` store, which is for tests and single-node development; without it such a store is refused at start naming this flag. No effect with a Postgres store. Needs `--store` |
//! | `--store-unreachable-after <duration>` | `60s`: how long the store paths of the tick (the job pass over the job tables) may fail tick after tick before `/healthz` answers 503 `store unreachable` and the alert `store:unreachable` holds; the first tick whose store work succeeds clears both. Zero or an unparsable value is refused at start naming the flag |
//! | `--log-level <level>` | `info`: the least severe level of the lines the server writes to its standard error, one of `error`, `warn`, `info`, `debug` and `trace` (each writes its own lines and those of every more severe level); any other value is refused at start. At `info` a job service call writes its line only when it changed state or was denied, refused or failed (a read that answered, a `SubmitJob` that answered and a call answered `not-found` write theirs at `debug`), and each pass writes one line for the refusals of every host (each host's line, with the figures of its latest refusal of each reason, is at `debug`). Read once at start |
//! | `--boot initialise\|resume` | required: `initialise` is the first start (a live elastic pool may have no records yet), `resume` a later one (its records must exist); the server reads no lease file at either, so `resume` without one starts |
//! | `--pool-config <path>` | removed, and hidden from `--help`: the agentless hosts-file pool is not served. A start that gives it is refused naming it, with the migration (run `js-agent` on each listed host and use `--agent-pool-config`, or a `[[pool]]` of `kind = "joined"`; see "Migrating an agentless pool" in `docs/design/configuration.md`). `--agent-pool-config` is required |
//! | `--agent-token-file <path>` | accepted, hidden from `--help` and not read: a host is admitted by its certificate only (see `--agent-client-ca`), so a start that gives it prints a warning saying it is ignored |
//! | `--agent-pool-config <path>` | the pool agents join, as TOML: `name`, `class`, `max_machines?` (from 1 to 262144: the most hosts the pool holds, a hello of a host new to a pool that holds that many refused `pool-full`; absent, the pool has no machine cap and is bounded by what its hosts report, every host whose certificate the server trusts admitted whatever the number of hosts; a pool of class `whole-node` may leave it out too, and every host that joined may then be whole, counted when a whole-node request is decided, unless `max_whole_node` sets fewer), `[shape]` (`cpu_millis`, `memory_bytes`, `gpus?`, `gpu_class?`, `disk_bytes?`: the scratch disk booked for a host that has not said hello since a restart; zero or absent books none and means the pool books no disk per job; no amount of `[shape]` is a floor or a ceiling: a host is booked at the CPU, memory, GPUs and disk it reports, less or more than `[shape]`, whose numbers are booked only for a host that has reported none yet; required above zero when `[capabilities]` names `scratch-quota`, or the file is refused; a pool that names `scratch-quota` refuses a host whose `scratch-quota` is not `project` (reason `below-floor`), or whose `scratch-default-gib` is absent, zero or above the wire maximum, or whose default is more than the disk the host reports (reason `quota-default-unfit`), with `shape-not-accepted`; a pool that does not name `scratch-quota` refuses with `shape-not-accepted` (reason `quota-without-pool-disk`) a host that runs with `--scratch-quota` when the pool books no disk or the host reports none), `[capabilities]`, `heartbeat_interval`, `grace`, `lost_retention`, `memory_schedulable_percent` (1 to 100, default 100: the share of the memory each host reports that the pool books, rounded down; a hello is held to no memory; write it before `[shape]`), `exec` (`container` or `sandbox-exec`: the hosts must report a `runtime` of that mode, and `gpu-toolkit` when the shape has GPUs and the host reports some, or are refused `host-contract` or `execution-mismatch`; absent, nothing is required). Turns agent registration on; `share_class?`: a class that books part of a host, served beside `class` so that its work shares a host with room (it may not name `class`); a joined pool of the file takes the same key; `join_token_file?`: accepted and not read, as `--agent-token-file` is (the start says it is ignored). Repeatable: each further file is one more pool beside the first, which a hello joins by naming it (Linux nodes and Macs, say). One registry holds the hosts of every pool, each held to its own pool's capabilities, `exec`, `max_machines` and timing, and a host id is in one pool at a time (a hello for it in another is refused `host-listed`). A hello that names a pool the server does not hold is refused `unknown-pool`. A later file is refused, naming it, when its name is an earlier pool's, its `memory_schedulable_percent` is not the first pool's (the scheduler books one share of every host), or it has whole-node settings (its class is `whole-node`: the server's whole-node settings, and the timing of a host put back after a restart before its hello, are the first pool's) |
//! | `--agent-hello-burst`, `--agent-hello-interval` | the hellos one host may say in a burst (`60`) and how often one more is allowed after (`1s`) |
//! | `--require-host-credential` | accepted, hidden from `--help` and not read, as `--agent-token-file` is: a start that gives it prints a warning saying it is ignored. Needs `--agent-pool-config` |
//! | `--placement js-sched` | deprecated, and does nothing: `js-sched` is the only placement. The flag is accepted with the warning `--placement is deprecated and does nothing: js-sched is the only placement (drop the flag)`; `--placement registry`, the removed first-free placement, is refused at start, `the registry placement mode was removed; js-sched is the only placement (drop the flag)`. The server keeps one `js-sched` scheduler for the life of the server, built once and told of every hello, accepted heartbeat (with its load reading) and stop as the registry takes them, and of every host the registry forgets; it places the jobs on the hosts that registered themselves, and the scheduler is built again only when its picture of those hosts and the registry's books disagree, keeping each host's last three readings, and the start is counted. The pool's `memory_schedulable_percent` is the scheduler's rule: the registry books each host's whole reported memory and the scheduler books no more than the percent of it; `GET /v1/hosts` shows the cut memory as `shape.memory_bytes`, beside the percent. A host a whole-node request has set aside takes work of the pool's `share_class` only as backfill, by the end of the host's tail as the mark took it, with the backfill margin to spare (`--backfill-margin`); a wall time above `--max-job-wall` never does, and nothing does with `--backfill-bounds-enforced false`. An agent pool (`--agent-pool-config`, or a joined pool of the file) whose capabilities name no `arch` is refused at start, naming the pool; an elastic pool is not: each of its machines is placed by what it reports and the capabilities its agent reported at hello, `arch` among them. Needs `--agent-pool-config` |
//! | `--cpu-slack <multiplier>` | how far above a host's cores the scheduler may charge it, from `1.0` to `2.0` with at most three decimals, such as `1.1`; the scheduler's own default (1.1) unless given. A job is placed on a host whose agent does not report `load-admission` only where the summed bookings of its jobs stay within what its hello offers, with no slack. A host booked by curve (`--placement-curves on`) is held to its cores, with no slack. Needs `--agent-pool-config` |
//! | `--pack-limit <fraction>` | how full the scheduler packs a host before it places on the least full one, as a fraction of the host's capacity (the larger of its CPU and memory share, bookings with the new lease added) from `0.0` to `1.0` with at most three decimals, such as `0.5`; the scheduler's own default (0.5) unless given. Within the limit the fullest host that fits is chosen; past it, the least full. Needs `--agent-pool-config` |
//! | `--score-balance <n>`, `--score-slack-tolerance-ppm <n>`, `--key-share-percent <n>` | the scheduler's scoring settings, which rank the hosts a job fits on and admit nothing, each a whole number refused outside its range (never clamped), and each the scheduler's own default unless given. `--score-balance` (0 to 4, default 1): how much of the other resource's leftover the score's fit counts beside the binding one. `--score-slack-tolerance-ppm` (0 to 1000000, default 10000, 1%): how far above its capacity a host may be charged, in millionths of it, before the score counts the excess against it. `--key-share-percent` (0 to 100, default 25): the share of a host's CPU the leases of one action key may take before the score prefers another host; each job is its own key (its request is named by its job id), so for jobs it is the share one job may take. Needs `--agent-pool-config` |
//! | `--placement-curves <off\|shadow\|on>` | `off` unless given. `on` learns and logs as `shadow` does and books a class that has kept a CPU run by its CPU curve (each point the mean over the kept runs of the class still running there, weighted by how recently each ended; the four checks are measured and gate nothing) on the hosts `--curve-hosts` names (every host when it is absent): a job of such a class is placed only where its curve fits, at every point of it held to the host's cores, however long it waits, and is never booked by its flat number instead; `--curve-hosts` books only under `on`. `shadow` learns a CPU profile and a memory profile for each job class from the series its runs recorded, and logs one line per run it checks, naming the run's mean and peak against what the class's profile predicted, under the log target `js_sched_placer::sizes::profile`. The profiles are built again from the job records after a restart, and the checks start only once the start has read and taught the ended jobs (on a store of about 570,000 of them, some 5 to 7 minutes): that target first logs `placement curves: the shadow checks start, the profiles learned from the ended jobs` with `classes`, `ended_jobs` and `took_secs`, then a check for each run that ended meanwhile. `shadow` (and `on`) also charges each host whose memory the walk can judge (a memory capacity and a fresh reading) by the memory sum of `docs/design/curve-sum.md` (each job its class's curve read at its own age, corrected by what the host reads, with no margin) and, beside the flat memory booking, logs under that target each placement that charge would have made sooner (`placement curves: a job's remaining maximum would have placed it sooner`, with `job`, `class`, `host`, `sooner_ms`) or not at all on its host (`placement curves: a job's remaining maximum would not have placed it on its host`, with `job`, `class`, `host`); `/metrics` totals them, and counts what each host's readings later showed against what its CPU and memory sums predicted 0, 60, 300 and 900 s ahead, by the sum placement reads, built from only the runs that reached each point (`survivor`), and by the same sum as placement once read it, a run that ended counting 0 (`ended0`) (`js_host_sum_prediction_*`). Under `on` it books memory by that sum, point by point, on the hosts `--memory-curve-hosts` names, testing a queued job by its curve from age 0, the curve it is charged by once placed. Beside each placement it makes, `shadow` also judges the job by the curve packing rule `on` would use on the hosts `--curve-hosts` names (reading each live job's record for its class and start, until its start is known), and logs under the same target `a job's curve booking would place it differently` with `job`, `class`, `flat_host` (absent when the flat placement placed it nowhere), `curve_host` (absent when its curve fits no host) and `offset_ms` (how far ahead the sum of `flat_host` is largest over the first point of the job's curve that does not fit it; absent with `flat_host`), a job left waiting once while it waits, until it is placed or leaves the queue. Placement is the same under `off` and `shadow`: nothing is booked, moved, throttled or killed by a profile. Under `shadow` and `on` the class profiles hold at most a quarter of the server's memory limit, read at its start (the lower of the lowest `memory.max` of its cgroup and the cgroups above it and the host's `MemTotal`) and logged as `the class profiles hold at most this share of the server's memory limit` with `limit_bytes`, `source`, `budget_bytes` and `keep_days`; at each pass past nine tenths of it the classes whose last run ended before `--history-retention-days` are released, the earliest first, down to four fifths, and at the budget itself the earliest go whenever they ran. A class a job queued, placed or running names (its own class, its target class, its target kind class or its kind) is in use and is never let go: only the classes no job names are released or evicted, and when the classes in use alone hold more than the budget they are kept, `js_profile_over_budget` is 1 and one warning is logged for the crossing. With no limit to read the start warns and the profiles are not bounded. Any other value is refused, `placement_curves must be off, shadow or on; got "On"`. Needs `--agent-pool-config` |
//! | `--placement-kind-curves <off\|shadow\|on>` | `on` unless given: what a job whose class and target class (the class its size-class label names) have no CPU curve (no CPU run kept) does with its kind's curve, the curve of the class its size-fallback label names. `off` teaches kinds nothing and reads no kind curve; `shadow` also teaches each run to its kind and records with each placement the kind curve the job would have booked, booking flat; `on` books that kind curve as its class's would be. Nothing is read under `--placement-curves off`. Any other value is refused, `placement_kind_curves must be off, shadow or on; got "On"`. Needs `--agent-pool-config` |
//! | `--curve-hosts <host,...>` | the canary of `--placement-curves on`, the flag of `server.curve_hosts`, read and refused by the same code as the key and read in every mode. It names the hosts that book by curve, host ids separated by commas (or the flag given again): a job placed on any other host is booked flat, and without the flag `on` books by curve on every host. An empty name, a name twice and a name that is not a host id (1 to 63 characters of `a-z`, `0-9`, `.`, `_` and `-`) are refused at start naming it, such as `--curve-hosts: names "mac-1" twice`. Needs `--agent-pool-config`. The wait bound `--curve-max-wait-seconds` (and `server.curve_max_wait_seconds`) was removed: given with any value, beside `--config` too, it is refused at start, `--curve-max-wait-seconds: the curve wait bound was removed: a job whose class books by its curve now waits until its curve fits a host, and is never booked by its flat number instead (drop the setting)` |
//! | `--memory-curve-hosts <host,...>` | the hosts that book memory by each job's memory curve at its age, point by point, under `--placement-curves on` (`docs/design/memory-over-time.md`), the flag of `server.memory_curve_hosts`, read and refused by the same code as `--curve-hosts` and read in every mode: host ids separated by commas (or the flag given again); without the flag every host that books by curve books memory by it, and a list narrows it; only a host whose agent reports a memory cap (`memory-cap-bytes`) at or below its memory, or a Mac whose agent reports macOS's compressor (`compressor`), ever does, and every other host keeps the flat memory booking. Such a host is charged by the memory sum of `docs/design/curve-sum.md` (each job its class's curve read at its own age, with no margin) when its agent reports swap behind it: swap (`swap-bytes`, more than 0) and zswap on (`zswap`), or the compressor and its swap active (`compressor` `true`); when it reports neither, every queued job is refused there as `memory-no-swap`, naming the swap facts its agent reported, from the walk after its agent stops reporting them, and placed again from the walk after a hello or a heartbeat reports them (an agent reads them again once a minute, so a swap set up after it started counts without a restart); a host that starts or stops being refused so is said once in the log, a warning naming its swap facts and an info line, and `js_host_memory_no_swap` is 1 for it meanwhile. The same names are refused (an empty name, a name twice, a name that is not a host id, an empty list), and so is a host that a given `--curve-hosts` does not name, `--memory-curve-hosts: names "h-2", which --curve-hosts does not name`; any name is accepted when `--curve-hosts` is absent. Needs `--agent-pool-config` |
//! | `--cold-cpu-millis <n>`, `--cold-memory-bytes <n>` | what a queued job that names no CPU or no memory books, for that dimension, while neither its class, its fallback class nor its client has a run (`docs/design/sizing.md`, section 7.7): millicores from `250`, bytes from `1073741824` (1 GiB). Each left out is its default, `22000` (22 cores) and `4294967296` (4 GiB); a CPU above a quarter of the most cores a registered host has books that quarter, and a memory above the most a registered host has books that most. Needs `--agent-pool-config` |
//! | `--cold-memory-bytes-on <os>=<n>` | the memory a queued job whose `os` constraint is `<os>` (as the job gives it, such as `macos`) books in place of `--cold-memory-bytes`, while neither its class, its fallback class nor its client has a run: bytes from `1073741824` (1 GiB), and above the most a registered host has, that most. A job of any other `os`, or of none, books `--cold-memory-bytes`. Repeatable, each `<os>` once; a value that is not `<os>=<n>`, an empty `<os>` and one given twice are refused at start. Needs `--agent-pool-config` |
//! | `--cold-cpu-millis-on <os>=<n>` | the CPU a queued job whose `os` constraint is `<os>` (as the job gives it, such as `macos`) books in place of `--cold-cpu-millis`, while neither its class, its fallback class nor its client has a run with a CPU sample: millicores from `250` to `4294967295`, and above a quarter of the most cores a registered host has, that quarter. A job of any other `os`, or of none, books `--cold-cpu-millis`. Repeatable, each `<os>` once; a value that is not `<os>=<n>`, an empty `<os>` and one given twice are refused at start. Needs `--agent-pool-config` |
//! | `--estimate-feed` | deprecated, and does nothing: no lease is costed by an estimate any more. The flag is accepted with the warning `--estimate-feed is deprecated and does nothing: no lease is costed by an estimate any more (drop the flag)`, and is still refused beside `--usage-off` and without `--agent-pool-config` |
//! | `--token-file <path>`, `--client-token <NAME>=<PATH>` | `--token-file`: required: a regular file owned by the server's user, mode 0600 or 0400, holding one token of printable ASCII of at least 32 bytes ([`MIN_TOKEN_BYTES`]; trailing whitespace is dropped). A shorter token is refused at start. The token of `GET /v1/hosts` and the brake and usage routes, and on the job service the token of the client named `default`. `--client-token`: repeatable, none by default: one more client of the job service (see `docs/design/configuration.md`), `NAME=PATH` or `NAME:ROLE=PATH`: its name (1 to 40 bytes of letters, digits, `.`, `_` and `-`, each name once, not `default`), its role (`client`, the default, `reader`, which reads every job and is refused every other call, or `operator`; the client `default` is an operator) and the file of its own token, checked as `--token-file`'s is and read again at every tick. A bad entry is refused by its position without repeating it; a short token, a file others can read, a name or a token another client has are refused naming the entry, never the token. Needs `--job-listen` |
//! | `--tick` | how often the job pass runs and, with agent registration on, the agent registry is advanced (reservation drain and prepare deadlines), `5s` unless given |
//! | `--tls-cert`, `--tls-key` | PEM files; both or neither. The key file must be owner-only like the token file; a symbolic link (as secret mounts are) is followed and the file it leads to is checked, so a link to a 0600 key is accepted and a link to a group-readable one is refused. Both are read at start and again on SIGHUP: a renewed pair is served from the next handshake, with no restart (connections already open keep theirs). The pair is checked whole first (key owner-only, key matches the certificate, certificate valid now by the server's clock); one that fails is refused with a logged error and the old pair stays |
//! | `--agent-client-ca <path>` | a PEM file of the CA certificates (hostkeeper's; two while one is replaced) that sign the hosts' certificates. Needs `--tls-cert` and `--tls-key` (refused naming the flag otherwise). The lease and agent listeners then ask a client for a certificate and do not insist on one; the job listener asks for none. A certificate that is presented must chain to the file and be an end-entity certificate with exactly one DNS SAN that is a host id (the host) and the extended key usage `clientAuth` and nothing else; URI SANs and the subject CN are not read, so no service name is needed; otherwise the handshake fails. On the agent routes (`/v1/agent/hello`, `/v1/agent/heartbeat`, `/v1/hosts/{id}`) the certificate is the only credential: a request that carries none is refused 401 `host-certificate-required` (on the dispatch poll too), and a bearer is not read; the hello's `pool` is taken as declared, and the host the request is about (the body's `host_id`, the path's id) must be the certificate's, or 403 `certificate-host-mismatch`. The registry binds the host to a credential derived from the host id alone, so a renewed certificate (new key and serial) carries on the same session. A host whose stored binding is to another credential that is not live is re-bound to its certificate by the certificate's first hello (taint and cordon kept, the binding committed first with the store); a live one is refused `host-live`. The file is read at start (an unreadable file, or one with no certificate, refuses the start) and again, with the TLS pair, on SIGHUP: a reload that fails keeps the CA and the pair in force. Lease clients present no certificate and are served as before; so a server that registers agents needs this flag and the TLS pair, or it admits no host |
//! | `--max-connections` | connections open at once, `256` unless given; at the cap the server stops accepting |
//! | `--handshake-timeout` | a TLS client's time to finish its handshake, `10s` |
//! | `--header-timeout` | a client's time to send a request head, from the connection's start and after each response (so also how long a keep-alive connection may idle), `10s` |
//! | `--read-timeout` | how long a read from a client may make no progress before the connection is closed (a client that sends a head and stops in the body); keep it above `--header-timeout`, `30s` |
//! | `--write-timeout` | how long a write to a client may make no progress before the connection is closed, `10s` |
//! | `--max-requests` | requests served on one connection before its last answer closes it, `100` |
//! | `--drain-timeout` | how long a stop waits for requests in flight before it cuts the rest, `10s` |
//! | `--drain-hold` | how long after SIGTERM or ctrl-c the server keeps serving the job service and ticking, its readiness route already answering 503 `draining`, before the stop begins, `15s`, at least `1ms`; the agent routes' listener closes at the signal (`--listen` itself when they share it, with every route on it) and no job is placed from then on |
//! | `--usage-db <path>` | the file the per-minute usage of nodes and the learned cost curves are kept in; `usage.db` beside `--state-file` unless given; not used with `--store`, which keeps them in the store. Needs agent registration to have anything to keep. Not with `--usage-off` |
//! | `--usage-off` | turns usage recording and its read routes off (for an emergency: the per-minute series is meant to be always collected) |
//! | `--profile-store-bytes <n>` | the most bytes the learned cost curves may take in the usage file, `268435456`; `0` is refused. It does not bound the placer's class profiles (`--placement-curves`), which hold at most a quarter of the server's memory limit |
//! | `--history-retention-days <n>` | how many days the record of each ended allocation is kept, `90`: in the usage file, where the daily prune removes older ones, and in the job store of `--job-listen`, where the job pass removes them, `--usage-off` or not; a record that ended exactly that long ago is kept; `0` is refused. Not a cap on tenants or cost (`docs/usage-store.md`) |
//! | `--job-retention <duration>` | how long an ended job's record and result (exit code, reason, log tails, timing, usage) are kept after the job ends, `7d`: a whole count of days (`7d`) or a duration (`36h`, `90m`), at least one minute; zero, a negative or unparsable value, or less than a minute is refused at start naming the flag. Read once at start: it is the window the job store (`js-jobs`) applies when a job ends, so a changed window affects only the jobs that end after the restart. The job store of `--job-listen` is opened with it; without `--job-listen` the setting is checked and kept, and nothing reads it. A freed allocation's row is not part of it: `--job-allocation-retention <duration>`, `14d`, same forms and rules, is how long that row is kept after its free before the tick deletes it (at most four batches of 500 a tick, each tick going on where the last stopped; the allocation's usage history is kept for `--history-retention-days`). `--job-feed-retention <count>`, `100000`, is the third window of the job store: how many of the newest changes of its change feed each tick keeps (a whole number of at least 1, never a time); older rows are trimmed, and a reader behind them is told to start again from the tables. Zero or a non-number is refused at start naming the flag |
//! | `--backfill-bounds-enforced <true\|false>` | whether the scheduler trusts a job's wall limit as its end; `true` unless given, since the job service ends every job at its wall limit. With `true` a host a whole-node request has set aside takes a job that ends, with the backfill margin to spare, before the host's tail, and a job whose end the scheduler does not know (an allocation taken up after a restart, whose wall limit it was not told) counts, when a host is picked to drain, as ending at its start plus `--max-job-wall`, the one wall limit the job service holds every job to (`server.max_lease_wall` bounds no job). With `false` nothing backfills and such a host ranks after every host whose tail is known. Needs `--agent-pool-config` |
//! | `--backfill-margin <duration>` | what a backfilled job keeps spare before its host's tail, and how long a job already past its end is taken to hold its host from now: a positive duration (`90s`, `2m`), one minute (`js_sched::Backfill::DEFAULT_MARGIN`) unless given; zero or an unparsable value is refused at start naming the flag. Needs `--agent-pool-config` |
//! | `--max-job-wall <duration>` | the most a submitted job's wall limit may be, `30d` (the job service's `DEFAULT_MAX_JOB_WALL`, the longest `server.max_lease_wall` accepts): a whole count of days (`30d`) or a duration (`12h`, `90m`), at least one second; zero, a negative or unparsable value, or less than a second is refused at start naming the flag. A job asking for more is refused `wall-time-above-ceiling`. Read once at start; it does not read `server.max_lease_wall`. Without `--job-listen` it is checked and kept, and nothing reads it |
//!
//! A start that is refused prints the flag at fault and exits with status 2. The
//! hello limit flags, `--require-host-credential` (ignored), `--placement`, `--estimate-feed`,
//! `--cpu-slack`, `--pack-limit`, `--score-balance`, `--score-slack-tolerance-ppm`,
//! `--key-share-percent`, `--backfill-bounds-enforced`, `--backfill-margin`,
//! `--placement-curves`, `--placement-kind-curves`, `--curve-hosts`, `--memory-curve-hosts`,
//! `--cold-cpu-millis`,
//! `--cold-memory-bytes`, `--cold-memory-bytes-on`, `--cold-cpu-millis-on` and `--job-listen`
//! need `--agent-pool-config`, and are refused without it.
//!
//! # The configuration file
//!
//! `--config <path>` reads a `[server]` table and `[[pool]]` tables instead of the flags
//! above, and no flag may be given beside it: the first one on the command line is refused,
//! such as `--listen: not allowed with --config; set server.listen`, before the file is read
//! and with exit status 2. `--token-file` is `server.client_token_file`,
//! `--agent-pool-config` is a `[[pool]]` table, `--agent-token-file` has no key (it is
//! ignored), a `--client-token` a `[[client]]` table, and every other flag is the `[server]` key of its name with `_` for `-`. Every table refuses a field it does not know, and the file holds no secret: a
//! secret is the path of a file that only its owner can use. A refusal names where it is,
//! `server.listen: ...` or `pool "gpu": provider.api_key_file: ...`, and never repeats a
//! value of the file; a syntax error says the line. Nothing is checked over the network
//! at start.
//!
//! ```toml
//! [server]
//! listen            = "100.64.0.1:7300"   # default 127.0.0.1:7300; off the loopback it needs tls_cert and tls_key
//! agent_listen      = "100.64.0.1:7301"   # agent routes only; required with an elastic pool
//! advertise_url     = "https://js.example.ts.net:7301"   # what agents dial; http:// off the loopback is refused with an elastic pool; required when a pool is live
//! scheduler_id      = "js"                               # default "js": marks what this scheduler launches; give each scheduler on one cloud account its own
//! state_file        = "/var/lib/jobscheduler/state"      # required
//! boot              = "resume"                           # required: "initialise" or "resume"
//! client_token_file = "/run/credentials/js/client-token" # required: the file --token-file names
//! tls_cert          = "/run/credentials/js/tls-cert"
//! tls_key           = "/run/credentials/js/tls-key"
//! # agent_client_ca (--agent-client-ca) needs tls_cert and tls_key: the flag's name and rules
//! # store: the path of an owner-only file holding the store's connection (never the
//! # connection itself); allow_sqlite_store (false): refused as true without store
//! # store_unreachable_after ("60s"): the flag's name, default and rules
//! # log_level ("info"): the flag's name, default and values
//! # silence_limit ("30m", a duration from 10m to 7d; a value outside it is refused naming the
//! # key): config file only, there is no flag; the limit the welcome carries to an agent that
//! # reports the `silence-bound` capability (and the server's row of that host keeps), and how
//! # long such a host may go unheard before the job pass ends its placed, starting and running
//! # jobs as lost (cause host-silent, never retried, their room kept until the host confirms
//! # them stopped). The agent stops its jobs before the limit; a host whose agent does not
//! # report the capability is sent no limit and its jobs end for no silence
//! # dispatch_lease_secs (10, a whole number of seconds from 1 to 3600), dispatch_recheck_ms
//! # (500, a whole number of milliseconds from 1 to 4999): config file only, there is no flag;
//! # how long a server's claim of a dispatch message holds it for the agent to acknowledge
//! # before another poll hands it out again, and how often a held dispatch poll reads its
//! # host's queue again
//! # tick, handshake_timeout, header_timeout, read_timeout,
//! # write_timeout, drain_timeout, drain_hold, max_connections, max_requests: the flags' names and defaults
//! # agent_hello_burst (60), agent_hello_interval ("1s"):
//! # the flags' names and defaults; refused unless a pool registers agents (an elastic pool)
//! # max_lease_wall: the ceiling on the wall time of the work a host takes; none by default,
//! # and required by a pool with accelerators (a floor of one GPU or more); the scaler's
//! # lifetime budget for a launch is built from it; config file only, there is no flag;
//! # placement: deprecated, as the flag; "js-sched" warns, "registry" is refused; refused unless a pool registers agents
//! # cpu_slack (1.1, a number): the flag's name, default and range; refused unless a pool
//! # registers agents
//! # pack_limit (0.5, a number): the flag's name, default and range; refused unless a pool
//! # registers agents
//! # score_balance (1), score_slack_tolerance_ppm (10000), key_share_percent (25): whole
//! # numbers, the flags' names, defaults and ranges; refused unless a pool registers agents
//! # backfill_bounds_enforced (true, a boolean), backfill_margin ("1m", a duration): the
//! # flags' names, defaults and values
//! # placement_curves ("off", a string): the flag's name, default and values ("off", "shadow" or
//! # "on"); refused unless a pool registers agents
//! # placement_kind_curves ("on", a string): the flag's name (--placement-kind-curves),
//! # default and values ("off", "shadow" or "on"); refused unless a pool registers agents
//! # curve_hosts (an array of host ids; every host): the hosts that book by curve; the flag's
//! # name (--curve-hosts) and rules; read in every mode, booking only under
//! # placement_curves = "on" ("shadow" judges the hosts named by curve for its log line alone);
//! # curve_max_wait_seconds, the removed wait bound, is refused with any value
//! # memory_curve_hosts (an array of host ids; every curve host): the hosts, among those that book by curve,
//! # that book memory by each job's memory curve at its age, summed point by point (only a host whose agent reports
//! # its non-job memory with a swap behind its jobs, memory-cap-bytes at or below its memory, or a Mac's compressor does); the flag's name (--memory-curve-hosts) and
//! # rules; refused when it names a host a given curve_hosts does not; read in every mode, booking
//! # only under placement_curves = "on"
//! # cold_cpu_millis (250 or more), cold_memory_bytes (1073741824 or more): what a queued job
//! # that names no CPU or memory books while neither its class, its fallback class nor its
//! # client has a run; each left out is its default (22000, 4294967296: 22 cores and 4 GiB);
//! # the CPU held at a quarter of the largest host's cores, the memory at the largest host; the flags' names (--cold-cpu-millis, --cold-memory-bytes) and rules
//! # cold_memory_bytes_on (a table, such as { macos = 4294967296 }; none): the cold memory of the
//! # jobs whose `os` is each key, in place of cold_memory_bytes, each 1073741824 or more; the rules
//! # of --cold-memory-bytes-on
//! # cold_cpu_millis_on (a table, such as { macos = 1000 }; none): the cold CPU of the jobs whose
//! # `os` is each key, in place of cold_cpu_millis, each from 250 to 4294967295; the rules of
//! # --cold-cpu-millis-on
//! # estimate_feed (false): deprecated, as the flag; true warns and does nothing; refused unless a
//! # pool registers agents, and refused as true beside usage_off = true
//! # usage_db (usage.db beside state_file), usage_off (false), profile_store_bytes (268435456),
//! # history_retention_days (90): the flags' names, defaults and rules; usage_db is refused
//! # beside usage_off = true
//! # job_retention ("7d"), job_feed_retention (100000), job_allocation_retention ("14d"): rules
//! # max_job_wall ("30d"): the flag's name, default and rules
//! # job_listen: off by default; the flag's name and rules (TLS off the loopback, from
//! # tls_cert and tls_key); refused unless a pool registers agents
//! # alert_webhook_url, alert_webhook_token_file, alert_repeat_after (1h): every alert of the
//! # scaler, and the store's store:unreachable, is also POSTed as {source, key, text} JSON
//! # to the https URL (http only to a loopback address) when it begins to hold, every
//! # alert_repeat_after while it holds, and again if it clears and returns; delivery is off the
//! # tick path. The token file (owner-only) holds the bearer token the receiver wants. The token
//! # file and alert_repeat_after are refused without the URL.
//!
//! [[pool]]
//! kind         = "joined"
//! name         = "gpu"
//! class        = "gpu-host"
//! max_machines = 2
//! shape        = { cpu_millis = 64000, memory_bytes = 549755813888, gpus = 8, gpu_class = "nvidia-a100" }
//! capabilities = { arch = "x86_64" }
//! ```
//!
//! A `[logs]` table says where live logs go ([`LogsConfig`], whose module lists its keys); no
//! flag sets one, and the start log line names it. With an object store the `logs` module
//! mints, delivers and renews the agents' upload credentials, and each start carries its sink.
//!
//! A pool whose provider launches machines (an elastic pool) also has `max_instances`
//! (1 to 255), `max_spend_per_hour` and `max_spend_per_day` (strings: a decimal with at
//! most two places, above zero, the day cap not below the hour cap), and optionally `idle`,
//! `max_age`, `min_host_lifetime`, `boot_timeout` (`15m`), `boot_fail_cooldown_max`, `boot_fail_trip_after`, `boot_fail_reset_after`, `launch`, `exec`, `agent` and `network`; `join_token_file` is accepted and not read (the start says it is ignored).
//! Every pool, joined or elastic, may set `memory_schedulable_percent`, a whole number from
//! 1 to 100 (default 100): the share of each host's memory that is booked, rounded down. A
//! registered host is booked that share of the memory it reports (of its pool's shape, a
//! joined pool's `shape` `memory_bytes` or an elastic pool's floor memory, 1 GiB, only while
//! it has not said hello since a restart), and a hello is held to no memory. `0`, above `100`, a negative number or a word is refused naming the pool and
//! the field.
//! An elastic pool may also set `live_until`, a TOML date-time with an offset such as
//! `2027-01-01T12:00:00Z`: from that instant the pool is in `plan` (the scaler's step ends the
//! go, and a file read after it starts the pool in `plan` with a warning), so a forgotten
//! `launch = "live"` stops spending by itself. Beside the pools' own caps, three totals count
//! the machines of every pool: `max_spend_per_day_total` (the last 24 hours),
//! `max_spend_per_month_total` (the last 30 days, rolling) and `max_spend_since_go_total`
//! (since each pool's go, its first launch since it was last in `plan`; the budget begins
//! again at the next go). They are strings like the pool caps, may be set in `[server]` (all pools) and
//! in a `[budget.<kind>]` table (the pools of that provider kind), and a launch must hold
//! both; a month total below the day total is refused, and a `[budget]` table of a kind the
//! server does not build is refused. A total only stops launches (`blocked` shows
//! `max_spend_total` in `GET /v1/pools`): it never drains or releases a machine, so the
//! machines admitted before it was reached run on, and can take the window past the figure. The
//! overrun is bounded by `max_spend_per_hour` for the cloud lifetime of a launch only when the
//! pool has both `max_age` and `server.max_lease_wall` (a busy host with no `max_age` is never
//! retired) and the releases succeed (a machine the provider will not release, or that the
//! cloud does not end, runs on: an alert says so, no cap does); the file warns when a total is
//! set and a live pool lacks either key. The totals are sums over the pools of their scope:
//! the server's since-go total adds the go of each pool that has one, so it is not a stable
//! figure when pools come and go. A pool taken out of the file for good keeps its go, and its
//! settled spend stays in that sum, until the pool is put back in `plan` for one step (the
//! step that sees a pool in plan ends its go), after which it can be taken out. `GET
//! /v1/pools` shows `launch` as the mode the pool is in now (`plan` once `live_until` has
//! passed) and `live_until_ms`.
//!
//! Failure brake. A refused launch (denied, a shape that fits nothing), a boot given up
//! on, and a spot preemption count as failures, but a pool is struck at most once in a step
//! (a wave of reclaims, or several launches of one step refused together, is one failure). A
//! machine whose host has been heard from, unbroken, for `boot_fail_reset_after` (`"10m"`, from
//! a minute to 24 hours) ends the count; a host that says hello and goes quiet does not. After a boot failure or such a refusal the pool launches nothing for 10 minutes, doubled
//! for each further failure in a row up to `boot_fail_cooldown_max` (`"2h"`, from 10
//! minutes to 24 hours); after `boot_fail_trip_after` failures in a row (3, from 1 to 100) the brake trips
//! the pool to `plan`: it launches nothing, `GET /v1/pools` shows `launch` as `plan` and
//! `blocked` as `brake`, and the alert `brake:<pool>` is raised. A preemption counts toward the
//! trip but starts no cooldown. Time does not end the trip, and it survives a restart (it is in
//! the scaler's records). Only `POST /v1/pools/{pool}/brake/reset` (the client token; 202,
//! applied at the next tick, 404 for a pool that is neither the server's nor one the records
//! still hold a trip for, harmless to repeat) clears
//! the count, the trip and the cooldown. The brake only stops launches: it never drains or
//! releases a machine. Rolling back to a server that predates the brake: it starts on the
//! records file, but its next save drops the brake, so a rolled-back server forgets a trip;
//! hold the pool in `plan` for the rollback.
//!
//! Rolling back to a server older than the totals: it reads the records file, but its next
//! save drops `go` and `pool_kinds` and it forgets records after 24 hours. After rolling forward
//! again the budget since the go starts afresh at the pool's next launch (the old go and what
//! was settled into it are forgotten), and the month window holds only the days since the
//! rollback, for up to 30 days. For that period tighten the totals, or hold the pools in
//! `plan`. A retry of a launch the provider told to wait (a `Planned` record), made when the
//! pool has no go, begins none: that launch is outside any go, and is bounded by the day and
//! month totals only.
//! `launch` is `plan` unless the file says `live`: a pool in `plan` launches nothing, and
//! one that is `live` launches machines for requests that wait, within `max_instances`,
//! `max_spend_per_hour` and `max_spend_per_day`, and releases them when they have been
//! idle for `idle` (ten minutes unless the file says) and have lived `min_host_lifetime`
//! (none unless the file says). A host is also drained and released at `max_age` from its
//! launch whether or not it is idle, without cutting its work: the drain only stops new
//! leases, and a lease ends within `server.max_lease_wall`. A pool with accelerators (its
//! provider's floor has one GPU or more) must set `idle`, `max_age` and `min_host_lifetime`,
//! and the file `server.max_lease_wall`; `max_age` must be longer than `boot_timeout` and
//! `min_host_lifetime` no longer than `max_age`. Each launch carries `max_age`
//! plus `max_lease_wall` plus the prepare timeout, `unknown_hold` and 10 minutes as the
//! lifetime the cloud is to enforce (a provider whose cloud cannot, Lambda, ignores it: there
//! only `max_age` with a live server bounds the cost). `max_age` and `max_lease_wall` are at
//! most 30 days. A `live` pool also needs `agent =
//! { x86_64 = { url = "https://...", sha256 = "<64 hex digits>" } }`, the build of the agent
//! the launched machine downloads and checks, one for each CPU architecture its offers
//! have (an offer of another is never launched with a build of this one), and `server.advertise_url`; with a Tailscale
//! network it needs `binary = { url = ..., sha256 = ... }` for the Tailscale build too
//! (`api_url` there names another Tailscale API, for a test). After a boot that fails
//! the pool launches nothing for ten minutes.
//! `exec` is `container` unless the file says `sandbox-exec`, or `none` for a pool whose
//! hosts predate the host contract: the hosts must report a `runtime` of that mode, and
//! `gpu-toolkit` when the pool has GPUs. `network` is `{ kind = "default" }`, which is
//! what a pool without it gets, or `{ kind = "tailscale", oauth_client_file = ..., tag
//! = ... }`. Any number of elastic and joined pools may be declared, each with its own
//! settings. The server starts on several joined pools, which share its one registry
//! of agents (each host in the pool its hello names, see
//! `--agent-pool-config`), and on one elastic pool alone: beside another pool that registers
//! agents an elastic pool is refused at start, naming the second, `several elastic pools are
//! parsed; this version runs one, as the server keeps one registry of agents` or `an elastic
//! pool is served alone; this version runs several pools only when every one is joined`
//! ([`Config::resolve_file`] still reads such a file). A joined pool after the first is held
//! to the first's rules as a later `--agent-pool-config` is. A file with no
//! pool that registers agents is refused naming `pool`. The removed agentless hosts-file
//! pool, a `[[pool]]` whose `provider` is of kind `static` (with or without a
//! `hosts_file`), is refused at start naming the pool and those keys, with the migration;
//! the `static` machine provider below is a different thing (hosts that run `js-agent` and
//! register themselves).
//!
//! ## Machine providers, platforms and pool settings
//!
//! A pool may name container platforms instead of a provider (design 4.2). A
//! `[[machine_provider]]` has a `name` (the grammar of pool names) and a `kind`: `static`
//! (the hosts that run `js-agent` and register themselves; no other key) or a provider kind
//! compiled in, such as `lambdalabs`, whose other keys are that kind's, as under a pool's
//! `provider` (`api_key_file` and the rest; secrets stay paths). `ec2` and `gce` are built
//! (their keys are in `crates/js-provider-ec2` and `crates/js-provider-gce`). A
//! `[[platform]]` has a `name` and a `kind`; only `default` is built (`kubernetes`,
//! `cloud_run` and `ecs` are refused as not built), and its
//! `machine_providers` lists declared machine providers first to last. A pool's `platforms`
//! lists declared platforms first to last; it is refused beside `provider`. Each declared
//! machine provider must be named by a platform, and each platform by a pool.
//!
//! ```toml
//! [[machine_provider]]
//! name = "rack"
//! kind = "static"
//!
//! [[machine_provider]]
//! name         = "lambda"
//! kind         = "lambdalabs"
//! api_key_file = "/run/credentials/js/lambda-key"
//!
//! [[platform]]
//! name              = "ours"
//! kind              = "default"
//! machine_providers = ["rack", "lambda"]   # first to last
//!
//! [[pool]]
//! name           = "gpu"
//! class          = "whole-node"
//! platforms      = ["ours"]
//! max_machines   = 4          # max_instances is the same cap; give one
//! max_queue_wait = "30m"      # default 1h
//! start_timeout  = "15m"      # default 15m
//! capacity_requeues    = 8     # default 8; 0 ends a job at its first refusal for capacity
//! capacity_refusal_bar = "60s" # default 60s; how long a host that refused for capacity is kept off the job
//! path_grace     = "15s"      # default 15s
//! # max_spend_per_hour, max_spend_per_day and the other keys of an elastic pool as above
//!
//! [pool.provider_limits.lambda]
//! allowed_instance_types   = ["gpu_1x_a10"]
//! max_price_cents_per_hour = 200
//! max_machines             = 2   # at most the pool's
//! max_spot_machines        = 1   # at most this table's max_machines
//! catalog_refresh          = "1h" # default 1h; how long the cached catalog is used
//! offer_cooldown           = "1h" # default 1h; how long a cooled-down offer is passed over
//! ```
//!
//! A pool with `provider = { kind = "lambdalabs", ... }` is read as exactly these tables:
//! a machine provider made from its provider table, the `static` machine provider, and a
//! `default` platform naming the two, `static` first. Their names start with `+`, which no
//! name in the file may hold. The job pass places a job on a free host of the first machine
//! provider in the order the pool lists its platforms and each platform its
//! `machine_providers` (any order, a launching provider before `static` included), and only
//! when none of an earlier provider can take it on one of a later provider; a pool's
//! platforms reach at least one machine provider that launches, and may reach several: a
//! launch is asked of the first that has a usable offer and room under its share, a
//! `capacity` refusal falls through to its other offers and then to the next provider, and a
//! request every provider refused waits the soonest `acquire_retry` of them (design 5.6,
//! step 5). Two machine providers of one kind (one provider id) in one pool are refused.
//! A pool's health is its first launching provider's checks, and the scaler reads that
//! provider's notices; a later provider's offers are its cached catalog. `max_queue_wait`, `start_timeout`
//! and `path_grace` (each a positive duration), `capacity_refusal_bar` (a positive duration, 60s by default),
//! `capacity_requeues` (0 to 1000, 8 by default: how many times a start a host refused for capacity sends a
//! job back to the queue before the next such refusal ends it) and the `provider_limits` tables (for a launching machine provider
//! of the pool's platforms; unknown keys are refused) are read and checked. Admission reads
//! `allowed_instance_types`, `max_price_cents_per_hour` and `max_machines` (see "Admission"
//! below); `quota_backoff` and `acquire_retry` (1h and 60s by default) time pass 2's failover;
//! `catalog_refresh` (a positive duration, one hour, zero refused) is how long the provider's cached catalog is used before the tick fetches it
//! again; `offer_cooldown` (the same) is how long an offer that is cooled down is passed
//! over by the pick of an offer (a launched machine's hello that does not match its offer cools it down, see `js_scaler::verify_hello` and docs/design/configuration.md); `size_tolerance_percent` (0 to 50, 10 by default) is how far below the offer's CPU, memory and disk that hello may measure; and `path_grace` is how long a
//! whole-node request of the pool waits once no host could serve it (the registry's
//! `regain_grace` for that pool). The job pass of the tick (design 6.1) ends a queued job of
//! the job tables past the pool's `max_queue_wait` as `no-capacity`, and a placed or
//! starting one past its `start_timeout` as `start-timeout` (a joined pool takes the
//! defaults). The scaler's pick of an offer (design 5.6, pass 2) enforces
//! `allowed_instance_types`, `max_price_cents_per_hour` and the provider's `max_machines`.
//! [`Config::resolve_file`] answers the [`Resolved`] machine providers, platforms and pools
//! of a file, and [`Resolved::describe`] prints them.
//!
//! A pool of machines that run `js-agent` and are started by hand has `kind = "joined"`
//! and no `provider`. Its keys are `name`, `class`, `shape` (`{ cpu_millis, memory_bytes }`
//! and optionally `gpus` and `gpu_class`), `max_machines` (from 1 to 262144; required here,
//! although the agent pool file may leave it out), and optionally `capabilities` (a table of text values, as the
//! agent pool file's `[capabilities]`: a lease request is matched against them, and a
//! host is admitted only if its hello reports each with the same value; a pool without
//! them fits no request that requires a capability), `exec` (as above, but absent is
//! `none`), `heartbeat_interval`, `grace`, `lost_retention`, `prepare_timeout` (class
//! `whole-node` only, refused on any other: how long a whole-node lease may take to become
//! ready, ten minutes unless set) and `join_token_file` (accepted and not read: the start says it is ignored). It launches
//! nothing: `launch`, `network`, `provider`,
//! `max_instances`, `max_spend_per_hour`, `max_spend_per_day`, `idle`, `max_age`, `min_host_lifetime` and `boot_timeout`
//! are each refused naming the key. It registers agents, so the server starts only when it
//! is the one pool that does, and `server.agent_listen` is required. Its nodes are admitted by
//! their host certificates, like every other host. An embedder
//! builds the pool from its own settings with [`JoinedPool`] and [`JoinedPool::validate`].
//!
//! # API
//!
//! Every route but `/healthz` needs `Authorization: Bearer <token>` (the scheme in any
//! letter case); a missing or wrong
//! token is a 401 with an empty body. Bodies are JSON, at most 64 KiB. Errors are
//! `{"error": "<code>"}` (a 400 adds `"reason"`, which says what kind of fault it was and
//! where the parser stopped, and never repeats a value of the request).
//!
//! # The job service
//!
//! With `--job-listen` (`server.job_listen`) the job service (`jobscheduler.v1.JobService`,
//! crate `js-proto`) is served on a port of its own, off by default. One listener speaks
//! HTTP/1.1 and HTTP/2 on it, whichever the client starts with: a request whose content type
//! is `application/grpc` (with any suffix) goes to the gRPC service, every other request to
//! its HTTP/JSON gateway (`js-api-gateway`, routes under `/v1/`, listed in
//! `docs/http-gateway.md`). Both are behind one check of the token of a client (`default`, of `--token-file`, or a `--client-token`, whose name each job records and whose role says what it may call; `docs/design/configuration.md`):
//! without one a gRPC call is answered `UNAUTHENTICATED` with an empty message and an HTTP
//! request 401 with an empty body. A request carries at most 64 KiB over either transport.
//! [`SERVED_CALLS`] are served: `SubmitJob` (validated, idempotent on the job id, admitted
//! over the registered hosts and the pool's catalog, committed before it answers, answered queued, and placed by the server's placement
//! poller, which the call pokes; its wall
//! limit held to `--max-job-wall`), `CancelJob` and the reads, and the fleet calls (`ListHosts`,
//! `CordonHost`, `UncordonHost`, `ClearHostTaint`, `RetireHost`, `ListPools`, `ListProviders`, `GetUsage`) over the server's
//! hosts, the status of its pools, and its usage and job stores. `docs/http-gateway.md` has the answers
//! of each call. The port has the connection cap and the timeouts of the other listeners, and
//! stops with them. The job routes are not served on `--listen`: the gateway's `/v1/hosts`
//! and `/v1/pools` are other routes than the server's of those names, so the two cannot
//! share a port while both exist.
//!
//! The job store is in the state store when `--store` is given (the server leaves a `.jobs`
//! file of an earlier start unread; `js-lease-server job-store copy` copies it in); without
//! it, a SQLite file beside the state file, `<state file>.jobs`, owner-only: the
//! single-node development backend. The server opens it once and holds that one handle: the job service and the
//! per-job heartbeat both read it. The open (its index backfill, the boot's raise of
//! deadlines) is one pass that always finishes while another server writes the tables, as the
//! old instance of a start-first update does: it reads the tables once and commits each row on
//! its own, and a row another server changed before its commit is read again and decided
//! again alone, with no wait and no new pass. Any error of the open refuses the start.
//! Without `--job-listen` no store is opened and no file is made.
//!
//! # The store
//!
//! `--store <path>` (`server.store`) is the design's `store` setting
//! (`docs/design/jobscheduler-design.md`, section 4.1: "The Postgres connection, as a path to
//! a file that holds it. SQLite is accepted only for tests and single-node development.").
//! The file holds one line: `postgres://...` or `postgresql://...`, or `sqlite:<absolute
//! path>` with `--allow-sqlite-store` (`server.allow_sqlite_store = true`). The URL is never
//! printed in a log line or an error; a Postgres server's refusal is said by its SQLSTATE.
//! The URL's `sslmode` (`disable` to `verify-full`) and `sslrootcert` choose its TLS. A
//! Postgres store must hold the state schema already: the server creates none.
//!
//! A Postgres store has no writer lock and no leader: any number of servers open the same
//! database and serve at once (in steady state one, and two while an update starts the new
//! release before it stops the old). Every decision is a transaction of the store that holds
//! for however many servers make it: a job is placed by the one transaction that finds it
//! queued, and books its host only if the host's live allocations leave room; a host's
//! heartbeat writes carry the connection that made them, and only the newest connection of a
//! host writes its rows; each periodic duty is claimed per period, by the server that
//! advances its row. The scaler's records and a pool with more than one server are as the
//! release notes say.
//!
//! A SQLite store is written by one process: the server takes the lock file beside the
//! store's file first, before it reads anything else and before it binds a listener (the
//! readiness listener of `--ready-listen` excepted, which is bound before the lock), and
//! holds it for its life. A second server on the same file does not wait unless
//! `--ready-listen` is given: it exits 2 with one line,
//! `--store: another process holds the store's writer lock`, having opened nothing else.
//! With `--ready-listen` it waits instead: it logs `waiting for the store's writer lock` once
//! and tries again every second, answering 503 on its readiness route meanwhile, and takes
//! the lock, still before it reads anything from the store and before it binds any other
//! listener, once the holder has let go. A lock that cannot be tried at all (a file call
//! failed) still refuses the start, exit 2, with or without the flag. A SIGTERM or ctrl-c
//! while it waits (or starts) ends the process with status 0, the lock not taken.
//!
//! With the setting, the host bindings (with their taints and cordons), the scaler's
//! records and its hosts to remove are kept in the store, under
//! `hosts/binding/<host id>`, `acquires/scaler/records` and
//! `acquires/scaler/unremoved`, instead of `<state file>.agents`, `.scaler` and
//! `.scaler.unremoved`. Rows under `hosts/join/` that an earlier release wrote are neither
//! read nor written nor deleted. Each change is committed before it is held in memory (the scaler's
//! before the call it records); a heartbeat with no new taint, a known host's hello and the
//! host book use no store. The first start over an empty store imports the three files once,
//! in one transaction with the marker `meta/server-state-imported`, and never changes them.
//! The job store and the usage rows are rows of the store too; `js-lease-server job-store`
//! copies a job store's file into it, and exports them back to files for a rollback.
//!
//! # Who may do what
//!
//! The server is single-tenant: there is one client token, and so one trust domain. Whoever
//! holds it can list every host and read every pool, and reset a pool's brake. It can also
//! settle the jobs of a host that has no `node/` row, which ends them. Share the
//! token only with parties that trust each other with every host of the pool. The job
//! service has its own clients and roles (see "The job service").
//!
//! | request | answers |
//! |---|---|
//! | `GET /v1/hosts` | 200 `{hosts: [{id, source, shape {cpu_millis, memory_bytes, gpus, gpu_class?, disk_bytes?}, memory {configured_bytes, schedulable_percent, bookable_bytes}, capabilities, labels, state?, lost?, phase?, agent_version?, agent_start_secs?, releasing?, taint?}]}`; `source` is `registered` (every listed host said hello; the value `static` of the removed agentless pool is not written any more), `capabilities` are those of the shape the pool books the host on and, for a host this server's registry holds, the `full-disk-access` its agent's last hello reported where that shape does not name it, and in place of the shape's own the keys only its agent knows as its last hello reported them (`memory-cap-bytes`, the swap facts, the Unix sockets and mounts of a native job, and `vm.slots`, `vm.image` and `vm-mounts`, by which it is sent VM jobs), and `state` (`live`, `lost`, `awaiting`), `lost`, `phase`, `agent_version`, `agent_start_secs` (when the agent program started, in seconds since the Unix epoch, as its hello reported it; absent when it gave none), `releasing` (work still to finish) and `taint` (`{reason, run_id?, check?}`, once the host reported one), `mark` (`reserved` for a waiting request, `held` while a whole-node lease is committed, `draining` and `releasing` while the host is being scaled away), `reserved_for` (the request id) and `drain_deadline_ms` (when the host a reservation is draining is expected to be drained at the latest; reaching it gives nothing up, and the mark stays) are those of a registered host; so is `cordon {expires_at_ms, holder?}`, present while the host is cordoned, with its holder when a holder placed or took it (see "Cordon" below: a host's own cordon left by a dead requester lapses within its last `lease_secs`, at most 3600 s after its last extension, and is not extended by another holder's request meanwhile; an operator's lasts the length it was set for, at most seven days; the host's own `:uncordon` or the operator's `UncordonHost` lifts it) |
//! | `GET /readyz` | only on the listener of `--ready-listen`, plain HTTP, no token (see "The readiness route"): 200 `ready` while the server serves; else 503 `waiting for the store's writer lock` (a SQLite store's file lock), `starting` or `draining` |
//! | `GET /readyz/sizes` | only on the listener of `--ready-listen`, same rules: 503 `teaching` until the server has read the ended jobs its start teaches the job sizes from; then 200 `taught`, `nothing to teach` (no job tables, or the start loaded the sizes the store kept), or `not taught: ` and why (the live allocations or the ended jobs were not read, or the server stopped first) |
//! | `GET /healthz` | 200 `ok`, no token; 503 `tick loop stopped` once the tick loop has stopped; else 503 `store unreachable` while the tick's store paths have failed for `--store-unreachable-after` (until a tick's store work succeeds) |
//! | `GET /v1/pools` | 200 `{pools: [{name, kind, network, exec, launch, memory {configured_bytes, schedulable_percent, bookable_bytes}, state, reasons, credentials, network_check, instances, blocked, no_offer, last_launch, machines {host, state, offer, zone, price_cents_per_hour, provider_id}, orphans, last_tick_ms, scaler, next_launch}], warnings, store}`; `store` is `{consecutive_failures, failing_since_ms, last_error, last_ok_ms, latency_ms, lock, unreachable_after_ms, unreachable, alerts}`, the health of the tick's store paths, `last_error` a kind (`disconnected`, `failed`, `stale_cursor`) and never an error's text, `lock` `none`, or `held` for a SQLite store's file lock, `alerts` by key; `state` is `checking` (no pass yet), `available` or `unavailable`; `provider_checks` is the provider's own checks of the last pass, each `{name, ok, reason, note, checked_at_ms}`; `next_launch` holds the launch plan with every secret printed as `***`; no token, on `server.listen` only, and not served (404) when that is not a private address, nor to a peer that is not a private address (an IPv4-mapped IPv6 peer counts as its IPv4 form) |
//! | `POST /v1/pools/{pool}/brake/reset` | 202 `{pool, reset: "requested"}`; 401; 404 for another pool |
//! | `POST /v1/hosts/{host}/absent/settle` | 200 `{host, lost}` (the host has no `node/` row; its live allocations settled now, as the job pass settles an absent host's, also while the brake on mass absence holds); 401; 404 `unknown-host` (no job service, or no host id) or `nothing-held`; 409 `host-present` or `row-moved`; 503 `state-write-failed` |
//! | `GET /status` | 200 the same data as a page; same rules |
//!
//! An unknown route is a 404 (the lease and run routes of earlier releases among them), a
//! known route with another method a 405, a body that is not the JSON the route takes a
//! 400 and a body over the cap a 413.
//!
//! # The readiness route
//!
//! `--ready-listen <addr>` (`server.ready_listen`) serves `GET /readyz` on a listener of its
//! own, on a loopback address only, plain HTTP whatever the other ports speak, with no
//! token, and `GET /readyz/sizes` (below); any other path is a 404. It is bound and answering before a SQLite store's file lock
//! is tried, and it is the last listener closed when the server stops, so a supervisor
//! can tell the phases of the process apart from outside. At start the program prints
//! `ready on <addr>` (the bound address) at once, and `listening on <addr>` when the start
//! is done.
//!
//! | phase | answers |
//! |---|---|
//! | another process holds the SQLite store's file lock and the server retries | 503 `waiting for the store's writer lock` |
//! | the lock is held (a server without a store setting has none to take) and the listeners are not all serving yet | 503 `starting` |
//! | every listener is bound and serving | 200 `ready` |
//! | from the SIGTERM or ctrl-c that starts the stop until the process exits | 503 `draining` |
//!
//! The route keeps answering through the whole drain of the other listeners. A signal that
//! arrives while the server waits for the lock or starts ends the process with status 0
//! at once, without a drain. `/healthz` is another question, served on the `--listen`
//! address: whether the tick loop and the store paths work.
//!
//! `GET /readyz/sizes` says whether the job sizes are taught: the server answers `ready`
//! before it reads the ended jobs its start teaches them from, and until that read ends a job
//! that books nothing is sized from the newest runs the start read alone. It answers 503
//! `teaching` until then,
//! whatever the phase, and 200 once the read has ended however it ended: `taught`, `nothing
//! to teach` (no job tables), `not taught: the live allocations were not read`, `not taught:
//! the ended jobs were not read` or `not taught: the server stopped before the ended jobs were
//! read`. A deploy can wait for its 200 before it replaces the server.
//!
//! # Admission
//!
//! Every submitted job is first admitted (design 5.6, step 2): it is accepted when a
//! capable host exists, else when a launching machine provider of the pool may offer a
//! machine for it, and otherwise refused at once with `no-capable-host`, before anything is
//! recorded. A host is capable when what the pool books of it holds the request and it
//! reports the `os`, `arch`, `disk-gib`, `isa_level`, `os_version` (at least, by major
//! version) and `exec` the request requires, as placement compares them, and it is neither tainted nor being released (leaving the
//! pool): a busy, silent, cordoned or drain-marked host is capable, and so is one whose
//! agent announced it is stopping, so a job that only has to wait is never refused for it.
//! A job's Xcode build (`xcode`) is not asked at admission: a job that names a build no host
//! lists is accepted and waits queued, and is placed and started only on a host whose hello lists
//! the build among its comma-joined `xcode` builds.
//! Nor are a native job's Unix sockets and mounts (`unix-sockets`, `local-mounts`): such a job is
//! accepted and waits queued, and is placed and started only on a host whose hello reports each.
//! A provider may offer when the request is inside its capabilities and its catalog has an
//! offer that fits the request (availability now is not asked) and the pool's
//! `provider_limits` (an allowed instance type, at most the maximum price, an unpriced offer
//! never under a price limit), with a share of machines above zero; a catalog that has never
//! been read may offer. Admission reads the catalog from the server's cache ([`Catalogs`])
//! and never calls the provider: the scaler's tick fetches a catalog before the first read,
//! once its `catalog_refresh` has passed since the last one that came, and after the
//! provider refused a launch for capacity or quota. A fetch that fails keeps the last
//! catalog that came and is tried again at the next tick; until one has come (and after a
//! restart) the catalog has never been read. A catalog that was read and is empty refuses.
//!
//! # Agents
//!
//! With `--agent-pool-config` a machine can register itself as
//! a host of the pool the pool file describes. The machine's agent calls its routes with its
//! host certificate, on the same listener, body cap, timeouts and connection cap as everything
//! else (see `--agent-client-ca`); a request without a verified certificate is refused 401
//! `host-certificate-required`. A server always has the pool file (or a registering `[[pool]]` of `--config`).
//!
//! | request | answers |
//! |---|---|
//! | `POST /v1/agent/hello` | 200 the welcome (protocol, epoch, heartbeat interval, grace, pool, session secret); 400 `invalid-hello`, a wire code, or `unsupported-protocol` with the majors served; 403 `unknown-pool`, `host-bound`, `host-listed`, `shape-not-accepted` (with `"reason"`: `below-floor`, the host's labels or capabilities, or the class of its GPUs, do not meet the pool's (never the CPU, memory, disk or GPUs it reports, at which it is booked); `quota-default-unfit`, the pool names `scratch-quota` and the host's scratch default is absent, zero or above the disk it is booked at; or `quota-without-pool-disk`, the host enforces a scratch quota, is booked no disk, and the pool does not name `scratch-quota`; a server logs the refusal with the host id, the code and the reason), `host-contract` and `execution-mismatch` (with `"field"`, the capability at fault; only a pool that declares an execution mode sends them), `pool-full`; 409 `host-live`; 413 `body-too-large`; 429 `rate-limited` with `Retry-After`; 503 `session-unavailable`, or `state-write-failed` when, with a store setting, the host's binding could not be committed |
//! | `POST /v1/agent/heartbeat` | 200 `{commands, result_acks, taint_ack, taint_cleared_ack?, beat_now?}` (see "Taint"; to an agent that reported `held-beat`, a reply with nothing to send is held open until a job is placed on the host, for the heartbeat interval at most 5 s, and says `beat_now`; for a host that polls dispatch a placement ends the hold, and a beat that lists a job `starting` is answered at once or within 200 ms of the host's last such answer, these without `beat_now`: `docs/design/held-beat.md`); 400 `invalid-heartbeat`; 403 `host-bound`, `session-mismatch`; 409 `stale-epoch`, `unknown-host` (the agent says hello again); 413; 503 `state-write-failed` when, with a store setting, the taint it brings could not be committed (nothing is recorded, and the agent reports it again) |
//! | `POST /v1/agent/dispatch` | the dispatch poll of an agent whose hello reported `dispatch-poll` (the welcome said `dispatch_poll`): 200 `{messages}`, the host's due starts and stops from the dispatch queue (claimed for `server.dispatch_lease_secs`, held up to 5 s when none is due, answered empty at once when the server drains), after deleting the messages the request acknowledges; 400 `invalid-dispatch`; 403 `host-bound`, `session-mismatch`; 409 `stale-epoch`, `unknown-host`, `dispatch-not-served` (the host did not report the capability, or this server holds no job tables: the agent backs off and polls again until a welcome without `dispatch_poll` ends its polls); 413; 500 `state-write-failed`. Nothing is recorded of the host: a poll is not a beat |
//! | `POST /v1/hosts/{id}:cordon` | with the host's certificate, for that host only: 200 the host as `GET /v1/hosts/{id}` reads it, plus `already_cordoned`; plus `held_by_other` (the cordon in force is another holder's and was left as it was); body optional, `{"lease_secs": n, "holder": "<id>", "take_over": true}` (default 300, cut to 3600; a request of another holder than the cordon's leaves it; `take_over`, with a holder only, makes it the caller's); 400 `invalid-cordon` (also a holder that is not an id, or `take_over` with no holder); 401 `host-certificate-required`; 403 `certificate-host-mismatch` (the certificate is another host's); 409 `unknown-host`; 413; 503 `cordon-unsaved` |
//! | `POST /v1/hosts/{id}:uncordon` | as the cordon, body optional, `{"holder": "<id>"}`: 200 the host, plus `lifted` and `held_by_other`; 200 also when it was not cordoned; with a holder, only that holder's cordon is lifted, and another's is left (`held_by_other: true`) |
//! | `GET /v1/hosts/{id}` | as the cordon: 200 `{id, state, epoch, session_started_ms?, leases, lease?, releasing, mark?, cordon? {expires_at_ms, expires_in_ms}, taint?, agent_version?, runtime?}`; `mark` is `reserved`, `held`, `draining` or `releasing` as in the `mark` of `GET /v1/hosts`, and absent for a host that is not set aside (a host is idle when `lease` is absent, `leases` is 0, `releasing` is false and `mark` is absent) |
//!
//! **Cordon.** A host takes itself out of placement with `POST /v1/hosts/{id}:cordon`, so
//! that an update of its agent, or an operator's measurement, can wait for the work it holds to
//! end without new work arriving. The routes serve the host of the certificate and no other. A cordon on this route is a lease the
//! requester sets and renews: a repeat extends it from the time of the repeat and never shortens
//! it, the server cuts a request to an hour, and a cordon that is not renewed lifts by itself.
//! A request may name its holder (`holder`): a request of another holder leaves the cordon as it
//! is and says `held_by_other`, so a requester that died is not kept alive by the next one and
//! its cordon lapses within its last `lease_secs`; `take_over` makes the cordon the caller's; a
//! request that names no holder extends any cordon, and one it extends past its end becomes
//! unnamed; a lift that names a holder ends only that holder's cordon, and one that names none
//! ends any. `already_cordoned` says whether the host was cordoned before the call. The
//! operator's `CordonHost` of the job service holds for up to seven days with nothing renewing
//! it. A cordoned host takes no new job from any server over the same store (with the job
//! service on, the job store keeps each cordon, and every placement checks it); the work it
//! holds goes on, and it reads `leases: 0` and `releasing: false` when it has ended. A cordon
//! is written to the agent state file (with a store setting, committed to the store) and, with
//! the job service on, to the job store before it is acknowledged, and survives a restart; an
//! uncordon is written the same way. The routes are served by the agent routes' listener (`agent_listen`, if any).
//!
//! A registered host takes work only while it
//! is live (heard within the grace period) and serving. A host that goes silent reads
//! `Unknown` until it is heard again.
//!
//! **Host identity.** A host is its certificate, and the client tokens (`--token-file`,
//! `--client-token`) are another secret that the agent routes never read: a request to them
//! that carries no verified certificate is refused 401 `host-certificate-required`, whatever
//! bearer it holds. A host id is bound to the credential derived from the host id of the
//! certificate that admitted it, which a renewed certificate keeps, so a certificate of
//! another host never says hello for it (403 `certificate-host-mismatch`). A session secret
//! issued in the welcome and carried in every heartbeat keeps the wrong process of one host
//! from keeping the host alive. Hellos are limited per host (`--agent-hello-burst`,
//! `--agent-hello-interval`); a refusal is logged once per host per interval, and the bucket
//! of a host that has refilled is dropped at the next tick. A host whose binding row still
//! holds the credential of a token an earlier release admitted it with is re-bound to its
//! certificate at the certificate's first hello. Hosts a pool admits are as trusted as the
//! holders of the CA's certificates: a lease is a whole machine that they run.
//!
//! **Taint.** The first taint a heartbeat reports is kept for the host (`taint` in `GET /v1/hosts`)
//! and acknowledged with `taint_ack: true`, but only once it is in the state file, so an agent that
//! stops reporting it has not left the server able to lose it in a restart; when the file cannot be
//! written the host is tainted at once and the reply says `taint_ack: false`, so the agent reports
//! again. A start the agent refuses with the detail `host-tainted` taints the host the same way,
//! since an agent that cannot write its own marker (a full disk) may never report. A tainted host
//! is sent no start, takes no new run (409 `host-tainted`), takes no new lease (a request only it
//! could serve is `no-capacity`; a lease already on it is untouched until it ends), still counts
//! toward `max_machines`, is never forgotten for being silent, and keeps its taint across its own
//! hello and a server restart (the `.agents` file or the store holds it, see "Restart"). The runs
//! it already holds finish: their stops are sent, their results are acknowledged, and the budget
//! returns when the host stops listing them. A taint ends in one of three ways. The first is the
//! agent's own heartbeat, which reports it cleared (`taint_cleared`: the agent re-checked an idle host twice, see its
//! `--taint-recheck-ms`): the server clears the host's taint when `taint_cleared` equals the
//! taint it holds, field for field, commits the binding without it first (as for a report), and
//! answers `taint_cleared_ack: true` (not `taint_ack`, which answers a taint report, so that a late acknowledgement of the report cannot end the agent's taint before the server has heard of the clear), so the agent stops sending it; a taint a refused start made (reason `host-tainted`) is cleared by a cleared report of
//! any taint, in the registry and in the store alike (the taint another server of an update stored); a cleared report of any other
//! taint (a host job's, say) changes nothing and is acknowledged all the same. A start refused
//! `host-tainted` in the beat that reports the clear taints nothing: those results predate it.
//! The second is the agent's saying it holds none: a heartbeat with `tainted: false` ends the
//! taint the host holds when the agent made it (any reason but `host-job` and `host-unsafe`,
//! which the server makes itself and only the third way ends), committed as a reported clear is
//! and logged as "a host's taint is cleared" with `by="agent-holds-none"`; the reply carries no
//! `taint_cleared_ack`, since the agent reported no clear. The agent's marker is the truth of the taints the agent makes, so a taint
//! the server kept from before the agent's restart without a marker (an operator moved it aside,
//! the host was reimaged) ends at the agent's first beat that holds none; a beat without the field (an agent that predates it) ends nothing this way. The
//! converse holds as well: a beat with `tainted: true` that reports no clear, on a host the
//! server holds no taint for (the operator cleared the server's taint, the marker stayed), gives
//! the host the `host-tainted` taint naming no run, which the agent's next beat with
//! `tainted: false` ends. With a store setting, a taint commit another server's change makes fail
//! (the store holds another taint than this server's registry does: the agent reported to the
//! other server, or its clear reached the other) is answered 503 `state-write-failed` as any failed commit is, and the
//! registry takes the stored taint before that answer (a host job's or a refused prepare's taint,
//! which the server makes itself, is kept), so the agent's next beat is judged on what the store
//! holds. Every reply names the taint the host holds once the beat is taken
//! (`host_taint`; absent when it holds none), which the agent shows on its health route and acts
//! on in no other way, and a reply that names only it is held as any other quiet reply is. The
//! pass over the queued jobs logs each live host it skips for a taint once, as a warning, "a live
//! host is skipped by placement for the taint the server holds", with the host, reason, check and
//! run id; it logs the host again when its taint changed or after it left the set and came back
//! tainted. The third is the operator's `ClearHostTaint` call of the job service (`js host host-taint`),
//! for a taint the agent's word does not end (a host job's, a refused whole-host prepare's, one
//! held for an agent too old to send `tainted`): the server commits the binding without the taint by
//! the same compare-and-set as a heartbeat's clear, under the same lock, then forgets it in the
//! registry; a host that has none changes nothing and writes nothing. The call does not reach
//! the agent, so an agent whose marker still holds the taint says `tainted: true` at its next beat
//! (or refuses the next start `host-tainted`), which the server takes as the host's taint again
//! (the `host-tainted` mirror): the operator moves the
//! agent's `taint.json`, `taint.pinned` and its `owed-*` records aside first (`js-agent
//! clear-taint`, `docs/runbooks/clear-a-taint.md`). A job with host isolation taints its host when
//! its placement commits (reason `host-job`, `run_id` the job's id; `docs/runbooks/host-jobs.md`),
//! and its own start is still sent. An agent that cleared a taint stays tainted for the server
//! until it is acknowledged, so a server that does not know the field (an older release) leaves
//! the agent tainted: roll the servers out before the agents.
//!
//! **Not built.** Several pools, a deny list of host ids.
//!
//! # Limits
//!
//! Before any token is checked a client can hold only so much. At most
//! `--max-connections` connections are open (the permit is taken before a connection is
//! accepted and kept until it closes), a TLS handshake that is not finished in
//! `--handshake-timeout` is dropped, and a connection whose request head has not arrived
//! in `--header-timeout` is closed; that clock starts again after each response, so it
//! also closes a keep-alive connection that idles. A read from the client that makes no
//! progress for `--read-timeout` closes the connection too. Writes are bounded as well: a write to the client that makes no progress for
//! `--write-timeout` closes the connection (a client that sends requests and never reads
//! the answers is cut and its slot is free again), and the answer to a connection's
//! `--max-requests`th request says `Connection: close`, with later requests pipelined
//! behind it unanswered. The server reads at most 64 KiB of a request head, so an
//! unauthenticated client cannot make it buffer more before the token is checked (a
//! larger head is a 431). A client that sends its head and then stalls on the
//! body does so with a valid token, since the token is checked on the head; it is cut
//! by `--read-timeout`. Those two timeouts limit stalls, not total time. A request
//! answered before its route read the body (a refused token, a hello over its rate
//! limit) has the rest of its body read and dropped before the answer goes, so the
//! connection does not close on bytes it never read; that read takes at most 64 KiB and
//! at most `--header-timeout`, so a client without a token holds a connection no longer
//! than its handshake and twice `--header-timeout`. A failed accept (descriptors used
//! up, say) is logged and retried after 100 ms.
//!
//! # Restart
//!
//! The server keeps no record of leases: it never opens, locks, reads, writes or deletes
//! the lease file of an earlier release, so a start with `--boot resume` and no lease file
//! at the state file's path starts, and a lease file left there is ignored. A rollback to
//! that release finds the file as this one left it. `--state-file` is the base path of the
//! state files beside it (`.agents`, `.scaler`, `.jobs`), and `--boot` decides
//! only whether a live elastic pool's records may be missing (`initialise`) or must exist
//! (`resume`).
//!
//! The registry holds nothing else across a restart except the hosts that had
//! reported a taint or were cordoned: each is put back as an *awaiting* host, bound as it
//! was and tainted or cordoned as it was, and it counts toward `max_machines`, until its
//! agent says hello again. An awaiting host whose agent has not returned is forgotten,
//! binding included, once the grace period and `lost_retention` have passed since the
//! restart that put it back; the next tick writes the file of bindings (or the store)
//! without it. With the job tables, which a restart keeps (in the store, or in `.jobs` beside
//! the state file), a host's session is its row `node/<host>`: an agent whose heartbeat
//! reaches a restarted server is served, its session taken from the row, and says no hello.
//! Without them, or for a host the rows do not hold, the heartbeat is answered 409
//! `unknown-host` and the agent says hello.
//!
//! What lets a host keep its id against any other host's certificate after a restart is the
//! binding of the host id to the credential and instance it was admitted with. The server
//! keeps the bindings (in the store with a store setting, see "The store") in a file of its
//! own beside the state file, `<state file>.agents` (TOML, mode 0600, replaced whole, keys
//! it does not know ignored), written when a hello admits a host and again at a tick when it
//! differs, and reads it at start. It holds the digest of the credential of each host, not
//! a secret, and the taint of each host that reported one. A file that is present and unreadable, or not
//! private, is a refused start naming `--state-file`. A missing file means no bindings: the
//! first hello binds the id. If the file cannot be written (the failure is logged and
//! counted) a binding made meanwhile does not survive a restart until a later tick writes it.
//!
//! The whole-node reservations of the registry (the host set aside for a waiting request,
//! the wait list's order) are in memory only: a restart forgets them, and the requests that
//! are presented again are reserved anew.
//!
//! # Usage
//!
//! With agents on (and no `--usage-off`) a heartbeat may carry the node's load. After the
//! registry accepted the beat, the server checks the load, turns it into plain values and
//! gives it to a [`UsageSink`]; the sink owns the arithmetic and the storage. A load that
//! is bad costs nothing but its own data: the beat's results, held list and taint are
//! handled as ever and the reply is unchanged (the load is counted in
//! [`Running::usage_counters`]). A beat the registry refuses (unknown host, stale epoch,
//! wrong session) records nothing. The seam types and [`NoUsage`] are public so that a
//! test or an embedding program can supply its own sink ([`Config::with_usage_sink`]).
//! Without a sink of its own the server records into the state store when `--store` is
//! given, else into the SQLite file `--usage-db` names (beside the state file by default): node minutes are written by the flush, and the
//! profiles an earlier release learned are kept under `--profile-store-bytes` and read by
//! `GET /v1/usage/keys/{key}`; a file that cannot be opened refuses the start.
//! `--usage-off` leaves the usage side out altogether. No lease is held, so a result a
//! heartbeat carries teaches the usage side nothing, and no profile is learned from a run.
//!
//! The same file keeps the record of every ended allocation (`docs/usage-store.md`), kept
//! for `--history-retention-days`; the daily prune removes the older ones. The records an
//! earlier release wrote are read as they were written.
//!
//! Every tick acts by the wall clock of the server: the sink is flushed every five
//! minutes and once more at shutdown, and pruned at the first tick and once a day; with the
//! usage rows in the store of the job service, the prune's deletes are run by the one server
//! that claims the `usage-prune` duty in a period. A
//! flush logs one `node minute` line for each node minute it closed and a warning for
//! each node and minute that had readings dropped.
//!
//! | request | answers |
//! |---|---|
//! | `GET /v1/usage/nodes/{id}?from=<minute>&to=<minute>` | 200 `{host, from, to, rows: [{minute, cpu_millis, ws_bytes, leases}], next}`; minutes are wall minutes since the Unix epoch, default the last 60 minutes up to now, at most 1,440 rows, and `next` is the minute to ask from for the rest (else `null`); a node with no rows is 200 with none, so an unknown node and a quiet one look alike; 400 for an id that is not exactly an id (capitals, escapes, slashes, dot-only segments, over 63 bytes), a query that is not `from` and `to` once each in digits, or `to` before `from`; 503 `usage-unavailable` |
//! | `GET /v1/usage/keys/{key}` | 200 `{key, runs, curve, last_used_day, stale}`, `curve` being `null` until there are enough runs, else `[{minute, cores_milli, ws_bytes}]` (`cores_milli` is `null` when the fit did not learn cores: too few runs outside node pressure, a memory-only curve); 404 `unknown-key`; 400 for a key that is not 1 to 128 characters of `[0-9a-z._-]` starting with a letter or digit; 503 `usage-unavailable` |
//!
//! Both are behind the client token (a host certificate is not one), exist only when usage is on,
//! and never echo the request in an answer or a log line.
//!
//! # Ticks
//!
//! The server ticks (the job pass, then the agent registry, when agent registration is on)
//! at every tick of its [`Ticker`] (a timer of `--tick` in production); `/healthz` answers
//! 503 once the loop has stopped, or while the store paths have failed for
//! `--store-unreachable-after`. On SIGTERM or ctrl-c the server (with `--ready-listen`, its
//! readiness route answering 503 `draining` from now on) closes the listener of the agent
//! routes (each connection once it has answered; a held heartbeat or dispatch poll is
//! answered at once, a dispatch poll that has claimed is answered with its claim), places
//! no more jobs, claims no more dispatch messages, and keeps serving the job service and ticking for `--drain-hold` (`15s`), so a
//! proxy that polls the route takes it out of rotation first and the agents move to another
//! server over the same store, then stops accepting, gives the
//! requests in flight `--drain-timeout` to finish (a connection still open then is cut),
//! ticks once more and exits 0. A second signal while it drains is not needed: the drain is
//! bounded. A SIGTERM or ctrl-c that arrives before the start is done (with or without
//! `--ready-listen`) ends the process at once with status 0, with no drain: nothing serves yet.
//!
//! SIGHUP reloads the TLS pair (`--tls-cert`, `--tls-key`) without a restart, so a
//! renewed certificate is served while the whole-host reservations in memory stay; with
//! `--agent-client-ca` it reads that file again too, and takes the pair and the CA together
//! or neither.

mod absent_api;
mod admit;
mod agent_api;
mod agent_pool;
mod agent_state;
mod agents;
mod alerts;
mod api;
pub mod bootstrap;
mod brake_api;
mod callbacks;
mod catalogs;
mod checks;
mod client_verifier;
mod clock;
mod config;
mod cordon;
mod cost;
mod cutover;
mod dispatch_state;
mod drain;
mod error;
mod file;
mod file_checks;
mod flags;
mod held_beat;
mod host_cert;
#[cfg(test)]
mod host_cert_mint;
mod host_keys;
mod host_lane;
mod host_starts;
mod hosts;
#[cfg(feature = "in-process")]
pub mod in_process;
mod io_timeout;
mod job_alloc;
#[cfg_attr(
    not(test),
    expect(
        dead_code,
        reason = "the calls read the service's fields and the group builders, once each group is served; until then only tests do"
    )
)]
mod job_api;
mod job_expiry;
mod job_held;
mod job_loss;
mod job_pass;
mod job_retry;
mod job_sizes;
mod job_start;
mod job_store;
mod job_whole;
mod kinds;
mod listener;
mod listening;
mod logs;
mod memory_limit;
mod metrics;
pub mod network;
mod node_rows;
mod orphan_api;
mod orphans;
mod per_job;
mod platform;
mod poller;
mod pool;
mod program;
mod rate;
mod ready;
mod scaler;
mod sched;
mod server;
mod status;
mod store;
mod store_health;
mod ticker;
mod tls;
pub mod update_hook;
mod usage;
mod usage_api;
mod usage_hub;
mod usage_js;
mod usage_map;
mod usage_setup;
mod util;
mod wire;

use std::ffi::OsString;
use std::io::Write;
use std::process::ExitCode;

pub use api::BODY_LIMIT;
pub use catalogs::Catalogs;
pub use clock::SharedClock;
pub use config::backfill::BackfillFlags;
pub use config::log_level::LogLevel;
pub use config::{
    BootMode, Cli, Config, CpuSlack, CpuSlackError, CurveFlags, Limits, MIN_TOKEN_BYTES, PackLimit,
    PackLimitError, Placement, TlsFiles, Token, Tunings, is_private_address, parse_duration,
};
pub use error::StartupError;
pub use file::{
    AccessKey, BrakePlan, ElasticPlan, JoinedPool, Launch, LogsConfig, Minting, NetworkPlan,
    ObjectStoreLogs, PoolSettings, ProviderLimits, Resolved, ResolvedMachineProvider,
    ResolvedPlatform, ResolvedPool,
};
pub use job_api::SERVED_CALLS;
pub use kinds::{
    BuildCtx, Built, Ctor, ElasticBuilt, Floor, KindError, Kinds, OwnerOnlyFiles, PlatformKind,
    SecretFiles,
};
pub use platform::DefaultPlatform;
pub use pool::LaunchInputs;
pub use scaler::{
    Call, Effects, InFlight, JobTables, KEY_VALID_FOR, Launcher, REGISTRY_FLOOR, REGISTRY_QUIET,
    RETRY_AFTER, RecordsFile, Scaler, UnremovedFile,
};
pub use server::{Running, start, start_waiting, start_with_checks};
pub use ticker::{ChannelTicker, IntervalTicker, Tick, TickHandle, Ticker, channel_ticker};
pub use usage::{
    BadKey, ClockIn, DropReason, Fit, HostLimits, KeyProfile, LoadIn, MAX_KEY_LEN, MinuteIn,
    NoUsage, NodeRow, Observation, Observed, ProfileCurves, ProfileKey, RunEnd, RunMinute,
    RunSeries, SinkCounters, UsageFault, UsageSink,
};
pub use usage_hub::UsageCounters;

use error::Failure;

/// The program: runs with the process's arguments and standard streams.
pub fn main() -> ExitCode {
    run(
        std::env::args_os(),
        &mut std::io::stdout(),
        &mut std::io::stderr(),
    )
}

/// Runs the server as the command line `args` (the program name first) says, until
/// SIGTERM or ctrl-c. Usage text and the lines naming the addresses (`ready on <addr>` for
/// the readiness route of `--ready-listen`, as soon as it is bound, and `listening on <addr>`
/// for the listen address, once the start is done) go to `out`; a refusal or failure goes to
/// `err`.
///
/// Exit status: 0 after an orderly stop (and for `--help`), 2 for a usage error or a
/// start that was refused (the message names the flag), 1 for any other failure. The verbs
/// `update-hook` ([`update_hook`]) and `job-store` (the job store's cutover between its SQLite
/// file and the store) are answered first, before any flag is read.
pub fn run(
    args: impl IntoIterator<Item = OsString>,
    out: &mut dyn Write,
    err: &mut dyn Write,
) -> ExitCode {
    run_words(args.into_iter().collect(), out, err)
}

/// [`run`] on the collected words: one body for every caller's iterator.
fn run_words(args: Vec<OsString>, out: &mut dyn Write, err: &mut dyn Write) -> ExitCode {
    if update_hook::is_verb(&args) {
        return update_hook::run(&args, out, err, &update_hook::Host::system());
    }
    if cutover::is_verb(&args) {
        return cutover::run(&args, out, err);
    }
    let parsed = Cli::try_parse_from(args);
    let cli = match parsed {
        Ok(cli) => cli,
        Err(usage) => return usage_exit(&usage, out, err),
    };
    let result = Config::from_cli(cli)
        .map_err(Failure::from)
        .and_then(|config| program::serve(config, out));
    exit_code(result, err)
}

/// Prints a usage error where clap would and picks the exit status clap picks.
fn usage_exit(usage: &clap::Error, out: &mut dyn Write, err: &mut dyn Write) -> ExitCode {
    let _ = match usage.use_stderr() {
        true => write!(err, "{usage}"),
        false => write!(out, "{usage}"),
    };
    ExitCode::from(u8::try_from(usage.exit_code()).unwrap_or(2))
}

/// Maps a result to the exit status, printing a failure to `err`.
fn exit_code(result: Result<(), Failure>, err: &mut dyn Write) -> ExitCode {
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(failure) => {
            let _ = writeln!(err, "js-lease-server: {failure}");
            failure.code()
        }
    }
}
