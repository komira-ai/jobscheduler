# js_whole

The pure rules of whole-node placement, in Mojo (`docs/design/mojo-jobscheduler.md`, section 2.3): the port of the
Rust crate `js-whole`, one module for each Rust file. It is pure: it reads no clock, sleeps nowhere and opens no
socket; every time is an argument, in milliseconds. A Rust `usize` is a `UInt64` and a Rust `Option` is an
`Optional`.

The examples below are built and run as tests with the package.

## The cost of draining a host

`drain_cost` orders the hosts a reservation may drain: the earliest tail first (`tail` is the latest end of a
host's leases, an estimate cut to its max wall), then the fewest leases, the earlier provider and the lowest id. A
host with a lease that has neither an estimate nor a bound ranks last. `fits_in_tail` says whether work may start
on a reserved host and end, with a margin, before the tail.

<!-- mojo-hidden from std.testing import assert_equal, assert_true, assert_false -->
```mojo
from js_whole.cost import HostLoad, drain_cost, fits_in_tail, tail

var busy_bounds = List[UInt64]()
busy_bounds.append(900)
var quick_bounds = List[UInt64]()
quick_bounds.append(300)
var hosts = List[HostLoad]()
hosts.append(HostLoad("busy", 1, busy_bounds.copy(), List[Optional[UInt64]](), 0))
hosts.append(HostLoad("quick", 1, quick_bounds.copy(), List[Optional[UInt64]](), 0))
var order = drain_cost(hosts, 100)
assert_equal(order[0].id, "quick")
assert_equal(order[0].wait_ms, UInt64(200))
assert_equal(order[1].id, "busy")
assert_true(tail(hosts[0]).value() == 900)
assert_true(fits_in_tail(100, Optional[UInt64](500), Optional[UInt64](900), 60))
assert_false(fits_in_tail(100, Optional[UInt64](), Optional[UInt64](900), 60))
```

## The caps

`may_reserve` says whether a reservation may start, or which cap blocks it first (an absent answer is "may
start"); `ceiling` is the most hosts that may be whole; `ceiling_excess` names the reservations to drop, newest
first, when the ceiling falls; `last_capable_blocks` keeps the last capable host of an older ordinary request.

<!-- mojo-hidden from std.testing import assert_equal, assert_true, assert_false -->
```mojo
from js_whole.caps import (
    Blocked,
    Counts,
    Limits,
    Mark,
    ceiling,
    ceiling_excess,
    may_reserve,
)

assert_equal(ceiling(Optional[UInt64](10), 4, 1), UInt64(3))
var limits = Limits(Optional[UInt64](10), 4, 1, 2, Optional[UInt64]())
var blocked = may_reserve(Counts(3, 0, 0), limits)
assert_true(blocked.value() == Blocked.KeepForOrdinary())
assert_false(Bool(may_reserve(Counts(2, 0, 0), limits)))

var marks = List[Mark]()
marks.append(Mark.Reserved("r1", 10))
marks.append(Mark.Reserved("r2", 20))
marks.append(Mark.Held("h", 1))
var drop = ceiling_excess(marks, 2)
assert_equal(len(drop), 1)
assert_equal(drop[0], "r2")
```

## The pool settings

`WholeNodeConfig.dedicated` and `.mixed` give the defaults of the design's table; `zero_key` names the first
setting that is zero where zero is meaningless.

<!-- mojo-hidden from std.testing import assert_equal, assert_false -->
```mojo
from js_whole import WholeNodeConfig

var cfg = WholeNodeConfig.mixed(3)
assert_equal(cfg.keep_for_ordinary, UInt64(1))
assert_equal(cfg.deadline_for_wall(1_000), UInt64(1_000))
assert_false(Bool(cfg.zero_key()))
cfg.max_replace = 0
assert_equal(cfg.zero_key().value(), "max_replace")
```
