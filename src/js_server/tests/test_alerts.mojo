# =============================================================================
# test_alerts.mojo: the webhook sink the configuration file names for the
# alerts (js_server.alerts).
#
# Step J31 of docs/design/mojo-jobscheduler.md. The port of
# crates/js-lease-server/src/alerts.rs (`alert_sink` and
# `DEFAULT_ALERT_REPEAT`). The Rust function has no test of its own; its
# cases are the ones of tests/server/alerts.rs
# (`the_alert_keys_are_read_and_refused_with_their_rules`: the token file
# read through the owner-only reader, refused with `server.alert_webhook_token_file:`
# and the reader's or the key's text, and the URL refused with
# `server.alert_webhook_url:` and the URL rule's text, neither repeating the
# URL nor the token) and the sink's own (crates/js-alert/src/webhook.rs).
# The cases:
#   * no alert keys give no sink;
#   * the default repeat is one hour, and is the js_config default;
#   * a URL alone gives a sink whose POST carries no authorization header,
#     whose body names `lease-server` as its source;
#   * a token file gives a sink whose POST carries `Authorization: Bearer
#     <key>` with the key as the file holds it, its line break dropped;
#   * a token file the reader refuses (missing, others can use it) is
#     refused at `server.alert_webhook_token_file` with the reader's text;
#   * a token file that is empty, holds two words or is too long is refused
#     at `server.alert_webhook_token_file` with the key's text, each by exact
#     equality, never repeating the content;
#   * a URL the rule refuses (a scheme, a shape, plain http to a remote
#     address) is refused at `server.alert_webhook_url` with the rule's
#     text, never repeating the URL;
#   * the token file is read before the URL is checked, so a bad token file
#     wins over a bad URL.
#
# Not ported, with the reason: the whole-server cases of
# tests/server/alerts.rs (a server given the fake sink in place of the
# file's, the scaler's alerts reaching it) need the scaler and the store
# health check, which are later steps; the host's reading of the file by
# owner and mode is js_config's test_secret.mojo, and here the files are
# held in memory. The sink's delivery limit is not observable without a
# clock race, so it is not asserted here (js_alert asserts the constant).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_alert import Alert, DELIVERY_LIMIT_NS, Receiver, ReceiverLeg, WebhookSink
from js_config.numbers import DEFAULT_ALERT_REPEAT_MS
from js_config.refusal import BadValue
from js_config.server_table import AlertKeys
from js_config.secret import SecretFiles

from js_server.alerts import DEFAULT_ALERT_REPEAT_NS, alert_sink

comptime _TOKEN_FILE = "hook-token"
comptime _PLACE = "server.alert_webhook_token_file: "


struct _Files(SecretFiles, Copyable, Movable):
    """The secret files, held in memory: one file of bytes, and optionally
    one path the owner-only reader refuses with a reason."""

    var path: String
    var bytes: List[UInt8]
    var refused_path: String
    var refused_reason: String

    def __init__(out self):
        self.path = String()
        self.bytes = List[UInt8]()
        self.refused_path = String()
        self.refused_reason = String()

    @staticmethod
    def holding(path: String, text: String) -> _Files:
        var files = _Files()
        files.path = path.copy()
        for b in text.as_bytes():
            files.bytes.append(b)
        return files^

    @staticmethod
    def refusing(path: String, reason: String) -> _Files:
        var files = _Files()
        files.refused_path = path.copy()
        files.refused_reason = reason.copy()
        return files^

    def read_private(self, path: String) raises BadValue -> List[UInt8]:
        if self.refused_path.byte_length() > 0 and path == self.refused_path:
            raise BadValue(self.refused_reason.copy())
        if path == self.path:
            return self.bytes.copy()
        raise BadValue(path + ": No such file or directory (os error 2)")

    def read_plain(self, path: String) raises BadValue -> String:
        raise BadValue(String("No such file or directory (os error 2)"))


struct _Send(ReceiverLeg):
    """Sends one alert through a sink and keeps how it went."""

    var sink: WebhookSink
    var alert: Alert
    var failed: Optional[String]

    def __init__(out self, var sink: WebhookSink, var alert: Alert):
        self.sink = sink^
        self.alert = alert^
        self.failed = Optional[String]()

    def run(mut self) raises:
        try:
            self.sink.send(self.alert)
        except e:
            self.failed = Optional[String](String(e))


