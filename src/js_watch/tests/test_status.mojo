# =============================================================================
# test_status.mojo: the status page of the lease server, read and parsed.
#
# The port of the inline tests of crates/js-watch/src/status.rs:
# `the_status_is_each_pools_tick_time_and_the_machines_not_the_orphans`,
# `a_read_returns_the_page_or_a_plain_error`,
# `an_unreachable_server_and_a_cut_body_are_errors` and
# `a_bad_url_makes_no_reader`, and the shape rules of the page that the Rust
# `serde` types state (section 4.6 of the port plan). The servers are loopback
# listeners on a port the system picks; nothing leaves 127.0.0.1.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_alert import Receiver, ReceiverLeg
from js_watch import HttpStatus, Status, parse_status

comptime _LIMIT_NS: UInt64 = 30_000_000_000

comptime _PAGE: String = """{"pools":[{"name":"gpu","launch":"live","last_tick_ms":1700,"scaler":true,
    "machines":[{"host":"js-a","provider_id":"i-1","state":"registered"},
                {"host":"js-b","provider_id":null,"state":"planned"}],
    "orphans":[{"host":"js-o","provider_id":"i-9"}]},
    {"name":"cpu","last_tick_ms":null,"machines":[]}],"warnings":[]}"""

comptime _NOT_POOLS: String = "the status page is not the pools JSON"


def _closed_port() raises -> UInt16:
    """A port nothing listens on: a receiver's, given up before the call."""
    var receiver = Receiver.start(200)
    return receiver.port()


def _url(port: UInt16, path: String) -> String:
    return String("http://127.0.0.1:", Int(port), path)


@fieldwise_init
struct _Read(Copyable, Movable):
    """What one read of a page ended in: the status, or the words of its
    error."""

    var status: Optional[Status]
    var error: Optional[String]


struct _ReadLeg(ReceiverLeg):
    """A read of the page, run on the thread that is not serving."""

    var reader: HttpStatus
    var status: Optional[Status]
    var error: Optional[String]

    def __init__(out self, var reader: HttpStatus):
        self.reader = reader^
        self.status = None
        self.error = None

    def run(mut self) raises:
        try:
            self.status = self.reader.read()
        except e:
            self.error = Optional[String](String(e))


def _read_from(mut receiver: Receiver, path: String) raises -> _Read:
    """Reads `path` of `receiver` while it serves."""
    var reader = HttpStatus(_url(receiver.port(), path), _LIMIT_NS)
    var leg = _ReadLeg(reader^)
    receiver.during(leg)
    return _Read(leg.status.copy(), leg.error.copy())


def _beat_text(status: Status, pool: String) -> String:
    var beat = status.beat(pool)
    if not beat:
        return String("none")
    var tick = String("null")
    if beat.value().tick_ms:
        tick = String(beat.value().tick_ms.value())
    return String(tick, "/", beat.value().scaler)


def _machines_text(status: Status) -> String:
    var text = String()
    for i in range(len(status.machines)):
        var machine = status.machines[i].copy()
        var id = String("null")
        if machine.provider_id:
            id = machine.provider_id.value().copy()
        text += String(machine.host, "=", id, ";")
    return text^


def _refused_words(body: String) -> String:
    """The words `parse_status` refuses `body` with, or `accepted`."""
    try:
        _ = parse_status(body)
    except e:
        return String(e)
    return String("accepted")


def test_the_status_is_each_pools_tick_time_and_the_machines_not_the_orphans() raises:
    var status = parse_status(_PAGE)
    var names = status.pools()
    assert_equal(len(names), 2)
    assert_equal(names[0], "cpu")
    assert_equal(names[1], "gpu")
    assert_equal(_beat_text(status, "cpu"), "null/False")
    assert_equal(_beat_text(status, "gpu"), "1700/True")
    assert_equal(_machines_text(status), "js-a=i-1;js-b=null;")
    var none = parse_status('{"pools":[]}')
    assert_true(none == Status())
    assert_equal(_refused_words("not json"), _NOT_POOLS)


def test_a_pool_that_shows_less_than_the_whole_shape_is_refused() raises:
    # A name, a machine list and a host are required; the tick time and the
    # scaler flag may be absent; nothing else is looked at.
    assert_equal(_refused_words('{"pools":[{"last_tick_ms":1,"machines":[]}]}'), _NOT_POOLS)
    assert_equal(_refused_words('{"pools":[{"name":"gpu"}]}'), _NOT_POOLS)
    assert_equal(_refused_words('{"pools":[{"name":"gpu","machines":[{"provider_id":"i"}]}]}'), _NOT_POOLS)
    assert_equal(_refused_words('{"pools":[{"name":7,"machines":[]}]}'), _NOT_POOLS)
    assert_equal(_refused_words('{"pools":[{"name":"gpu","last_tick_ms":"5","machines":[]}]}'), _NOT_POOLS)
    assert_equal(_refused_words('{"pools":[{"name":"gpu","last_tick_ms":-5,"machines":[]}]}'), _NOT_POOLS)
    assert_equal(_refused_words('{"pools":{}}'), _NOT_POOLS)
    assert_equal(_refused_words("{}"), _NOT_POOLS)
    assert_equal(_refused_words(""), _NOT_POOLS)
    var odd = parse_status('{"pools":[{"name":"p","machines":[],"extra":[1,2]}],"more":{}}')
    assert_equal(_beat_text(odd, "p"), "null/False")


