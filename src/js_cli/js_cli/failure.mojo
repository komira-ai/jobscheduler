# =============================================================================
# failure.mojo: what ends a `js` command without success, the exit status of
# each kind, and the line `js` prints for it. Ports `crates/js-cli/src/failure.rs`
# (the `exit` constants, `Failure`, its Display and `parts`) and
# `Render::failure` of `render.rs`.
# =============================================================================

from ._quote import json_string

comptime EXIT_OK: Int = 0
"""Success: the command succeeded."""
comptime EXIT_SERVER: Int = 1
"""The server or the network failed, or answered something this client does
not know."""
comptime EXIT_USAGE: Int = 2
"""A flag or a file it names is wrong (the status of a command line clap-style
parsing refuses is 2 as well)."""
comptime EXIT_REFUSED: Int = 3
"""The server refused: a job command's definite refusal other than an invalid
request."""
comptime EXIT_CONTRACT: Int = 4
"""The server refused the request itself: a rule of the contract, or a body it
cannot read."""
comptime EXIT_UNCONFIRMED: Int = 9
"""A job command sent its request and read no definite answer: the call may
have taken effect."""
comptime EXIT_JOB_FAILED: Int = 10
"""`job wait` and `job run`: the job failed (a nonzero exit code, or stopped
for its memory)."""
comptime EXIT_JOB_CANCELLED: Int = 11
"""`job wait` and `job run`: the job was cancelled."""
comptime EXIT_JOB_TIMED_OUT: Int = 12
"""`job wait` and `job run`: the job was stopped at its wall limit."""
comptime EXIT_JOB_LOST: Int = 13
"""`job wait` and `job run`: the job was lost (its container is gone, no
result exists)."""
comptime EXIT_JOB_NOT_STARTED: Int = 14
"""`job wait` and `job run`: the job failed to start."""
comptime EXIT_UNDETERMINED: Int = 15
"""`job wait` and `job run`: how the job ended could not be told."""

comptime SIGNAL_HANGUP: Int = 1
"""The number of SIGHUP, which a second signal of that name adds to 128."""
comptime SIGNAL_INTERRUPT: Int = 2
"""The number of SIGINT."""
comptime SIGNAL_TERMINATE: Int = 15
"""The number of SIGTERM."""


def signal_name(number: Int) -> String:
    """The name of a forwarded signal as a message shows it: `SIGHUP` (1),
    `SIGINT` (2) or `SIGTERM` (15); a number of no forwarded signal is shown
    as `SIG<number>`."""
    if number == SIGNAL_HANGUP:
        return "SIGHUP"
    if number == SIGNAL_INTERRUPT:
        return "SIGINT"
    if number == SIGNAL_TERMINATE:
        return "SIGTERM"
    return "SIG" + String(number)


