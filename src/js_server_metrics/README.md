# js_server_metrics

What the server's `/metrics` counts, in Mojo (`docs/design/mojo-jobscheduler.md`, step J32): the port of the `Recorder` and
the `MetricsSink` calls of `crates/js-lease-server/src/metrics.rs`, and of the text helpers, the histograms, the process
figures, the server's own work and the build of its `metrics/` directory. The text is the Prometheus text format, version
0.0.4, with the names, labels, help and order of the Rust server's (its golden, `src/metrics/golden.prom`, is the test).

The package sits low, on `js_types` and komira alone, so that the job service, the agent service, the scaler's shell, the
callback delivery and the server's passes can each count into a `Recorder` without depending on the server. An event is told
in the words the text uses (a start failure by its code, an ended job by its state and reason, a duration in nanoseconds);
the caller, which knows its own types, does the naming. The snapshot a scrape reads, the families written from it (the jobs,
the hosts, the placement, the curve mode, the memory shadow) and the route are in `js_server`.

A `Recorder` is a handle: a copy counts into the same counters, under a komira `SpinMutex` held for a few integer updates.
Every map keyed by a name from outside (a host, a pool, a route) holds at most 1024 keys, so the text of a long-running server
does not grow without bound. A duration histogram keeps its sum in whole microseconds and compares a bucket as integers, and a
seconds figure is written as Rust's `Duration::as_secs_f64` writes it.

| Module | What it holds |
|---|---|
| `js_server_metrics.recorder` | `Recorder`: every event of `MetricsSink`, `take_oldest_queued`, `write` (the recorder's families in the order of a scrape), `code_label` |
| `js_server_metrics.kinds` | `RetryOutcome`, `StreakChange`, `SubmitPhase`, `AgentRoute`, `PlacementPass`, `TablesFrom`, `PlacedClass`, `MemoryEnd` |
| `js_server_metrics.histogram` | `Histogram`, `Bound` and the bounds of each family |
| `js_server_metrics.text` | `family`, `counter`, `sample`, `label`, `pair`, `seconds_ns`, `seconds_us`, `decimal` |
| `js_server_metrics.tally` | `Tally`: counts by a key of one or two texts, sorted and bounded |
| `js_server_metrics.process` | `Process`, `Reading`, `write_process`: the four process families over a procfs root |
| `js_server_metrics.work` | `Work`, `write_work`: the server's own work and the store's |
| `js_server_metrics.build` | `Build`, `write_build`: `js_build_info` |
| `js_server_metrics.help` | the HELP text of each family, as constants |
| `js_server_metrics.testing` | the events of the known fixture and the procfs the tests write |

The examples below are built and run as tests with the package.

## Counting events

<!-- mojo-hidden from std.testing import assert_true -->
```mojo
from js_server_metrics import PlacedClass, Recorder

var recorder = Recorder()
var copy = recorder.copy()
copy.job_placed_as(2_000_000_000, PlacedClass.Release)
copy.job_lost()
var text = String()
recorder.write(text)
assert_true("\njs_job_placements_total 1\n" in text)
assert_true("\njs_jobs_lost_total 1\n" in text)
assert_true('\njs_queue_wait_release_seconds_bucket{le="5"} 1\n' in text)
```

## A duration as the text writes it

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_server_metrics import decimal, seconds_ns, seconds_us

assert_equal(seconds_ns(90_064_000_000), "90.064")
assert_equal(seconds_us(3_080_000), "3.08")
assert_equal(decimal(2500), "2.5")
```
