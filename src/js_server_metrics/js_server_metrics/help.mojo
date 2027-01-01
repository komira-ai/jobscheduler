# =============================================================================
# help.mojo: the HELP text of every family the recorder, the process, the
# server's own work and the build write.
#
# The text of each constant is the `help` the Rust code writes
# (crates/js-lease-server/src/metrics/{requests,ends,start,streak,absent,render,
# process,work,build}.rs), copied byte for byte: the golden
# (crates/js-lease-server/src/metrics/golden.prom) holds the line of the families
# it writes, and tests/test_help_lines.mojo checks every HELP line of the
# recorder, the process, the work and the build against the Rust text of the
# family of the same name (the golden's line, else the help the Rust source pairs
# with the name). A HELP line is written as it is, with no escape (no text holds
# a backslash or a line feed). The constant of a family is its name in capitals,
# with `_HELP`.
# =============================================================================

comptime JS_JOB_PLACEMENTS_TOTAL_HELP: StaticString = "Queued jobs placed on a host."

comptime JS_QUEUE_WAIT_SECONDS_HELP: StaticString = "How long each placed job waited in the queue, from its submit to its placement."

comptime JS_QUEUE_WAIT_RELEASE_SECONDS_HELP: StaticString = "How long each placed job of the class release waited in the queue, from its submit to its placement: a part of js_queue_wait_seconds."

comptime JS_QUEUE_WAIT_PR_CHECK_SECONDS_HELP: StaticString = "How long each placed job of the class pr-check waited in the queue, from its submit to its placement: a part of js_queue_wait_seconds."

comptime JS_QUEUE_WAIT_MERGE_QUEUE_SECONDS_HELP: StaticString = "How long each placed job of the class merge-queue waited in the queue, from its submit to its placement: a part of js_queue_wait_seconds."

comptime JS_JOB_START_SECONDS_HELP: StaticString = "How long each job took to start, by the operating system its host reported (linux, macos, or unknown for a host that reported neither): from the commit of its placement to the commit of the heartbeat that first listed it running, both on the server's clock. A job that ran and ended between two heartbeats is not counted."

comptime JS_JOB_START_FAILURES_TOTAL_HELP: StaticString = "Jobs that failed to start, by failure code."

comptime JS_JOBS_LOST_TOTAL_HELP: StaticString = "Jobs lost with their host or container."

comptime JS_JOB_RETRIES_TOTAL_HELP: StaticString = "Attempts of jobs that ended in a way that retries and were followed by another, by how they ended: start-failed (a start failure of the host's), host-lost, memory (a kill at the job's own memory limit, run again with more memory outside its retry policy) or host-memory (the kernel ended it for its host's memory, retried whatever the retry policy and however often)."

comptime JS_JOB_ATTEMPTS_EXHAUSTED_TOTAL_HELP: StaticString = "Jobs that ended in a way that retries with no attempt left under their retry policy."

comptime JS_ABSENT_BRAKE_PASSES_TOTAL_HELP: StaticString = "Job passes that ended no job for absence because more than one host, and more than half of the hosts that hold a live allocation, had no node row."

comptime JS_ABSENT_BRAKE_HOSTS_HELP: StaticString = "The hosts with no node row that the brake on mass absence kept from settlement at this server's last job pass; 0 while it does not hold."

comptime JS_JOBS_ENDED_TOTAL_HELP: StaticString = "Jobs that ended, by the state they ended in (succeeded, failed, cancelled, lost, failed-to-start) and why: a result's reason (exit, wall-limit, memory, host-memory, input-failed, cancelled), a lost job's host-lost or host-silent, a start failure's code. An attempt that is retried is not an end."

comptime JS_JOB_MEMORY_ENDS_TOTAL_HELP: StaticString = "Jobs that ended after the kernel killed an attempt of theirs for memory, by kind (own-limit: at the job's own memory limit; host-memory: for its host's memory) and outcome (final: the kill ended the job; retried-succeeded, retried-failed: a killed attempt was run again and the job then succeeded, or ended any other way); a job is counted once under each kind it met."

