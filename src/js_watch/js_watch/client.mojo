# =============================================================================
# client.mojo: the Lambda API handles the configuration describes: a reader for
# the watch path and an aborter for the abort command.
#
# The port of crates/js-watch/src/client.rs. The watch path gets only a
# `Reader`, which can list and nothing else; the aborter goes to the abort
# command alone. `Failure` is an exit status and what to say: a refusal of the
# configuration or the command line is status 2.
# =============================================================================

from async_rt.reactor.graceful_shutdown import ignore_sigpipe
from js_elastic import SchedulerId
from js_provider_lambdalabs import (
    DEFAULT_API_URL,
    Aborter,
    ApiKey,
    HttpApi,
    Reader,
)

from .config import LambdaTable


@fieldwise_init
struct Failure(Copyable, Movable, Equatable, Writable):
    """An exit status and what to say on standard error."""

    var code: Int
    """The exit status."""
    var message: String
    """What the program says, after `js-watch: `."""

    def __eq__(self, other: Self) -> Bool:
        """Whether both are the same failure."""
        return self.code == other.code and self.message == other.message

    def __ne__(self, other: Self) -> Bool:
        """Whether the failures differ."""
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


def refused[W: Writable](why: W) -> Failure:
    """The refusal of the configuration or the command line: status 2, and the
    words of `why`."""
    return Failure(2, String(why))


def _url_of(table: LambdaTable) -> String:
    """The API's address the table names, or Lambda's own."""
    if table.api_url:
        return table.api_url.value().copy()
    return String(DEFAULT_API_URL)


def _key_of(table: LambdaTable) raises Failure -> ApiKey:
    """The key the table names. Raises the refusal of a key file that cannot
    be used."""
    try:
        return ApiKey.from_file(table.api_key_file)
    except e:
        raise refused(e)


def reader(table: LambdaTable, scheduler: SchedulerId) raises Failure -> Reader[HttpApi]:
    """The read-only view of `scheduler`'s instances. Raises the refusal of a
    key or an address that cannot be used."""
    var key = _key_of(table)
    try:
        return Reader[HttpApi].connect(_url_of(table), key, scheduler)
    except e:
        raise refused(e)


def aborter(table: LambdaTable, scheduler: SchedulerId) raises Failure -> Aborter[HttpApi]:
    """The aborter for `scheduler`'s instances, for the abort command. Raises
    the refusal of a key or an address that cannot be used."""
    var key = _key_of(table)
    try:
        return Aborter[HttpApi].connect(_url_of(table), key, scheduler)
    except e:
        raise refused(e)


def authorization_of(path: String) raises Failure -> String:
    """The `Authorization` header value for the bearer token in the file at
    `path`: `Bearer <token>`. Raises the refusal of a file that cannot be
    used."""
    try:
        return ApiKey.from_file(path).authorization()
    except e:
        raise refused(e)


def survive_closed_pipes():
    """Makes a write to a departed peer return an error instead of ending the
    process: a webhook that hangs up, or a reader of standard output that
    leaves, must not end a run half way."""
    _ = ignore_sigpipe()
