# =============================================================================
# test_own_host_http.mojo: `HttpLease`, the own-host routes over HTTPS with the host's certificate,
# and the cordon verb over it (js_agent_admin.own_host, js_agent_admin.cordon).
#
# Ports crates/js-agent/tests/agent/cordon/http.rs against a stand-in of the lease server on
# loopback (js_agent_core.standin) in place of the real server the Rust tests start: the client
# names the holder and reads whose the cordon is (the bodies it sends are checked byte for byte),
# an answer that is not a host reading is not understood on each route, a server that cannot be
# reached is a server error that never prints the key, and the verb run over the real client
# renews and lifts as the fake-server tests say, ends 3 on another holder's cordon and 1 on a
# refused certificate.
#
# Not ported, with the reason: the Rust tests that enrol a host on a real lease server (the
# certificate of another host refused on the three routes, a restarted server, a server that forgot
# its jobs) need the lease server itself, which this package does not have; the refusals they
# show are each answered here by a canned reply of the same status and code. The stand-in does not
# tell GET from POST, so the three routes are told apart by their path and body.
#
# Catches: a route with a wrong path or body key, a take-over sent when it was not asked, a field of
# a reply that is dropped (`held_by_other`, the cordon's holder, `expires_in_ms`), a reply of an earlier
# server without the new fields that is refused, a 409 `unknown-host` worded as a refusal, a refusal that loses the
# server's code (or a status with no code that is not `http-<status>`), an answer that is not a host
# reading taken for one, an unreachable server reported as a usage error, a key written in an error,
# a flag the client cannot use that is not named, and a verb whose renewals or lift do not reach the server.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_agent_core.standin import CA_CERT, HOST_CERT, HOST_KEY, Canned, StandIn
from js_types import CordonHolder

from js_agent_admin.cordon import SystemConnector
from js_agent_admin.fake import FakePace, drive_with, linux_machine
from js_agent_admin.own_host import HttpLease, LeaseError, RequestLimit

comptime _HEAD = "/v1/hosts/mac-1"


def _lease(url: String) raises -> HttpLease:
    """The own-host routes of `mac-1` at `url`, with the test host certificate."""
    return HttpLease.connect(
        url, String(HOST_CERT), String(HOST_KEY), Optional[String](String(CA_CERT)), "mac-1", RequestLimit.default()
    )


def _holder(name: String) raises -> CordonHolder:
    return CordonHolder.new(name)


def _reading(extra: String) -> String:
    """A host reading of `mac-1` with the members of `extra` (each starting with a comma) added."""
    return '{"id":"mac-1","state":"live","epoch":1,"leases":0,"releasing":false' + extra + "}"


def _answers(bodies: List[String]) -> List[Canned]:
    var out = List[Canned]()
    for body in bodies:
        out.append(Canned.json(200, body.copy()))
    return out^


def _words(text: String) -> List[String]:
    var out = List[String]()
    for piece in text.split(" "):
        out.append(String(piece))
    return out^


def _cordon_error(mut lease: HttpLease) -> LeaseError:
    try:
        _ = lease.cordon(60)
    except e:
        return e^
    return LeaseError.unusable("no error")


