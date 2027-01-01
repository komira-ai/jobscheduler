# jobscheduler in Mojo: the package map, the threads, the build and the switch

Status: **step J0 of section 6.2 is in this repository; nothing else on this page is built.** J0 is the komira cell and one
package, `src/js_types`, which reads a build's `--version --json` with komira's `json` (section 4). No other komira package
work and no other port work starts before the owner approves this page. The Rust services keep running the farm until each host and each server instance switches. Until
then the Rust tree gets its normal work, and the Mojo port follows main (Decision D10).

This page says where every part of jobscheduler goes when jobscheduler is written in Mojo on top of komira. It uses the rule
of tierstore's matching page (komira-ai/tierstore#737, `docs/design/mojo-tierstore.md` on that branch): a part that another
komira module would plausibly use goes to komira; a part that only jobscheduler needs stays in this repository. It also
keeps **one komira package list with tierstore's**, so komira builds each common package once.

Section 1 is the end state. Section 2 is the package map: first the one komira list shared with tierstore, then every crate
and every major module of this workspace. Sections 3 to 5 say how it works: threads and I/O, the build, and the switch.
Section 6 is the order of work, one pull request per step, with the tests that fail first. Section 7 lists the decisions.
Section 8 lists the open questions, each with a recommended answer.

How the facts were found. Every row names a file or a search. Line counts are production lines: `wc -l` of the `*.rs` files
without `*_tests.rs`, `tests.rs`, `testing*.rs`, `tests/`, `*_tests/`, `benches/` and `examples/`, the same rule as
tierstore's page (the command is in the appendix). komira was read at its main branch on the day this page was written: the
`README.md` of the packages under `src/` and the code of each package this page names. Where this page says komira does not
have a thing, the search is named. Paths of komira are under its `src/`; paths of this repository are under `crates/`.

## 1. The end state

- Five shipped programs, written in Mojo and built in this repository against komira packages: `js-agent` (Linux and
  macOS), `js-server` (the binary of `js-lease-server`), `js` (the CLI), `js-bundle` and `js-mdm`. These are the five
  programs the release builds today (`.github/workflows/artifacts.yml`, `builds:`), and `js-agent` is the one program of
  the macOS installer package (`crates/xtask/src/macpkg/build.rs`, `PROGRAMS`).
- Each program does what the Rust program does on the farm, no more. It reads the same flags and configuration files. It
  writes the same files on disk. It speaks the same wires. It exports the same metric names. Section 5.1 lists them.
- The agent and the server run on komira's work-stealing runtime (tierstore's step K24), with every thread in a lane of
  fixed size, set at start (section 3). No pool grows.
- The reusable parts are komira packages. Of the 66 komira packages that tierstore or jobscheduler uses, jobscheduler uses
  55: 28 as they are, 18 extended, and 9 new (section 2.1 counts them).
- jobscheduler keeps only jobscheduler logic, in about 74 Mojo packages under `src/`: 64 libraries, 4 test packages and 6
  programs (section 2.3).
- The black-box suites stay Rust and judge both binaries from outside until the last switch (Decision D7).
- The Rust workspace is deleted after the last host and the last server instance have run the Mojo binaries for a set time
  (step J40).

### 1.1 What does not change

- The paths: the units and their flags files, `--state-root`, the store, the `.deb` and the macOS package layout
  (`packaging/`), the user the agent runs as.
- The wires: the agent's HTTP/1.1 JSON protocol (`crates/js-agent-wire`), the job service (`crates/js-proto/proto`), the
  mount-provider client protocol (`jobscheduler.provider.v1`), the guest frames (`crates/js-guest-wire`).
- The store: the Postgres tables and their migrations (`crates/js-state/src/postgres/migrations/`), the SQLite files, and
  every row codec on top of them.
- The configuration: every flag and every key of the server's file (`--config`) and of the pool file. The Rust release
  refuses an unknown key, so while a switch back to Rust is possible the Mojo release adds no new configuration key or
  flag; adding one first needs a Rust release that warns about it and goes on, as its own change.
- The update-hook contract with hostkeeper: the steps, the exit codes 0, 1, 75 and 76, the JSON last line, the locked record
  (`crates/js-update-hook`).

### 1.2 What is not ported

- **Test, measurement and build tools** that are not shipped: `xtask`, `js-coverage`, `js-measure`, `js-analysis`,
  `js-cpu-replay`, `js-mac-probe`, `js-sim`, `js-sim-cell`, `js-testkit`, `js-pool-fake`, `js-handover-check`. They stay
  Rust while the Rust tree exists. Section 2.2 gives the reason for each.
- **The gates**: `js-blackbox`, `js-conformance`, `js-fake-mount-provider`, `js-isolation-probe` and
  `js-mac-first-install` stay Rust until the last switch. They judge a binary from outside, so they judge a Mojo binary
  as well (Decision D7).
- **Dead code**: the scan of `crates/js-agent/src/leak_scan*` (not wired; its header says a Mac agent does not run it; its
  check-code strings stay, because a stored taint names them: `lifecycle/taint.rs:493-494`), the booking
  calls of `js-provider` that no server code calls (`crates/js-provider/src/lib.rs`, header), and the five hostless job
  calls of `js-platform` that no platform implements (`crates/js-platform/src/lib.rs`, header).
- **Deferred**: `js-vmm` and `js-guest`, the macOS VM backend. Neither program is in a release build or in the macOS package
  (see above). They are ported when the VM backend ships, not before (open question 6).

## 2. The package map

Each row has one of five letters, as on tierstore's page:

- **(a)** an existing komira package, used as it is;
- **(b)** an existing komira package, extended (the row says what is added);
- **(c)** a new komira package (the row names it and says who else can use it);
- **(d)** jobscheduler-only Mojo code, in this repository;
- **(e)** dropped: not written in Mojo.

### 2.1 The komira packages: one list with tierstore's

This is the combined list. The column **ts** is tierstore's letter from its page (section 2.1 there), and **js** is
jobscheduler's. A dash means the repository does not use the package. **Both first** marks a package that both rewrites need
before the first host of either one switches: these are the packages komira builds first (section 6.1).

**Existing packages.**

