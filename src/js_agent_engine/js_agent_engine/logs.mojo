# =============================================================================
# logs.mojo: a finished container's log: how its size is bounded on the host,
# and how the tail the result carries is cut.
#
# The port of crates/js-agent/src/cli_runtime/logs.rs: `log_args` puts a size
# bound on the engine's log when the container is created; `tail_of` turns the
# two streams of the one `logs` call into a `LogTail` of at most
# `MAX_LOG_STREAM_LEN` bytes of UTF-8 each, cut at a character boundary. The
# `logs` call itself is `CliRuntime.log_tail` (runtime.mojo).
#
# Difference from Rust: komira's runner keeps the first bytes of a stream that
# prints more than is asked, where Rust's keeps the last; `dropped` says so
# either way and the cut here is the same.
# =============================================================================

from hostkeeper_hook.runner import Streams

from js_wire import LogTail
from js_wire.limits import MAX_LOG_STREAM_LEN

from .engine import Engine

comptime LOG_MAX_SIZE: StaticString = "1048576"
"""The size, in bytes, at which the engine rotates a container's log."""

comptime LOGS_LIMIT_MS: Int = 30_000
"""How long the `logs` call may take: it reads a file of at most
`LOG_MAX_SIZE` (twice that for Docker), so it is quick."""


def log_args(engine: Engine) -> List[String]:
    """The flags of `create` that choose the log driver and bound the log:
    Podman's `k8s-file` driver with `max-size`, and Docker's `json-file` with
    `max-size` and a second file."""
    var out = List[String]()
    var driver = String("json-file")
    if engine == Engine.PODMAN:
        driver = "k8s-file"
    out.append("--log-driver")
    out.append(driver^)
    out.append("--log-opt")
    out.append("max-size=" + String(LOG_MAX_SIZE))
    if engine == Engine.DOCKER:
        out.append("--log-opt")
        out.append("max-file=2")
    return out^


@fieldwise_init
struct Text(Copyable, Movable):
    """A stream as text."""

    var text: String
    """At most `MAX_LOG_STREAM_LEN` bytes of UTF-8."""
    var cut: Bool
    """Whether the end was cut again to fit."""


def text_of(bytes: List[UInt8], dropped: Bool) -> Text:
    """`bytes` as text of at most `MAX_LOG_STREAM_LEN` bytes, keeping the end,
    invalid bytes replaced. `dropped` says that the reader already discarded
    older bytes, so the first bytes may be the rest of a character: at most
    three continuation bytes are skipped."""
    var start = 0
    if dropped:
        while start < 3 and start < len(bytes) and (bytes[start] & 0xC0) == 0x80:
            start += 1
    var view = Span(bytes)
    var text = String(from_utf8_lossy=view[start:])
    var over = text.byte_length() - MAX_LOG_STREAM_LEN
    if over <= 0:
        return Text(text^, False)
    # Replacing invalid bytes can lengthen the text (one byte becomes three).
    var raw = text.as_bytes()
    var at = over
    while (raw[at] & 0xC0) == 0x80:
        at += 1
    return Text(String(unsafe_from_utf8=raw[at:]), True)


def tail_of(streams: Streams) -> LogTail:
    """The tail of the two streams as text, each at most
    `MAX_LOG_STREAM_LEN` bytes, cut at a character boundary."""
    var out = text_of(streams.stdout, streams.dropped)
    var err = text_of(streams.stderr, streams.dropped)
    var cut = streams.dropped or out.cut or err.cut
    return LogTail(out.text.copy(), err.text.copy(), cut)
