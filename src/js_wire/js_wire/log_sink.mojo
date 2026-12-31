# =============================================================================
# log_sink.mojo: the live-log fields: where an agent uploads one job's output
# (`LogSink`, in a job start), the host's upload credential (`LogGrant`, in a
# heartbeat reply), what the agent holds of it (`LogGrantState`, in a
# heartbeat) and what the capture saw of each stream (`LogReport`, in a job's
# result).
#
# The port of crates/js-agent-wire/src/log_sink.rs. They ride in protocol
# major 1, announced by the hello capability `LOG_UPLOAD_CAPABILITY`. A log
# field never refuses a job or a heartbeat: each is decoded leniently
# (`lenient_log_sink`, `lenient_log_grant`, `lenient_log_grant_state`,
# `lenient_log_report`), and a value that does not decode reads as none. A
# value that decodes is checked apart from the message that carries it.
#
# A sink holds no secret. A grant's secret access key and session token never
# appear in its `write_to` text, nor more of its access key id than the first
# four characters.
#
# Differs from Rust:
#   - Rust's one generic `lenient::<T>` is four functions, one per type, as
#     Mojo has no serde to be generic over;
#   - a grant's text is the `{:?}` form of Rust (not `{:#?}`); the key id is
#     quoted by `js_types._debug.debug_quoted`, which escapes what that
#     function says;
#   - the IPv6 text of a bracketed host is read by this file's own parser of
#     the grammar Rust's `Ipv6Addr` reads (groups of 1 to 4 hex digits, one
#     `::`, an optional dotted IPv4 tail), and an IPv4 host by Rust's strict
#     form (four decimal octets, no leading zeros).
# =============================================================================

from json import JsonValue

from js_types._debug import debug_quoted

from .check import At, ident_byte, in_range, split_parts, token
from .codec import (
    last_wins,
    DecodeError,
    begin_object,
    def_bool,
    end_object,
    expect_object,
    opt_string,
    opt_u64,
    put_bool,
    put_opt_string,
    put_opt_u64,
    put_string,
    put_u64,
    req_string,
    req_u64,
    text_of,
)
from .error import Rule, ValidationError
from .limits import (
    MAX_LOG_BUCKET_LEN,
    MAX_LOG_CREDENTIAL_FIELD,
    MAX_LOG_ENDPOINT_LEN,
    MAX_LOG_JOB_ID_LEN,
    MAX_LOG_PREFIX_LEN,
    MAX_LOG_REGION_LEN,
    MAX_LOG_SESSION_TOKEN,
)


@fieldwise_init
struct LogSink(Copyable, Movable):
    """Where, and whether, the agent uploads one job's output: an
    S3-compatible store and the job's own prefix in it. It holds no secret:
    the credential is the host's, sent in a heartbeat reply, never in a
    start."""

    # The store's URL: `https://host[:port]`, or `http://` to a loopback host,
    # with no user, path, query or fragment (a trailing `/` is allowed); at
    # most `MAX_LOG_ENDPOINT_LEN` bytes.
    var endpoint: String
    # The region requests are signed for: `[A-Za-z0-9._-]`, leading letter or
    # digit, at most `MAX_LOG_REGION_LEN` bytes.
    var region: String
    # The bucket: `[A-Za-z0-9._-]`, leading letter or digit, at most
    # `MAX_LOG_BUCKET_LEN` bytes.
    var bucket: String
    # The job's prefix of the object layout with its trailing `/`: segments of
    # `[A-Za-z0-9._-]`, none empty, `.` or `..`, the last the start's own job
    # id; at most `MAX_LOG_PREFIX_LEN` bytes.
    var prefix: String
    # Whether the store needs `/bucket/key` URLs. Absent means false.
    var path_style: Bool

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads a sink: `endpoint`, `region`, `bucket` and `prefix` are
        required, `path_style` defaults to false."""
        expect_object(v, "LogSink")
        return Self(
            req_string(v, "endpoint"),
            req_string(v, "region"),
            req_string(v, "bucket"),
            req_string(v, "prefix"),
            def_bool(v, "path_style"),
        )

    def write_json(self, mut buf: List[UInt8]):
        """Writes the sink's five members."""
        var sep = begin_object(buf)
        put_string(buf, sep, "endpoint", self.endpoint)
        put_string(buf, sep, "region", self.region)
        put_string(buf, sep, "bucket", self.bucket)
        put_string(buf, sep, "prefix", self.prefix)
        put_bool(buf, sep, "path_style", self.path_style)
        end_object(buf)

    def encode(self) -> String:
        """The sink as JSON text."""
        var buf = List[UInt8]()
        self.write_json(buf)
        return text_of(buf)

    def check(self, at: At, job_id: String) raises ValidationError:
        """Checks the sink of the start of `job_id`: the endpoint, the region
        and bucket tokens, and the prefix, whose last segment must be
        `job_id`."""
        _endpoint(at.at("log_sink.endpoint"), self.endpoint)
        token(at.at("log_sink.region"), self.region, MAX_LOG_REGION_LEN)
        token(at.at("log_sink.bucket"), self.bucket, MAX_LOG_BUCKET_LEN)
        _prefix(at.at("log_sink.prefix"), self.prefix, job_id)


