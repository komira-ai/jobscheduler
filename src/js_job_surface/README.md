# js_job_surface

The calls of the job service and the command table of `js`, in Mojo (`docs/design/mojo-jobscheduler.md`, D12). The
Rust generator js-job-surface (`crates/js-job-surface`) renders them from the job service's descriptor set, with the
same rules it renders the Rust client and the Rust `js` from (its page `job-surface.md` gives them): `calls()` in
`calls.mojo` and `commands()` in `commands.mojo`, values of the types of `table.mojo`. Pure: it reads no clock and
opens no socket.

## The calls

Each call of `jobscheduler.v1.JobService`, in the definition's order, with the gRPC path a client sends it to, its
messages, and the request field it is idempotent on, if any:

<!-- mojo-hidden from std.testing import assert_equal, assert_false -->
```mojo
from js_job_surface import calls

var table = calls()
assert_equal(table[0].rpc, "SubmitJob")
assert_equal(table[0].path, "/jobscheduler.v1.JobService/SubmitJob")
assert_equal(table[0].request, "jobscheduler.v1.SubmitJobRequest")
assert_equal(table[0].retry_key.value()[1], "job_id")
assert_false(Bool(table[1].retry_key))
```

## The commands

One command of `js` per call, with one flag per leaf of the request:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_job_surface import Kind, commands

var table = commands()
var get = table[1].copy()
assert_equal(get.path[0], "job")
assert_equal(get.path[1], "get")
assert_equal(get.flags[0].name, "job-id")
assert_equal(get.flags[0].kind.code, Kind.TEXT)
assert_true(get.flags[0].required)
```

## Build files

`BUCK` builds the package with komira's `mojo_library` from the hand-written `table.mojo` and `__init__.mojo` and
from the two tables, which are build outputs and not files of this directory: `//crates/js-job-surface:mojo_tables`
runs js-job-surface's command `js-job-surface-mojo` over the job service's descriptor set
(`//crates/js-proto:proto_descriptors`, the set the Rust builds read) and writes `calls.mojo` and `commands.mojo`,
which the package is compiled from. A change to the `.proto` files or to the generator reaches the tables in the
same build; there is nothing to regenerate. To read them, build that target
(`buck2 build //crates/js-job-surface:mojo_tables --show-output`), or run `cargo xtask gen-job-surface --out <dir>`,
which writes the same two files with the Rust ones.

The root `BUCK`'s `//:mojo`, which the farm lane builds (`docs/farm.md`), names the package.
`buck2 build //src/js_job_surface:js_job_surface` runs every test of `tests/` and the examples above, and makes the
package only when they all pass. `coverage_held` holds the line coverage of `table.mojo`, the one hand-written
module, at komira's 99% target; the two tables open with komira's mark of a generated file, and komira's coverage
leaves them out.
