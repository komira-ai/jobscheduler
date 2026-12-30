# =============================================================================
# test_caller.mojo: who makes a call and what that caller may do
# (js_job_service.caller).
#
# The port of crates/js-lease-server/src/job_api/roles_tests.rs
# (`every_answer_has_its_outcome`, `only_an_operator_passes_the_fleet_gate`,
# `a_reader_reads_every_job_and_writes_nothing`) and of the token check of
# config/tokens.rs (`Clients::identify`: every client's digest compared, the
# last match wins, a token one byte off or one byte more is no client's) and
# api.rs (`bearer`: the scheme in any case, the first space, the rest as the
# token). The jobs the role table is read on are records built by hand
# (js_jobs.codec.fixtures), where Rust inserts them into tables.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from connect import (
    GRPC_STATUS_ABORTED,
    GRPC_STATUS_ALREADY_EXISTS,
    GRPC_STATUS_CANCELLED,
    GRPC_STATUS_DATA_LOSS,
    GRPC_STATUS_DEADLINE_EXCEEDED,
    GRPC_STATUS_FAILED_PRECONDITION,
    GRPC_STATUS_INTERNAL,
    GRPC_STATUS_INVALID_ARGUMENT,
    GRPC_STATUS_NOT_FOUND,
    GRPC_STATUS_OK,
    GRPC_STATUS_OUT_OF_RANGE,
    GRPC_STATUS_PERMISSION_DENIED,
    GRPC_STATUS_RESOURCE_EXHAUSTED,
    GRPC_STATUS_UNAUTHENTICATED,
    GRPC_STATUS_UNAVAILABLE,
    GRPC_STATUS_UNIMPLEMENTED,
    GRPC_STATUS_UNKNOWN,
)

from js_config.clients import Client, ClientClass, Clients, Role
from js_jobs import ClientName, JobRecord
from js_jobs.codec.fixtures import bare_job
from js_proto.job import RefusalCode

from js_job_service.caller import (
    Caller,
    OPERATOR_ONLY,
    READ_ONLY,
    admitted,
    bearer,
    identify,
    operator,
    outcome,
    writer,
)
from js_job_service.status import CallStatus
from js_job_service.testing import (
    TOKEN_BRIDGE,
    TOKEN_CI,
    TOKEN_OPS,
    TOKEN_OTHER,
    clients,
    client_of,
    expect,
)


def _caller(name: String, role: Role) -> Caller:
    return Caller(name.copy(), role)


def _of(code: UInt8) -> String:
    """The outcome of an answer with the gRPC code `code`."""
    return String(outcome(Optional[CallStatus](CallStatus(code, String("m")))))


def _job_of(client: Optional[String]) raises -> JobRecord:
    """A job of the client `client` (none: recorded before clients were
    named)."""
    var record = bare_job()
    if client:
        record.client = Optional[ClientName](ClientName.parse(client.value()))
    else:
        record.client = None
    return record^


def test_every_answer_has_its_outcome() raises:
    """The outcome of every gRPC code, of a hidden job and of a refusal: `ok`,
    `denied` for a permission refusal, an unauthenticated call and a job of
    another client (although its wire answer is NOT_FOUND `unknown-job`, the
    same as a job with no row), `not-found` for a plain NOT_FOUND, `refused`
    for a fault of the request, `failed` for the rest. Catches a denial logged
    as not found, a refusal logged as a server failure, and a hidden job whose
    answer differs on the wire from an unknown one."""
    assert_equal(String(outcome(None)), "ok")
    var hidden = CallStatus.hidden_job()
    assert_equal(hidden.code, GRPC_STATUS_NOT_FOUND)
    assert_equal(hidden.message, "unknown-job")
    assert_equal(String(outcome(Optional[CallStatus](hidden^))), "denied")
    assert_equal(
        String(outcome(Optional[CallStatus](CallStatus.not_found(String("unknown-job"))))),
        "not-found",
    )
    var conflict = CallStatus.refused(
        RefusalCode(RefusalCode.REFUSAL_CODE_JOB_ID_CONFLICT), String("x")
    )
    assert_equal(String(outcome(Optional[CallStatus](conflict^))), "refused")
    assert_equal(_of(GRPC_STATUS_OK), "ok")
    assert_equal(_of(GRPC_STATUS_CANCELLED), "failed")
    assert_equal(_of(GRPC_STATUS_UNKNOWN), "failed")
    assert_equal(_of(GRPC_STATUS_INVALID_ARGUMENT), "refused")
    assert_equal(_of(GRPC_STATUS_DEADLINE_EXCEEDED), "failed")
    assert_equal(_of(GRPC_STATUS_NOT_FOUND), "not-found")
    assert_equal(_of(GRPC_STATUS_ALREADY_EXISTS), "refused")
    assert_equal(_of(GRPC_STATUS_PERMISSION_DENIED), "denied")
    assert_equal(_of(GRPC_STATUS_RESOURCE_EXHAUSTED), "failed")
    assert_equal(_of(GRPC_STATUS_FAILED_PRECONDITION), "refused")
    assert_equal(_of(GRPC_STATUS_ABORTED), "failed")
    assert_equal(_of(GRPC_STATUS_OUT_OF_RANGE), "refused")
    assert_equal(_of(GRPC_STATUS_UNIMPLEMENTED), "failed")
    assert_equal(_of(GRPC_STATUS_INTERNAL), "failed")
    assert_equal(_of(GRPC_STATUS_UNAVAILABLE), "failed")
    assert_equal(_of(GRPC_STATUS_DATA_LOSS), "failed")
    assert_equal(_of(GRPC_STATUS_UNAUTHENTICATED), "denied")


