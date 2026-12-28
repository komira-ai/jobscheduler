"""Where an alert goes: a sink an operator reads, and the rule that says each alert once (step J33 of
`docs/design/mojo-jobscheduler.md`; the port of the Rust crate `js-alert`).

The package holds `Alert`, `SinkError`, the `AlertSink` trait and the recording `FakeSink`; the dedupe `Said` (time is an
input, in nanoseconds); the `Notifier`, the dedupe and a bounded queue whose delivery the caller runs (komira has no
detached thread); the URL rule (`Plain`, `UrlError`, `check`, `is_loopback_authority`); one HTTP call on komira's
`http_client` (`http_call`, `Header`, `HttpAnswer`, `TransportError`); the `WebhookSink`; and the loopback `Receiver`
the tests of code that POSTs use, on komira's `http_server`. The public API takes and returns owned values only; no
pointers. It reads no clock but the waits of the notifier, and no environment.
"""

from .notifier import Notifier
from .receiver import Receiver, ReceiverLeg, Seen
from .said import RETRY_BASE_NS, RETRY_CAP_NS, Said
from .sink import Alert, AlertSink, FakeSink, SinkError
from .transport import Header, HttpAnswer, TransportError, http_call, http_status
from .url_rule import Plain, UrlError, check, is_loopback_authority
from .webhook import DELIVERY_LIMIT_NS, WebhookSink
