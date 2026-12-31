# =============================================================================
# test_postgres_fail.mojo: the server-free parts of the Postgres back end: how
# an error is read and told (`js_state.postgres.fail`: `server_error`,
# `describe`, `connection_lost`, `retryable`, `duration_text`, `Fail`) and the
# byte layouts of the binary array bodies and integers (`js_state.postgres.codec`).
#
# Ported from the Rust tests of crates/js-state/src/postgres:
# - tests.rs `a_refusal_is_not_retried_and_keeps_its_words`;
# - the classification half of
#   `only_serialization_failures_and_deadlocks_are_run_again_and_not_for_ever`
#   (which codes are run again);
# - the describe half of
#   `an_error_that_is_not_the_servers_is_described_with_its_cause`;
# - conn.rs `connection_lost` (the class 08 codes, the ENDED list, a statement
#   the server refused);
# - session.rs / mod.rs the Busy text (`every one of the store's {n}
#   connections stayed in use for {d}`) and `Fail::into_store` / `into_failed`.
#
# Differences from the Rust tests:
# - the Rust tests raise the errors on a live server; here an error is the
#   text komira's client raises (`PgError[<SEVERITY> <SQLSTATE>]: <message>`,
#   `PgError[transport]: ...`), so no server is started;
# - the retry loop itself (200 attempts) needs a server and is in the
#   server tests; only `retryable` is checked here;
# - Rust has no codec unit tests (the `postgres` crate encodes); the Mojo
#   codec is ours, so its layouts are pinned here byte for byte.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_state import StoreError
from js_state.postgres.codec import (
    decode_int2,
    decode_int8,
    encode_bytea_array,
    encode_int2_array,
    encode_int8_array,
    encode_text_array,
)
from js_state.postgres.fail import (
    Fail,
    connection_lost,
    describe,
    duration_text,
    retryable,
    server_error,
)


def _server(severity: String, code: String, message: String) -> String:
    """The text of a server's ErrorResponse as komira raises it."""
    return "PgError[" + severity + " " + code + "]: " + message


