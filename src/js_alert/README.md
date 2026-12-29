# js_alert

Where an alert goes, in Mojo (`docs/design/mojo-jobscheduler.md`, step J33): the port of the Rust crate `js-alert`, which
`js_watch` and, later, the lease server use.

- `Alert`, `SinkError`, `AlertSink` (the trait: `send(mut self, alert) raises SinkError`) and `FakeSink`, a recording sink
  that refuses on demand. A copy of a `FakeSink` shares what it keeps.
- `Said`, the dedupe, with time as an input (`UInt64` nanoseconds): `consider(now, found)` returns the alerts to send,
  `delivered` and `refused` say how a send went. `RETRY_BASE_NS` (5 s) and `RETRY_CAP_NS` (600 s) bound the doubling
  wait after a refusal. (Rust's `pass` is `consider`: `pass` is a keyword of Mojo.)
- `Notifier`, `Said` plus a bounded queue (the oldest alert is dropped, counted, and answered as refused). It is a handle:
  a copy shares the queue. `observe` queues what is due and never waits on the sink; the delivery is a loop the caller
  runs: `deliver_one` and `deliver_all` on its own thread, or `run_delivery` on a thread of komira's `fork_join`, ended
  by `close`; `wait_idle` waits until everything queued has been answered. The Rust `Notifier` starts a detached
  thread; komira has no detached thread, so the program owns the thread and the notifier is its queue.
- `Plain`, `UrlError`, `check` and `is_loopback_authority`: the URL rule of the webhook and the watcher. A refusal never
  repeats the URL.
- `http_status`: the status of one call, the body never read.
- `http_call`, `Header`, `HttpAnswer`, `TransportError`: one HTTP call on komira's `http_client`, a fresh client per call,
  no proxy, no redirect followed, an HTTP error status an answer, the answer bounded.
- `WebhookSink` and `DELIVERY_LIMIT_NS`: `POST` of `{"key":..,"source":..,"text":..}` to a URL; a status outside 2xx
  is `the webhook answered <code>`; neither the URL nor the token is ever printed or put in an error.
- `Receiver`, `ReceiverLeg`, `Seen`: a recording receiver on 127.0.0.1, for the tests of code that POSTs. The receiver is
  stepped on one thread while the code under test runs on another (`Receiver.during`).

`https://[::1]` and `http://[::1]:8080` pass the URL rule (an `http` authority needs a port: `http://[::1]` is refused),
but komira's `http_client` dials IPv4 only, so nothing here dials an IPv6 address.

The package reads no environment. It reads a clock in two places only: `Notifier.run_delivery` and `Notifier.wait_idle`
each make a komira `MonotonicClock` and read it before every wait, to bound the wait to a 1 ms re-check of the queue
(a notify wakes it sooner). Nothing else reads a clock: `Said` takes time as an input, and `http_call` and `WebhookSink`
bound a call by `DELIVERY_LIMIT_NS`, passed to komira's `http_client`.

The examples below are built and run as tests with the package.

## An alert is said once while it holds

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_alert import Said
from js_types import TextMap

var said = Said(UInt64(3600) * 1_000_000_000)
var found = TextMap()
_ = found.insert("orphan:gpu:i-1", "a machine of ours no record knows")

var first = said.consider(UInt64(0), found)
assert_equal(len(first), 1)
assert_equal(first[0].key, "orphan:gpu:i-1")
said.delivered("orphan:gpu:i-1", UInt64(0))

# It still holds, and it was delivered: nothing is due.
assert_equal(len(said.consider(UInt64(1_000_000_000), found)), 0)
```

## A webhook URL that could leak is refused

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_alert import Plain, UrlError, check

assert_true(check("https://hooks.example.org/x", Plain.LoopbackOnly))

var refused = False
try:
    _ = check("http://10.0.0.5:7300", Plain.LoopbackOnly)
except e:
    refused = e == UrlError.PlainHttp
    assert_equal(String(e), "plain http is accepted for a loopback address only")
assert_true(refused)
```

## A notifier queues, and the caller delivers

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_alert import FakeSink, Notifier
from js_types import TextMap

var sink = FakeSink()
var notifier = Notifier(UInt64(3600) * 1_000_000_000, 8)
var found = TextMap()
_ = found.insert("stray:gpu:r:i-2", "a machine nobody asked for")

notifier.observe(UInt64(0), found)
assert_equal(len(sink.sent()), 0)
assert_equal(notifier.pending(), 1)

assert_equal(notifier.deliver_all(sink), 1)
assert_equal(sink.keys()[0], "stray:gpu:r:i-2")
```

## A webhook delivers to a loopback receiver

```mojo module
from std.testing import assert_equal

from js_alert import Alert, DELIVERY_LIMIT_NS, Receiver, ReceiverLeg, WebhookSink


struct Send(ReceiverLeg):
    var sink: WebhookSink

    def __init__(out self, var sink: WebhookSink):
        self.sink = sink^

    def run(mut self) raises:
        self.sink.send(Alert("k", "words"))


def main() raises:
    var receiver = Receiver.start(200)
    var leg = Send(
        WebhookSink("http://" + receiver.addr() + "/hook", Optional[String](), "lease-server", DELIVERY_LIMIT_NS)
    )
    receiver.during(leg)
    assert_equal(receiver.requests()[0].body, '{"key":"k","source":"lease-server","text":"words"}')
```
