# HTTP gateway

The job service (`jobscheduler.v1.JobService`, crate `js-proto`) is defined once, in
protobuf, and gRPC is its native transport. Scripts and browsers that cannot speak gRPC use
the HTTP/JSON gateway, crate `js-api-gateway`: routes under `/v1/` generated from the
`google.api.http` option each method carries in `service.proto`. No route and no JSON field
is written by hand, so a method appears over HTTP when it is annotated, and a method without
the option has no route.

The gateway is a library: a server mounts its router (`js_api_gateway::router`) beside its
own routes and puts its bearer layer in front. The router matches the whole request path, so
it is merged at the root, not nested under a prefix. The gateway itself
authenticates nothing; an unauthenticated request is the mounting server's 401 with an empty
body. The server's own routes (`/v1/agent`, `/healthz`, `/status`) are not part of it,
and its build fails if an option's path names `agent` as its resource after `/v1/`, or `leases`
(the resource of the lease routes, which the server no longer serves).

The lease server has routes of its own under the same resources, with other bodies and
other authentication: `GET /v1/hosts`, `GET` and `POST /v1/hosts/{target}` (which serves
`POST /v1/hosts/{id}:cordon` and `:uncordon`), `GET /v1/pools`,
`POST /v1/pools/{pool}/brake/reset`, `GET /v1/hosts/{host}/orphans`,
`POST /v1/hosts/{host}/orphans/{job_id}/end` (`docs/runbooks/orphan-jobs.md`),
`POST /v1/hosts/{host}/absent/settle` (`docs/runbooks/absent-rows.md`), `GET /v1/usage/nodes/{id}`
and `GET /v1/usage/keys/{key}`.
The gateway's router holds `/v1/hosts`, `/v1/pools` and `/v1/usage` and every path below each
(`/v1/hosts/{*rest}` and so on), so the two routers cannot be merged as they are: axum refuses
the overlapping routes. The server that mounts the gateway beside those routes has to
decide which one answers those paths. The lease server therefore does not mount the gateway beside its own routes: it serves
the gateway and the gRPC service together on a port of their own, `--job-listen`, behind the bearer tokens of its clients
([configuration.md](design/configuration.md)).

## Routes

The gateway's routes are `js_api_gateway::ROUTES`, in the order of the service definition,
which the gateway's build reads from the `google.api.http` options in `service.proto`. By
resource:

- Jobs: `POST /v1/jobs` submits a job (`SubmitJob`), `GET /v1/jobs/{job_id}` reads one
  (`GetJob`) and `GET /v1/jobs` lists them (`ListJobs`); `POST /v1/jobs/{job_id}:cancel`
  cancels one (`CancelJob`); `GET /v1/jobs/{job_id}/result` reads its result (`GetResult`) and
  `GET /v1/jobs/{job_id}/logs` its output (`GetLogs`).
- Hosts: `GET /v1/hosts` lists them (`ListHosts`); `POST /v1/hosts/{host_id}:cordon` and
  `POST /v1/hosts/{host_id}:uncordon` cordon a host and lift the cordon (`CordonHost`,
  `UncordonHost`), `POST /v1/hosts/{host_id}:cleartaint` clears its taint (`ClearHostTaint`)
  and `POST /v1/hosts/{host_id}:retire` retires its id (`RetireHost`).
- Pools, providers and usage: `GET /v1/pools` (`ListPools`), `GET /v1/providers`
  (`ListProviders`) and `GET /v1/usage` (`GetUsage`).

`cargo test -p xtask --test gateway_page` fails when this section leaves out a route
of the gateway or names one it does not have.

A call that succeeds answers its response with 200, or with the status its method's
`http_success_status` option names: `SubmitJob` names 201. A submit answers 201 also when it is
a repeat that the service answers from the job already made, with the same body, so a client
needs no branch for a first and a repeated submit.