def test_the_client_reads_a_host_and_a_cordon_and_a_lift() raises:
    """A read, a cordon of 120 s and an uncordon go to their own paths with the bodies the route takes (none, the
    lease length, `{}`), and every member of a full reading is read: the id, the state, the epoch, the session start,
    the leases, the lease, the releasing flag, the mark, the cordon with its expiry, time left and holder, the taint,
    the agent version and the runtime; `already_cordoned` and `lifted` are read from their routes.

    Catches: a client that sends the wrong path, drops `already_cordoned` or `lifted`, or reads the expiry wrong."""
    var full = _reading(
        ',"session_started_ms":1700,"lease":"1-1","mark":"held",'
        + '"cordon":{"expires_at_ms":9000,"expires_in_ms":600,"holder":"alice"},'
        + '"taint":{"reason":"disk","run_id":"r1","check":"c"},"agent_version":"0.1.0","runtime":"crun"'
    )
    var bodies = List[String]()
    bodies.append(full.copy())
    bodies.append(_reading(',"already_cordoned":false,"cordon":{"expires_at_ms":9000,"expires_in_ms":120000}'))
    bodies.append(_reading(',"lifted":true'))
    var standin = StandIn.start(_answers(bodies))
    var lease = _lease(standin.url())
    var read = lease.host()
    assert_equal(read.id, "mac-1")
    assert_equal(read.state, "live")
    assert_equal(read.epoch, UInt64(1))
    assert_equal(read.session_started_ms.value(), UInt64(1700))
    assert_equal(read.leases, UInt64(0))
    assert_equal(read.lease.value(), "1-1")
    assert_false(read.releasing)
    assert_equal(read.mark.value(), "held")
    var cordon = read.cordon.value().copy()
    assert_equal(cordon.expires_at_ms, UInt64(9000))
    assert_equal(cordon.expires_in_ms.value(), UInt64(600))
    assert_equal(cordon.holder.value(), "alice")
    assert_equal(read.taint.value().reason, "disk")
    assert_equal(read.taint.value().run_id.value(), "r1")
    assert_equal(read.taint.value().check.value(), "c")
    assert_equal(read.agent_version.value(), "0.1.0")
    assert_equal(read.runtime.value(), "crun")

    var placed = lease.cordon(120)
    assert_false(placed.already_cordoned)
    assert_false(placed.held_by_other)
    assert_equal(placed.host.cordon.value().expires_at_ms, UInt64(9000))
    assert_equal(placed.host.cordon.value().expires_in_ms.value(), UInt64(120000))
    assert_false(Bool(placed.host.cordon.value().holder))

    var lifted = lease.uncordon()
    assert_true(lifted.lifted)
    assert_false(lifted.held_by_other)

    var heard = standin.finish()
    assert_equal(len(heard), 3)
    assert_equal(heard[0].path, _HEAD)
    assert_equal(heard[0].body, "")
    assert_equal(heard[1].path, _HEAD + ":cordon")
    assert_equal(heard[1].body, '{"lease_secs":120}')
    assert_equal(heard[2].path, _HEAD + ":uncordon")
    assert_equal(heard[2].body, "{}")
    assert_true(len(heard[0].client_leaf) > 0, "the host certificate was presented")


def test_a_reading_with_only_the_required_members_reads_as_a_bare_host() raises:
    """A reading of an earlier server (no session start, lease, mark, cordon, taint, version or runtime) reads, and
    a cordon with no `expires_in_ms` or `holder` reads with none.

    Catches: a client that refuses the answer of an earlier release."""
    var bodies = List[String]()
    bodies.append(_reading(""))
    bodies.append(_reading(',"cordon":{"expires_at_ms":5}'))
    var standin = StandIn.start(_answers(bodies))
    var lease = _lease(standin.url())
    var bare = lease.host()
    assert_false(Bool(bare.session_started_ms))
    assert_false(Bool(bare.lease))
    assert_false(Bool(bare.mark))
    assert_false(Bool(bare.cordon))
    assert_false(Bool(bare.taint))
    assert_false(Bool(bare.agent_version))
    assert_false(Bool(bare.runtime))
    var cordon = lease.host().cordon.value().copy()
    assert_equal(cordon.expires_at_ms, UInt64(5))
    assert_false(Bool(cordon.expires_in_ms))
    assert_false(Bool(cordon.holder))
    _ = standin.finish()


