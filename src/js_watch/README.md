# js_watch

The `js-watch` program in Mojo (`docs/design/mojo-jobscheduler.md`, step J33): the port of the Rust crate `js-watch`. It
watches a scheduler's cloud from outside the lease server: one tick compares the cloud's list of the scheduler's
instances with the machines the server's status page shows, checks that the server's tick time still moves, runs a
periodic sweep for leftovers, and hands the alerts that hold to a webhook. `abort` stops every instance that carries one
scheduler's marks, as a dry run unless it is told to apply.

- `Config`, `ConfigError`, `Settings`: the configuration file, read key by key (a secret is the path of a file).
- `HttpStatus`, `StatusSource`, `Status`, `PoolBeat`, `parse_status`: the lease server's `GET /v1/pools`.
- `CloudView`, `LambdaView`, `Seen`, `Stray`, `StrayKind`: the cloud as the watcher may know it, reads only.
- `Watcher`, `Report`: the tick, the sweep, the alerts and `drive`.
- `abort`, `Target`, `LambdaTarget`, `Plan`, `Outcome`: the abort and the lines it prints.
- `run_with`, `main_program`: the command line, over its arguments, its two streams and the pause it makes.
- `FakeCloud`, `FakeStatus`, `FakeTarget`, `MemoryOutput`, `RecordingSleeper`: what the tests use.

The examples below are built and run as tests with the package.

## A tick

A watcher over a fake cloud, a fake status page and the fake sink. The server's tick time stops moving; at
`stale_after` the sink hears one alert, named for the pool.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_alert import FakeSink
from js_watch import FakeCloud, FakeStatus, PoolBeat, Settings, Status, Watcher

var page = Status()
page.set_beat("gpu", PoolBeat(Optional[UInt64](7), True))
var cloud = FakeCloud()
var status = FakeStatus(page^)
var sink = FakeSink()
var settings = Settings(300_000_000_000, 2, 1_800_000_000_000, 3_600_000_000_000)
var watcher = Watcher(cloud.copy(), status.copy(), sink.copy(), settings)

_ = watcher.tick(0)
watcher.flush()
assert_equal(len(sink.sent()), 0)
_ = watcher.tick(300_000_000_000)
watcher.flush()
assert_equal(len(sink.keys()), 1)
assert_equal(sink.keys()[0], "heartbeat:gpu")
assert_true("300 seconds" in sink.sent()[0].text)
```

## An abort that only prints

`abort` over a target that records its calls: without `apply` it asks for the plan and stops nothing.

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_watch import FakeTarget, Plan, abort, doomed

var plan = Plan()
plan.doomed.append(doomed("i-1", "region-a", Optional[UInt64](129)))
var target = FakeTarget(plan^, List[String]())
var outcome = abort(target, "js", False)

assert_equal(target.calls()[0], "plan")
assert_equal(len(target.calls()), 1)
assert_equal(outcome.stopped, 0)
assert_equal(outcome.lines[1], "would stop i-1 gpu_1x_fake region-a 1.29 USD/h")
assert_equal(outcome.lines[3], "dry run: nothing was stopped; run again with --apply to stop them")
```

## The program over memory

`run_with` is the program: its arguments, two output streams and the pause it makes between ticks. `--help` goes to
standard output and exits 0; a command line it refuses goes to standard error and exits 2.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_watch import MemoryOutput, RecordingSleeper, run_with

var out = MemoryOutput()
var err = MemoryOutput()
var sleeper = RecordingSleeper()
var args = List[String]()
args.append("--help")
assert_equal(run_with(args^, out.copy(), err.copy(), sleeper), 0)
assert_true("abort" in out.text())
assert_equal(err.text(), "")

var none = MemoryOutput()
var usage = MemoryOutput()
assert_equal(run_with(List[String](), none.copy(), usage.copy(), sleeper), 2)
assert_true("Usage" in usage.text())
```

## What differs from the Rust program

`cli_flags` leaves out clap's "tip: a similar argument exists" line on a mistyped flag. Log lines are komira `log`'s, not
`tracing`'s. The cloud and the status page are dialled over IPv4 only; the URL rule still accepts `http://[::1]:8080`,
which nothing can dial.