@fieldwise_init
struct LogGrant(Copyable, Movable, Writable):
    """The host's upload credential: a temporary S3 key that may put and
    delete under the log prefix and nothing else, one per host for every job
    on it. It writes its key id's first four characters and `..`, and the
    secret and the token as `***`."""

    # The access key id: at most `MAX_LOG_CREDENTIAL_FIELD` bytes.
    var access_key_id: String
    # The secret access key: at most `MAX_LOG_CREDENTIAL_FIELD` bytes. Secret.
    var secret_access_key: String
    # The session token of a temporary credential: at most
    # `MAX_LOG_SESSION_TOKEN` bytes. Secret. None when there is none.
    var session_token: Optional[String]
    # When the credential expires, in milliseconds since the Unix epoch;
    # above zero.
    var expires_at_ms: UInt64

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads a grant: `session_token` is optional, the rest required."""
        expect_object(v, "LogGrant")
        return Self(
            req_string(v, "access_key_id"),
            req_string(v, "secret_access_key"),
            opt_string(v, "session_token"),
            req_u64(v, "expires_at_ms"),
        )

    def write_json(self, mut buf: List[UInt8]):
        """Writes the grant's members, leaving the token out when none."""
        var sep = begin_object(buf)
        put_string(buf, sep, "access_key_id", self.access_key_id)
        put_string(buf, sep, "secret_access_key", self.secret_access_key)
        put_opt_string(buf, sep, "session_token", self.session_token)
        put_u64(buf, sep, "expires_at_ms", self.expires_at_ms)
        end_object(buf)

    def encode(self) -> String:
        """The grant as JSON text."""
        var buf = List[UInt8]()
        self.write_json(buf)
        return text_of(buf)

    def write_to(self, mut writer: Some[Writer]):
        """Writes Rust's `{:?}` text of the grant, with the secret and the
        token as `***` and the key id cut to four characters."""
        var shown = String()
        var taken = 0
        var end = 0
        for c in self.access_key_id.codepoints():
            if taken == 4:
                break
            end += c.utf8_byte_length()
            taken += 1
        shown = String(self.access_key_id[byte=0:end])
        writer.write("LogGrant { access_key_id: ", debug_quoted(shown + ".."))
        writer.write(", secret_access_key: ***, session_token: ")
        if self.session_token:
            writer.write("Some(***)")
        else:
            writer.write("None")
        writer.write(", expires_at_ms: ", self.expires_at_ms, " }")

    def check(self, at: At) raises ValidationError:
        """Checks every field: each text non-empty, within its cap and of
        printable ASCII with no space (it goes into a signed request's
        headers), and an expiry above zero."""
        _header_text(at.at("log_grant.access_key_id"), self.access_key_id, MAX_LOG_CREDENTIAL_FIELD)
        _header_text(at.at("log_grant.secret_access_key"), self.secret_access_key, MAX_LOG_CREDENTIAL_FIELD)
        if self.session_token:
            _header_text(at.at("log_grant.session_token"), self.session_token.value(), MAX_LOG_SESSION_TOKEN)
        in_range(at.at("log_grant.expires_at_ms"), self.expires_at_ms, 1, UInt64.MAX)