def test_the_client_names_the_holder_and_reads_whose_the_cordon_is() raises:
    """The cordon carries `lease_secs` and `holder`, and `take_over: true` only when a take-over is asked (the key is
    absent otherwise); the uncordon carries `holder` alone; the replies' `held_by_other` and the cordon's `holder` are
    read, and a reply of an earlier server that has neither reads as not held by another and holder-less.

    Catches: a body with a wrong key, a take-over sent when it was not asked, a field of the reply that is dropped,
    and a reply without the new fields that is refused."""
    var held = ',"cordon":{"expires_at_ms":9000,"expires_in_ms":600,"holder":"alice"}'
    var bare = ',"cordon":{"expires_at_ms":9000}'
    var bodies = List[String]()
    bodies.append(_reading(',"already_cordoned":true,"held_by_other":true' + held))
    bodies.append(_reading(',"already_cordoned":true,"held_by_other":false' + held))
    bodies.append(_reading(',"already_cordoned":false' + bare))
    bodies.append(_reading(',"lifted":false,"held_by_other":true' + held))
    bodies.append(_reading(',"lifted":true,"agent_version":"1"'))
    var standin = StandIn.start(_answers(bodies))
    var lease = _lease(standin.url())
    var me = _holder("me")

    var kept = lease.cordon_held(90, me, False)
    assert_true(kept.already_cordoned and kept.held_by_other)
    assert_equal(kept.host.cordon.value().holder.value(), "alice")
    assert_equal(kept.host.cordon.value().expires_in_ms.value(), UInt64(600))

    var taken = lease.cordon_held(90, me, True)
    assert_true(taken.already_cordoned and not taken.held_by_other)

    var earlier = lease.cordon_held(30, me, False)
    assert_true(not earlier.already_cordoned and not earlier.held_by_other)
    assert_false(Bool(earlier.host.cordon.value().holder))

    var left = lease.uncordon_held(me)
    assert_true(not left.lifted and left.held_by_other)
    var lifted = lease.uncordon_held(me)
    assert_true(lifted.lifted and not lifted.held_by_other)

    var heard = standin.finish()
    assert_equal(len(heard), 5)
    assert_equal(heard[0].path, _HEAD + ":cordon")
    assert_equal(heard[0].body, '{"lease_secs":90,"holder":"me"}')
    assert_equal(heard[1].path, _HEAD + ":cordon")
    assert_equal(heard[1].body, '{"lease_secs":90,"holder":"me","take_over":true}')
    assert_equal(heard[2].path, _HEAD + ":cordon")
    assert_equal(heard[2].body, '{"lease_secs":30,"holder":"me"}')
    assert_equal(heard[3].path, _HEAD + ":uncordon")
    assert_equal(heard[3].body, '{"holder":"me"}')
    assert_equal(heard[4].path, _HEAD + ":uncordon")
    assert_equal(heard[4].body, '{"holder":"me"}')


def test_a_refusal_says_the_servers_code_and_an_unknown_host_says_so() raises:
    """A 409 `unknown-host` is the typed unknown host; any other status with a code is a refusal by that code (a 409
    of another code too); a status with no code in its body (no body, a body that is not JSON, JSON with no `error`)
    is `http-<status>`.

    Catches: an unknown host reported as a refused certificate, which would send an operator to the wrong place, and
    a refusal that loses the server's code."""
    var answers = List[Canned]()
    answers.append(Canned.json(409, '{"error":"unknown-host"}'))
    answers.append(Canned.json(403, '{"error":"certificate-host-mismatch"}'))
    answers.append(Canned.json(409, '{"error":"invalid-cordon"}'))
    answers.append(Canned.json(500, '{"detail":"x"}'))
    answers.append(Canned(502, String("Content-Type: text/html\r\n"), String("<html>proxy</html>"), False))
    answers.append(Canned(401, String(), String(), False))
    var standin = StandIn.start(answers^)
    var lease = _lease(standin.url())
    assert_true(_cordon_error(lease) == LeaseError.unknown_host())
    assert_true(_cordon_error(lease) == LeaseError.refused("certificate-host-mismatch"))
    assert_true(_cordon_error(lease) == LeaseError.refused("invalid-cordon"))
    assert_true(_cordon_error(lease) == LeaseError.refused("http-500"))
    assert_true(_cordon_error(lease) == LeaseError.refused("http-502"))
    assert_true(_cordon_error(lease) == LeaseError.refused("http-401"))
    _ = standin.finish()


