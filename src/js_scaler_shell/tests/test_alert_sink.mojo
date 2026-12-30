# =============================================================================
# test_alert_sink.mojo: the webhook sink the configuration file names for the
# scaler's alerts: no keys, no sink; a token file read through the server's
# owner-only reader becomes a bearer header; a token file that cannot be read or
# is not a token, and a URL the sink may not dial, are refused naming the key.
#
# New tests of crates/js-lease-server/src/alerts.rs (the Rust file has none of its
# own; its refusals are read through the configuration file in
# tests/server/alerts.rs, whose texts are the ones asserted here). The reader of
# secret files is a stand-in that answers fixed bytes or a reason; the sink is
# tried against the loopback receiver of `js_alert` on port 0, which records the
# request. Nothing leaves the machine.
#
# The API assumed of `js_scaler_shell.alert_sink`:
#   - `DEFAULT_ALERT_REPEAT_NS`: an hour in nanoseconds.
#   - `struct AlertKeys(Copyable, Movable)`: `webhook_url: String`,
#     `token_file: Optional[String]`.
#   - `alert_sink[F: SecretFiles](keys: Optional[AlertKeys], files: F) raises
#     StartupError -> Optional[WebhookSink]` (`SecretFiles` is
#     `js_config.secret.SecretFiles`; the token is read with `read_private`;
#     `StartupError` is `js_config.refusal.StartupError`, written
#     `<place>: <reason>`).
#
# Catches: a sink made for no keys, a token that is not sent as a bearer header
# or is sent when none was given, a source other than `lease-server`, a token
# file whose refusal does not name `server.alert_webhook_token_file`, a token of
# any shape accepted (empty, two words, too long), a URL refusal that names the
# wrong key or repeats the URL or the token, a webhook that would carry the token
# in clear to a remote address, and a repeat period other than an hour.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_alert import Alert, Receiver, ReceiverLeg, WebhookSink
from js_config.refusal import BadValue, StartupError
from js_config.secret import SecretFiles
from js_scaler_shell.alert_sink import AlertKeys, DEFAULT_ALERT_REPEAT_NS, alert_sink

comptime _TOKEN_FILE = "alerts/hook-token"


struct _Files(SecretFiles, Copyable, Movable):
    """The secret files of a test: one path, answering `content`, or refusing
    with `refusal` when that is set."""

    var path: String
    var content: List[UInt8]
    var refusal: Optional[String]

    def __init__(out self, path: String, content: String, refusal: Optional[String] = Optional[String]()):
        self.path = path.copy()
        self.content = List[UInt8](content.as_bytes())
        self.refusal = refusal.copy()

    def read_private(self, path: String) raises BadValue -> List[UInt8]:
        if self.refusal:
            raise BadValue(path + ": " + self.refusal.value())
        if path != self.path:
            raise BadValue(path + ": No such file or directory (os error 2)")
        return self.content.copy()

    def read_plain(self, path: String) raises BadValue -> String:
        raise BadValue(String("not read in these tests"))


struct _Send(ReceiverLeg):
    """Sends one alert through a sink and keeps how it went."""

    var sink: WebhookSink
    var failed: Optional[String]

    def __init__(out self, var sink: WebhookSink):
        self.sink = sink^
        self.failed = Optional[String]()

    def run(mut self) raises:
        try:
            self.sink.send(Alert("orphan:gpu:i-1", "a machine of ours no record knows"))
        except e:
            self.failed = Optional[String](String(e))


def _keys(url: String, token_file: Optional[String]) -> Optional[AlertKeys]:
    return Optional[AlertKeys](AlertKeys(webhook_url=url.copy(), token_file=token_file.copy()))


def _refused(keys: Optional[AlertKeys], files: _Files) raises -> StartupError:
    """The refusal of `alert_sink`; fails when the keys were accepted."""
    try:
        _ = alert_sink(keys, files)
    except refused:
        return refused^
    raise Error("the keys should be refused")


def test_no_keys_is_no_sink() raises:
    """(new) A file that names no alert URL has no sink, and the reader of secret
    files is not asked for anything."""
    var files = _Files("never-read", "tok", Optional[String]("must not be read"))
    var made = alert_sink(Optional[AlertKeys](), files)
    assert_false(Bool(made))


def test_a_token_file_makes_a_bearer_header() raises:
    """(new) The token read from its file is sent as `Authorization: Bearer
    <token>` with the trailing line end dropped, in one POST whose body names the
    source `lease-server`; with no token file no authorization header is sent."""
    var receiver = Receiver.start(200)
    var url = "http://" + receiver.addr() + "/hook"
    var files = _Files(_TOKEN_FILE, "tok-1\n")
    var made = alert_sink(_keys(url, Optional[String](String(_TOKEN_FILE))), files)
    assert_true(Bool(made))
    var leg = _Send(made.take())
    receiver.during(leg)
    assert_false(Bool(leg.failed))
    var seen = receiver.requests()
    assert_equal(len(seen), 1)
    assert_equal(seen[0].method, "POST")
    assert_equal(seen[0].path, "/hook")
    assert_equal(seen[0].header("authorization").value(), "Bearer tok-1")
    assert_equal(
        seen[0].body,
        '{"key":"orphan:gpu:i-1","source":"lease-server","text":"a machine of ours no record knows"}',
    )

    var open_receiver = Receiver.start(204)
    var open_url = "http://" + open_receiver.addr() + "/"
    var no_token = alert_sink(_keys(open_url, Optional[String]()), files)
    var open_leg = _Send(no_token.take())
    open_receiver.during(open_leg)
    assert_false(Bool(open_leg.failed))
    assert_false(Bool(open_receiver.requests()[0].header("authorization")))


