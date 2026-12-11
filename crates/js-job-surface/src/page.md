# The generated job commands and client

The job service is one protobuf `service`, `jobscheduler.v1.JobService`, in
`crates/js-proto/proto/jobscheduler/v1/` (design section 3.6). Two pieces of client code are
generated from it, so a call added to the definition appears in both with no hand-written
code:

- `client.rs`: one method of `js_client::jobs::JobClient` per call, taking and returning the
  messages of `js-proto`.
- `cli.rs`: `SURFACE`, the table of the `js` job commands (the words of each command, one flag
  per request field, the call), and `dispatch`, which sends a request through the client.

Both are rendered by js-job-surface (`crates/js-job-surface`) from the descriptor set js-proto
builds, when js-client and js-cli are built: the build script of each (`build.rs`) writes them,
and this page as `job-surface.md`, into the build's output directory (`OUT_DIR`), and the crate
includes its file from there. Neither is in the source tree, so neither can fall behind the
definition. To read them, `cargo xtask gen-job-surface --out target/job-surface` writes the
same files and the two Mojo tables below into a directory outside the source tree;
js-job-surface refuses an output directory inside it (but below `target` or `buck-out`). The hand-written parts are
the connection and the classification of failures in js-client (`jobs/mod.rs`, `jobs/wire.rs`,
`jobs/error.rs`), its reading of a submit's answer for a retry policy or callback the server
dropped (`jobs/dropped.rs`: `dropped_policies`), and the interpreter in js-cli (`jobs/mod.rs`, `jobs/text.rs`), which builds
the commands from the table and names no call.

The same calls and the same command table are rendered as Mojo, for the Mojo client and `js`
(design D12): `calls.mojo` (`calls()`, per call its name, its gRPC path, its request and
response, whether it streams, its idempotency and its retry key) and `commands.mojo`
(`commands()`, the table of `cli.rs` as values of the Mojo package `js_job_surface`). The Mojo
build cannot run the generator, so these two are committed, in
`src/js_job_surface/js_job_surface/`, and js-job-surface's test `mojo_tables_are_fresh` fails
while either differs from what the generator renders from js-proto's descriptor set. After a
change to the definition, regenerate them with
`cargo xtask gen-job-surface --out target/job-surface` and copy `calls.mojo` and
`commands.mojo` from there into that directory; the failing test also prints each file it
expected, as one quoted Rust string.

Three commands are written by hand because each is a loop over several calls, not one call:
`js job wait` (reads the job until it has ended and exits with a status that says how),
`js job follow` (writes a stream of the job's output to its end) and `js job run` (submits,
follows both streams, waits, and cancels on a signal). Their loops are js-client's
(`jobs/loops.rs`: `wait_for_terminal`, `follow_logs`, `submit_retrying`, over the `JobCalls`
trait and an injected `Waiter`); js-cli's `jobs/wait.rs`, `jobs/follow.rs` and `jobs/run.rs`
read their flags, print, and map the job's end to the exit status. `job run` takes the
flags of `job submit` from the table, so a field added to `SubmitJobRequest` is a flag of
both. Their help is held to goldens beside the generated commands'.

## `js call` and `--request`

`js call PACKAGE.SERVICE/METHOD --request PATH` makes one call of the job service named in
full, with its whole request as one JSON object in proto3 JSON, read from the file `PATH` or
from standard input when `PATH` is `-`, and prints each answer on stdout as one JSON object on
one line and nothing else:

```text
echo '{"jobId": "j-1"}' \
  | js --server https://jobs.example:7300 --token-file js.token --json \
      call jobscheduler.v1.JobService/GetJob --request -
```

It connects with the same global flags, client and token as every other `js` command, and
exits as they do: 2 when the name is not a call of the service or the request is not the
call's request message in JSON (nothing is sent), 1, 3 or 4 as a job command's failures, and 9
when the request was sent and no answer was read (`unconfirmed`). The request is sent as read;
`js call` draws no id.