struct LogGrantState(Copyable, Movable):
    """What the agent holds of the host's credential, sent in every heartbeat
    of an agent that reported the log-upload capability."""

    # The agent asks for a new credential: it holds none, or the one it holds
    # has expired, is close to it, or was refused by the store.
    var stale: Bool
    # The `expires_at_ms` of the credential the agent holds, so that the
    # server can tell which one it has; none when it holds none.
    var until_ms: Optional[UInt64]

    def __init__(out self, stale: Bool = False, until_ms: Optional[UInt64] = None):
        self.stale = stale
        self.until_ms = until_ms

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads a state: `stale` defaults to false, `until_ms` to none."""
        expect_object(v, "LogGrantState")
        return Self(def_bool(v, "stale"), opt_u64(v, "until_ms"))

    def write_json(self, mut buf: List[UInt8]):
        """Writes `stale` and, when held, `until_ms`."""
        var sep = begin_object(buf)
        put_bool(buf, sep, "stale", self.stale)
        put_opt_u64(buf, sep, "until_ms", self.until_ms)
        end_object(buf)

    def encode(self) -> String:
        """The state as JSON text."""
        var buf = List[UInt8]()
        self.write_json(buf)
        return text_of(buf)


@fieldwise_init
struct LogReport(Copyable, Movable):
    """What the capture saw of each stream of a job, in its result."""

    # The length of the standard output: every byte the job printed to it.
    var stdout_bytes: UInt64
    # The length of the standard error.
    var stderr_bytes: UInt64
    # The bytes of the standard output the host's capture could not keep;
    # never uploaded. At most `stdout_bytes`.
    var stdout_dropped: UInt64
    # The bytes of the standard error the capture could not keep. At most
    # `stderr_bytes`.
    var stderr_dropped: UInt64

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads a report: all four members are required."""
        expect_object(v, "LogReport")
        return Self(
            req_u64(v, "stdout_bytes"),
            req_u64(v, "stderr_bytes"),
            req_u64(v, "stdout_dropped"),
            req_u64(v, "stderr_dropped"),
        )

    def write_json(self, mut buf: List[UInt8]):
        """Writes the four members."""
        var sep = begin_object(buf)
        put_u64(buf, sep, "stdout_bytes", self.stdout_bytes)
        put_u64(buf, sep, "stderr_bytes", self.stderr_bytes)
        put_u64(buf, sep, "stdout_dropped", self.stdout_dropped)
        put_u64(buf, sep, "stderr_dropped", self.stderr_dropped)
        end_object(buf)

    def encode(self) -> String:
        """The report as JSON text."""
        var buf = List[UInt8]()
        self.write_json(buf)
        return text_of(buf)

    def consistent(self) -> Bool:
        """Whether neither stream dropped more bytes than it had."""
        return self.stdout_dropped <= self.stdout_bytes and self.stderr_dropped <= self.stderr_bytes


# ---- lenient decoding ------------------------------------------------------


def lenient_log_sink(v: JsonValue) -> Optional[LogSink]:
    """A `log_sink` member read leniently: a value that is not a sink reads as
    none, so it never fails the message around it."""
    try:
        return LogSink.from_json(last_wins(v))
    except:
        return None


def lenient_log_grant(v: JsonValue) -> Optional[LogGrant]:
    """A `log_grant` member read leniently: a value that is not a grant reads
    as none."""
    try:
        return LogGrant.from_json(last_wins(v))
    except:
        return None