def test_a_token_file_that_cannot_be_read_is_refused_at_the_token_file_key() raises:
    """(new) A token file the owner-only reader refuses (open to others, not the
    user's own) or cannot find is refused at `server.alert_webhook_token_file`
    with the reader's whole reason after the place, which holds neither the URL
    nor any token."""
    var url = "https://hooks.example.org/SECRET-HOOK-PATH"
    var token = Optional[String](String(_TOKEN_FILE))
    var open = _Files(_TOKEN_FILE, "SECRET-TOKEN\n", Optional[String]("Permission denied (os error 13)"))
    var refused = _refused(_keys(url, token), open)
    assert_equal(
        String(refused),
        "server.alert_webhook_token_file: " + _TOKEN_FILE + ": Permission denied (os error 13)",
    )
    assert_equal(refused.flag, "--config")
    assert_equal(refused.place.value(), "server.alert_webhook_token_file")
    assert_false("SECRET" in String(refused))

    var missing = _Files("another/path", "tok")
    var gone = _refused(_keys(url, token), missing)
    assert_equal(
        String(gone),
        "server.alert_webhook_token_file: " + _TOKEN_FILE + ": No such file or directory (os error 2)",
    )


def test_a_token_that_does_not_parse_is_refused_at_the_token_file_key() raises:
    """(new) A token file that holds nothing, two words or a character a header
    cannot carry, or is over 4096 bytes, is refused at
    `server.alert_webhook_token_file` with the key reader's words naming the file
    and never its content."""
    var url = "https://hooks.example.org/hook"
    var keys = _keys(url, Optional[String](String(_TOKEN_FILE)))
    var empty = _refused(keys, _Files(_TOKEN_FILE, "\n  \n"))
    assert_equal(String(empty), "server.alert_webhook_token_file: " + _TOKEN_FILE + ": is empty")
    var two = _refused(keys, _Files(_TOKEN_FILE, "SECRET-TOKEN second\n"))
    assert_equal(
        String(two),
        "server.alert_webhook_token_file: "
        + _TOKEN_FILE
        + ": must hold one key of printable ASCII with no space or line break inside it",
    )
    assert_false("SECRET-TOKEN" in String(two))
    var control = _refused(keys, _Files(_TOKEN_FILE, "tok\x01en"))
    assert_equal(control.place.value(), "server.alert_webhook_token_file")
    var long = String("")
    for _ in range(4097):
        long += "a"
    var big = _refused(keys, _Files(_TOKEN_FILE, long))
    assert_equal(
        String(big),
        "server.alert_webhook_token_file: " + _TOKEN_FILE + ": is longer than 4096 bytes",
    )


def test_a_url_the_sink_may_not_dial_is_refused_at_the_url_key() raises:
    """(new) A URL that is not https, or plain http to an address that is not the
    loopback, or that has no host, is refused at `server.alert_webhook_url` with
    the rule that broke, and the refusal repeats neither the URL nor the token;
    plain http to the loopback and https are accepted."""
    var files = _Files(_TOKEN_FILE, "SECRET-TOKEN\n")
    var token = Optional[String](String(_TOKEN_FILE))
    var cases: List[Tuple[String, String]] = [
        (
            "http://192.0.2.5/SECRET-HOOK-PATH",
            "server.alert_webhook_url: plain http is accepted for a loopback address only",
        ),
        (
            "ftp://x",
            "server.alert_webhook_url: the URL must start with https:// or http://",
        ),
        (
            "https://",
            "server.alert_webhook_url: the URL needs a host and no space, control character, user or fragment",
        ),
    ]
    for entry in cases:
        var refused = _refused(_keys(entry[0], token), files)
        assert_equal(String(refused), entry[1])
        assert_equal(refused.place.value(), "server.alert_webhook_url")
        assert_false("SECRET" in String(refused))
    assert_true(Bool(alert_sink(_keys("https://hooks.example.org/hook", token), files)))
    assert_true(Bool(alert_sink(_keys("http://127.0.0.1:9/x", token), files)))
    assert_true(Bool(alert_sink(_keys("https://hooks.example.org/hook", Optional[String]()), files)))


def test_the_default_repeat_is_an_hour() raises:
    """(ported) An alert that keeps holding is said again after an hour unless
    `server.alert_repeat_after` says otherwise."""
    assert_equal(DEFAULT_ALERT_REPEAT_NS, UInt64(3_600_000_000_000))


def main() raises:
    test_no_keys_is_no_sink()
    print("test_no_keys_is_no_sink: PASS")
    test_a_token_file_makes_a_bearer_header()
    print("test_a_token_file_makes_a_bearer_header: PASS")
    test_a_token_file_that_cannot_be_read_is_refused_at_the_token_file_key()
    print("test_a_token_file_that_cannot_be_read_is_refused_at_the_token_file_key: PASS")
    test_a_token_that_does_not_parse_is_refused_at_the_token_file_key()
    print("test_a_token_that_does_not_parse_is_refused_at_the_token_file_key: PASS")
    test_a_url_the_sink_may_not_dial_is_refused_at_the_url_key()
    print("test_a_url_the_sink_may_not_dial_is_refused_at_the_url_key: PASS")
    test_the_default_repeat_is_an_hour()
    print("test_the_default_repeat_is_an_hour: PASS")
