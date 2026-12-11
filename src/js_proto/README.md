# js_proto

The messages and enums of the job service (`jobscheduler.v1`) and of the mount-provider protocol
(`jobscheduler.provider.v1`), in Mojo (`docs/design/mojo-jobscheduler.md`, step J3). They are generated from the
`.proto` files the Rust crate js-proto compiles (`crates/js-proto/proto`), so both languages read one schema, by
komira's protoc plugin, and conform to komira's `proto_codec`: `encode_proto` and `decode_proto` give the protobuf
binary form. One module per `.proto` file: `job`, `fleet`, `usage`, `service` and `provider`. The services
themselves are not generated: the Mojo job client is written over komira's gRPC client with the call table of
`js_job_surface`, as the Rust client is.

## A request on the wire

A request encodes to the bytes a Rust client sends for it, and decodes back:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from proto_codec import decode_proto, encode_proto
from js_proto.service import GetJobRequest

var bytes = encode_proto(GetJobRequest(String("job-1")))
assert_equal(bytes, [0x0A, 0x05, 0x6A, 0x6F, 0x62, 0x2D, 0x31])
assert_equal(decode_proto[GetJobRequest](bytes^).job_id, "job-1")
```

A field with presence (`optional`, or a message) is an `Optional`, and an enum is its value's number:

<!-- mojo-hidden from std.testing import assert_equal, assert_false -->
```mojo
from proto_codec import decode_proto, encode_proto

from js_proto.service import GetLogsRequest, LogStream

var request = GetLogsRequest(
    String("job-1"),
    LogStream(LogStream.LOG_STREAM_STDOUT),
    Optional[UInt64](),
    Optional[UInt32](4096),
    Optional[Bool](),
    Optional[UInt32](),
)
var read = decode_proto[GetLogsRequest](encode_proto(request))
assert_equal(read.stream.value, LogStream.LOG_STREAM_STDOUT)
assert_equal(read.max_bytes.value(), UInt32(4096))
assert_false(Bool(read.from_offset))
```

## Where the bytes differ from prost's

Both encoders write the same bytes when every field without presence of its own is set (`tests/` holds this
against the Rust goldens of `crates/js-proto/tests/golden`). They differ, and each reads the other's bytes as the same
message, in four ways: `proto_codec` writes a field without presence at its default (prost leaves it out), writes a
repeated number or enum one element at a time (prost packs them), writes a map's entries in the order it holds them
with key and value always (prost in key order, without a default key or value), and writes a `oneof` after the
message's other fields (prost in field-number order).

## Build files

`BUCK` declares the package with `js_proto_library` (`defs.bzl`), which runs komira's Mojo proto toolchain
(`toolchains/BUCK`, whose plugin is the program of `crates/js-mojo-protoc`) over `//crates/js-proto:proto` with
`messages_only=true`. The generated files are committed in `generated/js_proto/`; `:js_proto_fresh` holds them to the
generator byte for byte, and the package is not built while they differ. After a change to a `.proto` file,
regenerate them with

    buck2 run komira//tools/build/gen:regen -- jobscheduler//src/js_proto:js_proto

(the check's message, komira's, spells the command `./buck2`, komira's own launcher; here it is the `buck2` of
`docs/farm.md`).

`buck2 build //src/js_proto:js_proto` runs every test of `tests/` and the examples above, and makes the package only
when they all pass. Every source of the package is generated and opens with komira's mark of a generated file, so
komira's coverage measures nothing of it and the package holds no `coverage_held`.