def lenient_log_grant_state(v: JsonValue) -> Optional[LogGrantState]:
    """A `log_grant_state` member read leniently: a value that is not a state
    reads as none."""
    try:
        return LogGrantState.from_json(last_wins(v))
    except:
        return None


def lenient_log_report(v: JsonValue) -> Optional[LogReport]:
    """A `logs` member read leniently: a value that is not a report reads as
    none."""
    try:
        return LogReport.from_json(last_wins(v))
    except:
        return None


# ---- checks ----------------------------------------------------------------


def _header_text(at: At, value: String, max: Int) raises ValidationError:
    """Non-empty, at most `max` bytes, every byte printable ASCII other than a
    space."""
    var n = value.byte_length()
    if n == 0:
        raise at.fail(Rule.Empty)
    if n > max:
        raise at.fail(Rule.TooLong)
    for b in value.as_bytes():
        if b < 0x21 or b > 0x7E:
            raise at.fail(Rule.BadChars)


def _endpoint(at: At, url: String) raises ValidationError:
    """The store's URL, as `LogSink.endpoint` says. An `http` URL to a host
    that is not loopback breaks `Rule.Escapes`; every other fault of the
    form, `Rule.BadChars`."""
    if url.byte_length() > MAX_LOG_ENDPOINT_LEN:
        raise at.fail(Rule.TooLong)
    var secure = True
    var rest: String
    if url.startswith("https://"):
        rest = String(url[byte=8:])
    elif url.startswith("http://"):
        secure = False
        rest = String(url[byte=7:])
    else:
        raise at.fail(Rule.BadChars)
    var authority = rest.copy()
    if rest.endswith("/"):
        authority = String(rest[byte = 0 : rest.byte_length() - 1])
    var host = _authority_host(authority)
    if not host:
        raise at.fail(Rule.BadChars)
    if not (secure or _is_loopback(host.value())):
        raise at.fail(Rule.Escapes)


def _authority_host(authority: String) -> Optional[String]:
    """The host of `authority`, `host` or `host:port`, or none when it is
    anything else. The host is a name or an IPv4 address (`[A-Za-z0-9.-]`,
    non-empty) or an IPv6 address in brackets; the port 1 to 65535 in decimal
    digits."""
    var bytes = authority.as_bytes()
    var n = len(bytes)
    var colon = -1
    for i in range(n):
        if bytes[i] == 0x3A:
            colon = i
    var host = authority.copy()
    var has_port = False
    var port = String()
    if colon >= 0 and not authority.endswith("]"):
        host = String(authority[byte=0:colon])
        port = String(authority[byte = colon + 1 :])
        has_port = True
    if has_port and not _port_ok(port):
        return None
    var hb = host.as_bytes()
    var name = len(hb) > 0
    for b in hb:
        if not (
            (b >= 0x30 and b <= 0x39) or (b >= 0x41 and b <= 0x5A) or (b >= 0x61 and b <= 0x7A) or b == 0x2E or b == 0x2D
        ):
            name = False
    var v6 = False
    if host.startswith("[") and host.endswith("]"):
        var inner = _parse_v6(String(host[byte = 1 : host.byte_length() - 1]))
        if inner:
            v6 = True
    if name or v6:
        return host^
    return None


def _port_ok(port: String) -> Bool:
    """Decimal digits only, from 1 to 65535."""
    var bytes = port.as_bytes()
    if len(bytes) == 0:
        return False
    var acc = 0
    for b in bytes:
        if b < 0x30 or b > 0x39:
            return False
        acc = acc * 10 + Int(b - 0x30)
        if acc > 65535:
            return False
    return acc > 0


def _is_loopback(host: String) -> Bool:
    """`localhost`, an IPv4 address in `127.0.0.0/8` or `[::1]`."""
    if host.lower() == "localhost":
        return True
    if host.startswith("["):
        var groups = _parse_v6(String(host[byte = 1 : host.byte_length() - 1]))
        if not groups:
            return False
        var g = groups.value().copy()
        for i in range(7):
            if g[i] != 0:
                return False
        return g[7] == 1
    var octets = _parse_v4(host)
    if not octets:
        return False
    return octets.value()[0] == 127