A call that changes state is a POST and a read is a GET. Cancel is
`POST /v1/jobs/{job_id}:cancel`, not `DELETE /v1/jobs/{job_id}`: a cancel keeps the job's
record and its result, where a `DELETE` would read as removal. It is idempotent on the job, so
a repeat answers 200 with the same final state. `GetLogs` without a `stream` answers the job's
state and its result's tails. With a stream it reads one page of that stream from the log
store. Its query parameters are `stream` (`LOG_STREAM_STDOUT` or `LOG_STREAM_STDERR`, the
names of the `LogStream` enum), `fromOffset`, `maxBytes`, `follow` and `attempt` (the attempt
whose output to read, from 1; absent, the job's current attempt). In the
answer `data` is
base64 of the bytes, `offset` and `nextOffset` are decimal strings, `gaps` is a list of
`{"offset", "length"}` objects with decimal strings, and `firstByteAtMs` is a decimal string
when present. The mapping is the generic one of the other calls.

## Requests

- A path variable (`{job_id}`, `{host_id}`) sets the request field it names, percent-decoded
  exactly once (`/v1/jobs/%61` is the job `a`; a malformed escape or text that is not UTF-8
  is a 400 naming the field). An empty path segment (`/v1/jobs/`, `/v1/jobs//result`) is an
  empty value. Literal segments and custom verbs are matched as written.
- The path decides before the method: of the routes whose path matches, the most specific
  count (a custom verb before none, then more literal segments), so `GET /v1/jobs/x:cancel`
  is a 405 of the cancel route allowing POST, not a read of the job `x:cancel`.
- A route whose option has `body: "*"` (every POST here) takes the request message as its JSON
  body (an empty body reads as `{}`) and no query string. A body or query field the path sets (`{"jobId": ...}` on a cancel, `?jobId=` on a
  read) is refused, whatever it holds, `null` and the default included.
- Any other route (every GET here) takes no body. Its query string sets the other fields: `name=value` for a singular
  field (once), the same name repeated for a list, and `name[key]=value` for each entry of a
  map (`labels[]` is the empty key; brackets inside a key are kept), names and values
  percent-decoded once, with `+` read as a space; a malformed escape (`%`, `%4`, `%zz`) is a
  400. A parameter without `=` has an empty value. For example
  `GET /v1/jobs?states=JOB_STATE_QUEUED&states=JOB_STATE_RUNNING&labels[team]=ml&pageSize=50`.
- A field may be named by its JSON name (`pageSize`) or its proto name (`page_size`), not by
  both in one request. A 400 names it by its JSON name either way, and a map entry's
  parameter by the map field alone (`labels`, not `labels[team]`), since the key is a value
  of the request.
- A `job_id` (1 to 100 bytes of letters, digits, dot, underscore and dash) is checked before
  the call, in the path, the body and the query. An empty one in a body or a query is left to
  the service: an empty job id in a submit asks the service to mint one. The 400 for a bad
  one in the path names `jobId`; for one in the body or the query it names the field and then
  why, as the service does: `spec.jobId: has a byte other than a letter, a digit, '.', '_' or
  '-' at offset 4` (the offset, in bytes from 0, of the first byte outside the alphabet), or
  `spec.jobId: is 101 bytes, more than 100`; never the value. Any other path variable, such
  as a `host_id`, must not be empty; the service judges the rest.

## JSON mapping

Bodies are the proto3 JSON mapping of the messages:

- fields by their lowerCamelCase JSON names (`jobId`, `wallLimitSeconds`); a request may also
  use the proto names;
- enums by their value names (`"JOB_STATE_RUNNING"`);
- 64-bit integers as decimal strings (`"queuedAtMs": "1800000000000"`), so that no JSON number
  rounds a value above 2^53; 32-bit integers as numbers;
- bytes (the log tails) as base64;
- a field at its default value (0, `false`, empty) left out of a response, but an optional
  field that is present written even at zero;
- an enum value this version does not know written as its number;
- the keys of every object in order, so the same message is always the same bytes.

In a request, `null` leaves a field absent, an object that gives a member twice is refused,
and an integer field takes a JSON number only as an exact integer: a fraction, an exponent or
a number past the 64-bit range (which a JSON parser would round) is a 400, while a decimal
string is read exactly.

A request with a field its message does not have is refused with a 400 that names it, so an
older server tells a newer client that it does not know the field instead of dropping it.

## Limits

A request body over 64 KiB (65536 bytes, the lease server's body limit) is a 413
`request-too-large` before anything is decoded. The gateway adds no buffer of its own for the
request head; the listener in front of it bounds the head, query string included.

## Errors

An answer that is not the call's response is `{"error": "<code>"}`, plus `"field"` (the first
offending field, by its JSON-name path: `spec.jobId` inside the submitted job,
`spec.ports[1].hostPort` in a list, a map field without its key), which for a refusal that
says why goes on after the path, a colon and a space (`spec.env: invalid-env`, `spec.jobId: is
101 bytes, more than 100`), and `"reason"` (a fixed text) on a 400. Neither ever repeats a value of the request, and a 500 never says its
cause.

| answer | status | `error` |
|---|---|---|
| a request the gateway cannot decode: malformed JSON, an unknown field, a value of the wrong kind, a bad id | 400 | `invalid-argument`, with `field` when one is to blame |
| a body over 64 KiB | 413 | `request-too-large` |
| no route matches the path under a resource of the gateway | 404 | `not-found` |
| a route matches the path for another method only (with an `Allow` header) | 405 | `method-not-allowed` |
| refusal `job-id-conflict`: the same id with a different job | 409 | `job-id-conflict` |
| refusal `no-capable-host` at admission | 422 | `no-capable-host` |
| refusal `wall-time-not-positive` | 400 | `wall-time-not-positive`, `field` `spec.wallLimitSeconds` |
| refusal `wall-time-above-ceiling` | 400 | `wall-time-above-ceiling`, `field` `spec.wallLimitSeconds` |
| an unknown job | 404 | `unknown-job` |
| a result or logs past retention | 410 | `expired` |
| the result of a job that has not ended | 409 | `not-finished` |
| logs asked of a server whose log sink is `none` | 409 | `no-log-sink` |
| live logs asked of a job that ran without them | 409 | `no-live-logs` |
| a log offset past the end of the stream | 400 | `out-of-range`, `field` `fromOffset` |
| logs asked of an attempt above the job's current one | 400 | `out-of-range`, `field` `attempt` |
| too many follows open at once | 429 | `too-many-follows` |
| the log store cannot be read | 503 | `log-store-unavailable` |
| a fleet call of a client that is no operator (`PERMISSION_DENIED`, `operator-only`) | 403 | `operator-only` |
| a submit or a cancel of a client of the role `reader` (`PERMISSION_DENIED`, `read-only`) | 403 | `read-only` |
| an argument the service refuses | 400 | `invalid-argument`, with `field` when the service names one |
| a method the service does not implement | 501 | `unimplemented` |
| a store write that failed | 500 | `state-write-failed` |
| a store write the store was too busy to take (`UNAVAILABLE`, `state-write-failed`): nothing was written, and a retry may pass | 503 | `state-write-failed` |
| a store read the store was too busy to take, or a fleet call that could not read the store (`UNAVAILABLE`, `store-unavailable`) | 503 | `store-unavailable` |
| any other failure, a response that cannot be written | 500 | `internal` |
| unauthenticated (the mounting server's bearer layer) | 401 | empty body |

How the service's answer selects a row: a gRPC status that carries a `Refusal` in its details
is answered by the refusal's code. Any other status is answered by its gRPC code and its
message, which the service sets to the code of the table: `NOT_FOUND` with `unknown-job` (404)
or `expired` (410), `FAILED_PRECONDITION` with `not-finished`, `no-log-sink` or `no-live-logs` (409),
`OUT_OF_RANGE` with `field: fromOffset` or `field: attempt` (400 `out-of-range`), `RESOURCE_EXHAUSTED` with
`too-many-follows` (429), `UNAVAILABLE` with `log-store-unavailable`, `store-unavailable` or
`state-write-failed` (503, the same code), `PERMISSION_DENIED` with `operator-only` or `read-only` (403),
`INTERNAL` with `state-write-failed` (500 `state-write-failed`), `UNIMPLEMENTED` (501), and
`INVALID_ARGUMENT`
(400, where a message `field: <name>` gives the `field`). Every other status, and a refusal
code this version does not know, is a 500 `internal`. The crate's goldens
(`crates/js-api-gateway/tests/golden/`) hold the whole mapping.

## The lease server's job service

The lease server holds the job service in `crates/js-lease-server/src/job_api/`: one service
object that both transports call, gRPC (the generated `JobService` server) and this gateway,
with one bearer layer in front of both. A request that does not present
`Authorization: Bearer <token>` with the token of one of the server's clients reaches no call:
over gRPC it is answered `UNAUTHENTICATED`, over the gateway 401 with an empty body. The
clients are `default`, whose token is the one the server's own guarded routes take (`--token-file`), and each
`--client-token` of the server; a presented token is compared with every client's. A request
that passes goes to its call as that client: `SubmitJob` records the client's name on the job,
and every answer that carries a job shows it as `client` (absent on a job recorded before
clients were named). The name and the role (below) come from the token, never from the
request.

### Clients, roles and token reload

**Roles.** Each client has a role, `client`, `reader` or `operator`:

| call | `client` | `reader` | `operator` |
|---|---|---|---|
| `SubmitJob` | yes | `PERMISSION_DENIED` `read-only` (403 `read-only`) | yes |
| `GetJob`, `GetResult`, `GetLogs` | its own jobs only | every job | every job |
| `CancelJob` | its own jobs only | `PERMISSION_DENIED` `read-only` (403 `read-only`) | every job |
| `ListJobs` | its own jobs only, whatever the filter | every job | every job |
| `ListHosts`, `CordonHost`, `UncordonHost`, `ClearHostTaint`, `RetireHost`, `ListPools`, `ListProviders`, `GetUsage` | `PERMISSION_DENIED` `operator-only` (403 `operator-only`) | `PERMISSION_DENIED` `operator-only` (403 `operator-only`) | yes |

A `reader` calls `GetJob`, `GetResult`, `GetLogs` and `ListJobs` on every job, as an operator
does, and nothing else: it is for a service that follows jobs it did not submit, such as a
bridge that passes job results on as notifications, and whose token, if it leaks, must not
let its holder submit, cancel or touch a host. A reader's `SubmitJob` and `CancelJob` are
refused before any job is read, so the answer is `read-only` whether or not the job exists, and
nothing is recorded or cancelled. A reader's listing takes the `client` filter like an
operator's, and a job with no row is `unknown-job` to it as to anyone.

**What a reader is shown.** A reader reads other clients' jobs, so `GetJob` and `ListJobs`
leave out what a submitter puts a secret in:

- `spec.env`: every variable is listed by name with an empty value. An operator, and the
  client that submitted the job, see the values.
- `spec.callback`: the URL is empty (its query string and path can hold a token); the deadline
  and `callbackStatus` are shown. The signing key is empty for every caller.
- `spec.files`: every file is named with empty contents, as for every caller.

Every other field of a job is shown as to an operator: the image, the command and its
arguments, the labels, the resources, the host, the times, the attempts and their outcomes, and
the client. Put secrets in the environment or in files, never in the arguments or labels.

`GetResult` and `GetLogs` are not scrubbed. A reader reads the result of every job (its exit
code, its reason, its times, its resource usage and the tails of its standard output and
standard error) and, with a stream,
every page of the job's standard output and standard error for each attempt, live or stored,
byte for byte as the job wrote them. Whatever a job prints, a reader can read; a job that
prints a secret discloses it to every reader.

A client's own jobs are the ones recorded with its name. A job recorded with no client
(submitted before clients were named) belongs to no client, so only an operator can read or
cancel it. When a client asks for another client's job, the answer is the same as for an id
with no row: `NOT_FOUND` `unknown-job` (404). The client cannot tell another client's job from
a job that does not exist. Job ids are still one namespace. An operator retrying any job gets
the stored job back. A client retrying an id that another client's job holds gets
`job-id-conflict` (409), whatever the job, so it never reads a job it does not own.

**Token entries and the default role.** A named client gets its role from its entry:

```toml
[[client]]
name = "console"
token_file = "/run/credentials/js/console-token"
role = "operator"            # optional: "client" (the default), "reader" or "operator"
```

With flags, the entry is `--client-token NAME=PATH` (role `client`) or
`--client-token NAME:ROLE=PATH`, with `ROLE` one of `client`, `reader` and `operator`. Any other role is refused at start, naming the entry and never
repeating the value. **An entry with no role is a `client`**, the least privilege. So after an
upgrade, every named client that calls the fleet calls or cancels other clients' jobs (an
operator's console or admin tooling, for example) must be given `role = "operator"` in the
deployment's configuration. Clients that only submit and follow their own jobs (CI, a build
farm) keep the default. The client `default`, whose token is the one in `--token-file`
(`server.client_token_file`), is always an `operator`. That token already opens the host
routes and the brake reset, so a narrower role on the job service would
restrict nothing its holder cannot already do.

**Issuing a reader token.** An operator gives a service read access to every job by giving it a
client of its own with the role `reader`; no call of the service issues a token, and no token is
shared between clients:

1. Make a new random token of at least 32 bytes of printable ASCII (no space or line break),
   for example 32 random bytes hex-encoded, and write it into a file that only the server's
   user can read (mode `0600` or `0400`): the same rules as every client's token file. A token
   another client already has is refused at start.
2. Add the client to the server's configuration, under a name of its own:

   ```toml
   [[client]]
   name = "bridge"
   token_file = "/run/credentials/js/bridge-token"
   role = "reader"
   ```

   or, with flags, `--client-token bridge:reader=/run/credentials/js/bridge-token`.
3. Restart the server: a new client, like a change of role, is read at start. A restart ends
   no job. A server of an earlier release refuses `role = "reader"` (and `NAME:reader=PATH`) at
   start, naming the entry, so add the entry only once every server that reads the
   configuration runs a release that has the role.
4. Give the token to the service, which sends it as `Authorization: Bearer <token>`. Its calls
   log `client="bridge"` and `role="reader"`.

To rotate or revoke the token, write a new one into the same file (see **Reload** below): the
old one is refused from the first request after the next tick, with no restart. To take the
reader away, remove its entry and restart.

**Reload.** At every tick the server reads each named client's token file again. The bearer layer reads the set in force on every
request. So when a token file is rewritten with a new token, the old token is refused (401,
`UNAUTHENTICATED`) from the first request after the next tick, and the new one is accepted.
This is how a leaked token is revoked without a restart. A reload is all or nothing. If any
file cannot be read, holds no valid token, or holds another client's token, the whole set in force is kept and one warning line names the entry (never
the token). A good set is never replaced by an empty or partial one. A reload that changes a
token logs one info line. Names, roles and paths come from the configuration and are read once
at start, like every other key: adding or removing a client, or changing its role, takes a
restart. The token of `default` is the token of the server's own guarded routes and is read once at start
along with them.