def test_an_absent_tick_time_and_scaler_read_as_none_and_false() raises:
    var status = parse_status('{"pools":[{"name":"p","machines":[]},{"name":"q","last_tick_ms":0,"scaler":true,"machines":[]}]}')
    assert_equal(_beat_text(status, "p"), "null/False")
    assert_equal(_beat_text(status, "q"), "0/True")
    assert_equal(_beat_text(status, "absent"), "none")


def test_machines_of_all_pools_are_joined_in_page_order_and_a_name_repeated_keeps_the_last() raises:
    var page = String(
        '{"pools":[{"name":"b","last_tick_ms":1,"machines":[{"host":"b1","provider_id":"i-b1"}]},'
        '{"name":"a","last_tick_ms":2,"machines":[{"host":"a1","provider_id":null},{"host":"a2"}]},'
        '{"name":"b","last_tick_ms":3,"machines":[]}]}'
    )
    var status = parse_status(page)
    assert_equal(_machines_text(status), "b1=i-b1;a1=null;a2=null;")
    assert_equal(len(status.pools()), 2)
    assert_equal(_beat_text(status, "b"), "3/False")


def test_a_read_returns_the_page_or_a_plain_error() raises:
    var page = Receiver.start_with(200, _PAGE)
    var got = _read_from(page, "/v1/pools")
    assert_true(got.status)
    assert_equal(_beat_text(got.status.value(), "gpu"), "1700/True")
    var seen = page.requests()
    assert_equal(len(seen), 1)
    assert_equal(seen[0].method, "GET")
    assert_equal(seen[0].path, "/v1/pools")

    var down = Receiver.start_with(503, "SECRET")
    var refused = _read_from(down, "/")
    assert_false(refused.status)
    assert_equal(refused.error.value(), "the status page answered 503")

    var odd = Receiver.start_with(200, "<html>SECRET</html>")
    var html = _read_from(odd, "/")
    assert_false(html.status)
    assert_equal(html.error.value(), _NOT_POOLS)


def test_a_status_other_than_200_is_an_answer_not_a_page() raises:
    # Every status that is not 200 reads as an answer, even a 2xx that is not
    # the page, and the body of the answer is never repeated.
    var codes: List[Int] = [204, 299, 302, 404, 500]
    for i in range(len(codes)):
        var receiver = Receiver.start_with(codes[i], _PAGE)
        var got = _read_from(receiver, "/")
        assert_false(got.status, String(codes[i]))
        assert_equal(got.error.value(), String("the status page answered ", codes[i]))


def test_an_unreachable_server_is_an_error() raises:
    var url = _url(_closed_port(), "/")
    var reader = HttpStatus(url, _LIMIT_NS)
    var refused = String()
    try:
        _ = reader.read()
    except e:
        refused = String(e)
    assert_equal(refused, "the status page could not be read")


def test_a_cut_body_is_an_error() raises:
    # A server that promises 100 bytes, sends 5 and hangs up.
    var cut = Receiver.start_cut(200, 100, "short")
    var got = _read_from(cut, "/")
    assert_false(got.status)
    assert_equal(got.error.value(), "the status page could not be read")


def test_a_bad_url_makes_no_reader() raises:
    var refused = False
    try:
        _ = HttpStatus("ftp://host", _LIMIT_NS)
    except e:
        refused = True
    assert_true(refused)


def test_plain_http_to_any_address_makes_a_reader() raises:
    # The page takes no token and the request carries none, so plain http to a
    # private address is allowed (the rule of the alert webhook is stricter).
    _ = HttpStatus("http://10.0.0.5:7300/v1/pools", _LIMIT_NS)
    _ = HttpStatus("https://status.example.org/v1/pools", _LIMIT_NS)


def main() raises:
    test_the_status_is_each_pools_tick_time_and_the_machines_not_the_orphans()
    test_a_pool_that_shows_less_than_the_whole_shape_is_refused()
    test_an_absent_tick_time_and_scaler_read_as_none_and_false()
    test_machines_of_all_pools_are_joined_in_page_order_and_a_name_repeated_keeps_the_last()
    test_a_read_returns_the_page_or_a_plain_error()
    test_a_status_other_than_200_is_an_answer_not_a_page()
    test_an_unreachable_server_is_an_error()
    test_a_cut_body_is_an_error()
    test_a_bad_url_makes_no_reader()
    test_plain_http_to_any_address_makes_a_reader()
    print("test_status: PASS")
