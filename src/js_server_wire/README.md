# js_server_wire

The tests of the built `js-lease-server` program over the wire (`docs/design/mojo-jobscheduler.md`, step J32a). Each
test starts the program the BUCK file stages (the `[runnable]` directory of `//src/js_lease_server:js-lease-server`)
as a child in a process group of its own, reads its standard output and standard error, and reaches it on its ports
as a job client, a host and an operator would. The store is a Postgres server of the test's own
(`js_state_testdb`), or the SQLite file beside the state file. Nothing is timed: every wait is on a condition (a line
written, a session waiting on a lock, a start in a heartbeat's reply) and bounded by a count of polls.

It is a test package: nothing builds on it.

| Test | What it proves |
|---|---|
| `test_agent_wire` | a host is admitted by its certificate on the TLS agent listener, welcomed, heard, and given the start of a job submitted through the gateway on the job port, which is TLS too when the program has a certificate (its line says `tls=true`, and the start says gRPC is not served over TLS), and a scrape of `--metrics-listen` then reads the job tables and the host (no job queued, `farm-1` booked with the job's CPU and memory); no certificate, another host's and a certificate of the wrong shape are refused; SIGHUP serves the certificate read again |
| `test_drain` | a request held running on the store when SIGTERM comes is answered once the program has said it drains, and the program then exits 0 |
| `test_file_clock` | the clock of the test build (`js_server_wire_clock`) reads the wall clock plus the offset its file holds |
| `test_helpers` | what the tests share: a value read out of a log line, the host's messages, the refusal a status carries, and the child when the program refuses a flag (status 2) |
| `test_job_suite` | js-conformance's job-service suite (`js_job_conformance`) passes against the program over gRPC, every scenario on a program and a database of its own; `CallbackOnceAfterRetries` is not run over the wire, because the program's own deliverers claim a due callback (it runs in process in `js_job_conformance`) |
| `test_start_line` | the start line names each lane the program started, in J26's words: the runtime's default workers, the store's 8 sessions on Postgres and on the SQLite file, one Listen and one Pass thread; SIGTERM then ends the program with status 0 |
| `test_store_sessions` | with twice as many store calls in flight as the store has sessions, 8 sessions wait and the program never opens a ninth; every call is answered once the store is free |
| `test_tick` | the program's own tick, on its test build's clock: a cancelled job is read until the clock passes the tick, then the server's job pass deletes it (404 `unknown-job`), with no pass called by the test |

| Module | What it holds |
|---|---|
| `js_server_wire.running` | `Running`: the program as a child, its lines, its signals and its exit |
| `js_server_wire.setup` | the files its flags name and the command lines |
| `js_server_wire.hosts` | `known_host`, `known_host_in`: the row of a host the job store knows, written before a submit |
| `js_server_wire.calls` | `grpc_call` (with the refusal of the details), `gateway` (a plain job port), `AgentCaller` (the agent listener, or a TLS job port) |
| `js_server_wire.agent` | the host's certificates (`Certs`), its hello and heartbeat, the starts of a reply |
| `js_server_wire.pg` | `state_database` (a database with the state schema), `HeldLock` on the store's table, the program's sessions in `pg_stat_activity` |
| `js_server_wire_clock` | `FileClock`, which `:js-lease-server-clocked` (the program with that clock) reads time from |