**Audit.** Each call writes exactly one line, `job service call`, with these fields:

- `call`: the method.
- `client` and `role`: the caller, from its token.
- `target`: the job id, or the host for `CordonHost`, `UncordonHost`, `ClearHostTaint` and `RetireHost`; empty for a listing.
- `job`: the job alone, as before.
- `outcome`: `ok`, `denied` (a fleet call of a client or a reader, a reader's submit or
  cancel, or another client's job, logged as `denied` although the answer is `unknown-job`), `not-found`, `refused` (an argument, a
  conflict or a precondition), or `failed` (the server could not answer).
- `code`: the gRPC code.

This includes the state-changing calls `SubmitJob`, `CancelJob`, `CordonHost`,
`UncordonHost`, `ClearHostTaint` and `RetireHost`. The line is at info, except for a read call
that answered, a submit that answered, and a call answered `not-found`: `GetJob`, `ListJobs`,
`GetResult`, `GetLogs`, `ListHosts`, `ListPools`, `ListProviders`, `GetUsage` and `SubmitJob`,
when the outcome is `ok`, and every call whose outcome is `not-found`, write their line at debug,
since their clients poll them many times a second, submit once per job, or probe for a job that
is not there. A call that is denied, refused or fails otherwise writes its line at info like any
other. The server writes debug lines with `--log-level debug` (`server.log_level = "debug"`). No line holds a token or its digest. A request whose token is no client's
reaches no call and writes no call line. The job record does not take a `cancelled_by` field:
the line is the record of who cancelled.