| Package | ts | js | What jobscheduler uses, and what it adds | Evidence | Both first |
|---|---|---|---|---|---|
| `async_rt` | b | b | Everything tierstore adds (Unix sockets, the fixed I/O lane with a bounded queue, the parking `Sleeper`, the work-stealing runtime K24). jobscheduler also adds: several named fixed lanes, each with its own bounded queue and a deadline for the caller (the agent's `js-create`, `js-remove`, `js-paths`, `js-lookups` pools); a named long-lived thread with join (the lifecycle worker); a timed receive on the bounded multi-producer queue `async_rt.channel.mpsc`, which has `try_send` and `try_recv` today; `SIGHUP`, and one flag per signal (today `SIGTERM` and `SIGINT` set one shared flag). | `crates/js-agent/src/pool.rs:1-62`; `worker.rs:374,632`; `signals.rs:129-144`; komira `async_rt/reactor/graceful_shutdown.mojo:62-66` and `_posix_shim.c:123-150` (`SIGTERM` and `SIGINT`, one flag; `grep -rn SIGHUP src/async_rt`: none); `async_rt/channel/mpsc.mojo:1-20` | yes |
| `clock` | b | b | The `Clock` trait with real, monotonic and manual conformers. It replaces `js-system-clock` and the clock pair of `js-types`. | `crates/js-system-clock/src/lib.rs:1-6`; tierstore K3 | yes |
| `libc` | b | b | tierstore's calls (`flock`, `statvfs`, `lstat`, `readlink`, the directory walk, `SCM_RIGHTS`), and: the `*at` family with `O_NOFOLLOW` and `O_DIRECTORY` (`openat`, `mkdirat`, `unlinkat`, `renameat`, `symlinkat`, `fstatat`, `fchownat`, `fchmodat`); `openat2` with `RESOLVE_BENEATH`; `open_tree`, `move_mount`, `mount_setattr`, `unshare`, `setns`; `fstat`, `fchown`, `fchmod`, `geteuid`, `kill`, `execv`; `setuid`, `setgid`, `setgroups`, `setrlimit`, `setpriority`; `getpwnam_r`, `getpwuid_r`; the XFS project-quota `ioctl`s and `quotactl`; `statfs`; and `bind_in_netns`, one shim call that joins a network namespace, binds and returns on one thread (the agent's host ports). | `crates/js-agent/src/crun/fs/kernel.rs`, `host_ports/kernel.rs:43`, `quota/sys.rs:23-225`, `trusted_file.rs:59`; `crates/js-host-step/src/real.rs:1-4`; `crates/js-bundle/src` (unpack); `grep -rl 'openat2\|setns\|quotactl\|O_NOFOLLOW' src/libc`: none (`libc` has `openat` with a folder descriptor only inside its create shim, `native/komira_libc_posix.c:50`) | yes |
| `supervisor` | b | b | tierstore's `run_with_timeout`, and: spawn as a given uid, gid and groups, with `setsid`, and with stdin, stdout and stderr on descriptors the caller opened (a working directory and a closed environment exist today); the identity of a process (pid and start time: `/proc/<pid>/stat` on Linux, `proc_pidinfo` on macOS) and an alive check by identity; on macOS, a spawn attribute that disclaims TCC responsibility. | `crates/js-agent/src/image/fetch.rs:232-250`; `crates/js-supervise/src/lib.rs:8-40`; `crates/js-agent/src/mac_supervisor/launch.rs:225-250`; `crates/js-mac-session/src/disclaim/darwin.rs:19`; komira `supervisor/README.md` (a folder and a closed environment; no uid, no identity, no disclaim) | yes |
| `metrics` | b | b | tierstore's Prometheus text renderer, labelled families and per-family histogram bounds. The server's `/metrics` has golden files that pin the output. | `crates/js-lease-server/src/metrics/render.rs`; `metrics/golden.prom`; tierstore K10 | yes |
| `http_server` | b | b | tierstore's streamed body and Unix listener, and: per-connection limits (a connection cap that stops accepting, header, handshake, read and write time limits, a cap of requests per connection, the half-close answer); HTTP/1.1 and HTTP/2 on one port, as hyper's automatic builder serves the job port today; a drain that ends HTTP/2 streams. The static bearer check is a jobscheduler `Middleware` in the existing user-middleware slot (`http_auth` fills that slot with JWT only). | `crates/js-lease-server/src/listener.rs:397-420`, `io_timeout.rs`, `api.rs`; komira `http_server/README.md`, `http_server/middleware/chain.mojo:226-242`, `http_auth/README.md` | yes |
| `json` | a | a | The agent wire, the state-root records, the scaler records. A number keeps its source text, so a 64-bit id reads back exactly. | komira `json/README.md` | yes |
| `log` | a | a | Replaces `tracing`; the agent's `js-agent: warning:` line is a small sink over it. | `crates/js-agent/src/warnings.rs:1-8` | yes |
| `sync` | a | b | A condition variable with a timed wait for threads that are not reactor tasks (the lifecycle worker, the dispatch cell, the log wake). komira's `sync` has `SpinMutex` only; the queue side is the `async_rt` row. | `crates/js-agent/src/worker.rs:117-149`, `dispatch/cell.rs:4,55`, `logs/wake.rs:5`; komira `sync/README.md`; `grep -rliE condvar src --include=*.mojo` finds comments and `async_rt`'s waker, no public type | |
| `containers` | b | b | tierstore's `LruIndex` (the tree store evicts by budget, `crates/js-treestore/src/store.rs`), and: `SortedMap` and `SortedSet` with ordered range iteration. The pure crates use `BTreeMap` (rule R4), and the store's range scans and every replay depend on key order. | `grep -rln 'struct SortedMap\|struct BTree' src`: none | |
| `crypto` | b | b | SHA-256, HMAC-SHA-256, `constant_time_eq`, the system entropy source, the bundled root store, RSA and Ed25519. jobscheduler adds public decoded accessors for the subject alternative names, the extended key usage and the basic constraints, read from the existing `extensions` (`chain.mojo` parses the first and the last privately today; `not_after` is already a field). | `crates/js-lease-server/src/host_cert.rs`, `tls.rs:175`; komira `crypto/src/crypto/cert/x509.mojo:158,474-482` | |
| `http_core` | a | b | Server TLS (s2n). jobscheduler adds: a client certificate that is optional at the handshake, a CA trust store from a PEM file, the peer chain after the handshake, and a swap of the certificate and key for new handshakes without a restart. | `crates/js-lease-server/src/tls.rs`, `client_verifier.rs`; komira `http_core/tls/s2n_shim.mojo` | |
| `http_client` | a | b | A client certificate and key presented at the handshake and read again from their files before each request (hostkeeper replaces them in place); trust of one given CA PEM or the bundled roots only; a Unix-socket connector (the mount-provider client); a dial of an address already judged, with the URL's name kept for SNI and the certificate check (the callback rule against DNS rebinding); a hook that refuses an address class at connect time (the registry rule); `Retry-After` in seconds; a time limit per request. | `crates/js-agent/src/transport.rs:25-76`; `crates/js-client/src/identity.rs:1-5`; `crates/js-callback/src/address.rs:1-5`, `sender.rs`; `crates/js-oci/src/policy.rs:63-135,412`; komira `http_client/README.md` | |
| `aws_core` | b | b | tierstore's streaming transport; jobscheduler uses `sigv4_presign`, and adds an inline session `Policy` to STS `AssumeRole` (the per-host log credential). | `crates/js-logmint/src/sts.rs:1-12`; komira `aws_core/sts_credentials.mojo:269-300` (no `Policy` field) | |
| `hashing` | b | a | FNV-1a, the checksum of the stored size summaries. | `crates/js-sizing/src/codec.rs:1-10`; komira `hashing/README.md` | |
| `objectstore`, `objectstore_s3` | b | a | Ranged get, list, put and delete of live-log chunks (`js-logstore`). | `crates/js-logstore/src/client.rs` | |
| `async_api` | a | a | The future of a capacity-provider call. | `crates/js-elastic/src/provider.rs:3-13` | |
| `retry` | a | a | `Backoff`, `Jitter`, `Sleeper`: the heartbeat backoff and the upload retries. | `crates/js-agent/src/backoff.rs:1-35` | |
| `xml` | a | b | The Apple property lists: `version.plist` and `diskutil -plist` are read, the `.mobileconfig` is written. A plist starts with `<!DOCTYPE plist ...>`, and `xml` refuses every DTD; jobscheduler adds a reader mode that skips a `DOCTYPE` with no internal subset and never expands an entity. The plist reader itself is about 30 lines in jobscheduler; no plist package. | `crates/js-agent/src/xcode.rs:123-128`; `crates/js-mdm-core/src/profile.rs:22`; komira `xml/src/xml/xml_reader.mojo:681-686` | |
| `encoding`, `datetime` | a | a | Hex, base64 (webhook signatures), times in the STS answer. | `crates/js-callback/src/sign.rs`; `crates/js-logmint` | |
| `protobuf`, `proto_codec` | a | a | The job service and the mount-provider messages, generated from the same `.proto` files. | `crates/js-proto/proto/jobscheduler/` | |
| `connect`, `grpc` | a | a | The job service's gRPC server (14 unary calls), and the gRPC client of `js` and of the agent's provider calls. | `grep -c 'rpc ' crates/js-proto/proto/jobscheduler/v1/service.proto` = 14 | |
| `awslc`, `komira_error`, `runtime_paths`, `fs`, `net` | a | a | Crypto through `crypto`; the error type; scratch folders in tests; `write_file_atomic` (temp file, sync, rename, directory sync: the agent's state root and the server's kept files); `resolve_host` for the callback rule. | `crates/js-agent/src/lifecycle/taint.rs:336-378`; `crates/js-lease-server/src/agent_state.rs:965` | |
| `host_probe` | a | a | The CPUs and the memory the process may use (cpuset, `cpu.max`, `memory.max`): the agent's offer under a limited cgroup. | `crates/js-agent/src/container.rs:1-4`; komira `host_probe/README.md` | |
| `db` | – | a | The `SqlDatabase` layer under both store back ends. | komira `db/README.md` | |
| `db_sqlite` | – | a | The SQLite back end: one writer, `BEGIN IMMEDIATE`, WAL pragmas and `VACUUM INTO` through `execute`. | `crates/js-state/src/sqlite/schema.rs:71-77`, `backup.rs:62` | |
| `db_postgres` | – | b | `LISTEN` and `NOTIFY` (the `NotificationResponse` message, and `LISTEN` again after a reconnect); `sslmode` `verify-ca` and `verify-full` with a root file, in place of the `verify_cert` flag; the startup options `search_path` and `application_name`; `statement_timeout` and `lock_timeout` per session; the `synchronous_commit` check per session. komira has the wire client, TLS, SCRAM, the extended protocol, a pool and transactions. | `crates/js-state/src/postgres/mod.rs:4-30,207`, `listen.rs:77`; `grep -rn -i 'notification\|LISTEN' src/db_postgres/wire`: none | |
| `oauth` | – | a | Client credentials for the Tailscale API. | `crates/js-lease-server/src/network/oauth.rs` | |
| `oci` | – | b | A verified pull: the manifest by digest, the platform picked from an index, each blob checked against its digest as it arrives and written to a file, bearer-realm sign-in, the Docker and OCI `tar+gzip` layer types. Today `oci` copies and pushes. | `crates/js-oci/src/client.rs`, `manifest.rs:27-36`; komira `oci/README.md` | |
| `compression` | – | a | One-shot zstd for bundle layers; gzip and deflate for the archives `js-mdm` fetches. | `crates/js-bundle/src/pack.rs`; `crates/js-mdm/src/archive.rs:1-9` | |
| `zip` | – | a | The zip archives (stored or deflated) that `js-mdm` fetches. komira's `zip` reads archives and writes none, which is all `js-mdm` does. | `crates/js-mdm/src/archive.rs:1-9`; komira `zip/README.md` | |
| `zlib` | – | b | A streaming inflate, so a gzip layer of hundreds of MiB is never held whole. | `crates/js-contain/src/unpack.rs`; komira `zlib/README.md` (one-shot) | |
| `aws_ec2` | – | b | `DescribeInstanceTypes`, `DescribeInstanceTypeOfferings`, `DescribeSpotPriceHistory`, `DescribeCapacityBlockOfferings`, `PurchaseCapacityBlock` and `DescribeCapacityReservations` in the generator's list, with paging. | `crates/js-provider-ec2/src` (action names); komira `aws_ec2/README.md` (twelve calls) | |
| `gcp_compute` | – | b | `instances.aggregatedList`, `machineTypes.aggregatedList`, `acceleratorTypes.aggregatedList`, and the zone and region lists. | `crates/js-provider-gce/src/http`; komira `gcp_compute/README.md` ("no listings") | |
| `gcp_core`, `jose` | – | a | The service-account assertion of the GCE provider. | `crates/js-provider-gce` | |
| `byte_buffer`, `aws_s3`, `tstr_codec`, `spsc_ring`, `atomic_alias`, `trace`, `mcp_server` | a or b | – | tierstore only. | tierstore's section 2.1 | |

**New packages.** Each name was checked against the names under komira's `src/`.

