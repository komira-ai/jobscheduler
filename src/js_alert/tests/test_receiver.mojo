# =============================================================================
# test_receiver.mojo: the recording receiver on 127.0.0.1 that the tests of code
# that POSTs use.
#
# The port of crates/js-alert/src/receiver.rs. Its one inline test
# (`serve_returns_at_the_first_connection_once_stopped`) is about the detached
# thread of the Rust receiver and its stop flag; the Mojo receiver has no
# thread of its own (komira has no detached thread): it is stepped by thread 0
# of a duet while the code under test runs on thread 1 (`during`), and the
# step bound of `during` is what ends a server whose client never came, so
# that test has no counterpart. What `Receiver` promises, which the Rust tests
# of the webhook rely on, is tested here: it answers every request with one
# status and body, keeps the requests in order with their method, path, query,
# lower-cased header names and body, and listens on loopback port 0.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_alert import Header, Receiver, ReceiverLeg, http_call


struct _Calls(ReceiverLeg):
    """Sends the calls it was given, in order, to one receiver and keeps the
    answers."""

    var base: String
    var paths: List[String]
    var bodies: List[Optional[String]]
    var statuses: List[Int]
    var answered: List[String]
    var then_fail: Bool

    def __init__(out self, base: String):
        self.then_fail = False
        self.base = base
        self.paths = List[String]()
        self.bodies = List[Optional[String]]()
        self.statuses = List[Int]()
        self.answered = List[String]()

    def add(mut self, path: String, body: Optional[String]):
        self.paths.append(path)
        self.bodies.append(body)

    def run(mut self) raises:
        for i in range(len(self.paths)):
            var headers = List[Header]()
            headers.append(Header("X-Mixed-Case", "Value-" + String(i)))
            var payload = Optional[List[UInt8]]()
            if self.bodies[i]:
                payload = Optional[List[UInt8]](List[UInt8](self.bodies[i].value().as_bytes()))
            var answer = http_call(self.base + self.paths[i], False, 5_000_000_000, headers, payload, 1 << 20)
            self.statuses.append(answer.status)
            self.answered.append(answer.text())
        if self.then_fail:
            raise Error("the leg failed")


def test_it_listens_on_loopback_on_a_port_of_its_own() raises:
    """The address is 127.0.0.1 and a port the system chose, and two receivers
    never share one."""
    var one = Receiver.start(200)
    var two = Receiver.start(200)
    assert_true(one.addr().startswith("127.0.0.1:"))
    assert_equal(one.addr(), "127.0.0.1:" + String(Int(one.port())))
    assert_true(one.port() != 0)
    assert_true(one.port() != two.port())
    assert_equal(len(one.requests()), 0)


def test_it_answers_every_request_with_its_status_and_body_and_keeps_them_in_order() raises:
    """Two requests of one leg are both answered with the receiver's status and
    body, and kept in the order they came with method, path, query, header
    names in lower case, and body."""
    var receiver = Receiver.start_with(202, "accepted")
    var leg = _Calls("http://" + receiver.addr())
    leg.add("/first?x=1&y=2", Optional[String]("one"))
    leg.add("/second", Optional[String]())
    receiver.during(leg)
    assert_equal(len(leg.statuses), 2)
    assert_equal(leg.statuses[0], 202)
    assert_equal(leg.statuses[1], 202)
    assert_equal(leg.answered[0], "accepted")
    var seen = receiver.requests()
    assert_equal(len(seen), 2)
    assert_equal(seen[0].method, "POST")
    assert_equal(seen[0].path, "/first")
    assert_equal(seen[0].query, "x=1&y=2")
    assert_equal(seen[0].body, "one")
    assert_equal(seen[0].header("x-mixed-case").value(), "Value-0")
    assert_equal(seen[1].method, "GET")
    assert_equal(seen[1].path, "/second")
    assert_equal(seen[1].query, "")
    assert_equal(seen[1].body, "")
    assert_equal(seen[1].header("x-mixed-case").value(), "Value-1")
    assert_false(Bool(seen[1].header("authorization")))


def test_start_answers_with_no_body() raises:
    """`start(204)` answers its status and an empty body."""
    var receiver = Receiver.start(204)
    var leg = _Calls("http://" + receiver.addr())
    leg.add("/", Optional[String]("{}"))
    receiver.during(leg)
    assert_equal(leg.statuses[0], 204)
    assert_equal(leg.answered[0], "")
    assert_equal(len(receiver.requests()), 1)


def test_a_leg_that_fails_fails_during_with_its_error() raises:
    """When the code under test raises, `during` raises that error once the
    server's thread has stopped, and the requests made before it are kept."""
    var receiver = Receiver.start(200)
    var leg = _Calls("http://" + receiver.addr())
    leg.add("/ok", Optional[String]())
    leg.then_fail = True
    var text = String("")
    try:
        receiver.during(leg)
    except e:
        text = String(e)
    assert_equal(text, "the leg failed")
    assert_equal(len(receiver.requests()), 1)


struct _OneGet(ReceiverLeg):
    """One GET of `url`, keeping how it went."""

    var url: String
    var failed: Bool
    var status: Int

    def __init__(out self, url: String):
        self.url = url
        self.failed = False
        self.status = 0

    def run(mut self) raises:
        try:
            var answer = http_call(self.url, False, 5_000_000_000, List[Header](), Optional[List[UInt8]](), 1 << 20)
            self.status = answer.status
        except _:
            self.failed = True


def test_a_cut_receiver_promises_more_than_it_sends_and_hangs_up() raises:
    """`start_cut(200, 100, "short")` answers a body of 5 bytes under a length
    of 100 and closes: the reader of the answer fails, the request is kept, and
    the receiver has hung up for a second `during`."""
    var receiver = Receiver.start_cut(200, 100, "short")
    var leg = _OneGet("http://" + receiver.addr() + "/page")
    receiver.during(leg)
    assert_true(leg.failed)
    assert_equal(len(receiver.requests()), 1)
    assert_equal(receiver.requests()[0].path, "/page")
    var again = _OneGet("http://" + receiver.addr() + "/page")
    var text = String("")
    try:
        receiver.during(again)
    except e:
        text = String(e)
    assert_equal(text, "the receiver has hung up")


def main() raises:
    test_it_listens_on_loopback_on_a_port_of_its_own()
    test_it_answers_every_request_with_its_status_and_body_and_keeps_them_in_order()
    test_start_answers_with_no_body()
    test_a_leg_that_fails_fails_during_with_its_error()
    test_a_cut_receiver_promises_more_than_it_sends_and_hangs_up()
    print("test_receiver: PASS")
