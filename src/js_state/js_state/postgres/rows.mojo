# =============================================================================
# rows.mojo: the parameters the store sends komira's client and the cells it
# reads back.
#
# Not a file of the Rust crate: the Rust `postgres` crate converts Rust values
# to parameters (`ToSql`) and reads cells (`Row::get`) itself. Komira's client
# takes `PgValue`s and reads `PgRow`s whose getters raise a plain `Error`, so
# this file builds the parameters (an array parameter is the binary body of
# `codec.mojo`, sent as a `bytea` parameter whose bytes are that body) and
# reads each cell into a Mojo value, raising a `Fail`.
#
# Differences from the Rust code: a cell the client cannot read (a column of
# another type, a body of the wrong length) is a `Fail.refused` that says so;
# Rust's `Row::get` panics there. A NULL `bytea` cell reads as absent where the
# caller asks for an optional value.
# =============================================================================

from db_postgres.wire.pg_types import OID_INT8, PgRows, PgValue

from .codec import (
    decode_int2,
    encode_bytea_array,
    encode_int2_array,
    encode_int8_array,
    encode_int8_array_opt,
    encode_text_array,
)
from .fail import Fail


def value_text(text: String) -> PgValue:
    """A `text` parameter."""
    return PgValue.text(text.copy())


def value_int8(n: Int64) -> PgValue:
    """A `bigint` parameter."""
    return PgValue.int8(n)


def value_over(over: Optional[Int64]) -> PgValue:
    """The clock override of a statement: the injected reading in
    microseconds, or NULL to read the database's clock."""
    if over:
        return PgValue.int8(over.value())
    return PgValue.null(OID_INT8)


def value_body(body: List[UInt8]) -> PgValue:
    """A parameter whose binary body is `body` (an array the statement casts,
    such as `$1::text[]`): komira's `bytea` parameter sends its bytes as they
    are."""
    return PgValue.bytea(String(StringSlice(unsafe_from_utf8=Span(body))))


def value_texts(values: List[String]) -> PgValue:
    """A `text[]` parameter."""
    return value_body(encode_text_array(values))


def value_int8s(values: List[Int64]) -> PgValue:
    """An `int8[]` parameter."""
    return value_body(encode_int8_array(values))


def value_int8s_opt(values: List[Optional[Int64]]) -> PgValue:
    """An `int8[]` parameter whose elements may be NULL."""
    return value_body(encode_int8_array_opt(values))


def value_int2s(values: List[Int16]) -> PgValue:
    """An `int2[]` parameter."""
    return value_body(encode_int2_array(values))


def value_byteas(values: List[Optional[List[UInt8]]]) -> PgValue:
    """A `bytea[]` parameter whose elements may be NULL."""
    return value_body(encode_bytea_array(values))


def unreadable(e: Error) -> Fail:
    """The failure of a cell the client could not read."""
    return Fail.refused(
        String("the server's answer could not be read: ") + String(e)
    )


def cell_text(rows: PgRows, i: Int, col: Int) raises Fail -> String:
    """Column `col` of row `i` as text."""
    try:
        return rows.row(i).get_text(col)
    except e:
        raise unreadable(e)  # cov: unreachable the statement fixes the column and the client reads the bytes of any cell as text


def cell_bytes(rows: PgRows, i: Int, col: Int) raises Fail -> List[UInt8]:
    """Column `col` of row `i` as bytes (a `bytea` cell, or text)."""
    try:
        var text = rows.row(i).get_text(col)
        var out = List[UInt8]()
        out.extend(Span(text.as_bytes()))
        return out^
    except e:
        raise unreadable(e)  # cov: unreachable the statement fixes the column and the client reads the bytes of any cell as text


def cell_opt_bytes(
    rows: PgRows, i: Int, col: Int
) raises Fail -> Optional[List[UInt8]]:
    """Column `col` of row `i` as bytes, or absent when it is NULL."""
    try:
        if rows.row(i).is_null(col):
            return Optional[List[UInt8]]()
    except e:
        raise unreadable(e)  # cov: unreachable is_null does not fail for a column the statement fixes
    return Optional[List[UInt8]](cell_bytes(rows, i, col))


def cell_int8(rows: PgRows, i: Int, col: Int) raises Fail -> Int64:
    """Column `col` of row `i` as a `bigint`."""
    try:
        return rows.row(i).get_int8(col)
    except e:
        raise unreadable(e)


def cell_opt_int8(
    rows: PgRows, i: Int, col: Int
) raises Fail -> Optional[Int64]:
    """Column `col` of row `i` as a `bigint`, or absent when it is NULL."""
    try:
        return rows.row(i).get_opt_int8(col)
    except e:
        raise unreadable(e)


def cell_int2(rows: PgRows, i: Int, col: Int) raises Fail -> Int16:
    """Column `col` of row `i` as a `smallint`."""
    var body = cell_bytes(rows, i, col)
    try:
        return decode_int2(body)
    except e:
        raise unreadable(e)