def _keys(url: String, token_file: Optional[String]) -> AlertKeys:
    return AlertKeys(
        webhook_url=url.copy(),
        token_file=token_file.copy(),
        repeat_after=UInt64(DEFAULT_ALERT_REPEAT_MS),
    )


def _refusal(keys: AlertKeys, files: _Files) raises -> String:
    """What `alert_sink` refuses `keys` with; fails the test when it accepts."""
    var said = String()
    var refused = False
    try:
        _ = alert_sink(Optional[AlertKeys](keys.copy()), files)
    except e:
        said = String(e)
        refused = True
    assert_true(refused, "the keys were accepted")
    return said^


def test_without_alert_keys_there_is_no_sink() raises:
    """Asserts a file that names no alert URL gives no sink, and reads no
    file. Catches a sink built from nothing."""
    var sink = alert_sink(Optional[AlertKeys](), _Files())
    assert_false(Bool(sink))


def test_the_default_repeat_is_one_hour() raises:
    """Asserts an alert that keeps holding is sent again after 3600 s unless
    the file says otherwise, and that this is the default js_config reads
    (3600000 ms). Catches two defaults that drift apart."""
    assert_equal(DEFAULT_ALERT_REPEAT_NS, UInt64(3_600_000_000_000))
    assert_equal(DEFAULT_ALERT_REPEAT_NS, DEFAULT_ALERT_REPEAT_MS * UInt64(1_000_000))
    assert_equal(DELIVERY_LIMIT_NS, UInt64(10_000_000_000))


def test_a_url_alone_gives_a_sink_that_sends_no_authorization() raises:
    """Asserts a URL with no token file gives a sink whose one POST has no
    authorization header and a body that names `lease-server` as its source.
    Catches a bearer header invented without a token and a wrong source."""
    var receiver = Receiver.start(200)
    var url = "http://" + receiver.addr() + "/hook"
    var sink = alert_sink(Optional[AlertKeys](_keys(url, Optional[String]())), _Files())
    assert_true(Bool(sink))
    var leg = _Send(sink.take(), Alert("orphan:gpu:i-1", "a machine of ours"))
    receiver.during(leg)
    assert_false(Bool(leg.failed))
    var seen = receiver.requests()
    assert_equal(len(seen), 1)
    assert_equal(seen[0].method, "POST")
    assert_equal(seen[0].path, "/hook")
    assert_false(Bool(seen[0].header("authorization")))
    assert_equal(
        seen[0].body,
        '{"key":"orphan:gpu:i-1","source":"lease-server","text":"a machine of ours"}',
    )


def test_a_token_file_gives_a_bearer_token_without_its_line_break() raises:
    """Asserts the file's key, read through the secret-file reader and
    parsed as an API key (its trailing line break dropped), is the POST's
    `Authorization: Bearer <key>`. Catches a token sent with its newline, a
    token file not read, and a header that is not the bearer form."""
    var receiver = Receiver.start(204)
    var url = "http://" + receiver.addr() + "/"
    var files = _Files.holding(_TOKEN_FILE, "secret-key-0123\n")
    var keys = _keys(url, Optional[String](_TOKEN_FILE))
    var sink = alert_sink(Optional[AlertKeys](keys^), files)
    var leg = _Send(sink.take(), Alert("k", "t"))
    receiver.during(leg)
    assert_false(Bool(leg.failed))
    assert_equal(
        receiver.requests()[0].header("authorization").value(),
        "Bearer secret-key-0123",
    )


def test_a_token_file_the_reader_refuses_is_refused_at_its_key() raises:
    """Asserts a missing file, and a file others can use, are refused at
    `server.alert_webhook_token_file` with the reader's own text and nothing
    of the file's content. Catches a reader's refusal worded as the URL's, and
    one that names the wrong key."""
    var url = "https://hooks.example.org/SECRET-PATH"
    var keys = _keys(url, Optional[String](_TOKEN_FILE))
    var missing = _refusal(keys, _Files())
    assert_equal(
        missing,
        _PLACE + "hook-token: No such file or directory (os error 2)",
    )
    var open_reason = (
        "hook-token must be a regular file owned by the user running the"
        " server and readable only by that user (mode 0600 or 0400), not mode"
        " 0644 owned by uid 1000"
    )
    var open = _refusal(keys, _Files.refusing(_TOKEN_FILE, open_reason))
    assert_equal(open, _PLACE + open_reason)
    assert_false("SECRET" in open)