Every generated command, and `js job run`, also takes `--request PATH` in place of its own
flags (`js job get --request -`); only `--id` of `job submit` and `job run` may join it, and
replaces the request's id, so after a lost answer the same command with the `--id` it names
sends the same job again (with `--request -`, pipe the same request in again). The flag is added by the interpreter (`src/jobs/call.rs` of
js-cli) to each command it builds from the table, so neither the generated files nor
the generator change for it, and a call added to the definition takes
`--request` and is a name `js call` accepts with no hand-written code. The rules in full are in
the crate docs of js-cli ("`js call` and `--request`").

## Adding a call

1. Add the `rpc` and its messages to the `.proto` files, under the evolution rule in the
   header of `service.proto`, with a comment on the call and on every field: the comments
   become the client's documentation and the commands' help.
2. Build js-cli: its build renders the command and the client's method. To read what it
   renders:

   ```text
   cargo xtask gen-job-surface --out target/job-surface
   ```

3. Move the goldens the change moves (the help texts under
   `crates/js-cli/tests/cli/goldens/job_help/` and `job_surface.json`), and add the call's
   server side. When the server starts serving a call, add it to
   `js_lease_server::SERVED_CALLS` (`crates/js-lease-server/src/job_api/wiring.rs`, whose test
   fails when the list and what the server serves differ, and another when it leaves out a
   call of the service). Name the call's route in the route list of `docs/http-gateway.md`.

`docs/http-gateway.md` is hand-written: no generator writes any of it.
`cargo test -p xtask --test gateway_page` fails when the route list of its `Routes` section
leaves out a route of `js_api_gateway::ROUTES` (which the gateway's build reads from the
`google.api.http` options) or names one the gateway does not have.
`cargo test -p xtask --test generated_files` fails when a generated file is checked in (a file
that carries a marker generators write, outside the exclusions it lists, each with its reason)
or when a file this generator renders is in the tree again.

`cargo test -p xtask --test doc_refs` checks the other direction for the operator docs: every
`js` command, with its flags, in `docs/runbooks/*.md`, and every `/v1/` route there and in
`docs/http-gateway.md`, must exist in the command tree of `js` (`js_cli::command()`) or among
the gateway's and the lease server's routes; it fails naming the file, line and word.

## The rules

