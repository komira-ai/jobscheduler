# js_wire

The agent wire, in Mojo (`docs/design/mojo-jobscheduler.md`, step J2): the port of the Rust crate `js-agent-wire`.
It is what a host agent and the server send each other over HTTP/1.1 with JSON:

- the hello, the server's reply to it (a welcome or a refusal), and the protocol range;
- the heartbeat, with its held runs, results, per-job lists and load, and the server's reply with its commands
  (a job start, a job stop, or a command this version does not know);
- the dispatch poll and its reply;
- a job's spec, its run or native body, its root file system, its network, and every limit the wire holds.

Each message type has `decode` (text to value, as the Rust `serde_json::from_str` reads it: an unknown member is
ignored, a known member given twice is refused, an absent `default` member takes its default), `encode` (the
bytes `serde_json::to_string` writes, member for member) and `validate`, which raises a `ValidationError` naming
the field, the rule and the refusal code an operator reads. The package root re-exports what the Rust crate's root
re-exports.

The files of `crates/js-agent-wire/tests/fixtures/wire` hold every message both ways. The Rust tests and
`tests/test_fixtures.mojo` both decode, check and re-encode each one to the same bytes, so the two codecs read and
write one wire.

The examples below are built and run as tests with the package.

## A hello

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_wire import Hello, Phase

var text = String('{"protocol":{"min":1,"max":1},"host_id":"mac-01","pool":"builders","agent_version":"0.1.0","shape":{"cpu_millis":8000,"memory_bytes":17179869184,"gpus":0},"capabilities":{},"gpu_devices":[],"labels":{},"phase":"serving","held":[],"added_later":true}')
var hello = Hello.decode(text)
hello.validate()
assert_equal(hello.host_id, "mac-01")
assert_equal(hello.encode(), '{"protocol":{"min":1,"max":1},"host_id":"mac-01","pool":"builders","agent_version":"0.1.0","shape":{"cpu_millis":8000,"memory_bytes":17179869184,"gpus":0},"capabilities":{},"gpu_devices":[],"labels":{},"phase":"serving","held":[]}')
```

A hello that names a host with a character no host id may hold is refused under its field:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_wire import Hello

var text = String('{"protocol":{"min":1,"max":1},"host_id":"mac/01","pool":"builders","agent_version":"0.1.0","shape":{"cpu_millis":8000,"memory_bytes":17179869184,"gpus":0},"capabilities":{},"gpu_devices":[],"labels":{},"phase":"serving","held":[]}')
var hello = Hello.decode(text)
var refused = String()
try:
    hello.validate()
except e:
    refused = String(e.field) + " " + String(e.code)
assert_equal(refused, "host_id invalid-hello")
```

## Values this version does not know

A newer peer may send a value this version has no name for. Most enums read it as `Unknown`, so the message
around it still reads; a phase reads as `Quarantined`, which takes no work. The values that decide where and how
a job runs (its isolation, its network level, its operating system and architecture) are refused instead: a job
is never run under a value the agent cannot name.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_wire.codec import parse_document
from js_wire import Ack, Isolation, Outcome, Phase

assert_true(Outcome.from_json(parse_document('"evicted"')) == Outcome.Unknown)
assert_true(Ack.from_json(parse_document('"UNKNOWN_LEASE"')) == Ack.Unknown)
assert_true(Phase.parse("rebooting") == Phase.Quarantined)
var refused = String()
try:
    _ = Isolation.from_json(parse_document('"vm"'))
except e:
    refused = String(e)
assert_equal(refused, "unknown variant `vm` for `isolation`")
```

## A heartbeat reply

A command this version cannot read is kept as an unknown command, which the agent skips, and the reply's other
commands still run:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_wire import HeartbeatReply

var reply = HeartbeatReply.decode('{"commands":[{"type":"start_vm_slice","id":"x"},{"type":"job_stop","job_id":"job-1"}],"result_acks":[],"taint_ack":false}')
assert_equal(len(reply.commands), 2)
assert_true(reply.commands[0].is_unknown())
assert_true(reply.commands[1].is_job_stop())
```