struct Failure(Copyable, Movable, Writable):
    """Why a command failed. `message()` is what `js` prints after `js: `; it
    never holds the token. Made by its static methods; `kind` is one of the
    kind constants of this struct."""

    comptime USAGE: Int = 1
    """A flag or a file it names is unusable."""
    comptime SERVER: Int = 2
    """The server or the network failed, or the program itself."""
    comptime REFUSED: Int = 3
    """The server refused with a code other than invalid-argument."""
    comptime CONTRACT: Int = 4
    """The server refused the request itself."""
    comptime NOT_SENT: Int = 5
    """A request that never reached the server's handling."""
    comptime UNANSWERED: Int = 6
    """A request was written and no definite answer was read."""
    comptime UNDETERMINED: Int = 7
    """`job wait` or `job run` could not tell how the job ended."""
    comptime ABANDONED: Int = 8
    """A second signal ended `job run` before its job did."""

    # One of the kind constants.
    var kind: Int
    # The text of the failure; for ABANDONED empty.
    var text: String
    # ABANDONED: the number of the second signal, else 0.
    var signal: Int
    # ABANDONED: the job, else empty.
    var job: String

    def __init__(out self, kind: Int, var text: String, signal: Int = 0, var job: String = ""):
        """A failure of `kind` with `text`; ABANDONED also names the second
        `signal` (its number) and the `job`."""
        self.kind = kind
        self.text = text^
        self.signal = signal
        self.job = job^

    @staticmethod
    def usage(var text: String) -> Self:
        """A flag or a file it names is unusable (exit 2, `usage`)."""
        return Self(Self.USAGE, text^)

    @staticmethod
    def flag(flag: String, why: String) -> Self:
        """A usage failure naming `flag`: `{flag}: {why}`."""
        return Self(Self.USAGE, flag + ": " + why)

    @staticmethod
    def server(var text: String) -> Self:
        """The server or the network failed, or the program itself did (exit
        1, `server`)."""
        return Self(Self.SERVER, text^)

    @staticmethod
    def refused(var reason: String) -> Self:
        """The server refused with this reason (exit 3, `refused`)."""
        return Self(Self.REFUSED, reason^)

    @staticmethod
    def contract(var reason: String) -> Self:
        """The server refused the request itself, with this reason (exit 4,
        `rejected`)."""
        return Self(Self.CONTRACT, reason^)

    @staticmethod
    def not_sent(var text: String) -> Self:
        """A request that never reached the server's handling (exit 1,
        `not-sent`)."""
        return Self(Self.NOT_SENT, text^)

    @staticmethod
    def unanswered(var text: String) -> Self:
        """A request written with no definite answer read (exit 9,
        `unconfirmed`)."""
        return Self(Self.UNANSWERED, text^)

    @staticmethod
    def undetermined(var text: String) -> Self:
        """`job wait` or `job run` could not tell how the job ended (exit 15,
        `undetermined`)."""
        return Self(Self.UNDETERMINED, text^)

    @staticmethod
    def abandoned(signal: Int, var job: String) -> Self:
        """A second signal, with this number, ended `job run` before `job`
        did (exit 128 plus the number, `interrupted`)."""
        return Self(Self.ABANDONED, String(), signal, job^)

    def message(self) -> String:
        """The text after `js: `, as the Rust Display of `Failure` writes
        it."""
        if self.kind == Self.REFUSED:
            return "refused: " + self.text
        if self.kind == Self.CONTRACT:
            return "rejected: " + self.text
        if self.kind == Self.ABANDONED:
            return (
                signal_name(self.signal)
                + " again: stopped waiting; job "
                + self.job
                + " may still be running (js job cancel --job-id "
                + self.job
                + ")"
            )
        return self.text.copy()

    def exit_status(self) -> Int:
        """The exit status of this failure."""
        if self.kind == Self.USAGE:
            return EXIT_USAGE
        if self.kind == Self.SERVER or self.kind == Self.NOT_SENT:
            return EXIT_SERVER
        if self.kind == Self.REFUSED:
            return EXIT_REFUSED
        if self.kind == Self.CONTRACT:
            return EXIT_CONTRACT
        if self.kind == Self.UNANSWERED:
            return EXIT_UNCONFIRMED
        if self.kind == Self.UNDETERMINED:
            return EXIT_UNDETERMINED
        return 128 + self.signal

    def json_kind(self) -> String:
        """The machine-readable kind of this failure: `usage`, `server`,
        `refused`, `rejected`, `not-sent`, `unconfirmed`, `undetermined` or
        `interrupted`."""
        if self.kind == Self.USAGE:
            return "usage"
        if self.kind == Self.SERVER:
            return "server"
        if self.kind == Self.REFUSED:
            return "refused"
        if self.kind == Self.CONTRACT:
            return "rejected"
        if self.kind == Self.NOT_SENT:
            return "not-sent"
        if self.kind == Self.UNANSWERED:
            return "unconfirmed"
        if self.kind == Self.UNDETERMINED:
            return "undetermined"
        return "interrupted"

    def write_to[W: Writer](self, mut w: W):
        """Writes `message()`."""
        w.write(self.message())


def failure_line(f: Failure, json: Bool) -> String:
    """The line `js` prints on stderr for `f`: `js: {message}` and a line end,
    or with `json` the object `{"error":<kind>,"message":<message>}` (keys
    sorted, compact) and a line end."""
    if json:
        return (
            '{"error":'
            + json_string(f.json_kind())
            + ',"message":'
            + json_string(f.message())
            + "}\n"
        )
    return "js: " + f.message() + "\n"
