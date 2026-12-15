# jobscheduler

jobscheduler places jobs on hosts by their CPU and memory. A client submits a job to the job service of a server
(`js-lease-server`), which records it as queued, places it on a host whose agent runs it, and keeps its result after it ends.
`js` is the client: one command for each call of the job service, three commands that loop over calls (`job wait`, `job follow`,
`job run`), and `js call`, which makes any call with its request in JSON. This skill says how to connect, how to submit, read,
list and cancel jobs, how to read what `js` prints and the status it exits with, and where each call is described in full.
[Concepts](../../docs/concepts.md) has the model the commands act on: jobs, hosts, pools and clients.

## Connect

Every call needs two flags, which may stand before or after the command:

- `--server URL`: the server's job service, `https://host:port`. Plain `http://` is taken only for the machine itself
  (`localhost`, `127.0.0.0/8`, `::1`): the bearer token never crosses a network in clear.
- `--token-file PATH`: a file holding the bearer token, owned by you, mode 0600 or 0400. The jobs a token submits are its
  client's, and a client reads and cancels only its own jobs; the token of the server's own `--token-file` is the operator
  `default`, which reads and cancels every job.

Two more are optional: `--ca-cert PATH`, a PEM file whose certificates alone are trusted for `https://` (without it, the public
roots built into `js`, never the system's store), and `--json`, which prints each answer as one line of proto3 JSON and each
failure as a JSON object on stderr. `js` reads no environment variable: everything is a flag.

```text
js --server https://jobs.example:7300 --token-file ~/.config/js/token job list
```

The commands each list their flags, with the comment of the field each sets:

```sh
js --help
```

## The commands

| command | the call | what it does |
|---|---|---|
| `js job submit --id ID --spec.image REF --spec.wall-limit-seconds DUR ...` | `SubmitJob` | records a job as queued and prints it |
| `js job get --job-id ID` | `GetJob` | prints the job: its state, its host once placed, its times, why it waits |
| `js job list [--states S ...] [--labels K=V ...]` | `ListJobs` | prints the jobs, a page at a time (`--page-token`) |
| `js job cancel --job-id ID` | `CancelJob` | cancels a job; a second cancel changes nothing |
| `js job result --job-id ID` | `GetResult` | prints the result of an ended job: its exit code and the tails of its output |
| `js job logs --job-id ID` | `GetLogs` | prints the tails of a job's output, or a page of one stream |
| `js job wait --job-id ID` | `GetJob`, `GetResult` | waits for the job to end and exits with a status that says how |
| `js job follow --job-id ID` | `GetLogs` | writes a stream of the job (stdout unless `--stream stderr`) as the job writes it |
| `js job run <the flags of job submit>` | all three | submits, follows both streams, waits, and exits as `job wait` does |
| `js host list`, `js pool list`, `js provider list`, `js usage` | `ListHosts`, `ListPools`, `ListProviders`, `GetUsage` | read the fleet and the bookings that ended |
| `js call PACKAGE.SERVICE/METHOD --request PATH` | any | the call named in full, its request in proto3 JSON from a file or `-` (stdin) |

A field of the request is a flag: its name in kebab case, joined by dots through nested messages (`--spec.needs.cpu-millis 500`).
A repeated field repeats the flag, a map is `--labels KEY=VALUE` repeated, an enum is its value's short name (`--states queued`),
and a field named `*_seconds` takes a duration: `90`, `90s`, `15m` or `2h`. A field no flag can spell (a list of messages, bytes)
is `--<name>-file PATH`, a file of its value in proto3 JSON. Every command also takes `--request PATH` in place of its flags.

## Submit a job

A job names an image pinned by digest (`NAME[:TAG]@sha256:<64 hex>`; a tag alone is refused) and a wall limit above 0, after which
it is stopped. What it needs of a host is `--spec.needs.*`: `cpu-millis`, `memory-bytes`, `gpus` with `gpu-class`, or
`whole-host true`. The server refuses a job no host of any pool could ever run (`no-capable-host`), so a refused job was never
recorded.

Give every submit an id with `--id`. The same id with the same job answers the job the first submit made, in whatever state it is
now, so a submit is safe to send again. Without `--id`, `js` draws an id and prints `js: job id <id>` on stderr before it sends.
When the request was sent and no answer came back, `js` exits 9: the job may exist, and the same command with the same `--id` is
the one safe next step. The same id with another job is refused `job-id-conflict`.

```text
js job submit --id build-1 --spec.image registry.example/app@sha256:<64 hex> --spec.needs.cpu-millis 2000 --spec.wall-limit-seconds 2h
js job wait --job-id build-1
js job result --job-id build-1
```

A cancel of a queued job ends it at once. A cancel of a placed, starting or running job asks its host to stop it: the job shows
`cancel_requested: true` until it ends cancelled.

## Read what js prints

An answer prints as one `path: value` line for each field that is set, in the order the proto declares them: a nested field under
its parent's name with a dot (`job.spec.image`), a list's items by index (`jobs[0].id`), a map's entries by key, an enum as its
short name (`job.state: queued`). A field at its default (0, empty, false) is not printed. With `--json` the answer is the call's
response in proto3 JSON on one line: field names in lower camel case, enums by their full names (`JOB_STATE_QUEUED`) and 64-bit
integers as strings. Times are milliseconds since the Unix epoch.

A failure is one line on stderr, `js: <why>`, or with `--json` `{"error": <kind>, "message": <why>}`, and the exit status says what
kind of failure it is.

## Exit status

| status | meaning |
|---|---|
| 0 | the command succeeded; for `job wait` and `job run`, the job succeeded |
| 1 | the server or the network failed, or the token was refused; for a job command, also a request that was not sent (`not-sent`) |
| 2 | a flag or a file it names is wrong (clap's message on stderr); nothing was sent |
| 3 | refused (`refused`): an unknown job, `job-id-conflict`, `no-capable-host` |
| 4 | the request itself was refused (`rejected`): a field that is not valid, a wall limit of 0 |
| 9 | the request was sent and no answer read (`unconfirmed`): run the same command again, with the same `--id` for a submit |
| 10 to 14 | `job wait`, `job run`: the job failed, was cancelled, timed out, was lost, or failed to start |
| 15 | `job wait`, `job run`: how the job ended could not be told |

A 1 from a network or server failure, a 9 and a 15 are worth a retry, and a retry of a submit keeps its `--id`; a 1 for a refused
token is not. A 2, 3 or 4 is the same answer every time until the command changes.

## Examples

Each example is a transcript of `js` against a job service, one command after another with what it prints: a line `$ js ...` is
the command, a line `2> ...` is what it wrote to stderr, `[exit N]` the status it exited with when that is not 0, and every other
line is stdout. The commands are given with the two flags every call needs, which the transcripts leave out. The build runs every
command against a job service in memory and holds its output to the transcript, so each is what `js` prints.

- [submit-and-read.txt](examples/submit-and-read.txt): submit a job, read it, list the jobs by state, cancel it twice.
- [mistakes.txt](examples/mistakes.txt): an image not pinned by digest (to `job submit` and `job run`), no wall limit, an unknown job, the same id for another
  job, and a flag spelt wrong, each with what `js` says and the status it exits with.
- [json-and-call.txt](examples/json-and-call.txt): `--json`, and `js call` with its request on stdin.

The first submit and what it printed:

```text
$ js job submit --id demo-1 --spec.image registry.example/tools/hello@sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855 --spec.args hello --spec.needs.cpu-millis 500 --spec.needs.memory-bytes 268435456 --spec.wall-limit-seconds 10m
job.id: demo-1
job.spec.job_id: demo-1
job.spec.image: registry.example/tools/hello@sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
job.spec.args[0]: hello
job.spec.needs.cpu_millis: 500
job.spec.needs.memory_bytes: 268435456
job.spec.wall_limit_seconds: 600
job.state: queued
job.times.queued_at_ms: 1798761600000
job.client: default
job.attempt: 1
```

## Every call in full

The site's API reference has a page for each method of `jobscheduler.v1.JobService`, at `/reference/api/JobService/<Method>/`:
its comment from the proto, its `js call` line, its HTTP route, and the fields of its request and its response with their JSON
names and types. The command reference below has the `--help` of every command of `js`, which is where a flag's meaning is.

## Rules

- Configure `js` with flags only; it reads no environment variable, and a token never goes on the command line, only in its file.
- Use `https://` for any server that is not the machine itself.
- Pin every image by digest, give every job a wall limit, and give every submit an `--id`.
- Read the exit status before the output: a nonzero status means stdout holds no answer.