def test_every_route_reports_a_refusal() raises:
    """The read, the cordon, the uncordon and both holder routes each report a refused certificate as a refusal by its
    code.

    Catches: a route that reports a refusal as an unreachable server."""
    var answers = List[Canned]()
    for _ in range(5):
        answers.append(Canned.json(403, '{"error":"certificate-host-mismatch"}'))
    var standin = StandIn.start(answers^)
    var lease = _lease(standin.url())
    var denied = LeaseError.refused("certificate-host-mismatch")
    var me = _holder("me")
    var errors = List[LeaseError]()
    try:
        _ = lease.host()
    except e:
        errors.append(e^)
    try:
        _ = lease.uncordon()
    except e:
        errors.append(e^)
    try:
        _ = lease.cordon(60)
    except e:
        errors.append(e^)
    try:
        _ = lease.cordon_held(60, me, False)
    except e:
        errors.append(e^)
    try:
        _ = lease.uncordon_held(me)
    except e:
        errors.append(e^)
    assert_equal(len(errors), 5)
    for i in range(5):
        assert_true(errors[i] == denied)
    _ = standin.finish()


def test_an_answer_that_is_not_a_host_reading_is_not_understood() raises:
    """A 200 whose body is not what the route answers (another JSON, text that is not JSON, a member of the wrong type)
    is a server that was not understood, on each of the five routes.

    Catches: a client that crashes or invents a host from a body it could not read."""
    var answers = List[Canned]()
    for _ in range(4):
        answers.append(Canned.json(200, '{"unexpected":true}'))
    answers.append(Canned.json(200, _reading("").replace('"epoch":1', '"epoch":"one"')))
    answers.append(Canned(200, String("Content-Type: text/html\r\n"), String("<html>proxy</html>"), False))
    var standin = StandIn.start(answers^)
    var lease = _lease(standin.url())
    var me = _holder("me")
    var texts = List[String]()
    try:
        _ = lease.cordon(60)
    except e:
        texts.append(String(e))
    try:
        _ = lease.uncordon()
    except e:
        texts.append(String(e))
    try:
        _ = lease.host()
    except e:
        texts.append(String(e))
    try:
        _ = lease.cordon_held(60, me, False)
    except e:
        texts.append(String(e))
    try:
        _ = lease.host()
    except e:
        texts.append(String(e))
    try:
        _ = lease.uncordon_held(me)
    except e:
        texts.append(String(e))
    assert_equal(len(texts), 6)
    for i in range(6):
        assert_true(texts[i].startswith("the answer is not understood: "), texts[i])
    _ = standin.finish()


def test_an_understood_failure_is_typed_unusable() raises:
    """The error of an answer that is not understood is the `unusable` kind and not `unreachable` or a refusal.

    Catches: a server that answers, reported as one that could not be reached."""
    var answers = List[Canned]()
    answers.append(Canned.json(200, '{"unexpected":true}'))
    var standin = StandIn.start(answers^)
    var lease = _lease(standin.url())
    var error = LeaseError.unreachable("none")
    try:
        _ = lease.cordon(60)
    except e:
        error = e^
    assert_true(error.is_unusable())
    _ = standin.finish()


