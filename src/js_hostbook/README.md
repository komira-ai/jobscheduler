# js_hostbook

The host table of jobscheduler, in Mojo (`docs/design/mojo-jobscheduler.md`, sections 1.2 and 2.2): the port of the Rust
crate `js-provider`, renamed by the design. It keeps `HostBook`, the table of hosts a server lists (which hosts are
listed, their shapes and their memory rules), which the registry of self-registered hosts reads; and `StartAck` and
`Observed`, what a table answers about a lease. `Candidate`, `HostCapacity`, `RefusalCode` and `StartSpec` are
re-exported from `js_types`, as the Rust crate does. The booking calls of the Rust table (`start_where`, `start_by`,
`start_over`, `seat`, `stop`) are not ported: no server code calls them. It is pure: it reads no clock and opens no
socket.

The examples below are built and run as tests with the package.

## Listing hosts

<!-- mojo-hidden from std.testing import assert_true, assert_false, assert_equal -->
```mojo
from js_hostbook import HostBook
from js_types import HostId, MemoryHeadroom, MemoryPercent, Resources, Shape, TextMap

var book = HostBook()
var offered = Shape.new(Resources.new(4000, UInt64(8) << 30, 0, Optional[String]()), TextMap())
book.insert_host(HostId.new("b"), offered.copy())
book.insert_host_with(HostId.new("a"), offered.copy(), MemoryHeadroom.new(UInt64(10) << 30, MemoryPercent.new(80)))
assert_true(book.contains(HostId.new("a")))
assert_true(book.shape_of(HostId.new("b")).value() == offered)
var listed = book.hosts()
assert_equal(len(listed), 2)
assert_true(listed[0].host == HostId.new("a"))
assert_true(book.remove_free(HostId.new("a")))
assert_false(book.contains(HostId.new("a")))
```

## What a table answers

Only an explicit absence frees a booking.

<!-- mojo-hidden from std.testing import assert_true, assert_false -->
```mojo
from js_hostbook import Observed, StartAck
from js_types import HostId, RefusalCode

assert_true(Observed.Absent().frees_booking())
assert_false(Observed.Unknown().frees_booking())
assert_true(StartAck.Refused(RefusalCode.NoCapacity).is_refused())
assert_true(StartAck.Started(HostId.new("a")).host().value() == HostId.new("a"))
```