Both transports are served on the port of `--job-listen` (off by default). The server serves
every call of the service: `js_lease_server::SERVED_CALLS` lists the calls it serves, a test
of the server holds that list to what its service answers, and another fails when the list
leaves out a call of the service, so this sentence cannot fall behind the server.

A request carries at most 64 KiB over either transport: a larger gateway body is 413
`request-too-large`, and a larger gRPC message is not decoded (`OUT_OF_RANGE`).

| calls | file |
|---|---|
| `GetJob`, `ListJobs`, `GetResult`, `GetLogs` | `read.rs` |
| `SubmitJob` | `submit.rs` (its checks in `validate.rs`) |
| `CancelJob` | `cancel.rs` |
| `ListHosts`, `CordonHost`, `UncordonHost`, `ClearHostTaint`, `RetireHost`, `ListPools`, `ListProviders`, `GetUsage` | `fleet.rs` |

### Serving the read calls

`GetJob`, `ListJobs`, `GetResult` and `GetLogs` are served from the job tables (`read.rs`).
They read the store and nothing else: no call changes any state, none takes a lock of the
server, and the only time they read is the service's clock, to tell an ended job past its
retention end.

| case | gRPC | gateway |
|---|---|---|
| a `job_id` that is not a job id | `INVALID_ARGUMENT`, `field: jobId` | 400 `invalid-argument`, `field` `jobId` |
| no job with the id: never submitted, or swept after its retention window | `NOT_FOUND`, `unknown-job` | 404 `unknown-job` |
| `GetResult` or `GetLogs` of a job past its retention end and not yet swept | `NOT_FOUND`, `expired` | 410 `expired` |
| `GetResult` of a job that has not ended | `FAILED_PRECONDITION`, `not-finished` | 409 `not-finished` |
| a `page_token` no listing gave | `INVALID_ARGUMENT`, `field: pageToken` | 400 `invalid-argument`, `field` `pageToken` |
| a read of the store that failed | `INTERNAL`, `internal` | 500 `internal` |
| a read the store was too busy to take (no connection came free, or the statement waited past its limit) | `UNAVAILABLE`, `store-unavailable` | 503 `store-unavailable` |