def test_only_an_operator_passes_the_fleet_gate() raises:
    """A client is PERMISSION_DENIED `operator-only`, a request no bearer check
    admitted UNAUTHENTICATED with an empty message; a client's listing is held
    to its own name while an operator's is not. Catches a client let through
    to the fleet, a gate that admits a call with no caller, and an operator's
    listing cut to its own jobs."""
    var ops = _caller("ops", Role.Operator)
    var ci = _caller("ci", Role.Client)
    ops.operator()
    var denied = Optional[CallStatus]()
    try:
        ci.operator()
    except e:
        denied = Optional[CallStatus](e^)
    expect(denied, GRPC_STATUS_PERMISSION_DENIED, String(OPERATOR_ONLY))

    var none = Optional[CallStatus]()
    try:
        _ = admitted(None)
    except e:
        none = Optional[CallStatus](e^)
    expect(none, GRPC_STATUS_UNAUTHENTICATED, "")
    assert_equal(admitted(Optional[Caller](ci.copy())), ci)
    assert_equal(ci.only_jobs_of().value(), "ci")
    assert_false(Bool(ops.only_jobs_of()))

    var gated = Optional[CallStatus]()
    try:
        operator(Optional[Caller](ci.copy()))
    except e:
        gated = Optional[CallStatus](e^)
    expect(gated, GRPC_STATUS_PERMISSION_DENIED, "operator-only")
    var ungated = Optional[CallStatus]()
    try:
        operator(None)
    except e:
        ungated = Optional[CallStatus](e^)
    expect(ungated, GRPC_STATUS_UNAUTHENTICATED, "")
    operator(Optional[Caller](ops.copy()))


def test_a_reader_reads_every_job_and_writes_nothing() raises:
    """What each role may read and write, on a job of its own, a job of another
    client and a job with no client: a client reads and owns its own job only
    and writes; a reader reads every job, owns none but its own, is not held to
    its name in a listing, is refused the fleet `operator-only`, and is the one
    role not shown a job's secrets; an operator reads, owns and writes
    everything. Catches a reader that may cancel, a reader whose listing is cut
    to its own jobs, a reader let through the fleet gate, and a write gate that
    also stops a client or an operator."""
    var ci = _caller("ci", Role.Client)
    var bridge = _caller("bridge", Role.Reader)
    var ops = _caller("ops", Role.Operator)
    var of_ci = _job_of(Optional[String]("ci"))
    var of_bridge = _job_of(Optional[String]("bridge"))
    var of_none = _job_of(None)

    assert_true(ci.reads(of_ci))
    assert_false(ci.reads(of_bridge))
    assert_false(ci.reads(of_none))
    assert_true(ci.owns(of_ci))
    assert_false(ci.owns(of_bridge))
    assert_false(ci.owns(of_none))

    assert_true(bridge.reads(of_ci))
    assert_true(bridge.reads(of_bridge))
    assert_true(bridge.reads(of_none))
    assert_false(bridge.owns(of_ci))
    assert_true(bridge.owns(of_bridge))
    assert_false(bridge.owns(of_none))

    assert_true(ops.reads(of_ci))
    assert_true(ops.reads(of_bridge))
    assert_true(ops.reads(of_none))
    assert_true(ops.owns(of_ci))
    assert_true(ops.owns(of_bridge))
    assert_true(ops.owns(of_none))

    assert_true(ci.sees_secrets())
    assert_false(bridge.sees_secrets())
    assert_true(ops.sees_secrets())

    ci.writes()
    ops.writes()
    var refused = Optional[CallStatus]()
    try:
        bridge.writes()
    except e:
        refused = Optional[CallStatus](e^)
    expect(refused, GRPC_STATUS_PERMISSION_DENIED, String(READ_ONLY))
    assert_equal(String(READ_ONLY), "read-only")
    assert_equal(String(outcome(refused)), "denied")

    var fleet = Optional[CallStatus]()
    try:
        bridge.operator()
    except e:
        fleet = Optional[CallStatus](e^)
    expect(fleet, GRPC_STATUS_PERMISSION_DENIED, String(OPERATOR_ONLY))
    assert_false(Bool(bridge.only_jobs_of()))