| Package | ts | js | What it holds | Who else uses it | Both first |
|---|---|---|---|---|---|
| `toml` | c | a | A TOML reader with line numbers on errors. jobscheduler reads the server's `--config` file, the pool file, the provider tables, the hook's `--params` file and `js-watch`'s file with it. | tierstore (node file, hook params); any komira tool that reads `mopm.toml` | yes |
| `cli_flags` | – | c | A flag parser: `--flag value` and `--flag=value`, repeatable flags, typed values, required and conflicting flags, hidden flags, subcommands, usage text and exit status 2. It replaces `clap` in every shipped program but the container's PID 1, which reads its arguments with `std` alone (the server has 48 flags, `grep -c 'arg(' crates/js-lease-server/src/config.rs`). | **tierstore too**: its CLI uses `clap` (`crates/tierstore/Cargo.toml`), and its page names no parser. In komira: `bench_runner/flags.mojo`, `bench_data/stage_cli.mojo`, `job_supervisor/job_supervisor_config.mojo` hold private parsers today. | yes |
| `hostkeeper_hook` | – | c | The side of hostkeeper's hook contract that does not depend on the service: the step names, `Outcome` and `Report` (exit 0, 1, 75, 76 and the JSON last line), the locked state folder and its record, the unit managers for `systemctl` and `launchctl`, the release link swap and the kill-point gate. From `crates/js-update-hook` (1,973 lines), which the agent and the server already share in Rust. | **tierstore too**: its page keeps its 11,581-line `server/update_hook` in tierstore because "no second user exists"; jobscheduler is that second user (open question 1) | yes |
| `cgroup` | – | c | cgroup v2: find the own cgroup, enable controllers, make and remove a child, write `cpu.max`, `cpu.weight`, `cpuset.*`, `memory.oom.group` and the memory files, `cgroup.kill`; read `memory.current`, `memory.peak`, `memory.events`, `cpu.stat` and the pressure files into plain values. | `host_probe`'s private cgroup reads move into it; tierstore reads its own limits through `host_probe`. Any komira service that bounds a child. | |
| `oci_runtime` | – | c | The OCI runtime-spec `config.json` as typed values, with a writer, and the `crun` driver: the argument lists of create, start, kill, delete and state, the state JSON, the exit status. komira's `oci` is a registry client, so the name differs. | No komira user today (open question 2). | |
| `tar` | – | c | A tar reader and writer: ustar, GNU long names, a reproducible mode (sorted names, owner 0:0, time 0), and a reader that gives each entry's kind, path, link target, mode and size, so the caller applies its own rules for hostile input. | `oci` (layers), mopm-style archives, any komira tool that packs a folder | |
| `macos_sys` | – | c | Darwin calls behind safe functions, with the FFI in its own C shim (rule M9): `libproc` (`proc_listallpids`, `proc_pidinfo`, `proc_pid_rusage`), `mach_timebase_info`, Mach `host_statistics64`, the audit session, `sandbox_init_with_parameters`, `getfsstat` and unmount, `F_BARRIERFSYNC`, `chflags`, ACL removal, `sysctlbyname`, `clonefile`. | komira's `engine_runtime/hardware_detect.mojo:261` says the Mach call "is not ported"; tierstore's Mac node may use the mount table read (not checked) | |
| `aws_pricing`, `aws_servicequotas`, `gcp_cloudbilling` | – | c | Generated clients of the AWS Price List (`GetProducts`), Service Quotas (`GetServiceQuota`) and Cloud Billing Catalog (`skus.list`) APIs, for the provider catalogs. | any komira tool that prices cloud machines | |
| `fuse`, `nfs3_server`, `s3_server`, `tstree_codec`, `komira_objectstore_conformance` | c | – (`s3_server`: test only) | tierstore only. `js-logstore`'s tests use the fake S3 on `s3_server` in place of their own fake. | tierstore's section 2.1 | |

**Counts.** A row that names several packages counts each one. The combined list has 66 komira packages. tierstore uses 45
(24 as is, 15 extended, 6 new). jobscheduler uses 55: 28 as is (two of them, `toml` and, in tests only, `s3_server`, are new
packages of tierstore's list), 18 extended, and 9 new (`cli_flags`, `hostkeeper_hook`, `cgroup`, `oci_runtime`, `tar`,
`macos_sys`, `aws_pricing`, `aws_servicequotas`, `gcp_cloudbilling`). 34 packages are used by both. 15 packages are new:
tierstore's 6 and jobscheduler's 9. Eleven packages are marked **both first**; `json` and `log` are used as they are, so nine
packages (in eleven steps) need work first.

**Candidates that are not komira packages, and why.**

| Need | Answer | Evidence |
|---|---|---|
| Linux namespaces | Not a package. The agent does not create namespaces: `crun` does, from the spec. The two calls the agent makes itself (`setns` for host ports, `unshare` for the job file system) are `libc` wrappers; `setns` comes with its bind as one `libc` call (`bind_in_netns`). | `crates/js-contain/src/oci/crun.rs:33-35,498`; `crates/js-agent/src/host_ports/kernel.rs:43` |
| seccomp | Not a package. The filter is data: a pinned `seccomp.json` copied into the spec's `linux.seccomp`, applied by `crun`. It stays in `js_contain` with its SHA-256 check. | `crates/js-contain/src/oci/hardening.rs:21-33` |
| macOS sandbox and launchd | The Seatbelt profile text is jobscheduler's (`js-mac-pool`). `sandbox_init_with_parameters` goes to `macos_sys`. launchd is only `launchctl` run as a program, in `hostkeeper_hook`. Open Directory stays in `js_mac_accounts` with its own C shim over `CFOpenDirectory`, as no second user exists. | `crates/js-agent/src/mac_supervisor/macos/sys.rs:12-100`; `crates/js-agent/src/mac_accounts/macos/directory.rs`; `crates/js-update-hook/src/launch_units.rs` |
| A CPU and memory curve model | Not a package. The curves (65 slots of 2 s per class, the fit checks, the charge of a running job, the memory curves) are placement logic. tierstore sizes its pools from `host_probe` and places nothing. They stay in `js_sizing`, `js_sched` and `js_placer`. | `crates/js-sizing/src/curve.rs:18-31`; `crates/js-sched/src/admission/profile.rs`; `crates/js-sched-placer/src/curves.rs` |
| nftables and netlink | Not a package. The egress code runs the operator's `ip`, `nft` and `nsenter` programs and compares listings as text. | `crates/js-agent/src/egress/host.rs:1-12` |
| systemd | Not a package. Nothing calls `sd_notify`; units are files, and `systemctl` is a program (`hostkeeper_hook`). | `grep -rn sd_notify crates`: none |
| YAML | Not needed. `saphyr-parser` is used only by `xtask`'s tests. | `crates/xtask/Cargo.toml` |
| Virtualization.framework | Not now. `js-vmm` is deferred (section 1.2); an Objective-C bridge is a question for when it is ported. | `crates/js-vmm/src/vz/mod.rs:1-5` |

### 2.2 Every Rust crate, and every major module of `js-agent` and `js-lease-server`

The disposition column gives the main letter. The "goes to" column names the komira packages (from 2.1) and the
jobscheduler packages (from 2.3). Line counts of the module rows add up to the crate's count.

**`crates/js-agent`: 92,385 lines.**

| Module | Lines | Disp. | Goes to | Notes and evidence |
|---|---:|---|---|---|
| `lifecycle/` | 15,095 | d | `js_agent_core`; `clock`, `retry`, `json`, `fs` | The per-job state machine over the `Runtime`, `CheckHook` and `Clock` seams; it reads only the clock it is given and never sleeps (`lifecycle/mod.rs:1-6`). The state-root files (taint, hold, hand-over) are written with `write_file_atomic` (`lifecycle/taint.rs:336-378`). The `Runtime` trait (`lifecycle/runtime.rs:413`) is the seam every runtime implements. |
| `worker.rs`, `worker/` | 1,921 | d | `js_agent_core`; `sync` (b), `async_rt` (b) | One thread owns the lifecycle; the session and the dispatch poller put orders in a bounded queue of 16 and never wait (`worker.rs:117-149`). |
| `session*`, `transport.rs`, `dispatch/`, `run.rs`, `refused_body.rs` | 2,572 | d | `js_agent_core`, `js_wire`; `http_client` (b), `json`, `retry` | Hello, heartbeat and the dispatch long poll over HTTP/1.1 with JSON bodies (the routes: `session.rs:226-229`, `js-agent-wire/src/dispatch.rs:45`), with the host certificate as a TLS client certificate through `js-client` (`transport.rs:60-78`, `crates/js-client/src/identity.rs:1-5`). |
| `contract*`, `facts*`, `host.rs`, `login.rs`, `os_version.rs`, `system.rs`, `systemd.rs`, `agent_process.rs`, `trusted_file.rs`, `flags_file.rs` | 3,479 | d | `js_agent_host`; `supervisor` (b), `host_probe`, `crypto`, `libc` (b) | What the hello reports. The seams of `facts` (`CommandRunner`, `FileReader`) are where the hello's probes start programs and read files (`facts.rs:1-5`). `facts/apple.rs` (82 lines) lists Metal devices through a small C shim of its own. |
| `health.rs`, `readiness.rs` | 680 | d | `js_agent_core`; `http_server`, `supervisor` (b) | The loopback `/healthz` and `/version` route, and the readiness hook with a time limit. |
| `logs/` | 1,947 | d | `js_agent_logs`, `js_logstore`; `retry`, `clock` | Live log cutting by byte offset, chunks up to 1 MiB, uploads with SigV4. The Rust uploader catches a panic (`logs/uploader.rs:7`); in Mojo an upload failure is a raised value. |
| `usage/`, `series/` | 1,850 | d | `js_agent_usage`; `cgroup` (c), `macos_sys` (c) | Per-lease CPU and memory from cgroup v2 and `/proc/stat`; Mach counters on macOS (`usage/macos.rs:1-48`). |
| `signals.rs`, `backoff.rs`, `pool.rs`, `in_place.rs`, `warnings.rs` | 696 | b | `async_rt` (`SIGHUP` and a flag per signal, named fixed lanes), `retry`, `log`, `libc` | These modules are runtime glue: the named fixed pools (`pool.rs`), the signal thread, the doubling backoff, the re-exec after `SIGHUP`. |
| `cli.rs`, `cli/` | 1,031 | c | `cli_flags`; the flag table in `js_agent` | `clap` derive (`cli.rs:8`). |
| `hidden_verbs*`, `start_refused.rs`, `lib.rs`, `main.rs`, `jobs.rs`, `running.rs`, `platform/` | 4,167 | d | `js_agent` (binary), `js_agent_platform` | Hidden verbs run before any thread or signal handler exists (`hidden_verbs.rs:1-5`); `main` only forwards (rule T4). Per-OS code is two modules picked by the build (`platform/mod.rs:6-12`). |
| `crun/` | 8,693 | d | `js_agent_crun`, `js_contain`; `oci_runtime` (c), `cgroup` (c), `libc` (b), `supervisor` (b) | Leases as a folder, a cgroup and a sidecar ledger; adoption of an older agent's leases; the image budget; the job file system (`crun/mod.rs:1-30`, `crun/fs/`). |
| `crun_host.rs`, `container.rs`, `fuse_env.rs`, `gpu_dropin.rs`, `disk.rs` | 1,842 | d | `js_agent_crun`; `host_probe`, `libc` (b), `supervisor` (b) | The start check of the host (`crun`, id maps, controllers), the agent's own limits, the `/dev/fuse` probe, the GPU drop-in verb, free disk by `statvfs`. |
| `image/` | 1,331 | b | `oci` (b), `zlib` (b), `tar` (c); the rest in `js_agent_crun` | Pulls run as the job's user in a process of their own (`image/fetch.rs:232-250`). |
| `registry_credentials.rs` | 657 | d | `js_agent_crun`; `libc` (b) | Root-owned `USER:PASSWORD` files read without following a link. |
| `egress/` | 4,102 | d | `js_agent_egress`; `supervisor`, `json`, `fs` | Runs `ip`, `nft` and `nsenter`; the rule text and the listing compare must match the Rust text byte for byte. |
| `host_ports/` | 542 | d | `js_agent_egress`; `libc` (b), `async_rt` | A listener in the job's network namespace. The `setns`, bind and return happen in one `libc` call (`bind_in_netns`, step K30), because a task on the work-stealing runtime may move between threads. |
| `quota/` | 1,548 | d | `js_agent_quota`; `libc` (b) | XFS project quota by two `ioctl`s and `quotactl` (`quota/sys.rs`). |
| `provider/` | 1,035 | b | `http_client` (b: Unix connector), `grpc`, `proto_codec`; the call bounds in `js_agent_core` | The mount-provider client (`provider/mod.rs:1-20`). tierstore serves the same messages. |
| `integrity/` | 2,487 | d | `js_agent_integrity`; `crypto`, `fs` | The post-job check of processes, mounts, accounts and watched folders against a baseline. |
| `cordon/`, `clear_taint/`, `hold_cordon.rs`, `own_host.rs` | 2,282 | d | `js_agent_admin`; `http_client` (b), `hostkeeper_hook` | Operator verbs over mutual TLS to the server. |
| `identity/` | 394 | d | `js_agent_host`; `http_client`, `json` | The cloud instance document (IMDSv2, GCE metadata) sent in the hello. |
| `exclusive.rs` | 299 | d | `js_agent_core` | The pure state of a whole-node lease. |
| `cli_runtime/` | 3,507 | d | `js_agent_engine`; `supervisor` (b), `json` | The Docker and Podman runtime. Still shipped: `packaging/js-agent/js-agent.service:95` passes `--allow-container-engine` (open question 9). |
| `bundle/` | 2,053 | d | `js_agent_bundle`; `js_bundle`, `js_treestore`, `oci` (b) | The macOS bundle placer and its admission rules. |
| `vm/` | 1,027 | d | `js_agent_mac`; `js_vm_lease` | Starts `js-vmm lease` and drives it by its line protocol. It is compiled into the Mac agent, so it is ported with it. |
| `native/`, `native_fs*` | 6,841 | d | `js_mac_native`; `macos_sys` (c), `libc` (b), `fs` | The native runtime on a Mac: profile inputs, start, adopt, remove, the lease journal, output copy without following links. |
| `mac_accounts/` without the cycle verb | 5,277 | d | `js_mac_accounts`; `macos_sys` (c), `libc` (b) | The slot accounts: lend, retire, prove gone, the append-only ledger (a format on disk). Mostly logic over a host trait with a fake. |
| `mac_accounts/cycle.rs`, `mac_accounts/macos/as_account.rs` | 583 | e | — | `__account-cycle` and its run-as-account helper, a proof verb run by hand; no workflow runs it (`grep -rln __account-cycle .github`: none). Rule B14 forbids check CLIs in the shipped program. |
| `mac_supervisor/` | 1,745 | d | `js_mac_supervisor`; `macos_sys` (c), `supervisor` (b), `libc` (b) | The single-thread `__supervise-native` process: it drops to the slot account, applies the profile by `sandbox_init_with_parameters`, and starts the job (`mac_supervisor/mod.rs:1-12`). |
| `mac_sweep/`, `mac_usage/`, `mac_put/`, `mac_allow.rs`, `xcode*` | 2,028 | d | `js_mac_native`; `macos_sys` (c), `crypto`, `xml` | The process sweep, usage by uid, the three-name put into tierstore's put folder (names and mode `0640` are a contract with tierstore), the allow list, the Xcode probe. |
| `update_hook/` | 10,252 | d | `js_agent_update_hook`; `hostkeeper_hook` (c), `toml`, `supervisor` (b) | The agent's `update-hook` and `config-hook`. hostkeeper runs the binary as a process; no hostkeeper crate is a production dependency (`crates/js-agent/Cargo.toml`, dev-dependencies). |
| `leak_scan*` | 236 | e | the check-code strings to `js_agent_core` | The scan is dead (`leak_scan.rs:1-8`). Its `code` strings stay: a stored taint names them, and an operator clears such a taint (`lifecycle/taint.rs:493-494`). |
| `test_tracing.rs` | 186 | e | — | A test helper for `tracing`; Mojo tests use a `log` sink. |

**`crates/js-lease-server`: 56,996 lines.**

| Module | Lines | Disp. | Goes to | Notes and evidence |
|---|---:|---|---|---|
| `job_api/` | 7,010 | d | `js_job_service`; `connect`, `proto_codec`, `http_server` (b) | Submit, read, cancel, logs, fleet calls, and one bearer check for gRPC and the JSON gateway. Includes two test rigs (`logs_rig.rs`, `writes_rig.rs`, 815 lines). |
| `agent_api*`, `per_job.rs`, `logs/`, `absent_api.rs`, `brake_api.rs`, `orphan_api.rs`, `orphans.rs`, `cordon.rs` | 4,731 | d | `js_agent_service`, `js_wire`; `http_server` (b), `json`, `js_logmint` | The agent's routes (hello, heartbeat, dispatch, held replies, host certificate, log grants) and the operator routes. |
| `agents*.rs`, `hosts.rs`, `node_rows.rs`, `held_beat.rs`, `dispatch_state.rs`, `agent_state*.rs`, `host_keys.rs` | 4,046 | d | `js_agent_service`, `js_registry`; `fs` | Hosts, cordons, taints, node rows; the host bindings in a file or in the store (`agent_state.rs:1-60`; the atomic replace at `:944-966`). |
| `server.rs`, `server_tasks.rs`, `program.rs`, `ready.rs`, `ticker.rs`, `poller.rs`, `drain.rs`, `clock.rs`, `rate.rs`, `util.rs`, `error.rs`, `flags.rs`, `lib.rs`, `main.rs` | 3,297 | d | `js_server`; `async_rt` (b), `clock` (b), `log` | Start, the tick loop, the placement poller, drain, `/readyz`, the hello token bucket. One tokio runtime with its defaults today (`program.rs:16`). |
| `listener.rs`, `listening.rs`, `io_timeout.rs`, `api*`, `status.rs`, `wire.rs`, `cost.rs` | 2,819 | b | `http_server` (b); the policy in `js_server` | The accept loop and its limits (`listener.rs:397-420`), the routes, the status page. `api/rig.rs` (230) is a test rig. |
| `tls.rs`, `client_verifier.rs`, `host_cert.rs` | 443 | b | `http_core` (b), `crypto` (b); the host-certificate shape in `js_server` | rustls with an optional client certificate, reloaded with the pair; the certificate's shape rules. |
| `store*`, `job_store*` | 1,879 | d | `js_store`, `js_state`; `db_postgres` (b), `db_sqlite`, `libc` (b: `flock`) | Opens the store, takes the SQLite lock, imports the old kept files once, trims the change feed. |
| `cutover*` | 563 | d | `js_store`; `js_state` | The `job-store copy` and `job-store export` verbs of the server binary (`lib.rs:938-954`): the copy of job rows between a SQLite file and the store, and back for a rollback. Ported, because the shipped binary has them. |
| `config*`, `file*`, `file_checks.rs`, `agent_pool.rs` | 10,381 | d | `js_config`; `toml` (c), `cli_flags` (c), `crypto` | The flags, the `--config` file and the pool file, with their refusals. `agent_pool.rs` is 999 lines, so the port splits it. `config/clients_rig.rs` (158) is a test rig. |
| `metrics*` | 3,072 | b | `metrics` (b); the families in `js_server` | `/metrics`, pinned by `metrics/golden.prom` and `placement.prom`. |
| `scaler/`, `checks.rs`, `pool.rs`, `kinds.rs`, `platform.rs`, `alerts.rs`, `catalogs.rs` | 5,705 | d | `js_scaler_shell`; `js_scaler`, `js_elastic`, the provider packages | The shell around the pure scaler step: ticks, effects, kept records, catalogs, checks. |
| `network/` | 1,070 | d | `js_network`; `http_client`, `oauth`, `json` | Tailscale mode (an auth key per launch, device delete) and the default mode. |
| `bootstrap/` | 682 | d | `js_bootstrap` | Renders the boot script of a launched machine. Pure text. |
| `update_hook/` | 2,331 | d | `js_server_update_hook`; `hostkeeper_hook` (c), `toml`, `supervisor` (b) | The server's `update-hook`. |
| `sched/`, `admit.rs`, `job_alloc.rs`, `job_start.rs`, `job_pass.rs`, `job_loss.rs`, `job_retry.rs`, `job_expiry.rs`, `job_held.rs`, `job_whole.rs`, `job_sizes.rs` | 4,441 | d | `js_server_passes`; `js_placer`, `js_jobs`, `js_store` | The passes over the job tables. `sched/engine_rig.rs` (209) is a test rig. |
| `usage*.rs`, `usage_hub/`, `usage_js/` | 1,547 | d | `js_server_usage`; `js_usage`, `js_store` | Heartbeat load to the usage rows and the `/v1/usage` routes. |
| `callbacks*.rs` | 460 | d | `js_server`; `js_callback` | Eight delivery workers (`callbacks.rs:46`). `callbacks_receiver.rs` (156) is a test receiver. |
| `in_process.rs` | 259 | e | — | Behind the `in-process` feature, which no shipped build turns on (`lib.rs:826-827`). |
| `host_cert_mint.rs` | 123 | e | — | Test only (`lib.rs:822-823`); `rcgen` is a dev-dependency. |
| `agent_api_job_*.rs`, `agent_api_peer_rig.rs` | 2,137 | e | — | Test rigs whose names lack `_tests`; they are `#[path]` modules under `cfg(test)` (`agent_api.rs:669-689`). |

**The other 64 crates.**

| Crate | Lines | Disp. | Goes to | Notes and evidence |
|---|---:|---|---|---|
| `js-types` | 11,298 | d | `js_types`; `crypto`, `json`, `clock` | Plain data and the `sched/` state-machine types. Pure. |
| `js-agent-wire` | 7,441 | d | `js_wire`; `json` | The agent protocol: JSON, additive, no `deny_unknown_fields`, unknown enums read as `Unknown` (`src/lib.rs:1-80`). |
| `js-agent-usage` | 607 | d | `js_agent_usage` | The pure binner of node samples. No dependency. |
| `js-bundle` | 3,322 | d | `js_bundle`; `tar` (c), `compression`, `crypto`, `libc` (b) | The macOS bundle format: deterministic tar in one zstd frame, and the extractor for hostile input (`pack.rs:1-30`). |
| `js-caps` | 2,045 | d | `js_caps` | Parsers of `/proc/cpuinfo`, `sysctl`, PCI sysfs and `ioreg` text, and capability matching. Pure. |
| `js-elastic` | 4,362 | d | `js_elastic`; `async_api`, `crypto` | The capacity-provider contract. Its `conformance` module becomes a Mojo test package. |
| `js-elastic-fake` | 936 | d | `js_elastic_fake` (test package) | The in-memory provider the scaler and server tests use. |
| `js-guest-wire` | 1,101 | d | `js_guest_wire`; `json` | Binary frames and JSON probe frames on the guest socket, pinned by golden bytes (`src/wire.rs:1-45`). The Mac agent's `vm/` speaks it. |
| `js-mac-pool` | 3,297 | d | `js_mac_pool` | The Seatbelt profile text and its start-up self-test. Ported with the same golden texts. |
| `js-mdm-core` | 2,073 | d | `js_mdm_core`; `xml`, `crypto` | The renderer of the MDM kit; output files are compared with what is installed, so the bytes match. |
| `js-platform` | 512 | d | `js_platform` | Only the id, the capabilities and `can_ever_serve`; the five hostless calls have no implementor (section 1.2). |
| `js-pool-fake` | 332 | e | — | A test-only fake read from TOML; one test uses it. |
| `js-provider` | 591 | d | `js_hostbook` | The host table the registry reads. Its booking calls are not ported (section 1.2). |
| `js-scaler` | 4,610 | d | `js_scaler`; `json` | The pure scaler step. Its records file has `deny_unknown_fields` (`record.rs:100,285,413,426`), so the Mojo server writes no field the last Rust release does not know (section 5.1). |
| `js-sizing` | 3,673 | d | `js_sizing`; `hashing` | The size estimator and its stored records (versions 1 to 3, LEB128 keys, exact re-encode), byte for byte. |
| `js-whole` | 1,109 | d | `js_whole` | Whole-node rules. No dependency. |
| `js-sim` | 2,056 | e | — | The deterministic simulation kernel, used by tests and by `js-sim-cell` only. It stays Rust with `js-sim-cell` (open question 8). |
| `js-sched` | 16,602 | d | `js_sched`; `containers` (b) | The scheduler core, pure: leases, admission by load, scoring, backfill, whole-host reservation. Ported in several steps. |
| `js-sched-placer` | 12,112 | d | `js_placer`; `metrics`, `crypto`, `sync` | The engine, the curve rooms, learned sizes, whole-host jobs. About 8,000 lines are pure. |
| `js-jobs` | 38,766 | d | `js_jobs`; `json`, `crypto`; its suite becomes the test package `js_jobs_suite` | The job tables and their row codec over the store. About 22,700 lines are test support (`src/suite`: 20,823), behind `test-support`. |
| `js-state` | 11,204 | d | `js_state`; `db`, `db_postgres` (b), `db_sqlite`, `libc` (b) | The versioned store contract (compare-and-set, transactions, counters, expiry, revisions, change feed) with Postgres, SQLite and in-memory back ends. The Postgres back end keeps its own commit-head order, row locks in key order and `pg_notify`. |
| `js-registry` | 4,289 | d | `js_registry`; `crypto`, `sync` | Host admission, sessions, the credential check by constant-time compare. |
| `js-api-gateway` | 3,286 | d | `js_gateway`; `http_server`, `proto_codec` | The JSON routes of the 14 calls. Mojo has no runtime protobuf reflection, so the route table is generated from the `.proto` files in the build, and nothing of it is checked in (section 2.4). |
| `js-callback` | 1,455 | d | `js_callback`; `crypto`, `encoding`, `net`, `http_client` (b) | The completion callback: URL rule, address rule, Standard Webhooks signing, one try. |
| `js-alert` | 1,089 | d | `js_alert`; `http_client`, `json` | Alert sinks and the dedupe rule. |
| `js-logstore` | 3,338 | d | `js_logstore`; `objectstore_s3`, `aws_core`, `clock`; tests on `s3_server` | The object layout of live logs, presigned URLs, credentials. Its fake (about 1,150 lines) becomes a test helper on `s3_server`. |
| `js-logmint` | 801 | d | `js_logmint`; `aws_core` (b), `datetime` | The per-host upload credential. |
| `js-usage` | 7,591 | d | `js_usage`; `js_state` | Recorder, the curve fit, profile and history rows. `x2_export.rs` serves an example replay and is not ported. |
| `js-job-surface` | 1,553 | e | — | A build-time generator of the CLI and client tables from the descriptor set. It stays a Rust generator that writes Mojo, until a protoc plugin replaces it (open question 7); a build action writes the Mojo tables, and nothing of them is checked in. |
| `js-treestore` | 2,345 | d | `js_treestore`; `containers` (b), `crypto`, `libc` (b), `macos_sys` (c) | The agent's sealed content-addressed tree store on a Mac. Not tierstore's tree store. |
| `js-proto` | 685 | d | `js_proto`, generated by `protobuf` and `proto_codec`; `refusal.rs` to `js_wire` | The eight `.proto` files (2,075 lines: the four job-service files are 1,755, the mount-provider file 184, and the status and vendored `google/api` files the rest) stay the one source. |
| `js-client` | 2,879 | d | `js_client`; `http_client` (b), `grpc`, `crypto`, `net` | The token API client: host identity files read again, the last good address kept, the trust rule. |
| `js-cli` | 2,577 | d | `js_cli` (the `js` program); `cli_flags` (c), `grpc`, `proto_codec` | The Rust `js call` and renderer use `prost_reflect` dynamic messages (`render.rs:3`, `jobs/call.rs:22`); the Mojo `js_cli` uses typed structs from generated tables. |
| `js-watch` | 1,554 | d | `js_watch`; `toml`, `cli_flags`, `http_client`, `js_alert` | The cloud watcher. Not in a release build, but run as a service by operators. |
| `js-system-clock` | 44 | b | `clock` (b) | Disappears into the `clock` trait. |
| `js-supervise` | 843 | d | `js_supervise`; `supervisor` (b), `fs`, `json` | The per-run supervisor's handshake and its `exit.json` (a format on disk). |
| `js-host-step` | 1,299 | d | `js_host_step`; `libc` (b), `supervisor` (b) | Host configuration as data, with a dry run by default. |
| `js-update-hook` | 1,973 | c | `hostkeeper_hook` | The shared hook contract (section 2.1). |
| `js-vm-lease` | 955 | d | `js_vm_lease`; `json` | The VM driver trait and the line protocol with `js-vmm lease`. |
| `js-testkit` | 4,922 | e | — | Programs for kbf's tests and Rust fakes. Mojo tests use komira's helpers (`komira_test_fake_s3`, `oci_fake_registry`, `runtime_paths`). |
| `js-contain` | 13,894 | d | `js_contain`; `oci_runtime` (c), `cgroup` (c), `tar` (c), `zlib` (b) | Most of it is jobscheduler's (`src/oci/`: lease, image, gc, pin, hardening; `delegate.rs`; `job_fs`; `subids.rs`). The spec writer and the `crun` driver (`oci/spec.rs`, `oci/crun.rs`), the cgroup files (`cgroup.rs`) and the unpack go to the new packages. `init/init.rs` (449 lines) is the container's PID 1, linked statically, and `init/static_elf.rs` (54) refuses a dynamic build (`build.rs:1-15`): open question 4. |
| `js-oci` | 5,221 | b | `oci` (b), `http_client` (b); the allow-list policy in `js_oci` | The registry client over hyper and rustls. |
| `js-provider-ec2` | 6,358 | d | `js_provider_ec2`; `aws_ec2` (b), `aws_pricing` (c), `aws_servicequotas` (c), `crypto` | The EC2 provider: catalog, launch, Capacity Blocks, the identity-document check. |
| `js-provider-gce` | 7,187 | d | `js_provider_gce`; `gcp_compute` (b), `gcp_cloudbilling` (c), `gcp_core`, `jose` | The GCE provider. |
| `js-provider-lambdalabs` | 5,743 | d | `js_provider_lambdalabs`; `http_client`, `json` | A thin JSON client; komira has no Lambda Labs client and no second user. |
| `js-vmm` | 15,894 | d | deferred | Virtualization.framework through `objc2`. Not shipped (section 1.2). |
| `js-guest` | 8,989 | d | deferred | The agent inside a macOS guest. Not shipped. |
| `js-mac-first-install` | 3 | e | — | One black-box test of the installed package; a gate (Decision D7). |
| `js-mac-probe` | 3,687 | e | — | A measurement of hosted Macs, run by `macos-probe.yml`. |
| `js-mac-provision` | 3,687 | d | `js_mac_provision`; `supervisor`, `fs` | The pf anchor and the launchd plist text; the agent and `xtask` use it. |
| `js-mac-session` | 925 | b | `supervisor` (b: disclaim), `macos_sys` (c); the program plan in `js_agent_host` | The one way the Mac agent starts a program. |
| `js-mdm` | 1,885 | d | `js_mdm`; `http_client`, `compression`, `zip`, `tar` (c), `crypto` | The `js-mdm` program: fetch, install, verify. |
| `js-isolation-probe` | 4,263 | e | — | The acceptance probe of the Mac slot accounts. It judges the agent from inside a job, so it judges a Mojo agent too (Decision D7). |
| `js-handover-check` | 687 | e | — | An operator check that `xtask` runs; it shells out to `js`. |
| `js-measure` | 2,470 | e | — | A benchmark harness; it drives the server over the wire. |
| `js-cpu-replay` | 6,669 | e | — | Offline replay against the Rust placer; no workflow runs it. |
| `js-analysis` | 1,631 | e | — | Statistics of the benchmark arms. |
| `js-sim-cell` | 17,920 | e | — | Links the Rust server and agent; it cannot test a Mojo binary (open question 8). |
| `js-conformance` | 5,633 | e | — | The agent and job-service suites: a gate (Decision D7). |
| `js-blackbox` | 414 | e | — | The black-box driver of the released `.deb`: a gate. |
| `js-coverage` | 3,162 | e | — | The cargo coverage ratchet. Mojo packages keep their own floors (rule T3). |
| `js-fake-mount-provider` | 1,072 | e | — | A gRPC stand-in for tierstore in the black-box tests; it speaks the wire, so it serves a Mojo agent. |
| `js-bundle-cli` | 1,077 | d | `js_bundle_cli` (the `js-bundle` program); `oci`, `tar` (c), `compression` | Pack, inspect, verify and push. |
| `xtask` | 23,949 | e | — | The repository's CI and release tooling. It stays Rust while it builds the Rust tree (open question 10). |

**Counts of the rows above (main letter).** 117 rows: 33 for the modules of `js-agent`, 20 for the modules of
`js-lease-server`, and 64 for the other crates.

| Letter | `js-agent` | `js-lease-server` | Other crates | All |
|---|---:|---:|---:|---:|
| (a) reused as is | 0 | 0 | 0 | **0** |
| (b) extended | 3 | 3 | 3 | **9** |
| (c) new komira package | 1 | 0 | 1 | **2** |
| (d) jobscheduler-only Mojo | 26 | 14 | 43 | **83** |
| (e) dropped | 3 | 3 | 17 | **23** |

Two rows of (d) are deferred: `js-vmm` and `js-guest`. The main letter is the unit's own fate: most (d) rows also use
komira packages, and their "goes to" cell names them. No row is (a): even `js-proto`, whose messages komira's generator
writes, keeps a jobscheduler package for its refusal codes.

### 2.3 The jobscheduler Mojo packages

The Mojo code of this repository goes under `src/`, one package per layer, as tierstore's does. Each package has a README
with examples that run as tests, a BUCK file and its own coverage floor. This is a starting list; a step may split a package.
The layers of `layers.toml` carry over: the `types` and `pure` packages read no clock and open no socket (rule R4 in its Mojo
form).

| Layer | Packages |
|---|---|
| types | `js_types` |
| pure | `js_proto`, `js_wire`, `js_agent_usage`, `js_bundle`, `js_caps`, `js_elastic`, `js_guest_wire`, `js_mac_pool`, `js_mdm_core`, `js_platform`, `js_hostbook`, `js_scaler`, `js_sizing`, `js_whole`, `js_sched`, `js_bootstrap` |
| runtime | `js_state`, `js_jobs`, `js_registry`, `js_placer`, `js_usage`, `js_callback`, `js_alert`, `js_logstore`, `js_logmint`, `js_client`, `js_supervise`, `js_host_step`, `js_vm_lease`, `js_treestore`, `js_contain`, `js_oci`, `js_provider_ec2`, `js_provider_gce`, `js_provider_lambdalabs`, `js_mac_provision` |
| agent | `js_agent_core`, `js_agent_host`, `js_agent_platform`, `js_agent_crun`, `js_agent_egress`, `js_agent_quota`, `js_agent_integrity`, `js_agent_logs`, `js_agent_admin`, `js_agent_engine`, `js_agent_bundle`, `js_agent_mac`, `js_mac_native`, `js_mac_accounts`, `js_mac_supervisor`, `js_agent_update_hook` |
| server | `js_config`, `js_store`, `js_agent_service`, `js_job_service`, `js_gateway`, `js_scaler_shell`, `js_network`, `js_server_passes`, `js_server_usage`, `js_server_update_hook`, `js_server` |
| app | the binaries `js_agent`, `js_server_bin`, `js_cli`, `js_bundle_cli`, `js_mdm`, `js_watch`: each `main` forwards to its library (rule T4) |
| test | `js_jobs_suite`, `js_state_conformance`, `js_elastic_fake`, `js_elastic_conformance` |

The Mojo rules of komira (M1 to M16, from komira's `CLAUDE.md` and its Mojo safety design) apply to all of this code and to
every komira package above:

- no pointer type in a public signature (M1);
- a `# SAFETY:` comment on every `UnsafePointer` (M3), and no wildcard origins outside FFI internals (M4);
- FFI only in the module that owns the resource (M9): cgroup files in `cgroup`, Darwin calls in `macos_sys`, Open
  Directory in `js_mac_accounts`, Metal in `js_agent_host`, process spawn in `supervisor`, the namespace bind
  (`bind_in_netns`) in `libc`;
- `ParallelDispatch` and `fork_join_shared`, never stdlib `parallelize` (M7);
- `.mojoc` packages, with `deps` as the full closure (M11);
- movable-only values in `Slab` or behind `OwnedPointer` (M14);
- files under 1000 lines (M15): `agent_pool.rs` (999 lines) and the large modules of `js-sched` and `js-jobs` are split as
  they are ported.

### 2.4 Choices, and why

- **`hostkeeper_hook` goes to komira.** tierstore's page keeps its hook in tierstore because no second user exists. Here,
  three services (tierstore, the agent, the server) run the same contract, and jobscheduler already shares it between two of
  them in Rust (`crates/js-update-hook`). The steps and the record of each service stay in its repository.
- **`cli_flags` is new, and both need it first.** Every shipped program and service of both repositories parses flags
  with `clap`, except the agent's static PID 1 (`crates/js-contain/init/init.rs:107`).
  komira's `app_framework` flags are tied to the komira environment (tierstore's page, "Not used").
- **The container code calls `crun`, as today.** The agent writes an OCI spec and runs `crun`. Namespaces and seccomp stay
  `crun`'s work. So there is no namespace or seccomp package (section 2.1).
- **`cgroup` and `oci_runtime` go to komira, `macos_sys` too.** They wrap kernel and OS interfaces, not jobscheduler rules,
  which is the owner's test for komira. `oci_runtime` has no second user today (open question 2).
- **The Darwin calls are one package, not part of `libc`.** `libc` holds POSIX wrappers. The Darwin calls are private or
  Mach interfaces with their own C shim, and only a Mac build links them.
- **Plist and launchd are not packages.** Property lists are read in two places and written in one, over `xml`. launchd is
  only `launchctl`.
- **The curve model stays here.** It is placement logic, and tierstore places nothing.
- **No runtime protobuf reflection.** `js call`, the CLI renderer and the JSON gateway use `prost-reflect` today. In Mojo
  they use the generated structs and a generated table of methods, generated in the build and never checked in, as komira
  does with its generated code.
- **The gates stay Rust.** They are the one oracle that both binaries face (Decision D7).

## 3. Threads and I/O on komira's runtime

### 3.1 Today

- **The agent** has no async runtime on its main path. It runs std threads: the main thread runs the session loop; one
  thread owns the lifecycle (`worker.rs:374,632`); one long-polls dispatch (`lib.rs:945-950`); one answers the health route;
  one reads signals on a current-thread tokio runtime (`signals.rs:129-144`). Beside them it builds five more runtimes or
  pools: the crun runtime with 2 workers (`crun/mod.rs:463-467`), `js-pull` with 2 (`lifecycle/prefetch.rs:171`),
  `js-provide` with 2 (`provider/mod.rs:142`), `js-ports` with 2 (`host_ports/forward.rs:123`), and a 1-worker bundle
  runtime (`bundle/place.rs:455`). Named fixed pools hold the blocking work: `js-create` 4, `js-remove` 4, `js-paths` 4 and
  `js-lookups` 80 (16 layers and 64 mounts, so one start's lookups never wait behind a dead FUSE mount;
  `crun/fs/mod.rs:93,325`). Some work starts a thread per event: one uploader per running job (`logs/uploader.rs:112`), one
  per VM run, one or two per probe child (`facts.rs:200-381`). `max_blocking_threads` is never set, so the crun runtime's
  blocking pool can grow to tokio's 512.
- **The server** runs one tokio runtime with its defaults: as many workers as CPUs, and a blocking pool that can grow to
  512 (`program.rs:16`). Postgres is the synchronous `postgres` crate, called through `blocking()` on that pool
  (`util.rs:34`; 54 call sites outside tests, and two direct `spawn_blocking` calls, `checks.rs:286` and `logs/mod.rs:376`), with at most 8 sessions (`crates/js-state/src/postgres/mod.rs:207`) and separate `LISTEN`
  connections. Eight std threads deliver callbacks (`callbacks.rs:46`). One task runs the tick loop (`--tick`, 5 s), one the
  placement poller (one pass at a time), one the elastic checks.

These counts come from `grep -rn 'spawn_blocking\|thread::spawn\|new_multi_thread\|new_current_thread\|Pool::named\|blocking('`
over non-test code. The totals (about 105 threads plus one per running job for the agent; up to about 540 for the server) are
added up from constants, not measured on a running host.

### 3.2 In Mojo: fixed lanes, sized at start

Every thread belongs to one lane. Each lane has a fixed size, set at start, written to the start line, and checked against
`host_probe`. No lane grows. A full queue is back-pressure: the caller waits or gets the refusal it gets today. Both
services run on komira's work-stealing runtime (step K24), as tierstore does, because both share their host with other
work: the agent with the jobs, the server with its container's neighbours.

**The agent.**

| Lane | Size | Runs | Never does |
|---|---|---|---|
| Workers (work-stealing runtime) | 2, as the crun runtime today; a new optional key | the session loop, the dispatch long poll, the health route, provider calls, host-port forwarding, log uploads (tasks, not threads), image pulls (at most 2 at once, as `PULL_THREADS`) | a blocking system call on a file |
| Lifecycle | 1 | the lifecycle state machine, fed by its bounded order queue of 16 | wait on the network |
| `create`, `remove`, `paths` | 4 each, as today | lease start and removal, file-system assembly and checks | |
| `lookups` | 80, as today (`MAX_LAYERS + MAX_MOUNTS`) | host-path lookups with their deadline | |
| `scratch` | the scratch clean-up count of today's settings | scratch removal | |
| Signals | 0 threads: the handler sets one flag per signal, and the reactor loop reads the flags, as komira does for `SIGTERM` today | `SIGTERM`, `SIGINT`, `SIGHUP` | |

`setns` for a host port is done, with the bind, in one `libc` call (`bind_in_netns`), so no worker changes namespace. A probe child is waited on
through its pidfd on the reactor (komira's `supervisor` already watches exits this way), not by a thread per child. The
agent then has a fixed set of about 100 threads (the 80 lookup threads are most of it), independent of the number of jobs.

**The server.**

| Lane | Size | Runs | Never does |
|---|---|---|---|
| Workers (work-stealing runtime) | the CPUs the process may use, from `host_probe`, as tokio's default today; a new optional key may lower it | the listeners and their connections (at most `max_connections`, default 256), the routes, the tick loop, the elastic checks, callback delivery (8 tasks, as the 8 threads today), log-credential minting, provider HTTP calls | a store call |
| Store | the store's session count (default 8, as today), one session per thread | every store call, in the order the caller makes it; the SQLite writer and its reader connection when the store is SQLite | wait on anything but its database |
| Listen | 1 | the `LISTEN` connection that wakes peers on a notice | |
| Pass | 1 | the placement pass, one at a time, as the poller runs it today | |

The store lane replaces the unbounded blocking pool. Today 54 sites call `blocking()` and the job tables already limit
themselves to 32 calls at once; in Mojo a call waits for a free session thread, which is what it waits for today inside the
pool. komira's `db_postgres` also has a reactor-driven query (`PgQueryOp`); the store lane keeps the synchronous `Store`
trait that `js-jobs` and the passes are written against, so the port does not change their shape (open question 5).

The Rust release refuses an unknown configuration key, so while a switch back to Rust is possible the Mojo release adds
no new configuration key or flag. Adding one first needs a Rust release that warns about it and goes on, as its own
change.

### 3.3 Memory

The services book nothing on top of `memory_schedulable_percent` (rule B14). The agent's buffers are bounded by its lanes:
log chunks are at most 1 MiB, one per running job; image blobs stream to a file and are hashed as they arrive. The server holds what the store and the connections hold, each bounded by a value at start.

## 4. The build

The same answer as tierstore's page, section 4. This page does not design a second one:

1. komira is a git external cell, pinned by commit (`[external_cell_komira] commit_hash`), named `komira`.
2. jobscheduler's Mojo packages load komira's rules (`@komira//tools/build/mojo:defs.bzl`) and name komira packages in
   `deps`.
3. jobscheduler pins buildrules at the same commit as komira.
4. Step J0 proves it with one package that depends on `komira//src/json:json`. The toolchain points of tierstore's step T0
   (`:rust` declared twice, the target platform) are the same here; whichever repository lands first writes the fix, and the
   other copies it.

**What step J0 settled.** tierstore landed first, and this repository copies its fix: `toolchains/BUCK` calls
`komira_toolchains(omit = ["proto", "rust"])` beside `rust_toolchains`, `mopm_toolchains` and `mojo_toolchains`, with komira's
`mojo_pins.bzl` and `mopm_pins.bzl`; every cell is configured for one platform, `jobscheduler//platforms:linux_x86_64`, which
carries buildrules' constraints and the prelude's and is also the configuration of the one execution platform; `.buckconfig`
aliases komira's `tests` cell to `komira`. komira is pinned at the commit tierstore pins. buildrules stays at this repository's
pin, a descendant of the one komira pins that `blackbox_test` needs: the commits between them change no file of buildrules'
Mojo or mopm rules, so point 3 holds for every rule a Mojo package uses. The package is `src/js_types`, the first piece of
`js-types` (J1 ports the rest into it): `Version`, what a build's `--version --json` prints, and its parser. The farm lane
builds it as `//:mojo` beside `//:ci` (`docs/farm.md`).

The Cargo workspace and the Mojo packages build side by side in one Buck2 graph until the last Rust crate is deleted. A
pull request builds and tests on Linux x86_64 only (rule B9-linux). The macOS packages (`macos_sys`, `js_mac_*`) build and
test in the beta stage of the release, as the macOS Rust code does today. The Linux tests that need root, real cgroups,
namespaces or `crun` are named integration targets that run on the build farm for the release commit, never in the
pull-request set (rule B9).

**One difference from tierstore.** The release links every Linux program statically against musl and refuses a binary that
needs a shared library (`.github/workflows/artifacts.yml`, the `readelf -d ... NEEDED` check), and the container's PID 1 is
a static ELF with no program interpreter (`crates/js-contain/build.rs:1-15`). A Mojo binary links dynamically today. Open
questions 3 and 4 say what changes.

## 5. The formats and the switch

### 5.1 What the two binaries share

Both binaries read and write these formats. Each format has fixture files, and each binary's tests read the same fixtures
(rule B8).

| Format | Defined in | Fixtures |
|---|---|---|
| Agent wire: hello, welcome, heartbeat, dispatch, results, the job spec, over HTTP/1.1 with JSON and the host certificate | `crates/js-agent-wire` | its golden tests; step J2 adds shared fixture files of each message, both ways |
| Job service (`jobscheduler.v1`, 14 unary calls) and its JSON gateway | `crates/js-proto/proto`, `crates/js-api-gateway` | `js-conformance`'s job-service suite |
| The mount-provider client (`jobscheduler.provider.v1`) | `crates/js-proto/proto/jobscheduler/provider/v1` | `js-fake-mount-provider` |
| The store: Postgres tables `kv`, `feed`, `counters`, `head`, `writer_generation`; the SQLite files | `crates/js-state/src/postgres/migrations/`, `crates/js-state/src/sqlite` | `js-jobs`'s suite, run on both binaries' back ends |
| Row codecs on the store: the job tables, sizes, usage profiles | `crates/js-jobs/src/codec.rs`, `crates/js-sizing/src/codec.rs`, `stored.rs`, `crates/js-usage` | golden rows; unknown tags are carried forward |
| The server's kept files without a store (`.agents`, `.scaler`, `.scaler.unremoved`) and the scaler records | `crates/js-lease-server/src/store/import.rs`, `crates/js-scaler/src/record.rs` | golden files |
| The agent's state root (taint, hold, hand-over, owed results, retired fences, silence, egress records) | `crates/js-agent/src/lifecycle/` | golden files |
| The crun lease folder, cgroup and sidecar ledger, adopted by the next agent | `crates/js-agent/src/crun/ledger.rs`, `adopt.rs` | golden files; the switch case of 5.3 |
| The run supervisor's `exit.json` | `crates/js-supervise/src/lib.rs` | golden files |
| On a Mac: the account ledger, `ready.json` and `exit.json`, the lease journal, the put names and mode | `crates/js-agent/src/mac_accounts/ledger.rs`, `mac_supervisor/record.rs`, `native/journal.rs`, `mac_put/mod.rs` | golden files |
| Live-log objects and gap markers | `crates/js-logstore/src/layout.rs` | golden names |
| The bundle format and the guest frames | `crates/js-bundle`, `crates/js-guest-wire` | their golden bytes |
| The configuration: flags, `--config`, the pool file, the flags files, the exit codes | `crates/js-lease-server/src/config*`, `file*`, `crates/js-agent/src/cli*` | `docs/` examples; refusals word for word |
| The update-hook protocol: steps, exit codes, the JSON last line, the locked record | `crates/js-update-hook` | hostkeeper's hook conformance harness |
| Metric names and the `/metrics` text | `crates/js-lease-server/src/metrics/` | `golden.prom`, `placement.prom` |

Two formats need care in the switch:

- **The scaler records** refuse unknown fields (`deny_unknown_fields`). Until the last Rust server is gone, the Mojo server
  writes no field the last Rust release does not know.
- **The bundle's compressed layers** come from a different zstd encoder (Rust uses `ruzstd`, komira `libzstd`), so the
  compressed bytes and their digest differ for the same tree. The tar stream and its digest are equal, and both readers
  decode both. Step J33 checks that nothing pins a compressed digest.

### 5.2 Refusals, not silence

The Mojo programs know every flag and every key of the Rust release. A flag or key of a part the Mojo release does not
serve yet is refused by name, with the exit code of a bad flag. So a host or a server whose configuration asks for a part
that is not ported yet stays on Rust: its hook's `prepare` fails and hostkeeper does not switch it.

### 5.3 The gate

A host or a server instance switches to a Mojo release only when that release passes, on the release commit and never on a
pull request (rule B9). On Linux the gate is the release's black-box job (`blackbox`, on the build farm through `farm.yml`);
on a Mac it is the beta stage:

1. **The black-box suites** of each component, run against the Mojo binary: the agent's suite (`js-blackbox`, driving the
   released `.deb` only from outside), and the server's suite with stand-ins (the job service, the bookings of
   komira-ai/jobscheduler#1415, and the agent wire with a stand-in agent). They take the binary under test as an input, so
   they judge the Rust and the Mojo binary alike.
2. **The conformance suites** of `js-conformance` over the wire: the agent suite through a wire adapter, and the job-service
   suite against the Mojo server.
3. **A two-binary switch case**: a host goes from the Rust agent to the Mojo agent and back with jobs running, on the same
   state root; a server pair runs one Rust and one Mojo instance on one Postgres, with agents and clients served by either.
4. **The shared fixtures** of 5.1, read and written by the Mojo tests.
5. On a Mac: the first install (`js-mac-first-install`) and the isolation probe (`js-isolation-probe`).

### 5.4 How a host switches, and how it switches back

1. The Mojo agent ships in the same `.deb` and the same macOS package: the same units, the same flags files, the same
   paths. Its `bin/js-agent` is the Mojo binary.
2. hostkeeper's `prepare` runs the new binary's checks against the host's flags. A refused flag stops the update.
3. The agent hands over as it does today: the new process adopts the leases the old one made (the crun ledger and
   sidecars), reads the state root, and keeps the jobs running. The Mojo agent adopts what the Rust agent made, and the
   Rust agent adopts what the Mojo agent made.
4. `verify` checks the health route and the first heartbeat. A failure makes hostkeeper roll back to the Rust release.
5. **The order:** one Linux host, then one pool, then all Linux hosts; then one Mac, then all Macs.

### 5.5 How the server switches

The server already runs as several stateless instances on one Postgres (`docs/design/multi-instance.md`, section 0): any
instance serves any agent and any client, and what one instance knows, every instance reads in Postgres. So:

1. A Mojo instance is added beside the Rust instances, on the same store and the same configuration file.
2. The Rust instances are replaced one at a time.
3. **Switch back** is the same in reverse: stop the Mojo instance; the Rust instances read every row it wrote.
4. A server that runs on SQLite (one process, one file lock) switches by a restart on the same files, and back the same way.

## 6. The order of work

One step is one pull request, except the switch steps, which are operator steps. Each step writes its Mojo unit tests first;
they fail before the code exists, and the pull request check runs them. Steps K are in komira-ai/komira. Steps J are in
this repository. A step names the steps it needs. Steps without a dependency can run at the same time.

### 6.1 komira, bottom up: one numbering with tierstore's

Steps K1 to K24 are tierstore's (its section 6.1). jobscheduler needs these of them: K3 (`clock`), K4 and K5 (`libc`), K6
(`async_rt` lanes and Unix sockets), K8 (`containers` `LruIndex`), K9 (`toml`), K10 (`metrics`), K19 (`http_server`), K20
(`s3_server`, for tests only), K23 (`supervisor` `run_with_timeout`) and K24 (the work-stealing runtime). The steps below
continue the numbering, so the two lists merge into one.

**Build first: the nine packages both rewrites need before the first host of either switches,** in eleven steps, in
order: K3 (`clock`), K4 and K5 (`libc`), K9 (`toml`), K25 (`cli_flags`), K6 and K24 (`async_rt`), K23 (`supervisor`), K10
(`metrics`), K19 (`http_server`), K26 (`hostkeeper_hook`). Everything else waits for a step that needs it.

| Step | Change | Needs | Tests written first |
|---|---|---|---|
| K25 | `cli_flags`: new package | — | `--a b` and `--a=b` give the same value; a repeated flag keeps every value in order; an unknown flag exits 2 with its name; a required flag that is missing is refused by name; help text matches a golden file |
| K26 | `hostkeeper_hook`: new package, from `crates/js-update-hook` | K9, K23 | the report's last line for each outcome equals the Rust golden; exit codes 0, 1, 75, 76; a second holder of the state lock is refused; a record written by the Rust crate reads back |
| K27 | `containers`: `SortedMap` and `SortedSet` | — | range iteration in key order; insertion order does not change iteration; removal during a range is refused |
| K28 | `sync`: a condition variable with a timed wait | — | a waiter wakes on a signal and on its time limit, each on the manual clock; a signal before the wait is not lost |
| K29 | `async_rt`: several named fixed lanes, each with a bounded queue and a deadline; a named long-lived thread; a timed receive on `channel.mpsc`; `SIGHUP` and one flag per signal | K6 | a lane has exactly N threads after M submissions; a call past its deadline answers "late" and the lane keeps N threads; a timed receive returns on the manual clock; `SIGINT` and `SIGHUP` each set their own flag |
| K30 | `libc`: the `*at` family with no-follow flags, `openat2`, the mount calls, `setns`, `unshare`, `fstat`, `fchown`, `fchmod`, `kill`, `execv`, the set-id calls, `setrlimit`, `setpriority`, `getpwnam_r`, the quota `ioctl`s and `quotactl`, `statfs`, `bind_in_netns` | K4 | on scratch files: an `openat` through a symbolic link with `O_NOFOLLOW` is refused; `openat2` with `RESOLVE_BENEATH` refuses `..`; `mkdirat` over a name answers "exists"; the root-only calls are skipped with a stated reason when not root |
| K31 | `http_client`: client certificate re-read per request, a given trust PEM, a Unix connector, a dial of a judged address with the name kept, an address-class hook, `Retry-After`, a time limit | K6 | on loopback: a replaced key file is used by the next request; a server certificate from another CA is refused; a refused class never reaches `connect`; the name sent in SNI is the URL's, not the address |
| K32 | `http_core` and `crypto`: optional client certificate, peer chain, certificate swap; the X.509 accessors | — | a handshake without a client certificate passes and one with an unknown CA fails; a swapped certificate serves the next handshake; the SAN, EKU and basic constraints of a fixture certificate |
| K33 | `http_server`: per-connection limits, HTTP/1.1 and HTTP/2 on one port, the HTTP/2 drain | K19 | the 257th connection waits at a cap of 256; a slow header is cut at its limit on the manual clock; an HTTP/2 preface on the HTTP/1.1 port is served as HTTP/2 |
| K34 | `supervisor`: spawn as a uid, gid and groups, with `setsid` and given descriptors; process identity; the macOS disclaim attribute | K23, K30 | the child's ids and descriptors are those asked for; an identity check of a reused pid answers "gone"; the macOS case runs in the beta stage |
| K35 | `db_postgres`: `LISTEN` and `NOTIFY`, `verify-ca` and `verify-full` with a root file, startup options, session time limits, the `synchronous_commit` check | — | against a test database: a notice reaches the listener and a reconnect listens again; a server certificate from another CA is refused under `verify-ca`; a statement past `statement_timeout` answers its SQLSTATE |
| K36 | `tar`: new package | — | a reproducible tree packs to the bytes of the Rust packer's fixture; a GNU long name round-trips; the reader reports a `..` path and a link target without acting on them |
| K37 | `zlib`: streaming inflate | — | a stream fed one byte at a time equals the one-shot result; a truncated stream is refused |
| K38 | `oci`: verified pull | K31, K36, K37 | on komira's fake registry: a blob with a wrong digest is refused before it is kept; the platform is picked from an index; a bearer challenge is answered |
| K39 | `cgroup`: new package | K30 | on a scratch tree shaped like `/sys/fs/cgroup`: the files written for a child; `memory.events` and `cpu.stat` fixtures parse; the real cgroup cases run on the farm in a named integration target |
| K40 | `oci_runtime`: new package | — | the spec of a fixture run equals the Rust writer's `config.json`; the `crun` argument lists; a `crun state` fixture parses |
| K41 | `aws_core`: inline session policy on `AssumeRole` | — | the signed form carries the `Policy` field; the fake STS answer parses |
| K42 | `aws_ec2` calls, `aws_pricing`, `aws_servicequotas` | — | the generated golden files |
| K43 | `gcp_compute` lists, `gcp_cloudbilling` | — | the generated golden files; a paged list reads every page |
| K44 | `macos_sys`: new package | K30 | the pure parts on Linux; the Darwin calls in the beta stage, each against a process or file the test made |
| K45 | `xml`: a reader mode that skips a `DOCTYPE` with no internal subset | — | a fixture `version.plist` reads; a `DOCTYPE` with an internal subset is still refused; no entity is expanded |

### 6.2 jobscheduler

The smallest piece that ships alone is the `js` program (step J4): it talks only the public job service, whose `.proto`
files do not change, so a Mojo `js` works against the Rust server with no other change. Then the Linux agent (one host at a
time can switch and switch back), then the server, then the Mac agent and the tools.

| Step | Change | Needs | Tests written first |
|---|---|---|---|
| J0 | The komira cell; one package that depends on `komira//src/json:json` | — | that package's test, built in CI on Linux x86_64 |
| J1 | `js_types` | K3, K27, J0 | ported unit tests of `js-types`; the retry jitter of a fixed seed equals Rust's |
| J2 | `js_wire`: the agent wire | J1 | shared fixture files of every message, read by both binaries' tests; an unknown enum reads as `Unknown`; the three enums that refuse unknown values refuse them |
| J3 | `js_proto` from the `.proto` files, and the generated tables of the client and the CLI (the Rust generator writes Mojo) | J0 | the generated files are build outputs, none checked in; a request encodes to the Rust bytes |
| J4 | `js_client` and the `js` program | K25, K31, J3 | `js`'s command table and help equal the Rust golden; `js job get` against a stand-in server; a missing token file is refused by name |
| J5 | Ship `js` from Mojo: the release builds it; operators use it against the Rust server | J4, open question 3 | the release's `js --version`; the job-service suite's client cases |
| J6 | `js_sizing`, `js_whole`, `js_caps`, `js_platform`, `js_hostbook` | J1 | the stored-record fixtures of `js-sizing`, byte for byte; a non-shortest varint decodes to none |
| J7 | `js_elastic`, `js_elastic_fake`, `js_elastic_conformance` | J1 | the provider conformance cases on the fake |
| J8 | `js_sched`, in several pull requests (leases and fencing; admission and profiles; load and scoring; backfill and whole-host) | K27, J6, J7 | the ported tests of each module of `js-sched` |
| J9 | `js_state`: the trait, the in-memory back end, the SQLite back end, and `js_state_conformance` | K27, J1 | the conformance cases C1 to C8 on each back end; a SQLite file written by Rust opens |
| J10 | `js_state`: the Postgres back end | K35, J9 | the conformance cases on a test database; rows written by the Rust back end read back, and the reverse |
| J11 | `js_jobs` and `js_jobs_suite` | J9 | the suite on each back end; the row codec's golden rows; an unknown tag is carried forward |
| J12 | `js_registry`, `js_scaler`, `js_usage` | J7, J8, J11 | ported tests; the scaler record fixtures, and a Mojo record read by the Rust reader |
| J13 | `js_placer` | J8, J11, J12 | ported placer tests; the curve-room cases |
| J14 | `js_agent_core`: the lifecycle and the worker over a fake runtime | K28, K29, J2 | the agent-suite scenarios of `docs/design/agent-suite.md`, ported as Mojo unit tests over the fake runtime |
| J15 | The session, transport and dispatch | K31, J14 | a stand-in server on loopback: hello, heartbeat, the long poll; an unacknowledged result is sent again; `Retry-After` is the floor of the wait |
| J16 | `js_agent_host`: facts, contract, trusted files, flags files | K30, K34, J14 | a file owned by another user is refused; the hello of a fixture host equals Rust's |
| J17 | `js_contain` and `js_agent_crun`: spec, cgroup, leases, the ledger, adoption | K39, K40, K36, J16, open question 4 | the spec and ledger fixtures; a ledger written by the Rust agent is adopted; farm integration target on the release commit: a crun lease starts and stops |
| J18 | Image pull | K38, J17 | a layer whose digest does not match is refused; the pull runs as the job's user |
| J19 | Egress, host ports, quota | K30, J17 | the rule text equals Rust's for each fixture; a port forward reaches a listener in a namespace (integration target on the farm) |
| J20 | The provider client, logs, usage, integrity | K31, K39, J15, J17 | the provider call bounds; log chunks and their names; the usage of a fixture cgroup tree; the integrity baseline compare |
| J21 | The admin verbs, health, readiness, the engine runtime | K33, J15 | each verb's reference page holds; the health route answers on loopback only |
| J22 | `js_agent_update_hook` | K26, J17 | the hook-record fixtures; `prepare` refuses a flag the release does not serve |
| J23 | The Linux agent's `.deb` (same units and paths) and its beta gate | J18 to J22, open question 3 | the `.deb`'s file list equals the Rust one's; release: the gate of 5.3 |
| J24 | The first switch of one Linux host: an operator step | J23 | the gate of 5.3 on that release |
| J25 | `js_config`: the flags, `--config`, the pool file | K9, K25, J1 | every example file of `docs/` loads; each refusal word for word; an unknown key warns as Rust does |
| J26 | `js_store` and the server's start, lanes and drain | K24, K29, J10, J25 | the lane sizes on the start line; a store call waits for a session and the lane does not grow; drain finishes running requests |
| J27 | The agent service | K32, K33, J2, J12, J26 | the agent suite over the wire against the Mojo server; a host certificate of the wrong shape is refused |
| J28 | The job service and the gateway | K33, J3, J11, J26 | the job-service suite of `js-conformance` against the Mojo server |
| J29 | The passes, placement, usage | J13, J27, J28 | ported pass tests on the manual clock |
| J30 | The scaler shell and the providers | K42, K43, J12, J26 | the provider conformance cases on fakes; the catalogs of fixture answers |
| J31 | Callbacks, alerts, live-log credentials, the network modes, bootstrap | K41, J26 | a callback to a refused address class is never dialled; the boot script of a fixture plan; the session policy text |
| J32 | `/metrics`, the server's update hook, its image, and the first part of its program (`/readyz`, `/healthz`, `/metrics`, the update-hook verb, signals) | K10, K26, J26 to J31 | `/metrics` equals `golden.prom` and `placement.prom`; the update hook's exit codes equal `exit_codes.txt` |
| J32a | The `js-server` program: the composition root over J26 to J31 (`js_store` on the Postgres back end, the agent service, the job service and gateway, the tick loop and the passes with placement and usage, the scaler shell, callbacks, drain) | J32 | the agent suite and `js-conformance`'s job-service suite against the built Mojo binary, not the in-process library; the start line's lane sizes |
| J32b | The server's beta gate: the release job of 5.3 (the black-box suite with stand-ins, the job-service suite, a Rust and Mojo pair on one Postgres) | J32a | release: the gate of 5.3 |
| J33 | `js_bundle`, `js_bundle_cli`, `js_mdm_core`, `js_mdm`, `js_watch` | K36, K38, K25, J35 | the bundle fixtures (tar stream and diff ids equal); a layer packed by the Rust `js-bundle` and one packed by the Mojo one both unpack to the same tree, and no manifest fixture pins a compressed digest; the MDM kit renders the installed bytes |
| J34 | The first Mojo server instance beside the Rust ones: an operator step | J32b | the gate of 5.3 |
| J35 | `macos_sys` users: `js_treestore`, `js_mac_pool`, `js_mac_provision`, `js_supervise` | K34, K44, K45, J1 | the Seatbelt golden texts; the pf anchor text; the `exit.json` fixtures |
| J36 | The Mac agent: native runtime, accounts, supervisor, sweep, put, bundle placer, `vm/` | K44, J14 to J22, J35 | the account ledger fixtures; beta: the first install and the isolation probe |
| J37 | The macOS package and the first switch of one Mac: an operator step | J36 | the gate of 5.3 |
| J38 | All hosts and all server instances on Mojo: operator steps, one pool at a time | J24, J34, J37 | the gate of 5.3 on each release |
| J39 | The ports of the gates, if the owner wants them in Mojo (open question 8) | J38 | — |
| J40 | Delete the Rust crates, after every host and instance has run Mojo for a set time | J38 | a deletion with no test of its own: the gate of 5.3 passes with no Rust crate left but the gates and `xtask`, and the supersession check (rule B22) |

## 7. Decisions this page makes

- **D1.** The Mojo programs do what the Rust ones do on main at the time of each step, no more (as tierstore's D1 and
  D12).
- **D2.** One komira package list with tierstore's. A package that both need has one name and one owner in komira.
- **D3.** `hostkeeper_hook` and `cli_flags` are komira packages, used by both repositories (section 2.4).
- **D4.** The agent keeps running `crun` from an OCI spec. There is no namespace or seccomp package.
- **D5.** Threads come in fixed lanes on the work-stealing runtime, with today's sizes where today has a size (section 3).
  There is no growing pool and no thread per event.
- **D6.** jobscheduler consumes komira as a git external cell pinned by commit (tierstore's section 4).
- **D7.** The gates (`js-blackbox`, `js-conformance`, `js-fake-mount-provider`, `js-isolation-probe`,
  `js-mac-first-install`) stay Rust until the last switch. They are the one oracle that both binaries face.
- **D8.** The `js` program is the first shipped Mojo piece; then the Linux agent; then the server; then the Mac agent and
  the tools.
- **D9.** The server switches by adding a Mojo instance beside the Rust ones on one Postgres, and back by stopping it.
- **D10.** The Rust tree keeps its normal work during the port. A step ports main as it is when the step starts.
- **D11.** `js-vmm` and `js-guest` are deferred until the VM backend ships.
- **D12.** The generators of Mojo (`js-job-surface`, the gateway's route table) stay Rust and write Mojo until a protoc
  plugin replaces them. `js_proto`, `js_job_surface` and `js_gateway` are compiled from what the build generates, and no
  generated Mojo is checked in: a build action runs each Rust generator, `//crates/js-job-surface:mojo_tables` for the
  tables of `js_job_surface` and `//crates/js-api-gateway:mojo_routes` for the route table and call glue of `js_gateway`.

## 8. Open questions

Each question has the recommended answer.

1. Does tierstore move the shared part of its update hook to `hostkeeper_hook`? **Yes**: three services run one contract;
   tierstore keeps its steps and record.
2. Do `oci_runtime`, `cgroup` and `macos_sys` start in komira with no second user, as tierstore's D3 does for `fuse`
   (rule B20 asks for a concrete use)? **Yes for `cgroup`**, which takes over `host_probe`'s private cgroup reads; **yes for
   `macos_sys`**, because komira's engine already lacks the Mach call it holds; **ask the owner for `oci_runtime`**: on the
   owner's rule it goes to komira, on rule B20 it stays in `js_contain` until a second user exists.
3. The release refuses a Linux binary that links a shared library; a Mojo binary links dynamically. What is the shape of a
   Mojo release? **Ask komira's release shape and adopt it**: drop the static rule for the Mojo programs, ship them with the
   libraries they need, and run the gate on the oldest supported host before the first switch.
4. The container's PID 1 must be a static ELF with no interpreter. Can Mojo build one? **Keep `init/init.rs` as the one
   Rust file, built by Buck2 and embedded by the Mojo agent, with its static-ELF check, until komira can link a static Mojo
   binary**; it is `init.rs` (449 lines, std alone) and `static_elf.rs` (54).
5. Does the store lane move to `db_postgres`'s reactor-driven queries later? **No, not in the port**: the synchronous
   `Store` trait is what the passes and `js-jobs` are written against; revisit after the switch with a measurement.
6. When are `js-vmm` and `js-guest` ported? **When the VM backend is in a release**, not before; an Objective-C bridge is
   designed then.
7. Is the Rust generator of `js-job-surface` replaced by a protoc plugin? **Later**: it is build tooling, not shipped, and
   komira's own generators run the same way.
8. After the last switch, are the gates and the simulation (`js-sim`, `js-sim-cell`) ported to Mojo? **Port the scenarios
   and invariants of `js-sim-cell` as data against the Mojo server after the switch; keep the black-box driver Rust**, as
   tierstore's page leaves its driver.
9. The agent still ships the Docker and Podman runtime (`--allow-container-engine`). Is it ported or dropped? **Ported**,
   because it is shipped today; dropping it is a separate decision with its own pull request.
10. Does `xtask`'s release packaging (`.deb`, apt, the macOS package) move to buildrules before the Rust tree is deleted?
    **Yes**, the same answer as tierstore's question 7; it is the one Rust tool that the release cannot do without.
11. Is the agent's 80-thread lookup lane kept? **Yes for the port**: it is fixed today and it keeps one dead mount from
    holding a start. A smaller lane with a per-lookup deadline is a later change with a test.

## Appendix: how the numbers were measured

Production lines, from the root of this repository:

```text
prod() { find "$@" -name '*.rs' ! -name '*_tests.rs' ! -name 'tests.rs' ! -name 'testing*.rs' \
  ! -path '*/tests/*' ! -path '*_tests/*' ! -path '*/benches/*' ! -path '*/examples/*' | xargs cat | wc -l; }
prod crates/<crate>                          # one crate
prod crates/js-agent/src/lifecycle           # one module
```

The total is 92,385 lines for `crates/js-agent`, 56,996 for `crates/js-lease-server`, and 313,947 for the other 64
crates (measured). The komira facts are from `src/<package>/README.md` and the files named in each row.