**`GetJob`** answers the job: its spec as submitted (a file's contents left empty), its state
and start failure, its host once placed, whether a cancel was asked for, its times
(queued, placed, started, ended), and why it waits: its queue status (`queueStatus`, a code, a
detail and `sinceMs`), its placement attempts (`attempts`), its newest events (`events`, at most
32) and how many older ones were dropped (`droppedEvents`), as
[design/queue-status.md](design/queue-status.md) describes. For a job with a retry policy it also gives `attempt` (the current
attempt, or the last that ran, from 1), `attemptHistory` (the attempts that ended, oldest first, the newest 256, with
`droppedAttempts` counting the older ones) and `retryNotBeforeMs` while the job waits out a backoff: it reads `queued` with the queue
status `WAITING_FOR_RETRY` ([design/job-retry-and-completion-callback.md](design/job-retry-and-completion-callback.md), section 3).
For a job with a callback it gives `callbackStatus` (`state`, `tries`, `lastTryAtMs`, `lastFailure`, `deliveredAtMs` and
`deadlineAtMs`; absent for a job with none), as section 5.5 of that page describes. A job that
ended `LOST` because its host was not heard for the server's `silence_limit` gives `lostCause`
`LOST_CAUSE_HOST_SILENT`; every other job leaves it out. `spec.callback.signingKey` is empty in every
answer, `SubmitJob`'s included. `ListJobs` shows each job the same
way. The host silence is not set yet.

**The `expired` window.** An ended job keeps its record and result until its retention end
(the end plus the server's retention window, seven days by default). From that instant
`GetResult` and `GetLogs` answer `expired`, until the sweep, which runs on the server's tick,
deletes the row; then every call answers `unknown-job`, as for a job that never existed (no
tombstone is kept). `GetJob` and `ListJobs` show the job until it is swept.

**`GetResult`** of an ended job answers its stored result: the state it ended in, the exit
code, the reason, the last 8 KiB of standard output and of standard error with whether either
was cut, the times and the resource usage the agent reported. A job that ended without a
result (lost, or failed to start) answers its state and times alone.

**`GetLogs` without a stream** answers the job's state and the result's tails: for an ended
job the same tails as `GetResult` (at most 8 KiB a stream, with `truncated`), and for a job
that has not ended (queued, placed, starting or running) empty tails and `truncated` false,
never an error. Live output is read with a stream.

### Reading logs

`GetLogs` has two forms. Without `stream` (or with `LOG_STREAM_UNSPECIFIED`) it is the call
as it was before streams were added and answers the tails above, with every field below
empty. With `stream` set to `LOG_STREAM_STDOUT` or `LOG_STREAM_STDERR` it answers the job's
`state` and one page of that stream, read from the log store the server's `[logs]` table
names (`docs/design/live-logs.md`, sections 3.6 and 8), with empty tails. The job's row is
read first, by the rules of the table above, so an unknown, swept or expired job answers
as `GetJob` and `GetResult` do, whatever the store still holds (`logs.rs`).

The bytes pass through the service: each page is read from the store with the server's read
key for the answer and kept nowhere, neither in the job tables nor in the server's memory.
A client needs no store credential.

**Offsets.** A stream is addressed by byte offset from its first byte. The request gives
`fromOffset` (absent: 0) and `maxBytes` (absent: 262,144; above 1,048,576 it is cut to
1,048,576; 0 is refused). The answer gives `data`, contiguous bytes exactly as the job wrote
them (no line parsing, no re-encoding), at most `maxBytes` of them; `offset`, the offset of
the first byte of `data`; `nextOffset`, `offset` plus the length of `data`; `gaps`; `eof`;
and `firstByteAtMs`, the time the host's capture first saw the first byte of `data`, from
the chunk it came from (absent for an empty page and for a page read from a stream's final
file). To read a stream exactly once, call again with `fromOffset` set to the `nextOffset`
of the last answer, until `eof`.

**Gaps.** Bytes that are not in the store and never will be (the host dropped them past its
local cap, or they were never uploaded) are reported, not invented: `gaps` holds the range
from `fromOffset` to `offset` when the page skipped one, and `data` begins after it. A range
no object covers yet may still be uploaded; it is waited for (an empty page at
`fromOffset`) until 30 seconds after the object after it was written or the job ended, and
reported as a gap after that. A page ends before a gap, so the next call reports it.

**The end.** `eof` is set once the job has ended and `nextOffset` is the stream's length,
which the agent reported with the result; for a job lost without a result, once 30 seconds
have passed since it ended, where its stored bytes end. A queued job answers an empty page.

**Attempts.** `attempt` names the attempt whose output to read, from 1; absent, the job's
current attempt, which is chosen once, so a follow keeps reading it. The current attempt is
read as above. An earlier one, and the current one while the job waits for its next attempt
or after it ended in that wait, is read as a job lost without a result: its end is where its
stored bytes end, and no follow waits for it. Each attempt's output is kept apart, so an
attempt reads only its own bytes. An attempt whose output the server cannot find answers
`no-live-logs`.

**Follow.** With `follow=true`, a page with nothing new (no gap, no data, not at the end) of
a job that has not ended is a long poll: the server reads the store again every second and
answers as soon as there is something or the job ends, and after 20 seconds answers the empty
page; the client calls again from the same `nextOffset`. A job that has ended answers at
once. At most `max_follow` (the `[logs]` key, 256 by default) follows wait at once; one more
is refused with 429 `too-many-follows`, which a client retries after a backoff. A follow whose
client goes away gives its place back at once. The call stays unary: a long poll, not a
stream.

| case | gRPC | gateway |
|---|---|---|
| the server's `[logs]` table has `sink = "none"` | `FAILED_PRECONDITION`, `no-log-sink` | 409 `no-log-sink` |
| a job without live logs: its id has no log prefix, or it ended with a result that reports no stream lengths | `FAILED_PRECONDITION`, `no-live-logs` | 409 `no-live-logs` |
| `maxBytes` of 0 | `INVALID_ARGUMENT`, `field: maxBytes` | 400 `invalid-argument`, `field` `maxBytes` |
| `fromOffset` past the length of an ended job's stream | `OUT_OF_RANGE`, `field: fromOffset` | 400 `out-of-range`, `field` `fromOffset` |
| `attempt` of 0 | `INVALID_ARGUMENT`, `field: attempt` | 400 `invalid-argument`, `field` `attempt` |
| `attempt` above the job's current attempt | `OUT_OF_RANGE`, `field: attempt` | 400 `out-of-range`, `field` `attempt` |
| more than `max_follow` follows waiting | `RESOURCE_EXHAUSTED`, `too-many-follows` | 429 `too-many-follows` |
| the store unreachable, slow, failing, or refusing the read key | `UNAVAILABLE`, `log-store-unavailable` | 503 `log-store-unavailable` |

A store failure never carries the store's words, a URL or a key. The server's log line says
only whether the store refused the read key (an error: check `read_key_file` and `url`) or
could not be read (a warning). The call changes nothing, so a client retries it.

For example, `GET /v1/jobs/build-42/logs?stream=LOG_STREAM_STDOUT&fromOffset=0&follow=true`
answers, while the job runs and has printed `hello\n`:

```json
{"state": "JOB_STATE_RUNNING", "data": "aGVsbG8K", "nextOffset": "6", "firstByteAtMs": "1800000000123"}
```

(`offset` is 0, a default, so the answer leaves it out.)

**`ListJobs`** keeps the jobs in any of the `states` (a state this server does not know
matches none), carrying every one of the `labels` with the same value, submitted by the
`client` of that name when it is given (a job recorded with no client matches none), and
queued in the half-open window from `queuedAfterMs` (in) to `queuedBeforeMs` (out). Jobs come in the order
of their ids. A page holds 100 jobs when the request asks for 0, and at most 1000: a larger
`pageSize` is cut to 1000, not refused. A call reads the table 1000 rows at a time and stops
when its page is full, at the end of the table, or after 10,000 rows; so a page is short only
at the end of the table, where it carries no `nextPageToken`, or at that bound, where it
carries one even if it holds few jobs or none. The page token resumes after the last job or
row the page read; a job submitted between pages appears on a later page if its id sorts
after the token, and no job is listed twice. A listing whose `states` are all states of a job
that has not ended (`QUEUED`, `PLACED`, `STARTING`, `RUNNING`) reads the index of the jobs that
have not ended in place of the table, so its cost grows with those jobs and not with the ended
jobs kept for their retention window. It lists the same jobs in the same order with tokens of
the same form (its 10,000-row bound counts index entries, so it cuts a page later than the
scan), and a job that ends between two pages is on no later page.

### Serving the submit and cancel calls

`SubmitJob` (`submit.rs`, its checks in `validate.rs`) and `CancelJob` (`cancel.rs`) write the
job tables. Each answers only after its one store transaction has committed, and builds its
answer from what the commit returned; neither holds anything of its own outside the store.

| case | gRPC | gateway |
|---|---|---|
| a field of the job that is not valid (the first, in the message's order) | `INVALID_ARGUMENT`, `field: <name>` | 400 `invalid-argument`, `field` `<name>` |
| a wall limit that is absent or 0 | `INVALID_ARGUMENT` with the refusal | 400 `wall-time-not-positive`, `field` `spec.wallLimitSeconds` |
| a wall limit above the server's ceiling | `INVALID_ARGUMENT` with the refusal | 400 `wall-time-above-ceiling`, `field` `spec.wallLimitSeconds` |
| a job id that names a different job | `ALREADY_EXISTS` with the refusal | 409 `job-id-conflict` |
| a job nothing could ever serve | `FAILED_PRECONDITION` with the refusal | 422 `no-capable-host` |
| `CancelJob` of an id with no job, or of another client's job by a `client` | `NOT_FOUND`, `unknown-job` | 404 `unknown-job` |
| `SubmitJob` by a `client` of an id another client's job holds | `ALREADY_EXISTS` with the refusal | 409 `job-id-conflict` |
| a store that failed (the commit, or the read before it) | `INTERNAL`, `state-write-failed` | 500 `state-write-failed` |
| a store too busy to take the commit or the read before it (no connection came free, or a statement waited past its limit): nothing was written, and a retry may pass | `UNAVAILABLE`, `state-write-failed` | 503 `state-write-failed` |

**`SubmitJob`**, in order:

1. **Checks.** The image is pinned by digest (`NAME[:TAG]@sha256:<64 hex>`; a tag alone is
   refused naming `spec.image`); it may be empty only beside layers, and the command is then
   an absolute path (refused naming `spec.command`). The needs are a share of a host or the whole host alone; a
   GPU count needs a class, from `gpuClass` or else the accelerator's model, which the alias
   table resolves (an unknown model passes through). The constraints are in the capability
   vocabulary the hosts report: `os` `linux` or `macos`, any `arch` (`aarch64` is
   recorded as `arm64`), an execution mode, an ISA level, an accelerator that does not
   contradict the class, and an isolation (`contained`, or unspecified, which reads as
   contained, and `host`, which is refused as `no-capable-host` unless a registered host
   reported that it runs host jobs; an unknown value is refused naming
   `spec.constraints.isolation`); the ISA level and the accelerator are recorded among the
   job's capabilities, where placement reads them. The wall limit is present, above 0 and at most
   the ceiling, `--max-job-wall` (30 days unless given). The network level is a known one;
   each port is 1 to 65535 and no host port is given twice (refused naming
   `spec.ports[<i>].hostPort` or `.containerPort`); the environment is checked as a start's
   environment is (a name the agent sets, such as `HOME` or `TMPDIR`, one that steers the
   loader, the agent or a shell, such as `LD_*`, `DYLD_*`, `JS_*` or `IFS`, a name outside
   `[A-Za-z_][A-Za-z0-9_]*`, a value with a NUL or an environment over the wire's caps is
   refused naming `spec.env`, with the wire's code: `spec.env: invalid-env`); the files are
   checked as a start's files are; the labels as a caller's labels are (`Labels::from_caller`);
   the history key (`historyKey`) is empty or 1 to 512 bytes of printable ASCII, kept as sent,
   else refused naming `spec.historyKey: bad-length` or `spec.historyKey: not-printable-ascii`. The retry policy
   (`spec.retry`, `docs/design/job-retry-and-completion-callback.md`, section 3.1) is any `maxAttempts` (0 or 1 is one
   attempt; there is no ceiling); a `maxBackoffSeconds` below the effective initial wait (`initialBackoffSeconds`, 10 when absent,
   cut to 3600) is refused naming `spec.retry.maxBackoffSeconds`. The completion callback (`spec.callback`, section 5.2 of that
   page) has an `url` that is an https URL of printable ASCII with no space, a host, no userinfo, no fragment, a port of 1 to 65535
   and at most 2048 bytes, else refused as `spec.callback.url: <code>` with the code `not-https`, `userinfo`, `fragment`, `no-host`,
   `bad-port`, `not-printable-ascii` or `too-long`; a host that is an address literal must pass the server's address rule, else
   `spec.callback.url: refused-address` (a host that is a name is resolved and judged when the callback is sent); and a `signingKey`
   of 32 to 64 bytes (base64 in JSON), else `spec.callback.signingKey: bad-length`. The `deadlineSeconds` is not checked: absent
   is 86400, and any value is cut to the job's retention end. These refusals repeat neither the URL nor the key. The runtime (`spec.runtime`,
   `docs/design/vm-leases-linux.md`, section 1.1) is unspecified or `container` (the host's own runtime) or `vm`; an unknown
   number is refused naming `spec.runtime`. With `vm`, `spec.vm` must be given (else refused naming `spec.vm`; it is also
   refused with any other runtime), its `image` must be `NAME@sha256:<64 hex>` (else `spec.vm.image`), and its `outputs` at most 64
   absolute, distinct guest paths (else `spec.vm.outputs`; a host that reports `vm-mounts` copies each one below the
   target of the job's `READ_WRITE` mount into that mount after the guest exits, and names one it does not copy in the
   finding `outputs-failed`; none is refused for where it is); the job needs a
   `spec.command` (else refused naming it); `spec.image`, `spec.layers`, a GPU (`spec.needs.gpus`), an
   accelerator (`spec.constraints.accelerator`), the whole host (`spec.needs.wholeHost`) and isolation `host`
   (`spec.constraints.isolation`) are each refused by their own name, and the empty-image rule does not apply. Its mounts
   (`docs/design/vm-leases-linux.md`, section 9.2) are made in the guest: each, in order, has no target at or below
   `/inputs` or `/outputs` (else `spec.mounts[<i>].target`), no mode `COPY_ON_WRITE` and no second `READ_WRITE` mount
   (else `spec.mounts[<i>].mode`), and there are at most eight `READ_ONLY` mounts (else `spec.mounts`). A refusal
   of these checks never repeats the image or a path (admission's, step 3, names only the image's digest). The job is placed only on a host that reports `vm.slots` of at least 1 and the image's
   digest in `vm.image`, and, when it names mounts, `vm-mounts=true`, which it records among its capabilities in place of
   `layered-rootfs=true`; admission (step 3 below) counts only such a host; a read echoes `runtime` and `vm` back; a job of any other runtime echoes neither. The layers,
   mounts and host ports (`docs/design/job-rootfs.md`, section 2.5) are at most 16, 64 and
   16; each layer and mount has one source this server knows (else refused naming
   `spec.layers[<i>]` or `spec.mounts[<i>]`, "no source this server knows"); a host path is
   absolute and in normal form, a provider source (`docs/design/mount-providers.md`) has a
   name of 1 to 32 bytes of lower-case letters, digits and `-` that starts with a letter and
   a ref of 1 to 1024 bytes with no control character, a mount's target absolute, in normal
   form, outside the runtime's own places and unique in lower case, a `subPath` relative, a
   mode, propagation and protocol known; a host port and a job port are 1 to 65535, and no job port is given
   twice or is the container port of one of `ports` (each refused naming the entry's field,
   such as `spec.mounts[<i>].target` or `spec.hostPorts[<i>].containerPort`). A job with any
   of them is refused with host isolation (naming `spec.constraints.isolation`), one with a
   host port is refused with the whole host (naming `spec.needs`), and each records
   `layered-rootfs=true` among its capabilities (a VM job's mounts record `vm-mounts=true` instead, above), and each provider it names
   `mount-provider.<name>=true`, which admission and placement ask a host for; one with
   layers, or a host port at a job port of its own, records the execution mode
   `container` when it gave none, and is refused with `sandbox-exec` (naming
   `spec.constraints.exec`). Each default is recorded in its explicit form (read-only,
   private, TCP, the job port of a host port), so a resubmit that spells a default either way
   is the same job. The native options (`spec.native`: `unixSockets`, `localMounts`) are for a
   job that runs natively on a Mac (an image, and `sandbox-exec`, or no mode and `os` of `macos`,
   once layers and host ports have decided the mode); any other job that sets either is refused
   naming `spec.native`. Each option set is recorded as the capability `unix-sockets=true` or
   `local-mounts=true`, which admission leaves unasked and placement asks a host for, so a
   resubmit that leaves one out is `job-id-conflict`. The job id is empty (the service mints one) or 1
   to 100 bytes of letters, digits, `.`, `_` and `-`, else refused naming `spec.jobId` and
   why (the offset of the first byte outside the alphabet, or the length). A
   refusal never repeats a value of the request. Every check runs before the id is looked
   up, so a retry of a job the ceiling now refuses is refused, not answered.
2. **Idempotency.** A job id the tables hold, with the same job (every field but the
   priority, compared on the job as recorded; the retry policy and the callback are part of the job, the callback's key
   compared by its SHA-256 digest, so a resubmit with another policy, URL or key is `job-id-conflict`), is answered with that job as it is now, in
   whatever state, with its own priority (a job of a `client` is recorded at priority 0, whatever its request asks: only an
   `operator` sets one, [design/queue-place.md](design/queue-place.md)), and the same answer as a new job's (OK, 201): a
   retry cannot tell. A different job is `job-id-conflict`. An id is held for as long as its
   job's row is: until the sweep on the server's tick deletes it once its retention window has
   passed (seven days after it ended, by default); after that the id is free. A submit without
   an id has one minted, so repeating it makes a second job.
3. **Admission**, only for a job that would be made: a job that no registered host (busy and
   silent hosts count, tainted and departing hosts do not) and no catalog of the pool's
   launching provider could ever serve is refused `no-capable-host`, and nothing is
   recorded. A host counts only when the shape it is placed on has every capability the job
   records, as placement matches them: `fuse-device` for `constraints.fuseDevice`,
   `unix-sockets` and `local-mounts` for a native job's `native`, its `xcode` build,
   `layered-rootfs` for layers, mounts or host ports, its accelerator's model and memory per
   device, and the rest; a job one of them rules out on every host would wait for ever, so it
   is refused. A host of a pool that does not place by hello is placed on the pool's
   capabilities with only the keys the registry takes from every hello (its accelerator,
   `os_version`, memory cap, swap and memory compression, Unix sockets, mounts, VM mounts, VM
   slots and guest images), so such a pool names `fuse-device = "true"` in its capabilities for
   its hosts to take FUSE jobs. A job that names `isaLevel` is refused too: placement reads a
   host's level from its CPU features, which no host's shape lists. A VM job counts only a host that reports `vm.slots` of at least 1 and its
   image's digest in `vm.image`; when no host that is not departing does, the refusal's
   gRPC detail names that digest, as in
   `no host and no catalog could ever serve the job: no host reports a VM slot and the guest image sha256:<hex>`,
   and the JSON body is the code alone, as for every refusal. The catalogs are read from the server's catalog cache, so a
   submit calls no provider; a catalog the cache has not read (never fetched, or its fetch
   failed) may offer, so the job is admitted.
4. **Commit, then answer.** The job is inserted as queued in one transaction; the answer is
   the job as recorded (201 over the gateway). A failed commit is `state-write-failed` and
   nothing was recorded.
5. **Poke the placement poller.** The call pokes the server's placement poller and answers:
   a new job is answered `queued`, with no host, always, and the call never places it itself.
   The poller's pass places it, on its own task right after the answer, when a host has room;
   the placement wakes the host's held heartbeat, whose reply carries the start
   ([`design/held-beat.md`](design/held-beat.md)). A client that wants the host and the start
   reads the job (`GET /v1/jobs/{id}`) until it has left `queued`. A retry of a job already
   recorded is answered with the job as it now is.

**`CancelJob`** commits one transaction and answers the job as it then stands. A queued job is
cancelled at once (it has no allocation), with a result of reason cancelled and its retention
end. A placed, starting or running job gets the cancel intent (`cancelRequested`) and nothing
else: from that commit on its host is never sent its start, and its next heartbeat reply
carries the stop, resent until the host stops listing the job; the job is cancelled when the
host reports it stopped, or retires an id it never held. An ended job is answered unchanged
in its state. A second cancel is the first: it commits nothing and answers the same. A failed
commit is `state-write-failed` and the job is as it was.

### The fleet calls

The service's calls that are not about one job are an operator's view of the fleet. They
take the same bearer token as the job calls, and only a client of the role `operator` may call
them: any other client is answered `PERMISSION_DENIED` `operator-only` (403). This is what
`fleet.rs` does with the server's handles; the server serves them, as it serves every call
(above).

- `ListHosts` lists every host, by id, as `GET /v1/hosts` does (one function reads both), with
  the resources booked on it in `booked`: one `HostBooking` per live allocation (booked or
  releasing, until the host confirms the job's container gone), in the order they were booked,
  then (never now, because the server holds no lease) one per lease, under the lease id's text. A
  whole-host booking is the host's whole shape. `booked` is read-only: no call creates or ends
  a booking.
- `CordonHost` takes a registered host out of placement for `cordon_secs` (300 when absent,
  cut to 604800, seven days, 0 is `INVALID_ARGUMENT` `invalid-cordon`), or extends its cordon,
  whoever holds it, without ever shortening it; `already_cordoned` says it was cordoned before.
  The cordon holds its whole length with nothing renewing it, over restarts of the host's agent
  and of the server, and lapses at its end. `UncordonHost` lifts it, whoever placed it, and
  changes nothing on a host that is not cordoned. Both are the rules of the host's own
  `POST /v1/hosts/{id}:cordon` and `:uncordon` for a call that names no holder, and both answer
  only once the cordon is written (with the job service on, to the job store, which every
  server over it places by, and to the bindings): when it cannot be, the answer is
  `UNAVAILABLE` `cordon-unsaved`, and the same call again is the retry. A host the registry does
  not hold (a static host, or one that never said hello) is `NOT_FOUND` `unknown-host`.
- `ClearHostTaint` clears the taint the server stores for a host, so the host is offered jobs
  again: the registry's taint and the host's stored binding, by the compare-and-set a
  heartbeat's `taint_cleared` uses, under the same lock. `cleared` says a taint was there and
  is gone, and `cleared_reason` is its reason code; a host with no taint answers `cleared`
  false and nothing is written. A store that holds another taint than the server (another
  server's newer report) refuses the clear, `UNAVAILABLE` `taint-unsaved`, and nothing
  changes; in file mode, when the bindings file cannot be written, the clear holds on this
  server all the same. A host the registry does not hold is `NOT_FOUND` `unknown-host`. The
  call does not reach the agent: an agent whose marker still holds the taint says at its next
  heartbeat that it is tainted (or refuses the next start `host-tainted`), which the server takes
  as the host's taint again, so the operator moves the agent's `taint.json`, `taint.pinned` and
  its `owed-*` records aside first (`js-agent clear-taint`,
  [runbooks/clear-a-taint.md](runbooks/clear-a-taint.md)), or lets the agent clear the taint
  itself ([design/taint-self-clearing.md](design/taint-self-clearing.md)). The call is for the
  taints the agent's word does not end: a host job's and a refused whole-host prepare's, and
  one held for an agent too old to send `tainted`.
- `RetireHost` retires the id of a lost host, so that its pool has room for a new id: a host
  whose id changed (a host-certificate join after a token join with another `--host-id`), or a
  host that is gone, leaves a row in the job store, a stored binding and the server's record,
  and each keeps counting toward the pool's `max_machines`, so a pool sized to its machines
  refuses the new id `pool-full` (a pool whose file leaves `max_machines` out counts nothing and
  refuses no new id; the call still deletes what the lost host left). The call deletes the row at the version it read, then
  forgets the server's record and deletes the stored binding (in file mode, saves the bindings
  file without it), under the lock a hello takes. It is refused, with nothing written, while
  the host is live (heard within the grace): `FAILED_PRECONDITION` `host-live`; while it holds
  a job's work (a job placed, starting or running there, or one asked to cancel whose stop the
  host has not confirmed): `host-holds-jobs`; and while it is tainted, cordoned or marked for scale-down:
  `host-tainted`, `host-cordoned`, `host-marked`. A hello or beat that lands between the read
  and the delete keeps the row, and the host is then live. `retired` says something of the host
  was deleted; an id with nothing left answers `retired` false and writes nothing, so a repeat
  is harmless. A job that has ended there without the host confirming its stop (one lost to the
  host's silence, or whose start timed out) does not keep the host: the call frees its
  allocation once the row is gone, as the host's absence would. When a store cannot be read or
  written the answer is `UNAVAILABLE`
  `retire-unsaved`, and the same call again finishes what the first left. Each server keeps its
  own record of a host: with several servers over one store, the call made on each forgets that
  server's record (or it leaves when that server forgets the host as lost). A rename is: drain
  the old host, retire its id, start it under the new id. The call does not reach the agent.
- `ListPools` and `ListProviders` read the status `GET /v1/pools` writes: per elastic pool its
  name, kind, state, reasons, memory, machine count and last tick; per pool's provider its
  credentials check and its own checks, and the machines it launched. Nothing else of the
  status (the next launch's plan, the alerts, the orphans) is carried. `ListProviders` also
  tells what keeps a job waiting on the provider, which `GET /v1/pools` does not write: the
  catalog's fetch time and offer count, the instance types passed over for quota, the offers
  declined for capacity, the pool's brake and cool-down, and the launches whose call to the
  provider is out, with their age (`design/providers.md`, "Reading why a provider launches
  nothing"). A server with no elastic
  pool answers empty lists. Both are served whatever the listen address: unlike
  `GET /v1/pools`, which takes no token and is served only on a private address, they take a
  client's token.
- `GetUsage` reads the ended bookings of leases in the usage store and of jobs in the job
  store (see `usage-store.md`) as one listing, oldest end first (then by id, a lease's record
  before a job's with the same end and id), from `from_ms` included to `to_ms` excluded, of one
  host or one job when asked; a job's record carries the job id in `job_id`. A job's record
  carries `cpu_series` (`cpuSeries` over the gateway) when its host's agent reported the job's CPU
  second by second with its result: `granularity_secs` (the seconds each point covers: 1, 2, 4,
  and so on), `points` (the mean CPU of each span in sixteenths of a core, at most 128), `run_usec`
  (the run as the agent measured it) and `partial` (the series misses the start of the run), kept
  as reported; it is absent for a job whose agent reported none, and for a lease's record. It
  carries `memory_series` (`memorySeries`) the same way when the agent reported the job's
  non-file memory second by second (an agent started with `--memory-series`): the same four
  fields and the same bounds, each point the most the job held over its span in MiB rounded up.
  Non-file memory is what the job's control group held that the kernel cannot drop: its
  anonymous memory, the kernel memory the kernel cannot free, its shared memory and tmpfs pages,
  and none of the page cache of the files it read or of its reclaimable slab (on a Mac, the
  physical footprint of its processes). On Linux an agent from this release adds the group's
  pages in swap, which the job still holds, each counted once at its whole size; the listing
  does not say which agent a series came from (the job store's mark of it, which sizing reads,
  is not part of the record), so a series of a job that swapped may or may not include its
  `used.peak_swap_bytes`. On Linux `used.peak_memory_bytes` is the group's `memory.peak`, which counts that page cache too, so
  it can be the larger. A job's record also carries `prediction` (what the placer predicted
  when it placed the job under `--placement-curves shadow` or `on`: the job's CPU and memory
  with the basis of each, the job's kind's CPU curve (`kindCurveMillis` in the CPU part) when
  neither the class nor its target class has a curve and the kind has one, and the host's
  CPU and memory over
  the next 128 seconds and the rest of the sum's horizon),
  `started_at_ms` (`startedAtMs`, when the attempt started) and `class_name` (`className`),
  each absent when the job store did not keep it. A client from
  before the fields skips them. A page holds
  `page_size` records (100 when 0, at most 1000); the filters apply before the page is cut.
  `next_page_token` names the page's last record, its key and which store it came from: the
  next page starts right after it, so no record is read twice or skipped while records are
  written; it is empty on the last page. A token no answer gave is `INVALID_ARGUMENT`
  `invalid-page-token`. A server started with `--usage-off` lists the job store's records
  alone. When either store cannot be read the call is `UNAVAILABLE` `usage-unavailable`.

Over the gateway, a fleet call's `INVALID_ARGUMENT` is 400 `invalid-argument` as for any call,
but the gateway's error table does not name the fleet calls' other refusals yet: `unknown-host`
(`NOT_FOUND`), `host-live`, `host-holds-jobs`, `host-tainted`, `host-cordoned` and
`host-marked` (`FAILED_PRECONDITION`), and `cordon-unsaved`, `taint-unsaved`, `retire-unsaved`,
`store-unavailable` and `usage-unavailable` (`UNAVAILABLE`), each answer 500 `internal`; `js`
calls the service over gRPC and prints the code.

None of the reads takes a write lock, writes a row or counts anything. The hand-written
`GET /v1/hosts` and `GET /v1/pools` routes stay beside these calls with their own bodies.