def test_the_write_gate_names_the_caller_it_lets_through() raises:
    """`writer` is the caller of a submit or a cancel: a client or an operator
    comes back as itself, a reader is PERMISSION_DENIED `read-only`, and a
    call no bearer check admitted is UNAUTHENTICATED."""
    var ci = _caller("ci", Role.Client)
    assert_equal(writer(Optional[Caller](ci.copy())), ci)
    var ops = _caller("ops", Role.Operator)
    assert_equal(writer(Optional[Caller](ops.copy())), ops)
    var reader = Optional[CallStatus]()
    try:
        _ = writer(Optional[Caller](_caller("bridge", Role.Reader)))
    except e:
        reader = Optional[CallStatus](e^)
    expect(reader, GRPC_STATUS_PERMISSION_DENIED, "read-only")
    var nobody = Optional[CallStatus]()
    try:
        _ = writer(None)
    except e:
        nobody = Optional[CallStatus](e^)
    expect(nobody, GRPC_STATUS_UNAUTHENTICATED, "")


def test_a_caller_writes_its_name_and_role() raises:
    """A caller writes `name (role)`; callers are equal when both are."""
    var ci = _caller("ci", Role.Client)
    assert_equal(String(ci), "ci (client)")
    assert_true(ci == _caller("ci", Role.Client))
    assert_true(ci != _caller("ci", Role.Reader))
    assert_true(ci != _caller("other", Role.Client))


def test_the_bearer_scheme_is_read_in_any_case_and_the_rest_is_the_token() raises:
    """`Bearer <token>`: the scheme in any case, the token everything after
    the first space (`Bearer a b` is `a b`, `Bearer ` the empty token); another
    scheme, no space after it, a leading space or nothing at all is no token."""
    assert_equal(bearer("Bearer abc").value(), "abc")
    assert_equal(bearer("bearer abc").value(), "abc")
    assert_equal(bearer("BEARER abc").value(), "abc")
    assert_equal(bearer("BeArEr abc").value(), "abc")
    assert_equal(bearer("Bearer a b").value(), "a b")
    assert_equal(bearer("Bearer ").value(), "")
    assert_false(Bool(bearer("Basic abc")))
    assert_false(Bool(bearer("Bearerabc")))
    assert_false(Bool(bearer("Bearer")))
    assert_false(Bool(bearer(" Bearer abc")))
    assert_false(Bool(bearer("")))
    assert_false(Bool(bearer("Bearers abc")))
    assert_false(Bool(bearer("Beare abc")))


def _identified(token: String, set: Clients) -> Optional[Caller]:
    return identify(set, token.as_bytes())


def test_each_clients_token_names_its_client_and_role() raises:
    """The token of each client names that client and its role, and no other."""
    var set = clients()
    assert_equal(
        _identified(String(TOKEN_OPS), set).value(), _caller("ops", Role.Operator)
    )
    assert_equal(
        _identified(String(TOKEN_CI), set).value(), _caller("ci", Role.Client)
    )
    assert_equal(
        _identified(String(TOKEN_OTHER), set).value(), _caller("other", Role.Client)
    )
    assert_equal(
        _identified(String(TOKEN_BRIDGE), set).value(), _caller("bridge", Role.Reader)
    )


def test_a_token_that_is_not_a_clients_names_no_one() raises:
    """A token one byte off, a prefix of a token, a token and one byte more,
    the empty token and another client's token with a byte changed are no
    client's."""
    var set = clients()
    var token = String(TOKEN_CI)
    var off = String(token[byte=0 : token.byte_length() - 1]) + "X"
    assert_false(Bool(_identified(off, set)))
    assert_false(Bool(_identified(String(token[byte=0 : token.byte_length() - 1]), set)))
    assert_false(Bool(_identified(token + "0", set)))
    assert_false(Bool(_identified(String(), set)))
    assert_false(Bool(_identified("stranger-token-0123456789-abcdefghijklmn", set)))


def test_the_last_client_that_matches_is_the_one_named() raises:
    """Every client's digest is compared, and when two clients hold one token
    (a set the configuration refuses, but a caller of `identify` may hold) the
    last in the order is the one named."""
    var each = List[Client]()
    each.append(client_of("first", Role.Client, TOKEN_CI))
    each.append(client_of("second", Role.Operator, TOKEN_CI))
    var set = Clients(each^, List[ClientClass](), List[String]())
    assert_equal(
        _identified(String(TOKEN_CI), set).value(), _caller("second", Role.Operator)
    )


def test_a_set_of_no_clients_names_no_one() raises:
    """With no client in force no token names anyone."""
    var set = Clients(List[Client](), List[ClientClass](), List[String]())
    assert_false(Bool(_identified(String(TOKEN_OPS), set)))


def main() raises:
    test_every_answer_has_its_outcome()
    test_only_an_operator_passes_the_fleet_gate()
    test_a_reader_reads_every_job_and_writes_nothing()
    test_the_write_gate_names_the_caller_it_lets_through()
    test_a_caller_writes_its_name_and_role()
    test_the_bearer_scheme_is_read_in_any_case_and_the_rest_is_the_token()
    test_each_clients_token_names_its_client_and_role()
    test_a_token_that_is_not_a_clients_names_no_one()
    test_the_last_client_that_matches_is_the_one_named()
    test_a_set_of_no_clients_names_no_one()
    print("test_caller: PASS")
