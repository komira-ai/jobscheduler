# =============================================================================
# webhook.mojo: the webhook sink: one HTTP POST of a small JSON body per alert.
#
# The port of crates/js-alert/src/webhook.rs. The body is written by hand in
# the order serde_json writes the keys of a `json!` object (`key`, `source`,
# `text`: sorted), with its string escapes: `"` and `\` with a backslash, the
# control characters below 0x20 as `\n`, `\r`, `\t`, `\b`, `\f` or `\u00XX`,
# and every other character as it is (non-ASCII too).
# =============================================================================

from .sink import Alert, AlertSink, SinkError
from .transport import Header, http_call
from .url_rule import Plain, UrlError, check

comptime DELIVERY_LIMIT_NS: UInt64 = 10_000_000_000
"""How long one delivery may take, connect and TLS included: 10 s."""

# The most of an answer a delivery reads.
comptime _ANSWER_BYTES: Int = 1 << 20

comptime _HEX = "0123456789abcdef"


def _quoted(text: String) -> String:
    """`text` as a JSON string, quotes included."""
    var out = String("\"")
    var hex = String(_HEX).as_bytes()
    var bytes = text.as_bytes()
    var plain_from = 0
    for i in range(len(bytes)):
        var b = bytes[i]
        var escape = String("")
        if b == UInt8(ord('"')):
            escape = String('\\"')
        elif b == UInt8(ord("\\")):
            escape = String("\\\\")
        elif b == UInt8(10):
            escape = String("\\n")
        elif b == UInt8(13):
            escape = String("\\r")
        elif b == UInt8(9):
            escape = String("\\t")
        elif b == UInt8(8):
            escape = String("\\b")
        elif b == UInt8(12):
            escape = String("\\f")
        elif b < UInt8(32):
            escape = String("\\u00") + chr(Int(hex[Int(b >> 4)])) + chr(Int(hex[Int(b & 15)]))
        if escape.byte_length() > 0:
            out += String(text[byte=plain_from:i])
            out += escape
            plain_from = i + 1
    out += String(text[byte=plain_from : text.byte_length()])
    out += "\""
    return out^


struct WebhookSink(AlertSink, Movable, Writable):
    """Delivers an alert as `POST url` with the body
    `{"key":..,"source":..,"text":..}` (`content-type: application/json`) and
    an optional `authorization` header. A status outside 200 to 299 is a
    failure. The URL is `https://`, or `http://` to a loopback address; it and
    the header are never written or put in an error, because a webhook URL is
    often the secret itself."""

    var _url: String
    var _https: Bool
    var _authorization: Optional[String]
    var _source: String
    var _limit_ns: UInt64

    def __init__(
        out self,
        url: String,
        authorization: Optional[String],
        source: String,
        limit_ns: UInt64,
    ) raises UrlError:
        """A sink for `url` that names itself `source` in each body (so one
        receiver can tell the lease server from the watcher), sending
        `authorization` as the header of that name when given (the whole
        value: `Bearer <token>`). `limit_ns` bounds one delivery;
        `DELIVERY_LIMIT_NS` is a fair value.

        Raises the `UrlError` when the URL is not one the sink may dial."""
        self._https = check(url, Plain.LoopbackOnly)
        self._url = url.copy()
        self._authorization = authorization.copy()
        self._source = source.copy()
        self._limit_ns = limit_ns

    def send(mut self, alert: Alert) raises SinkError:
        """Posts `alert`. Raises `the webhook could not be reached` when no
        answer came, and `the webhook answered <code>` for a status outside
        200 to 299; neither repeats the URL or the token."""
        var body = (
            String('{"key":')
            + _quoted(alert.key)
            + String(',"source":')
            + _quoted(self._source)
            + String(',"text":')
            + _quoted(alert.text)
            + String("}")
        )
        var headers = List[Header]()
        headers.append(Header("content-type", "application/json"))
        if self._authorization:
            headers.append(Header("authorization", self._authorization.value()))
        var status = 0
        try:
            var answer = http_call(
                self._url,
                self._https,
                self._limit_ns,
                headers,
                Optional[List[UInt8]](List[UInt8](body.as_bytes())),
                _ANSWER_BYTES,
            )
            status = answer.status
        except _:
            raise SinkError("the webhook could not be reached")
        if status < 200 or status >= 300:
            raise SinkError("the webhook answered " + String(status))

    def write_to(self, mut writer: Some[Writer]):
        """Writes the source only: never the URL or the token."""
        writer.write("WebhookSink { source: ", _quoted(self._source), ", .. }")