def _parse_v4(text: String) -> Optional[List[Int]]:
    """Four decimal octets of one to three digits, no leading zero, none above
    255, as Rust's `Ipv4Addr` reads them."""
    var parts = split_parts(text, 0x2E)
    if len(parts) != 4:
        return None
    var out = List[Int]()
    for part in parts:
        var bytes = part.as_bytes()
        var n = len(bytes)
        if n == 0 or n > 3:
            return None
        if n > 1 and bytes[0] == 0x30:
            return None
        var acc = 0
        for b in bytes:
            if b < 0x30 or b > 0x39:
                return None
            acc = acc * 10 + Int(b - 0x30)
        if acc > 255:
            return None
        out.append(acc)
    return out^


def _hex_group(text: String) -> Int:
    """The value of one to four hex digits, or -1."""
    var bytes = text.as_bytes()
    var n = len(bytes)
    if n == 0 or n > 4:
        return -1
    var acc = 0
    for b in bytes:
        var d: Int
        if b >= 0x30 and b <= 0x39:
            d = Int(b - 0x30)
        elif b >= 0x61 and b <= 0x66:
            d = Int(b - 0x61) + 10
        elif b >= 0x41 and b <= 0x46:
            d = Int(b - 0x41) + 10
        else:
            return -1
        acc = acc * 16 + d
    return acc


def _side(text: String, last_may_be_v4: Bool, mut groups: List[Int]) -> Bool:
    """Appends the groups of one side of an IPv6 address; the last may be a
    dotted IPv4 address, which is two groups."""
    if text.byte_length() == 0:
        return True
    var parts = split_parts(text, 0x3A)
    for i in range(len(parts)):
        if last_may_be_v4 and i == len(parts) - 1 and parts[i].find(".").or_else(-1) >= 0:
            var v4 = _parse_v4(parts[i])
            if not v4:
                return False
            var o = v4.value().copy()
            groups.append(o[0] * 256 + o[1])
            groups.append(o[2] * 256 + o[3])
        else:
            var g = _hex_group(parts[i])
            if g < 0:
                return False
            groups.append(g)
    return True


def _parse_v6(text: String) -> Optional[List[Int]]:
    """The eight groups of an IPv6 address as Rust's `Ipv6Addr` reads it."""
    var cut = text.find("::").or_else(-1)
    var groups = List[Int]()
    if cut < 0:
        if not _side(text, True, groups):
            return None
        if len(groups) != 8:
            return None
        return groups^
    var head = List[Int]()
    var tail = List[Int]()
    if not _side(String(text[byte=0:cut]), False, head):
        return None
    if not _side(String(text[byte = cut + 2 :]), True, tail):
        return None
    if len(head) + len(tail) > 7:
        return None
    for g in head:
        groups.append(g)
    for _ in range(8 - len(head) - len(tail)):
        groups.append(0)
    for g in tail:
        groups.append(g)
    return groups^


def _prefix(at: At, value: String, job_id: String) raises ValidationError:
    """The job's prefix, as `LogSink.prefix` says: its last segment must be
    `job_id`, so a start cannot point one job's logs at another job's
    prefix."""
    if value.byte_length() > MAX_LOG_PREFIX_LEN or job_id.byte_length() > MAX_LOG_JOB_ID_LEN:
        raise at.fail(Rule.TooLong)
    if not value.endswith("/"):
        raise at.fail(Rule.BadChars)
    var path = String(value[byte = 0 : value.byte_length() - 1])
    var segments = split_parts(path, 0x2F)
    for segment in segments:
        var alphabet = segment.byte_length() > 0
        for b in segment.as_bytes():
            if not ident_byte(b):
                alphabet = False
        if not alphabet or segment == "." or segment == "..":
            raise at.fail(Rule.BadChars)
    if segments[len(segments) - 1] != job_id:
        raise at.fail(Rule.Inconsistent)
