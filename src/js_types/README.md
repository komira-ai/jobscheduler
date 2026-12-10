# js_types

The plain data of jobscheduler, in Mojo (`docs/design/mojo-jobscheduler.md`, section 2.3): the port of the Rust
crate `js-types`, written step by step in the order of that page's section 6.2. It is pure: it reads no clock and
opens no socket. Today it holds what a build's `--version --json` prints, read with komira's `json` package.

## A build's `--version --json`

`Version.parse` reads the bytes a binary printed, as the Rust `js_types::sched::Version::parse` does: at most
`VERSION_CAP` (4096) bytes, one JSON object with the fields a build reports. A field it does not name is ignored,
so a newer build may add one, and an optional field a build before it did not print is empty.

<!-- mojo-hidden from std.testing import assert_equal, assert_false -->
```mojo
from js_types import Version

var text = String('{"commit":"0123456789ab","min_protocol":3,"profile":"release","protocol":4,"state_schema":7,"version":"0.1.0","added_later":true}')
var bytes = List[UInt8]()
bytes.extend(Span(text.as_bytes()))
var build = Version.parse(bytes)
assert_equal(build.protocol, UInt64(4))
assert_equal(build.version, "0.1.0")
assert_false(Bool(build.seq))
build.check("0123456789abcdef0123456789abcdef01234567")
```

A report the Rust reader would refuse is refused, with the code word an operator or a record reads and the
reason:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_types import Version

var text = String('{"commit":"0123456789ab","min_protocol":3,"profile":"release","protocol":4,"protocol":4,"state_schema":7,"version":"0.1.0"}')
var bytes = List[UInt8]()
bytes.extend(Span(text.as_bytes()))
var code = String()
var message = String()
try:
    _ = Version.parse(bytes)
except e:
    code = e.code
    message = e.message
assert_equal(code, "version-unreadable")
assert_equal(message, "it printed no JSON object of the fields a build reports: duplicate field `protocol`")
```

An installer takes a component only when it declares no version number past the ones the installer understands:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_types import Supported, understood

var installer = Supported(UInt64(2), UInt64(2), UInt64(4))
understood(installer, Supported(UInt64(2), UInt64(1), UInt64(4)))
var refusal = String()
try:
    understood(installer, Supported(UInt64(2), UInt64(2), UInt64(5)))
except e:
    refusal = String(e)
assert_equal(refusal, "state_schema 5; this installer understands up to 4")
```

## Build files

`BUCK` builds the package with komira's `mojo_library`; komira is the git external cell `komira` (`.buckconfig`),
and the root `BUCK`'s `//:mojo`, which the farm lane builds (`docs/farm.md`), names it.
`buck2 build //src/js_types:js_types` runs every test of `tests/` and the examples above, and makes the package only
when they all pass. `coverage_held` holds its line coverage at komira's 99% target.