def test_a_token_file_that_is_not_a_key_is_refused_with_the_keys_text() raises:
    """Asserts an empty file, a file of two words and a file longer than 4096
    bytes are each refused at `server.alert_webhook_token_file` with the key's
    text, equal word for word, repeating none of the content. Catches a bad
    key accepted, a refusal that echoes the secret, and a wrong place."""
    var url = "https://hooks.example.org/x"
    var keys = _keys(url, Optional[String](_TOKEN_FILE))
    assert_equal(
        _refusal(keys, _Files.holding(_TOKEN_FILE, "\n")),
        _PLACE + "hook-token: is empty",
    )
    assert_equal(
        _refusal(keys, _Files.holding(_TOKEN_FILE, "   \n\n")),
        _PLACE + "hook-token: is empty",
    )
    var two = _refusal(keys, _Files.holding(_TOKEN_FILE, "SECRET-ONE SECRET-TWO\n"))
    assert_equal(
        two,
        _PLACE
        + "hook-token: must hold one key of printable ASCII with no space or"
        " line break inside it",
    )
    assert_false("SECRET" in two)
    var long = _refusal(
        keys, _Files.holding(_TOKEN_FILE, String("k") * 4097)
    )
    assert_equal(long, _PLACE + "hook-token: is longer than 4096 bytes")
    # The edge: 4096 bytes is a key.
    var receiver = Receiver.start(200)
    var edge = alert_sink(
        Optional[AlertKeys](
            _keys("http://" + receiver.addr() + "/", Optional[String](_TOKEN_FILE))
        ),
        _Files.holding(_TOKEN_FILE, String("k") * 4096),
    )
    assert_true(Bool(edge))


def test_a_url_the_rule_refuses_is_refused_at_its_key() raises:
    """Asserts a URL with another scheme, one with a space, and a plain http
    URL for a remote address are each refused at
    `server.alert_webhook_url` with the URL rule's text, repeating neither
    the URL nor the token. Catches a URL accepted that would send the token
    in clear to a remote address, and a refusal that echoes the path."""
    var files = _Files.holding(_TOKEN_FILE, "SECRET-TOKEN\n")
    var token = Optional[String](_TOKEN_FILE)
    var scheme = _refusal(_keys("ftp://x", token), files)
    assert_equal(
        scheme,
        "server.alert_webhook_url: the URL must start with https:// or http://",
    )
    var remote = _refusal(_keys("http://10.0.0.5/SECRET-PATH", token), files)
    assert_equal(
        remote,
        "server.alert_webhook_url: plain http is accepted for a loopback"
        " address only",
    )
    assert_false("SECRET" in remote)
    var shaped = _refusal(_keys("https://hooks.example/SECRET PATH", token), files)
    assert_equal(
        shaped,
        "server.alert_webhook_url: the URL needs a host and no space, control"
        " character, user or fragment",
    )
    assert_false("SECRET" in shaped)
    var without_token = _refusal(_keys("ftp://x", Optional[String]()), _Files())
    assert_equal(
        without_token,
        "server.alert_webhook_url: the URL must start with https:// or http://",
    )


def test_the_token_file_is_read_before_the_url_is_checked() raises:
    """Asserts a bad token file and a bad URL together are refused at the
    token file, as the Rust function reads the file first. Catches a changed
    order of refusals."""
    var keys = _keys("ftp://x", Optional[String](_TOKEN_FILE))
    assert_equal(
        _refusal(keys, _Files()),
        _PLACE + "hook-token: No such file or directory (os error 2)",
    )


def main() raises:
    test_without_alert_keys_there_is_no_sink()
    test_the_default_repeat_is_one_hour()
    test_a_url_alone_gives_a_sink_that_sends_no_authorization()
    test_a_token_file_gives_a_bearer_token_without_its_line_break()
    test_a_token_file_the_reader_refuses_is_refused_at_its_key()
    test_a_token_file_that_is_not_a_key_is_refused_with_the_keys_text()
    test_a_url_the_rule_refuses_is_refused_at_its_key()
    test_the_token_file_is_read_before_the_url_is_checked()
    print("test_alerts: PASS")
