# MCP server

`js-mcp` lets an agent, such as Claude Code, call the job service as MCP tools. It is buildrules' protomcp with a catalog made
from the job service's protos, and it runs each call through `js` on your machine, with the address and the client token file
you give it: the server holds no credential, and every setting it has is a flag.

## What an agent can call

Each method of `jobscheduler.v1.JobService` that the protos class as a read or a write is one tool, named `job_service_<method>`
in snake case: `GetJob` is `job_service_get_job`. An agent calls `job_service_get_job` with `{"jobId":"<id>"}`; in Claude Code
the full name is `mcp__jobscheduler__job_service_get_job`. A tool's arguments are its method's request in proto3 JSON, checked
against the request's JSON Schema before anything runs, and its result is the job service's answer.

- A read changes nothing, and is listed by default: `GetJob`, `ListJobs`, `GetResult`, `ListHosts`, `ListPools`,
  `ListProviders` and `GetUsage`.
- A write is listed, and may be called, only when the server is started with `--allow-writes`: `CancelJob`, `CordonHost` and
  `UncordonHost`.
- `SubmitJob`, `GetLogs` (a call held open while it waits for new bytes), `ClearHostTaint` and `RetireHost` are never tools. The
  test `crates/js-proto/tests/mcp_access.rs` holds the class of every method.

The server's first line on stderr says how many tools it lists, and whether the writes are among them. Started with no request on
its standard input, it says that line and ends; here is the part of it after the counts, without and with `--allow-writes` (a server
that refuses to start says why on that line instead, and the block prints it whole). Installed, `js-mcp` reads its catalog from
`js-mcp.catalog.json` beside it; this block names the catalog the build made with `--catalog`:

```sh
bin=$(command -v js-mcp)
catalog="${bin%/*}/js-mcp.catalog.json"
started=$(js-mcp serve --catalog "$catalog" --call js < /dev/null 2>&1) || true
echo "${started##*tools listed, }"
started=$(js-mcp serve --catalog "$catalog" --call js --allow-writes < /dev/null 2>&1) || true
echo "${started##*tools listed, }"
```

```output
write tools left out (no --allow-writes)
write tools served (--allow-writes)
```

When a session opens, the server hands the agent a page of instructions, `docs/mcp-instructions.md` (`[api.mcp]` of
`docs/docs.toml`): what the tools are, to start from a read, and what a failed call means.

## Build it

`js-mcp` is not in a release: build it from a checkout with Buck2, on the farm as every target of this repository.

```sh no_run
buck2 build //:js_mcp --show-output
```

The target makes two files side by side: the program, `js-mcp`, and its catalog, `js-mcp.catalog.json`. Copy both into a
directory on your PATH. The program reads the catalog named after itself, beside itself, so the two keep their names and stay
together. `js` must be on your PATH too.

## Set it up

`js` reads no settings file and no environment variable: the server hands it the job service's address and your client token
file as flags, with `--call-arg`, which puts a word before each call's own. Add the server with Claude Code's own command, which
keeps the address in your own settings, not in the repository:

```sh no_run
claude mcp add jobscheduler -- js-mcp serve --call js --call-arg=--server=https://js.example.com:8443 --call-arg=--token-file=/path/to/client-token
```

or name it in a `.mcp.json` of your own, with your address and token file in place of these:

```json
{
  "mcpServers": {
    "jobscheduler": {
      "type": "stdio",
      "command": "js-mcp",
      "args": [
        "serve",
        "--call",
        "js",
        "--call-arg=--server=https://js.example.com:8443",
        "--call-arg=--token-file=/path/to/client-token"
      ]
    }
  }
}
```

The token file is the one `js --token-file` takes ([the client](install.md) says what it holds): a file owned by you, mode 0600 or
0400. For a server whose certificate a public authority did not issue, add `--call-arg=--ca-cert=<file>` as well. To let the agent
make writes too, add `--allow-writes` to the arguments; each write tool is then listed with MCP's hint that it may change state.

```json
{
  "mcpServers": {
    "jobscheduler": {
      "type": "stdio",
      "command": "js-mcp",
      "args": [
        "serve",
        "--call",
        "js",
        "--call-arg=--server=https://js.example.com:8443",
        "--call-arg=--token-file=/path/to/client-token",
        "--allow-writes"
      ]
    }
  }
}
```

## What a call runs

A call whose arguments fit the input schema runs `js` with the `--call-arg` values first and then
`call jobscheduler.v1.JobService/<Method> --request - --json`; for `job_service_get_job` that is
`js --server=... --token-file=... call jobscheduler.v1.JobService/GetJob --request - --json`,
with the arguments on its standard input and an environment of `HOME` alone: no PATH, no token and no other variable of the
server's reaches it. `js` reads the token file, makes the call and prints the answer, which the agent gets
whole. A call that fails gets one fixed sentence with `js`'s exit status, never `js`'s own output: 1, the job service could not be
reached; 2, the request was wrong; 3, the job service refused it; 4, the job service found it invalid; 9, the request was sent
and no answer was read. `js-mcp serve` also takes `--timeout-secs` (30 seconds by default), `--max-output-bytes` and
`--max-concurrent`; buildrules' tools/docs/README.md says each.

The server speaks MCP over its standard input and output, in the current revision of the protocol (each request names it) and in
the two before it (a session opened by `initialize`).

The docs build tests all of this on every change: `//:mcp_examples` starts the server of [the example file](examples/mcp.json) the
way it names it, with its address and token file those of a stand-in job service of the test's own on the loopback, over the real
`js`, and runs the cases and the protocol sessions of `crates/js-docs/tests/bin/mcp.rs`.