comptime JS_STORE_WRITE_FAILURES_TOTAL_HELP: StaticString = "Passes over the job tables the server makes itself (the job pass, a placement, a heartbeat's job listing) that failed, so their write did not commit."

comptime JS_JOB_PASS_DURATION_SECONDS_HELP: StaticString = "How long each job pass of the tick took."

comptime JS_JOB_TABLES_TOTAL_HELP: StaticString = "Passes over the queued jobs, by where each took the job tables from: read from the store, kept from the last read with no write since, kept with the jobs this server's submits recorded since added to them, or brought up to date from the store's feed with the rows that changed since the last read."

comptime JS_SUBMIT_PHASE_SECONDS_HELP: StaticString = "How long each phase of each SubmitJob call took, by phase: validation (the checks of the job), get (the read of its id, for a job with one), admission (for a job not yet held), insert-checkout (of the insert, getting connections of the store's pool), insert-transaction (the rest of the insert) or note-inserted (the placer told of the job, never waiting for a pass). A call is timed in each phase it reaches, whatever the answer."

comptime JS_CALLBACK_DELIVERIES_TOTAL_HELP: StaticString = "Tries of jobs' completion callbacks whose answer was recorded, by result: delivered (a 2xx), abandoned (a 410), failed (any other status, a timeout, a refused connection, a redirect or a name that did not resolve) or refused-address (the address rule refused an address of the receiver, and nothing was sent)."

comptime JS_PLACEMENT_REFUSALS_TOTAL_HELP: StaticString = "Refusals of a host to a queued job by the placement, by host and by the predicate that refused: cpu (CPU slack), cpu-curve (the curve hosts' check of their CPU sum over time), memory-curve (the memory hosts' check of their memory sum over time), memory-no-swap (a host whose memory is judged by curve and whose agent reports no swap behind it), predicted-memory (the load predicate's memory side), booked-memory (the flat memory guard), booked-open-files (a Mac's open-file budget), cold-cap (the cold leases admitted in this window reach the cap), or provider-down (the host's agent reports down a mount provider the job names). A job is counted once for each host that refused it, in each pass."

comptime JS_AGENT_START_REFUSALS_TOTAL_HELP: StaticString = "Job starts a host's agent refused, by host and refusal code (the agent's code, or other), counted when the refusal is recorded, whether the job then goes back to the queue or fails."

comptime JS_HOST_START_STREAK_TOTAL_HELP: StaticString = "Changes of a host's start streak this server wrote, by host and change: held-back (its agent refused its last starts for a cause of the host, so no pass offers it until one probe job may be sent), probe-refused (the probe job sent to a held-back host was refused, and the next probe waits longer) and recovered (a held-back host started a job and takes placements again)."

comptime JS_AGENT_BODIES_TOO_LARGE_TOTAL_HELP: StaticString = "Agents' hellos and heartbeats refused 413 body-too-large, their body over the cap the server reads (65536 bytes), by route. The agent ends at such an answer, so each is an agent that stopped."

comptime JS_UNKNOWN_JOBS_FOUND_TOTAL_HELP: StaticString = "Jobs a host's heartbeat listed that the store holds no record of, by host, each counted once, at the beat that first listed it. They are kept running as orphans of the host, which takes no job while it lists one."

comptime JS_UNKNOWN_LISTING_GUARDED_TOTAL_HELP: StaticString = "Heartbeats whose listing was more than half jobs the store holds no record of, by host: the reply told the host to stop nothing but the orphans an operator ended (a stop already in its dispatch queue is still handed out). Any rise means the store may have lost or rolled back its tables."

comptime JS_ACQUIRES_TOTAL_HELP: StaticString = "Launches the scaler ran, by pool, whatever their answer."

comptime JS_ACQUIRE_FAILOVERS_TOTAL_HELP: StaticString = "Launches refused for capacity or quota, after which the scaler tries another offer, by pool."

comptime JS_REQUESTS_TOTAL_HELP: StaticString = "Requests the server answered, by route (one whose client went away before its answer is not counted): an HTTP route's path template or a job service call's name (over gRPC and the HTTP/JSON gateway alike). A request no route matched is not counted."

