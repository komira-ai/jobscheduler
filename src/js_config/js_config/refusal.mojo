# =============================================================================
# refusal.mojo: why the server may not start, as the Rust server says it.
#
# `StartupError` is the port of `crates/js-lease-server/src/error.rs`: one
# flag or one field of the configuration file is wrong, and the error names
# it. A flag reads `--listen: <reason>`; a field of the file reads as its
# place and the reason, `server.listen: <reason>` or
# `pool "gpu": max_machines: <reason>`. The process prints
# `js-lease-server: <error>` and exits with status 2 (`EXIT_REFUSED`), the
# status of a bad flag.
#
# `BadValue` is the reason a value parser gives for a text it refuses (the
# `Err(String)` of the Rust parsers); the caller names the flag or the key.
#
# `not_served` is the refusal of a part of the Rust release that this release
# does not serve yet (docs/design/mojo-jobscheduler.md, section 5.2): the flag
# or key is known, and it is refused by name, with the status of a bad flag,
# so a host or a server whose configuration asks for it stays on the Rust
# release.
# =============================================================================

comptime EXIT_REFUSED = 2
"""The exit status of a start that was refused: a flag or a field is wrong,
or names a part this release does not serve yet. clap's status for a bad flag
is the same."""

comptime NOT_SERVED = "is not served by this release yet; the Rust release of js-lease-server serves it"
"""The reason of a refusal by name of a part this release does not serve."""


struct StartupError(Copyable, Movable, Writable):
    """The server was refused permission to start: one flag is wrong, or one
    field of the configuration file, and the error names it."""

    var flag: String
    """The flag at fault, with its dashes (`--token-file`); `--config` for a
    field of that file."""
    var place: Optional[String]
    """Where a field of the configuration file is (`server.listen`,
    `pool "gpu": provider`); none for a flag."""
    var reason: String
    """What is wrong with it."""

    def __init__(
        out self, var flag: String, var place: Optional[String], var reason: String
    ):
        self.flag = flag^
        self.place = place^
        self.reason = reason^

    @staticmethod
    def new(flag: String, reason: String) -> StartupError:
        """A refusal naming `flag` (with its leading dashes) for `reason`."""
        return StartupError(flag.copy(), None, reason.copy())

    @staticmethod
    def at(place: String, reason: String) -> StartupError:
        """A refusal of a field of the configuration file, or of a place the
        Rust server names the same way: `place` is where it is. Its `flag` is
        `--config`."""
        return StartupError(String("--config"), place.copy(), reason.copy())

    def where(self) -> String:
        """What the message names: the place, else the flag."""
        if self.place:
            return self.place.value().copy()
        return self.flag.copy()

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.where(), ": ", self.reason)


struct BadValue(Copyable, Movable, Writable):
    """The reason a value parser refuses a text, without the flag or key: the
    caller names those."""

    var reason: String

    def __init__(out self, var reason: String):
        self.reason = reason^

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.reason)


def not_served(place: String, what: String) -> StartupError:
    """The refusal by name of `what`, a part of the Rust release this release
    does not serve yet, at `place` (a flag with its dashes, or a field of the
    file): `<place>: <what> is not served by this release yet; the Rust
    release of js-lease-server serves it`."""
    var reason = what + " " + NOT_SERVED
    if place.startswith("--") and " " not in place:
        return StartupError.new(place, reason)
    return StartupError.at(place, reason)