def test_a_flag_the_client_cannot_use_is_named() raises:
    """A server that is not `https://`, a certificate or key that is not there and a CA file that is not there are each
    refused by the flag that names them, and a usable set connects without sending anything.

    Catches: a missing file blamed on the wrong flag, and a host certificate sent over plain http."""
    var ca = Optional[String](String(CA_CERT))
    var limit = RequestLimit.default()

    var plain = String("none")
    try:
        _ = HttpLease.connect("http://localhost:1", String(HOST_CERT), String(HOST_KEY), ca.copy(), "mac-1", limit)
    except e:
        plain = e.flag.copy()
    assert_equal(plain, "--server")

    var no_cert = String("none")
    try:
        _ = HttpLease.connect("https://localhost:1", "absent.crt", String(HOST_KEY), ca.copy(), "mac-1", limit)
    except e:
        no_cert = e.flag.copy()
    assert_equal(no_cert, "--host-cert")

    var no_key = String("none")
    try:
        _ = HttpLease.connect("https://localhost:1", String(HOST_CERT), "absent.key", ca.copy(), "mac-1", limit)
    except e:
        no_key = e.flag.copy()
    assert_equal(no_key, "--host-key")

    var no_ca = String("none")
    try:
        _ = HttpLease.connect(
            "https://localhost:1", String(HOST_CERT), String(HOST_KEY), Optional[String]("absent-ca.pem"), "mac-1", limit
        )
    except e:
        no_ca = e.flag.copy()
    assert_equal(no_ca, "--ca-cert")

    _ = HttpLease.connect("https://localhost:1", String(HOST_CERT), String(HOST_KEY), ca.copy(), "mac-1", limit)
    _ = HttpLease.connect("https://localhost:1", String(HOST_CERT), String(HOST_KEY), None, "mac-1", limit)


def test_a_server_that_cannot_be_reached_is_unreachable_and_names_the_address() raises:
    """A server nothing listens on is the `unreachable` kind, naming the address.

    Catches: an unreachable server reported as a usage error or as a refusal."""
    var standin = StandIn.start(List[Canned]())
    var url = standin.url()
    _ = standin.finish()
    var lease = _lease(url)
    var error = _cordon_error(lease)
    assert_true(error.is_unreachable(), String(error))
    assert_true(String(error).startswith("cannot talk to " + url + ": "), String(error))


# ---- the verb over the real client --------------------------------------------------------------


def _flags(url: String, more: String) -> List[String]:
    """The flags of a run on host `h-1` of the stand-in at `url`, with the test host certificate and `more`."""
    return _words(
        "--server "
        + url
        + " --host-cert "
        + String(HOST_CERT)
        + " --host-key "
        + String(HOST_KEY)
        + " --ca-cert "
        + String(CA_CERT)
        + " --host-id h-1 "
        + more
    )


def _view(extra: String) -> String:
    """A reading of `h-1` with `extra`."""
    return '{"id":"h-1","state":"live","epoch":1,"leases":0,"releasing":false' + extra + "}"


def test_the_verb_holds_a_cordon_over_the_real_client_and_lifts_it() raises:
    """With a window of 200 s and cordons of 300 s the verb sends the cordon, one renewal (a third of 300 s in) and the
    lift to the server, each naming the holder, and prints `cordoned`, `idle` and `lifted` and no more; the server is
    asked three times and the renewal that finds the cordon placed says nothing.

    Catches: a verb whose renewals do not reach the server, and one that does not lift what it placed."""
    var held = ',"cordon":{"expires_at_ms":9000,"expires_in_ms":300000,"holder":"ops-1"}'
    var bodies = List[String]()
    bodies.append(_view(',"already_cordoned":false' + held))
    bodies.append(_view(',"already_cordoned":true' + held))
    bodies.append(_view(',"lifted":true'))
    var standin = StandIn.start(_answers(bodies))
    var pace = FakePace()
    var ran = drive_with(
        _flags(standin.url(), "--for 200s --holder ops-1"), linux_machine(), SystemConnector(), pace
    )
    assert_equal(ran.status, 0, ran.err)
    assert_equal(
        ran.out,
        "cordoned host=h-1 holder=ops-1 expires_in_ms=300000 leases=0\nidle host=h-1\nlifted host=h-1\n",
    )
    assert_equal(ran.err, "")
    var heard = standin.finish()
    assert_equal(len(heard), 3)
    assert_equal(heard[0].path, "/v1/hosts/h-1:cordon")
    assert_equal(heard[0].body, '{"lease_secs":300,"holder":"ops-1"}')
    assert_equal(heard[1].path, "/v1/hosts/h-1:cordon")
    assert_equal(heard[1].body, '{"lease_secs":300,"holder":"ops-1"}')
    assert_equal(heard[2].path, "/v1/hosts/h-1:uncordon")
    assert_equal(heard[2].body, '{"holder":"ops-1"}')
    assert_equal(len(pace.waits()), 2)
    assert_equal(pace.waits()[0], UInt64(100_000), "a renewal a third of 300 s in")