def _hex(bytes: List[UInt8]) -> String:
    """The bytes as lower-case hex pairs separated by spaces."""
    var digits = "0123456789abcdef"
    var out = String()
    for i in range(len(bytes)):
        if i > 0:
            out += " "
        var b = Int(bytes[i])
        out += chr(Int(digits.as_bytes()[b // 16])) + chr(Int(digits.as_bytes()[b % 16]))
    return out^


def _be32(value: Int) -> String:
    """Four big-endian bytes of the 32-bit `value` as hex pairs."""
    var v = UInt32(value) if value >= 0 else UInt32(0xFFFFFFFF) - UInt32(-value - 1)
    var out = List[UInt8]()
    out.append(UInt8((v >> 24) & 0xFF))
    out.append(UInt8((v >> 16) & 0xFF))
    out.append(UInt8((v >> 8) & 0xFF))
    out.append(UInt8(v & 0xFF))
    return _hex(out)


def _header(oid: Int, count: Int, has_null: Bool) -> String:
    """The 20-byte header of a one-dimensional array body."""
    var null = 1 if has_null else 0
    return (
        _be32(1) + " " + _be32(null) + " " + _be32(oid) + " "
        + _be32(count) + " " + _be32(1)
    )


def _bytes(text: String) -> List[UInt8]:
    """The UTF-8 bytes of `text`."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _raw(*values: Int) -> List[UInt8]:
    """The bytes with these values."""
    var out = List[UInt8]()
    for v in values:
        out.append(UInt8(v))
    return out^


# ---- describe and server_error ----------------------------------------------


def test_a_server_error_text_is_read_into_severity_code_and_message() raises:
    """`server_error` reads `PgError[ERROR 57014]: <message>` into its three
    parts, and `describe` tells it as `SEVERITY: message (SQLSTATE code)`, the
    words the server gave and not the client's empty "db error".
    Catches a describe that loses the SQLSTATE or the severity, or that
    returns the client's raw text."""
    var text = _server("ERROR", "57014", "canceling statement due to statement timeout")
    var got = server_error(text)
    assert_true(Bool(got), "a server error is read")
    var e = got.value().copy()
    assert_equal(e.severity, "ERROR")
    assert_equal(e.code, "57014")
    assert_equal(e.message, "canceling statement due to statement timeout")
    assert_equal(
        describe(text),
        "ERROR: canceling statement due to statement timeout (SQLSTATE 57014)",
    )
    assert_equal(
        describe(_server("FATAL", "57P01", "terminating connection due to administrator command")),
        "FATAL: terminating connection due to administrator command (SQLSTATE 57P01)",
    )


def test_a_detail_is_dropped_from_the_description() raises:
    """A server error that carries ` (detail: ...)` is described without it,
    as the Rust `describe` names severity, message and code only.
    Catches a detail leaking into the text a caller shows, or a message that
    keeps the detail's tail."""
    var text = _server(
        "ERROR", "23505",
        "duplicate key value violates unique constraint \"kv_pkey\" (detail: Key (k)=(a) already exists.)",
    )
    var e = server_error(text).value().copy()
    assert_equal(e.code, "23505")
    assert_equal(e.message, "duplicate key value violates unique constraint \"kv_pkey\"")
    assert_equal(
        describe(text),
        "ERROR: duplicate key value violates unique constraint \"kv_pkey\" (SQLSTATE 23505)",
    )


def test_an_error_that_is_not_the_servers_is_described_with_its_cause() raises:
    """A transport failure and a free text (a closed connection) are not
    server errors and are described as they are, never as an empty text.
    Catches a non-server error described as empty or with its cause dropped
    (the Rust test of the same name)."""
    var transport = "PgError[transport]: connection refused (os error 111)"
    assert_false(Bool(server_error(transport)), "a transport failure is not the server's")
    assert_equal(describe(transport), transport)
    var closed = "PgConnection.query: connection is closed"
    assert_false(Bool(server_error(closed)), "a free text is not the server's")
    assert_equal(describe(closed), closed)
    assert_true(describe(transport).byte_length() > 0)
    assert_false(Bool(server_error("")), "an empty text is not the server's")
    assert_equal(describe(""), "")


# ---- connection_lost ----------------------------------------------------------


def test_every_class_08_code_is_a_lost_connection() raises:
    """Every SQLSTATE of class 08 (connection exception) means the
    connection is gone.
    Catches a class-08 code that is treated as a refused statement and so not
    run again on a new connection."""
    var codes = List[String]()
    codes.append("08000")
    codes.append("08001")
    codes.append("08003")
    codes.append("08004")
    codes.append("08006")
    codes.append("08007")
    codes.append("08P01")
    for i in range(len(codes)):
        var text = _server("FATAL", codes[i], "connection exception")
        assert_true(connection_lost(text, False), "lost: " + codes[i])


def test_every_code_the_server_ends_a_session_with_is_a_lost_connection() raises:
    """The codes outside class 08 for a session the server ended (admin
    shutdown, crash shutdown, cannot connect now, idle in transaction timeout,
    idle session timeout) are lost connections.
    Catches a code missing from the ENDED list, which would fail a call a new
    connection would serve."""
    var codes = List[String]()
    codes.append("57P01")
    codes.append("57P02")
    codes.append("57P03")
    codes.append("25P03")
    codes.append("57P05")
    for i in range(len(codes)):
        var text = _server("FATAL", codes[i], "the server ended the session")
        assert_true(connection_lost(text, False), "lost: " + codes[i])


def test_a_statement_the_server_refused_is_not_a_lost_connection() raises:
    """A missing table (42P01), a canceled statement (57014), a serialization
    failure (40001), a deadlock (40P01), a lock not available (55P03) and a
    unique violation (23505) leave the connection as it was.
    Catches a refused statement taken for a dead connection (the session
    would be thrown away and the call run again for nothing)."""
    var codes = List[String]()
    codes.append("42P01")
    codes.append("57014")
    codes.append("40001")
    codes.append("40P01")
    codes.append("55P03")
    codes.append("23505")
    codes.append("42601")
    for i in range(len(codes)):
        var text = _server("ERROR", codes[i], "refused")
        assert_false(connection_lost(text, False), "kept: " + codes[i])


def test_a_closed_client_or_a_transport_failure_is_a_lost_connection() raises:
    """The client's own `closed` flag, a transport failure and a closed
    connection's text each mean the connection is gone, whatever code a server
    text carries.
    Catches a closed flag that a server text of another code hides, and a
    socket failure treated as a refused statement."""
    assert_true(connection_lost(_server("ERROR", "42P01", "no table"), True), "closed flag")
    assert_true(connection_lost("PgError[transport]: connection reset by peer", False))
    assert_true(connection_lost("PgConnection.query: connection is closed", False))
    assert_true(connection_lost("PgConnection.query: connection is closed", True))


# ---- retryable ----------------------------------------------------------------


def test_only_serialization_failures_and_deadlocks_are_retryable() raises:
    """`retryable` is true for 40001 and 40P01 and for no other code or text,
    and a store's own refusal is never retryable.
    Catches a serialization failure or a deadlock not run again, any other
    failure (a unique violation, a statement timeout, a lost connection, a
    transport failure) being run again, and a refusal retried (the Rust
    `a_refusal_is_not_retried_and_keeps_its_words`)."""
    assert_true(retryable(_server("ERROR", "40001", "could not serialize access")))
    assert_true(retryable(_server("ERROR", "40P01", "deadlock detected")))
    assert_false(retryable(_server("ERROR", "23505", "duplicate key")))
    assert_false(retryable(_server("ERROR", "57014", "canceling statement")))
    assert_false(retryable(_server("FATAL", "57P01", "terminating connection")))
    assert_false(retryable(_server("ERROR", "40002", "transaction integrity")))
    assert_false(retryable("PgError[transport]: connection reset"))
    assert_false(retryable("PgConnection.query: connection is closed"))
    assert_true(Fail.pg(_server("ERROR", "40001", "x"), False).retryable())
    assert_true(Fail.pg(_server("ERROR", "40P01", "x"), False).retryable())
    assert_false(Fail.pg(_server("ERROR", "23505", "x"), False).retryable())
    assert_false(Fail.refused("synchronous_commit is off").retryable())
    assert_false(Fail.tls("bad certificate").retryable())
    assert_false(Fail.busy("busy").retryable())


# ---- Fail -> StoreError -------------------------------------------------------


def test_a_refusal_keeps_its_words() raises:
    """A refusal the store made itself becomes `failed` with its own text,
    not retryable and not lost, whether or not a call was under way.
    Catches a refusal's text replaced by a generic one, or reported as
    unavailable or disconnected."""
    var text = String("synchronous_commit is off")
    assert_false(Fail.refused(text).retryable())
    assert_false(Fail.refused(text).lost())
    assert_equal(Fail.refused(text).into_store(), StoreError.failed(text))
    assert_equal(Fail.refused(text).into_failed(), StoreError.failed(text))
    assert_equal(Fail.tls("no root").into_store(), StoreError.failed("no root"))
    assert_equal(Fail.tls("no root").into_failed(), StoreError.failed("no root"))


def test_a_busy_pool_is_unavailable_with_its_text() raises:
    """A pool that gave no connection in time is `unavailable` with the
    sentence naming how many connections stayed in use and for how long
    (`every one of the store's 1 connections stayed in use for 200ms`), in
    a call and outside one.
    Catches the busy text lost or turned into a failure, and a duration
    printed in other units."""
    var why = "every one of the store's 1 connections stayed in use for " + duration_text(200_000_000)
    assert_equal(
        why, "every one of the store's 1 connections stayed in use for 200ms"
    )
    assert_equal(Fail.busy(why).into_store(), StoreError.unavailable(why))
    assert_equal(Fail.busy(why).into_failed(), StoreError.unavailable(why))
    assert_false(Fail.busy(why).lost())
    assert_equal(
        "every one of the store's 8 connections stayed in use for "
        + duration_text(10_000_000_000),
        "every one of the store's 8 connections stayed in use for 10s",
    )


def test_a_lost_connection_is_disconnected_in_a_call_and_failed_outside_one() raises:
    """A lost connection (class 08, an ENDED code, or the closed flag) is
    `disconnected` with the description for `into_store` and `failed` with the
    same description for `into_failed`.
    Catches a lost connection reported as a failure by a call (the caller
    would not know the store may come back) and one reported as disconnected
    by an open, where nothing was under way."""
    var text = _server("FATAL", "57P01", "terminating connection due to administrator command")
    var said = "FATAL: terminating connection due to administrator command (SQLSTATE 57P01)"
    assert_true(Fail.pg(text, False).lost())
    assert_equal(Fail.pg(text, False).into_store(), StoreError.disconnected(said))
    assert_equal(Fail.pg(text, False).into_failed(), StoreError.failed(said))
    var closed = "PgConnection.query: connection is closed"
    assert_true(Fail.pg(closed, True).lost())
    assert_equal(Fail.pg(closed, True).into_store(), StoreError.disconnected(closed))
    assert_equal(Fail.pg(closed, True).into_failed(), StoreError.failed(closed))
    var gone = _server("FATAL", "08006", "connection failure")
    assert_equal(
        Fail.pg(gone, False).into_store(),
        StoreError.disconnected("FATAL: connection failure (SQLSTATE 08006)"),
    )


def test_a_statement_timeout_or_lock_wait_is_unavailable() raises:
    """SQLSTATE 57014 (canceled) and 55P03 (lock not available) become
    `unavailable` with the description, in a call and outside one, and are not
    lost.
    Catches a timed-out statement reported as a plain failure (the caller
    would not answer its own caller with a retryable status)."""
    var cancel = _server("ERROR", "57014", "canceling statement due to statement timeout")
    var cancel_said = "ERROR: canceling statement due to statement timeout (SQLSTATE 57014)"
    assert_false(Fail.pg(cancel, False).lost())
    assert_equal(Fail.pg(cancel, False).into_store(), StoreError.unavailable(cancel_said))
    assert_equal(Fail.pg(cancel, False).into_failed(), StoreError.unavailable(cancel_said))
    var lock = _server("ERROR", "55P03", "could not obtain lock on row in relation \"kv\"")
    var lock_said = "ERROR: could not obtain lock on row in relation \"kv\" (SQLSTATE 55P03)"
    assert_equal(Fail.pg(lock, False).into_store(), StoreError.unavailable(lock_said))
    assert_equal(Fail.pg(lock, False).into_failed(), StoreError.unavailable(lock_said))


def test_any_other_server_error_is_failed_with_its_description() raises:
    """A unique violation, a missing table and a serialization failure that
    reaches the caller become `failed` with `SEVERITY: message (SQLSTATE
    code)`; a transport failure that is not marked closed is lost and so
    `disconnected` in a call.
    Catches the SQLSTATE dropped from a failure's text (the Rust test reads
    `SQLSTATE 23505` in it) and a failure reported as unavailable."""
    var unique = _server("ERROR", "23505", "duplicate key value violates unique constraint \"kv_pkey\"")
    var said = "ERROR: duplicate key value violates unique constraint \"kv_pkey\" (SQLSTATE 23505)"
    assert_equal(Fail.pg(unique, False).into_store(), StoreError.failed(said))
    assert_equal(Fail.pg(unique, False).into_failed(), StoreError.failed(said))
    assert_true(String(Fail.pg(unique, False).into_store()).find("SQLSTATE 23505").or_else(-1) >= 0)
    var missing = _server("ERROR", "42P01", "relation \"kbf_state.kv\" does not exist")
    assert_equal(
        Fail.pg(missing, False).into_store(),
        StoreError.failed("ERROR: relation \"kbf_state.kv\" does not exist (SQLSTATE 42P01)"),
    )
    var serial = _server("ERROR", "40001", "could not serialize access")
    assert_equal(
        Fail.pg(serial, False).into_store(),
        StoreError.failed("ERROR: could not serialize access (SQLSTATE 40001)"),
    )
    var transport = "PgError[transport]: connection reset by peer"
    assert_equal(
        Fail.pg(transport, False).into_store(),
        StoreError.disconnected(transport),
    )
    assert_equal(
        Fail.pg(transport, False).into_failed(), StoreError.failed(transport)
    )


# ---- duration_text ------------------------------------------------------------


def test_a_duration_is_written_as_rust_debug_writes_it() raises:
    """`duration_text` writes the shortest exact decimal in ns, µs, ms or s,
    as Rust's `{:?}` of a Duration does.
    Catches a wrong unit boundary (999ns, 1µs), a lost fraction (1.5s,
    1.000000001s), a fraction with trailing zeros, and a value past a unit
    rounded."""
    assert_equal(duration_text(0), "0ns")
    assert_equal(duration_text(1), "1ns")
    assert_equal(duration_text(999), "999ns")
    assert_equal(duration_text(1_000), "1µs")
    assert_equal(duration_text(1_500), "1.5µs")
    assert_equal(duration_text(999_999), "999.999µs")
    assert_equal(duration_text(1_000_000), "1ms")
    assert_equal(duration_text(1_500_000), "1.5ms")
    assert_equal(duration_text(200_000_000), "200ms")
    assert_equal(duration_text(999_999_999), "999.999999ms")
    assert_equal(duration_text(1_000_001), "1.000001ms")
    assert_equal(duration_text(1_000_000_000), "1s")
    assert_equal(duration_text(1_500_000_000), "1.5s")
    assert_equal(duration_text(1_000_000_001), "1.000000001s")
    assert_equal(duration_text(10_000_000_000), "10s")
    assert_equal(duration_text(61_000_000_000), "61s")
    assert_equal(duration_text(2_050_000_000), "2.05s")


# ---- codec --------------------------------------------------------------------


def test_an_empty_array_is_twelve_bytes_with_no_dimension() raises:
    """An empty array of each element type is ndim 0, hasnull 0 and the
    element OID (20 int8, 21 int2, 25 text, 17 bytea), nothing else.
    Catches an empty array written with a dimension (the server would refuse
    a zero-size one) or the wrong element type."""
    assert_equal(
        _hex(encode_int8_array(List[Int64]())),
        _be32(0) + " " + _be32(0) + " " + _be32(20),
    )
    assert_equal(
        _hex(encode_int2_array(List[Int16]())),
        _be32(0) + " " + _be32(0) + " " + _be32(21),
    )
    assert_equal(
        _hex(encode_text_array(List[String]())),
        _be32(0) + " " + _be32(0) + " " + _be32(25),
    )
    assert_equal(
        _hex(encode_bytea_array(List[Optional[List[UInt8]]]())),
        _be32(0) + " " + _be32(0) + " " + _be32(17),
    )
    assert_equal(len(encode_int8_array(List[Int64]())), 12)


def test_an_int8_array_is_big_endian_with_negatives_in_twos_complement() raises:
    """An int8 array of 1, -2 and the extremes has the 20-byte header
    (ndim 1, hasnull 0, OID 20, size, lower bound 1) and per element a length
    of 8 and the eight big-endian bytes.
    Catches little-endian output, a negative written as its magnitude, a
    wrong element length and a lower bound of 0."""
    var values = List[Int64]()
    values.append(1)
    values.append(-2)
    values.append(Int64.MAX)
    values.append(Int64.MIN)
    var want = _header(20, 4, False)
    want += " " + _be32(8) + " 00 00 00 00 00 00 00 01"
    want += " " + _be32(8) + " ff ff ff ff ff ff ff fe"
    want += " " + _be32(8) + " 7f ff ff ff ff ff ff ff"
    want += " " + _be32(8) + " 80 00 00 00 00 00 00 00"
    assert_equal(_hex(encode_int8_array(values)), want)


def test_an_int2_array_is_two_big_endian_bytes_a_element() raises:
    """An int2 array of 7, -1 and -32768 has OID 21 and per element a length
    of 2 and two big-endian bytes.
    Catches an int2 written as four bytes or with its sign lost."""
    var values = List[Int16]()
    values.append(7)
    values.append(-1)
    values.append(Int16.MIN)
    var want = _header(21, 3, False)
    want += " " + _be32(2) + " 00 07"
    want += " " + _be32(2) + " ff ff"
    want += " " + _be32(2) + " 80 00"
    assert_equal(_hex(encode_int2_array(values)), want)


def test_a_text_array_counts_bytes_not_characters() raises:
    """A text array of "a", "" and a multi-byte text ("é" and "日本" are two
    and three bytes each) has OID 25 and per element the byte length and the
    UTF-8 bytes; an empty element has length 0, not -1.
    Catches a length counted in characters, an empty text written as NULL,
    and a text that is not UTF-8."""
    var values = List[String]()
    values.append("a")
    values.append("")
    values.append("é日本")
    var want = _header(25, 3, False)
    want += " " + _be32(1) + " 61"
    want += " " + _be32(0)
    want += " " + _be32(8) + " c3 a9 e6 97 a5 e6 9c ac"
    assert_equal(_hex(encode_text_array(values)), want)


def test_a_bytea_array_marks_a_null_element_with_length_minus_one() raises:
    """A bytea array of a value, a NULL and an empty value sets hasnull to 1
    and writes the NULL as a length of -1 with no bytes; an empty value has
    length 0.
    Catches hasnull left 0 (the server would misread the body), a NULL
    written as an empty value, and a length of -1 written unsigned."""
    var values = List[Optional[List[UInt8]]]()
    values.append(Optional[List[UInt8]](_raw(0, 255, 16)))
    values.append(Optional[List[UInt8]]())
    values.append(Optional[List[UInt8]](List[UInt8]()))
    var want = _header(17, 3, True)
    want += " " + _be32(3) + " 00 ff 10"
    want += " " + _be32(-1)
    want += " " + _be32(0)
    assert_equal(_be32(-1), "ff ff ff ff")
    assert_equal(_hex(encode_bytea_array(values)), want)


def test_a_bytea_array_without_a_null_has_hasnull_zero() raises:
    """A bytea array whose elements are all present keeps hasnull at 0.
    Catches hasnull set for every non-empty array."""
    var values = List[Optional[List[UInt8]]]()
    values.append(Optional[List[UInt8]](_raw(1)))
    var want = _header(17, 1, False) + " " + _be32(1) + " 01"
    assert_equal(_hex(encode_bytea_array(values)), want)


def test_an_int2_and_an_int8_decode_from_big_endian() raises:
    """`decode_int2` reads two bytes and `decode_int8` eight, big-endian and
    signed.
    Catches little-endian reads and a negative read as a large positive."""
    assert_equal(decode_int2(_raw(0, 7)), Int16(7))
    assert_equal(decode_int2(_raw(255, 254)), Int16(-2))
    assert_equal(decode_int2(_raw(128, 0)), Int16.MIN)
    assert_equal(decode_int2(_raw(1, 0)), Int16(256))
    assert_equal(decode_int8(_raw(0, 0, 0, 0, 0, 0, 0, 1)), Int64(1))
    assert_equal(decode_int8(_raw(255, 255, 255, 255, 255, 255, 255, 254)), Int64(-2))
    assert_equal(decode_int8(_raw(128, 0, 0, 0, 0, 0, 0, 0)), Int64.MIN)
    assert_equal(decode_int8(_raw(0, 0, 0, 1, 0, 0, 0, 0)), Int64(4294967296))


def _raises_int2(bytes: List[UInt8]) -> Bool:
    """Whether `decode_int2` refuses `bytes`."""
    try:
        _ = decode_int2(bytes)
        return False
    except:
        return True


def _raises_int8(bytes: List[UInt8]) -> Bool:
    """Whether `decode_int8` refuses `bytes`."""
    try:
        _ = decode_int8(bytes)
        return False
    except:
        return True


def test_an_integer_of_the_wrong_length_is_refused() raises:
    """`decode_int2` refuses anything but two bytes and `decode_int8`
    anything but eight, including no bytes and one byte too many.
    Catches a short or long value read from the front and so returned as a
    number (a corrupt row would pass as a valid one)."""
    assert_true(_raises_int2(List[UInt8]()), "int2 of none")
    assert_true(_raises_int2(_raw(1)), "int2 of one")
    assert_true(_raises_int2(_raw(0, 0, 1)), "int2 of three")
    assert_true(_raises_int2(_raw(0, 0, 0, 0)), "int2 of four")
    assert_false(_raises_int2(_raw(0, 1)), "int2 of two")
    assert_true(_raises_int8(List[UInt8]()), "int8 of none")
    assert_true(_raises_int8(_raw(0, 0, 0, 1)), "int8 of four")
    assert_true(_raises_int8(_raw(0, 0, 0, 0, 0, 0, 1)), "int8 of seven")
    assert_true(_raises_int8(_raw(0, 0, 0, 0, 0, 0, 0, 0, 1)), "int8 of nine")
    assert_false(_raises_int8(_raw(0, 0, 0, 0, 0, 0, 0, 1)), "int8 of eight")


def main() raises:
    test_a_server_error_text_is_read_into_severity_code_and_message()
    test_a_detail_is_dropped_from_the_description()
    test_an_error_that_is_not_the_servers_is_described_with_its_cause()
    test_every_class_08_code_is_a_lost_connection()
    test_every_code_the_server_ends_a_session_with_is_a_lost_connection()
    test_a_statement_the_server_refused_is_not_a_lost_connection()
    test_a_closed_client_or_a_transport_failure_is_a_lost_connection()
    test_only_serialization_failures_and_deadlocks_are_retryable()
    test_a_refusal_keeps_its_words()
    test_a_busy_pool_is_unavailable_with_its_text()
    test_a_lost_connection_is_disconnected_in_a_call_and_failed_outside_one()
    test_a_statement_timeout_or_lock_wait_is_unavailable()
    test_any_other_server_error_is_failed_with_its_description()
    test_a_duration_is_written_as_rust_debug_writes_it()
    test_an_empty_array_is_twelve_bytes_with_no_dimension()
    test_an_int8_array_is_big_endian_with_negatives_in_twos_complement()
    test_an_int2_array_is_two_big_endian_bytes_a_element()
    test_a_text_array_counts_bytes_not_characters()
    test_a_bytea_array_marks_a_null_element_with_length_minus_one()
    test_a_bytea_array_without_a_null_has_hasnull_zero()
    test_an_int2_and_an_int8_decode_from_big_endian()
    test_an_integer_of_the_wrong_length_is_refused()
    print("test_postgres_fail: PASS")