How a call becomes a command and a field a flag is in the crate docs of js-cli ("Job
commands") and of `xtask::job_surface::cli`. In short: a call is a verb and a noun
(`ListHosts` is `js host list`); a request's one singular scalar field, when it has exactly
one, is its subject and its flag is required (`GetJob` is `js job get --job-id ID`); every leaf
field is a flag named by its path (`--spec.needs.cpu-millis`); a field the flags cannot spell is
read from a file of proto3 JSON (`--spec.ports-file`).

A job's file system beyond its image (`docs/design/job-rootfs.md`) is three such lists:
`--spec.layers-file`, `--spec.mounts-file` and `--spec.host-ports-file`. Each file holds the
list as proto3 JSON: a source is the one member of its `oneof` that is set, by its JSON name,
and an enum value is its full name. For example, a mounts file

```json
[
  {"hostPath": "/srv/trees/src", "target": "/work", "mode": "MOUNT_MODE_COPY_ON_WRITE"},
  {"hostPath": "/srv/cache", "target": "/work/cache", "mode": "MOUNT_MODE_READ_WRITE",
   "subPath": "v2", "noExec": true}
]
```

and a host-ports file `[{"hostPort": 7070, "containerPort": 7171}]`. The job a submit answers
with (`Job.spec`) holds every default spelled out (`MOUNT_MODE_READ_ONLY`,
`MOUNT_PROPAGATION_PRIVATE`, `PORT_PROTOCOL_TCP`, a `containerPort` equal to the `hostPort`),
so a client can check that the server kept each list it sent.

A native job on a Mac (`os` macos, or `sandbox-exec`, with an image, and no layers or host
port at a job port of its own) may ask for two things beyond its network level, both off by
default: `--spec.native.unix-sockets true` binds and connects Unix sockets below its own run
directory, and `--spec.native.local-mounts true` mounts a file system (an NFS export served from
the host's loopback, a disk image attached with `hdiutil`) at a directory below the run
directory, which is unmounted when the run ends. A job that does not run natively and sets either
is refused naming `spec.native`. The job requires the capability `unix-sockets` or `local-mounts`,
and is placed and started only on a host that reports it. The job a submit answers with shows
`spec.native`.

A layer or a mount may also come from a node-local provider the host's operator named
(`docs/design/mount-providers.md`): its source is a `provider` member holding the provider's
name (1 to 32 bytes of `a-z`, `0-9` and `-`, the first a letter) and a `ref` (1 to 1024 bytes,
no control character) that only the provider reads. A layers file with one such layer is

```json
[{"provider": {"provider": "tierstore", "ref": "<key of the manifest object>"}}]
```

and a mount from the same provider is
`{"provider": {"provider": "tierstore", "ref": "<key>"}, "target": "/work/in"}`. The job then
requires the capability `mount-provider.tierstore`, one per distinct provider it names: a submit
is refused `no-capable-host` when no registered host reports it and no machine provider may
launch one, and the job is placed and started only on a host that reports it. A refusal of the
name or the ref names the field (`field: spec.layers[0].provider.ref`) and never repeats its
value; the ref is not secret, since every read of the job returns it.

On a Mac (a native job) a provider's mount must be `READ_ONLY`: every job that names the tree is given the same
directory of the provider's mount, so a read-write one is refused `input-not-allowed` when the start is admitted. The
job sees it as a link at its target to the directory the provider answered. Below the agent's trees root (tierstore's
one mount of the Mac) the mount must also set `no_exec` and be a tree the provider answered for the job's own run, or
the start is refused `input-not-allowed`, and the job can read only its own trees there; a job with no tree reads
nothing there. A layer from a provider is refused there as every layer is.

The subject rule has one limit: a request whose one singular scalar field is really optional
gets a required flag. The fix is to mark the field `optional` in the definition, which is
additive.

One entry is held by the generator and not read from the definition:
`xtask::job_surface::surface::RETRY_KEYS` says that `SubmitJob` is idempotent on
`spec.job_id` (design section 5.3 says so in words; the definition has no option for it). Its
flag is `--id`, and `js` draws a random id when it is not given, so that a submit whose answer
was lost can be run again as it was. Reading the job service fails when the call or the field
is gone, so the entry cannot fall out of date unnoticed; an additive option in the definition
would replace it.

The id that key names is 1 to 100 bytes of letters, digits, `.`, `_` and `-` (a build
target's key of 64 hex digits, a separator and a platform suffix fits). A submit with another
id is refused `INVALID_ARGUMENT` with the text `field: spec.jobId: <fault>`, where the fault
is `has a byte other than a letter, a digit, '.', '_' or '-' at offset N` (the offset, in
bytes counted from 0, of the first such byte, judged before the length) or `is N bytes, more
than 100`; the text never holds the id, and `js` shows it after `rejected: `. Over HTTP
the gateway checks the id first and answers 400 `invalid-argument` with the same text after
`spec.jobId: ` as its `field`. A read, cancel or log call with a bad id is refused as before,
`field: jobId`, with no offset.

Submitting an id twice is one job. While the first is queued or running, a submit with the same
id and the same job (every field but the priority) answers that same job, so the work runs
once; after it ended, the submit answers the ended job in its recorded state, and `GetResult`
returns the same result to every caller that reads it. The same id with a different job is
refused `job-id-conflict`. A job whose id is over 63 bytes has no live logs: the log store's
object layout takes ids of at most 63 bytes (its attempt segment is 64 hex digits and must
never be a job id), so the server builds the job no log sink and `GetLogs` answers
`no-live-logs`; the job itself runs and ends as any other. A server released before ids over
63 bytes reads a stored job whose id is longer as no job (its rows do not decode there), so a
server is rolled back past this only once no such job is kept.