def test_a_take_over_is_sent_on_the_first_call_only_over_the_real_client() raises:
    """`--take-over` puts `take_over: true` in the first cordon body and not in the renewal.

    Catches: a take-over sent at every renewal."""
    var held = ',"cordon":{"expires_at_ms":9000,"expires_in_ms":300000,"holder":"me"}'
    var bodies = List[String]()
    bodies.append(_view(',"already_cordoned":true' + held))
    bodies.append(_view(',"already_cordoned":true' + held))
    bodies.append(_view(',"lifted":true'))
    var standin = StandIn.start(_answers(bodies))
    var ran = drive_with(
        _flags(standin.url(), "--for 200s --holder me --take-over"), linux_machine(), SystemConnector(), FakePace()
    )
    assert_equal(ran.status, 0, ran.err)
    var heard = standin.finish()
    assert_equal(heard[0].body, '{"lease_secs":300,"holder":"me","take_over":true}')
    assert_equal(heard[1].body, '{"lease_secs":300,"holder":"me"}')


def test_another_holders_cordon_over_the_real_client_is_kept_and_exits_3() raises:
    """A reply that says `held_by_other` ends the verb with status 3 and the `kept` line with the holder and the time
    left; nothing more is sent, no renewal and no lift.

    Catches: an uncordon sent for a cordon the verb did not place."""
    var held = ',"cordon":{"expires_at_ms":9000,"expires_in_ms":120000,"holder":"alice"}'
    var answers = List[Canned]()
    answers.append(Canned.json(200, _view(',"already_cordoned":true,"held_by_other":true' + held)))
    var standin = StandIn.start(answers^)
    var pace = FakePace()
    var ran = drive_with(
        _flags(standin.url(), "--for 1h --holder ops-1"), linux_machine(), SystemConnector(), pace
    )
    assert_equal(ran.status, 3)
    assert_equal(ran.out, "kept host=h-1 reason=already_cordoned holder=alice expires_in_ms=120000\n")
    assert_equal(len(pace.waits()), 0)
    var heard = standin.finish()
    assert_equal(len(heard), 1)


def test_a_refused_certificate_over_the_real_client_is_a_credential_error() raises:
    """A 403 `certificate-host-mismatch` ends the verb with status 1, calls it a credential error naming the refusal,
    says which certificate was sent for which host, and sends nothing more.

    Catches: a refused certificate reported as an unreachable server."""
    var answers = List[Canned]()
    answers.append(Canned.json(403, '{"error":"certificate-host-mismatch"}'))
    var standin = StandIn.start(answers^)
    var ran = drive_with(_flags(standin.url(), "--for 1h"), linux_machine(), SystemConnector(), FakePace())
    assert_equal(ran.status, 1)
    assert_equal(ran.out, "")
    var how = (
        "; to cordon with what the agent on this host presents, give the agent's flags file with --flags-file (such as"
        " /etc/js-agent/flags)"
    )
    assert_equal(
        ran.err,
        "js-agent cordon: credential error: cannot cordon the host: the server refused the host certificate"
        " (certificate-host-mismatch)\njs-agent cordon: it sent the host certificate "
        + String(HOST_CERT)
        + " for host h-1"
        + how
        + "\n",
    )
    assert_equal(len(standin.finish()), 1)