comptime JS_REQUEST_DURATION_SECONDS_HELP: StaticString = "How long each request took to answer, by route; a held heartbeat or dispatch poll includes its hold."

comptime JS_REQUEST_STATEMENTS_TOTAL_HELP: StaticString = "Store statements the requests of each route sent, each a round trip, counted by the rule of js_store_statements_total; over the requests of the route, the statements a request costs. Work a request hands to a task of its own (a placement pass it pokes) is not counted here."

comptime JS_REQUEST_BLOCKING_TASKS_TOTAL_HELP: StaticString = "Tasks the requests of each route ran on the runtime's pool for blocking calls, each a hand-off to a thread of that pool and back, counted by the rule of js_blocking_tasks_total."

comptime JS_REQUEST_ABANDONED_SECONDS_HELP: StaticString = "How long each request whose client went away before its answer (it gave up waiting, or its connection ended) had run when it was dropped, by route as js_requests_total names it; such a request is counted here and not in the families above. A route with none has no series."

comptime JS_PLACEMENT_PASS_DURATION_SECONDS_HELP: StaticString = "How long each placement pass took, from the read of the hosts to its last commit, by pass: always (the tick's, run whatever changed) or if-changed (a submit's or a heartbeat's, which reads the hosts and is then skipped when nothing it depends on changed, and walks only the jobs queued since the last pass when they are all that changed)."

comptime JS_PLACEMENT_PASS_JOBS_EXAMINED_TOTAL_HELP: StaticString = "Queued jobs the placement passes examined, by pass: each pass that ran counts every job queued in the job tables it took, placed or not, or, when an if-changed pass walked only the jobs queued since the last pass, those; an if-changed pass that was skipped, and a pass whose read failed, count none. Over js_placement_pass_duration_seconds_count, the queued jobs a pass examines."

comptime JS_PLACEMENT_PASS_JOBS_PLACED_TOTAL_HELP: StaticString = "Queued jobs the placement passes placed, by pass: each placement a pass committed."

comptime PROCESS_CPU_SECONDS_TOTAL_HELP: StaticString = "The CPU time the server process spent, user and system, in seconds, from its /proc/self/stat."

comptime PROCESS_OPEN_FDS_HELP: StaticString = "The file descriptors the server process holds open, the entries of its /proc/self/fd."

comptime PROCESS_RESIDENT_MEMORY_BYTES_HELP: StaticString = "The resident memory of the server process, in bytes, the VmRSS of its /proc/self/status."

comptime PROCESS_START_TIME_SECONDS_HELP: StaticString = "When the server process started, in seconds since the Unix epoch, from the host's boot time and its /proc/self/stat. A change between two scrapes is a restart."

comptime JS_BLOCKING_TASKS_TOTAL_HELP: StaticString = "Tasks the server ran on the runtime's pool for blocking calls: its store calls, file writes and syncs, each a hand-off to a thread of that pool and back."

comptime JS_QUEUE_STATUS_WRITES_TOTAL_HELP: StaticString = "Queue statuses of jobs a pass did not place that the pass wrote, each a read and a transaction of its own: a job's status changed (it waits for another reason, or the detail of its wait changed). A rate near the rate of passes times the queued jobs means every pass rewrites every queued job."

comptime JS_STORE_STATEMENTS_TOTAL_HELP: StaticString = "Messages carrying statements the server's Postgres store sent, each a round trip: a read is one, a transaction one for each of its statements."

comptime JS_STORE_CALL_THREADS_TOTAL_HELP: StaticString = "Threads the server's Postgres store started to make a call away from the runtime; none while every call is made on the runtime's pool for blocking calls. A rise means each call starts and ends a thread."

comptime JS_STORE_HEAD_HOLD_SECONDS_HELP: StaticString = "How long each transaction of the server's Postgres store that took the commit head held it, from the lock's grant to the end of its commit or rollback, by the name the server opened it under (txn; unnamed for work the server does not name). Every writer queues on that lock, so a long hold makes every other writer wait; a hold over a second is also logged."

comptime JS_BUILD_INFO_HELP: StaticString = "The server program answering: its version and the commit it was built from (unknown for a build outside the release workflow), as labels of a sample of 1."
