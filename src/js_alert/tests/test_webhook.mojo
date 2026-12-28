# =============================================================================
# test_webhook.mojo: the webhook sink, against the loopback receiver.
#
# The port of the four inline tests of crates/js-alert/src/webhook.rs:
# `an_alert_is_one_post_with_a_json_body_and_the_token`,
# `without_a_token_there_is_no_authorization_header`,
# `a_refusal_and_an_unreachable_receiver_are_failures_that_name_no_secret` and
# `the_constructor_applies_the_url_rule`. The body is compared as bytes, in the
# order serde_json writes it (`key`, `source`, `text`), which is stricter than
# the Rust test's comparison of parsed values.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_alert import (
    Alert,
    AlertSink,
    DELIVERY_LIMIT_NS,
    Receiver,
    ReceiverLeg,
    SinkError,
    UrlError,
    WebhookSink,
)


def _alert() -> Alert:
    return Alert("orphan:gpu:i-1", "a machine of ours no record knows")


def _sink(url: String, token: Optional[String]) raises UrlError -> WebhookSink:
    var authorization = Optional[String]()
    if token:
        authorization = Optional[String]("Bearer " + token.value())
    return WebhookSink(url, authorization, "lease-server", DELIVERY_LIMIT_NS)


def _closed_port() raises -> UInt16:
    """A loopback port nothing listens on: one a receiver held and let go."""
    var receiver = Receiver.start(200)
    return receiver.port()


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


def test_the_delivery_limit_is_ten_seconds() raises:
    """One delivery may take 10 s, connect and TLS included."""
    assert_equal(DELIVERY_LIMIT_NS, UInt64(10_000_000_000))


def test_an_alert_is_one_post_with_a_json_body_and_the_token() raises:
    """One POST whose JSON body carries the key, the source and the text, with the
    content type and the authorization header the sink was given."""
    var receiver = Receiver.start(200)
    var url = "http://" + receiver.addr() + "/hook"
    var leg = _Send(_sink(url, Optional[String]("tok-1")), _alert())
    receiver.during(leg)
    assert_false(Bool(leg.failed))
    var seen = receiver.requests()
    assert_equal(len(seen), 1)
    assert_equal(seen[0].method, "POST")
    assert_equal(seen[0].path, "/hook")
    assert_equal(seen[0].header("content-type").value(), "application/json")
    assert_equal(seen[0].header("authorization").value(), "Bearer tok-1")
    assert_equal(
        seen[0].body,
        '{"key":"orphan:gpu:i-1","source":"lease-server","text":"a machine of ours no record knows"}',
    )


def test_a_text_with_quotes_and_a_newline_is_escaped_in_the_body() raises:
    """A quote, a backslash and a newline in the words stay one JSON string."""
    var receiver = Receiver.start(200)
    var url = "http://" + receiver.addr() + "/"
    var alert = Alert("k", 'say "hi"\\now\nbye')
    var leg = _Send(_sink(url, Optional[String]()), alert^)
    receiver.during(leg)
    assert_false(Bool(leg.failed))
    assert_equal(
        receiver.requests()[0].body,
        '{"key":"k","source":"lease-server","text":"say \\"hi\\"\\\\now\\nbye"}',
    )


def test_without_a_token_there_is_no_authorization_header() raises:
    """A sink with no token sends no authorization header."""
    var receiver = Receiver.start(204)
    var url = "http://" + receiver.addr() + "/"
    var leg = _Send(_sink(url, Optional[String]()), _alert())
    receiver.during(leg)
    assert_false(Bool(leg.failed))
    assert_false(Bool(receiver.requests()[0].header("authorization")))


def test_a_status_outside_200_to_299_is_a_failure_that_names_no_secret() raises:
    """A 500 is a failure `the webhook answered 500`; neither it nor the sink's
    printed form repeats the URL or the token."""
    var receiver = Receiver.start(500)
    var url = "http://" + receiver.addr() + "/SECRET-path"
    var leg = _Send(_sink(url, Optional[String]("SECRET-token")), _alert())
    receiver.during(leg)
    assert_equal(leg.failed.value(), "the webhook answered 500")
    assert_false("SECRET" in String(_sink(url, Optional[String]("SECRET-token"))))


def test_every_2xx_is_delivered_and_the_edges_are_not() raises:
    """200, 204 and 299 deliver; 300 and 404 do not."""
    var delivered: List[Int] = [200, 204, 299]
    for status in delivered:
        var receiver = Receiver.start(status)
        var leg = _Send(_sink("http://" + receiver.addr() + "/", Optional[String]()), _alert())
        receiver.during(leg)
        assert_false(Bool(leg.failed), String(status))
    var failed: List[Int] = [300, 404]
    for status in failed:
        var receiver = Receiver.start(status)
        var leg = _Send(_sink("http://" + receiver.addr() + "/", Optional[String]()), _alert())
        receiver.during(leg)
        assert_equal(leg.failed.value(), "the webhook answered " + String(status))


def test_a_2xx_answer_with_a_body_over_a_mebibyte_is_delivered() raises:
    """The status alone decides: a 200 whose body is 2 MiB is delivered, not
    `could not be reached`, so the alert is not sent again."""
    var receiver = Receiver.start_with(200, String("x") * (2 << 20))
    var leg = _Send(_sink("http://" + receiver.addr() + "/", Optional[String]()), _alert())
    receiver.during(leg)
    assert_false(Bool(leg.failed))


def test_an_unreachable_receiver_is_a_failure_that_names_no_secret() raises:
    """A port nothing listens on is `the webhook could not be reached`, with
    neither the URL nor the token in it."""
    var port = _closed_port()
    var url = "http://127.0.0.1:" + String(Int(port)) + "/SECRET-path"
    var sink = _sink(url, Optional[String]("SECRET-token"))
    var text = String("")
    try:
        sink.send(_alert())
    except e:
        text = String(e)
    assert_equal(text, "the webhook could not be reached")


def test_the_printed_form_holds_the_source_only() raises:
    """The sink writes its source and nothing of its URL or token."""
    var sink = _sink("https://hooks.example.org/SECRET", Optional[String]("SECRET-token"))
    var shown = String(sink)
    assert_true("lease-server" in shown)
    assert_false("SECRET" in shown)
    assert_false("hooks.example.org" in shown)


def test_the_constructor_applies_the_url_rule() raises:
    """A URL the rule refuses makes no sink, and an https URL makes one without
    dialing it."""
    var refused = False
    try:
        _ = WebhookSink("http://10.0.0.5/hook", Optional[String](), "x", DELIVERY_LIMIT_NS)
    except e:
        refused = e == UrlError.PlainHttp
    assert_true(refused)
    _ = WebhookSink("https://hooks.example.org/x", Optional[String](), "x", DELIVERY_LIMIT_NS)


def main() raises:
    test_the_delivery_limit_is_ten_seconds()
    test_an_alert_is_one_post_with_a_json_body_and_the_token()
    test_a_text_with_quotes_and_a_newline_is_escaped_in_the_body()
    test_without_a_token_there_is_no_authorization_header()
    test_a_status_outside_200_to_299_is_a_failure_that_names_no_secret()
    test_every_2xx_is_delivered_and_the_edges_are_not()
    test_a_2xx_answer_with_a_body_over_a_mebibyte_is_delivered()
    test_an_unreachable_receiver_is_a_failure_that_names_no_secret()
    test_the_printed_form_holds_the_source_only()
    test_the_constructor_applies_the_url_rule()
    print("test_webhook: PASS")
