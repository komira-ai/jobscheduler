# =============================================================================
# build.mojo: the request of a command, built from its flags, and the
# connection its flags name.
#
# The port of `Connection::of` and `request` of `crates/js-cli/src/jobs/mod.rs`
# and `given` of `call.rs`. The Rust program encodes each flag as a message of
# its own and joins the encodings, so a later one wins over an earlier; here the
# values are merged as proto3 JSON, in the same order (the `--request` file,
# then the flags in the order of the table, then a drawn id), each checked
# alone first so a refusal names its flag, and encoded once.
# =============================================================================

from js_job_surface import Command
from json import JsonValue

from .dispatch import request_bytes
from .failure import Failure
from .lines import drawn
from .request import (
    RetryKey,
    given_value,
    merge,
    not_a_message,
    parse_json_text,
    placed,
    read_request,
    resolve_retry_key,
)
from .services import Output, Services, put
from .tree import CommandLine


struct Connection(Copyable, Movable):
    """The three flags that say where the job service is and how to speak to
    it."""

    # `--server`.
    var server: String
    # `--token-file`.
    var token_file: String
    # `--ca-cert`, when given.
    var ca_cert: Optional[String]

    def __init__(out self, var server: String, var token_file: String, var ca_cert: Optional[String]):
        """A connection to `server`."""
        self.server = server^
        self.token_file = token_file^
        self.ca_cert = ca_cert^


struct Built(Copyable, Movable):
    """The request of a command: its message's bytes and its retry key."""

    # The message, in the wire's form.
    var bytes: List[UInt8]
    # The retry key the request holds, when its command has one.
    var key: Optional[RetryKey]

    def __init__(out self, var bytes: List[UInt8], var key: Optional[RetryKey]):
        """A request of `bytes` with `key`."""
        self.bytes = bytes^
        self.key = key^


def connection_of(line: CommandLine) raises Failure -> Connection:
    """The connection the flags of `line` name. `--server` and `--token-file`
    are required here, not by the flag parser: the failure is `--server: is
    required`, then `--token-file: is required`."""
    if not line.server:
        raise Failure.flag("--server", "is required")
    if not line.token_file:
        raise Failure.flag("--token-file", "is required")
    return Connection(line.server.value().copy(), line.token_file.value().copy(), line.ca_cert.copy())


def values_of(line: CommandLine, name: String) -> List[String]:
    """The values `line` gives the flag `name`, none when it gives none."""
    for k in range(len(line.given)):
        if line.given[k].name == name:
            return line.given[k].values.copy()
    return List[String]()


def last_value(line: CommandLine, name: String) -> String:
    """The last value `line` gives the flag `name`, empty when it gives
    none."""
    var values = values_of(line, name)
    if len(values) == 0:
        return String()
    return values[len(values) - 1].copy()


def request_text[Sv: Services](path: String, mut services: Sv) raises Failure -> String:
    """The text of the request `--request` names, read from the file `path`
    or, for `-`, from standard input: `--request: <source>: <why>` when it
    cannot be read or is not JSON."""
    var stdin = String()
    if path == "-":
        try:
            stdin = services.stdin_text()
        except e:
            raise Failure.usage("--request: standard input: " + String(e))
    return read_request(path, stdin, services)


def _json_of(text: String) raises Failure -> JsonValue:
    """The JSON of `text`, which holds a document already."""
    try:
        return parse_json_text(text)
    except e:
        raise Failure.usage(String(e))


def _same_path(a: List[String], b: List[String]) -> Bool:
    if len(a) != len(b):
        return False
    for k in range(len(a)):
        if a[k] != b[k]:
            return False
    return True


def _check(rpc: String, flag: String, part: JsonValue) raises Failure:
    """That the request `part` alone is one of the call `rpc`; the refusal
    names the flag `flag`."""
    try:
        _ = request_bytes(rpc, part.serialize())
    except e:
        raise Failure.flag("--" + flag, String(e))


def build_request[
    Sv: Services, E: Output
](command: Command, line: CommandLine, mut services: Sv, mut err: E) raises Failure -> Built:
    """The request of `command` that `line` gives: the `--request` file, if
    any, and the flags merged over it, then the retry key: the flag's value
    wins over the request's, and a key neither names is drawn and printed on
    `err` before anything is sent.

    Raises a usage failure for a request that is not readable, JSON, or the
    call's message, and for a flag whose value the message refuses (the
    failure names the flag)."""
    var whole = Optional[JsonValue]()
    var merged = JsonValue.empty_object()
    if line.request:
        var path = line.request.value().copy()
        var text = request_text(path, services)
        try:
            _ = request_bytes(command.rpc, text)
        except e:
            raise not_a_message(path, command.request, String(e))
        var parsed = _json_of(text)
        merged = parsed.copy()
        whole = Optional[JsonValue](parsed^)
    var given_id = Optional[String]()
    for i in range(len(command.flags)):
        ref flag = command.flags[i]
        var values = values_of(line, flag.name)
        var value = given_value(flag, values, services)
        if not value:
            continue
        var part = placed(flag.field, value.value().copy())
        _check(command.rpc, flag.name, part)
        merge(merged, part^)
        if command.retry_key and _same_path(flag.field, command.retry_key.value()):
            given_id = Optional[String](values[len(values) - 1].copy())
    var key = resolve_retry_key(command, given_id, whole, services)
    if key and key.value().drawn:
        merge(merged, placed(key.value().field, JsonValue.from_string(key.value().id.copy())))
    var bytes = List[UInt8]()
    try:
        bytes = request_bytes(command.rpc, merged.serialize())
    except e:
        raise Failure.usage(String(e))
    if key and key.value().drawn:
        try:
            put(err, drawn(command.path[0], key.value().id, line.json))
        except e:
            raise Failure.server("cannot print the drawn id, so nothing was sent: " + String(e))
    return Built(bytes^, key^)