def test_an_unknown_host_over_the_real_client_ends_the_verb_with_status_1() raises:
    """A 409 `unknown-host` ends the verb with status 1 saying the server holds no such host.

    Catches: an unknown host reported as a refused certificate."""
    var answers = List[Canned]()
    answers.append(Canned.json(409, '{"error":"unknown-host"}'))
    var standin = StandIn.start(answers^)
    var ran = drive_with(_flags(standin.url(), "--for 1h"), linux_machine(), SystemConnector(), FakePace())
    assert_equal(ran.status, 1)
    assert_true(
        ran.err.startswith(
            "js-agent cordon: server error: cannot cordon the host: the server holds no such host"
        ),
        ran.err,
    )
    _ = standin.finish()


def test_an_answer_that_is_not_understood_ends_the_verb_with_status_1() raises:
    """A 200 with another body ends the verb with status 1 naming the first call.

    Catches: a verb that invents a host from a body it could not read."""
    var answers = List[Canned]()
    answers.append(Canned.json(200, '{"unexpected":true}'))
    var standin = StandIn.start(answers^)
    var ran = drive_with(_flags(standin.url(), "--for 1h"), linux_machine(), SystemConnector(), FakePace())
    assert_equal(ran.status, 1)
    assert_true(ran.err.contains("server error: cannot cordon the host: the answer is not understood"), ran.err)
    _ = standin.finish()


def test_a_server_that_cannot_be_reached_ends_the_verb_with_status_1_and_prints_no_key() raises:
    """A server nothing listens on is a server error with status 1 naming the address, and standard error holds no line
    of the key.

    Catches: an unreachable server reported as a usage error (status 2) or as a refusal, and a key in an error."""
    var standin = StandIn.start(List[Canned]())
    var url = standin.url()
    _ = standin.finish()
    var ran = drive_with(_flags(url, "--for 1h"), linux_machine(), SystemConnector(), FakePace())
    assert_equal(ran.status, 1)
    var start = "js-agent cordon: server error: cannot cordon the host: cannot talk to " + url
    assert_true(ran.err.startswith(start), ran.err)
    var pem = String()
    with open(String(HOST_KEY), "r") as f:
        pem = f.read()
    var second = String(pem.split("\n")[1])
    assert_true(second.byte_length() > 10)
    assert_false(ran.err.contains(second), ran.err)


def main() raises:
    test_the_client_reads_a_host_and_a_cordon_and_a_lift()
    test_a_reading_with_only_the_required_members_reads_as_a_bare_host()
    test_the_client_names_the_holder_and_reads_whose_the_cordon_is()
    test_a_refusal_says_the_servers_code_and_an_unknown_host_says_so()
    test_every_route_reports_a_refusal()
    test_an_answer_that_is_not_a_host_reading_is_not_understood()
    test_an_understood_failure_is_typed_unusable()
    test_a_flag_the_client_cannot_use_is_named()
    test_a_server_that_cannot_be_reached_is_unreachable_and_names_the_address()
    test_the_verb_holds_a_cordon_over_the_real_client_and_lifts_it()
    test_a_take_over_is_sent_on_the_first_call_only_over_the_real_client()
    test_another_holders_cordon_over_the_real_client_is_kept_and_exits_3()
    test_a_refused_certificate_over_the_real_client_is_a_credential_error()
    test_an_unknown_host_over_the_real_client_ends_the_verb_with_status_1()
    test_an_answer_that_is_not_understood_ends_the_verb_with_status_1()
    test_a_server_that_cannot_be_reached_ends_the_verb_with_status_1_and_prints_no_key()
    print("test_own_host_http: PASS")
