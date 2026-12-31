# =============================================================================
# http_error.mojo: how an error of the cloud is told.
#
# The port of `refusal`, `error_reason` and `transport_error` of `http.rs` of
# the Rust crate js-provider-gce. komira's clients write an error answer as a
# text that names the verb, the HTTP status, the canonical code and, when the
# answer has one, the reason of its first error (`<VERB> <Rpc>: HTTP <n>,
# <CODE> (code <k>)[, reason <token>]...`) and never quote the answer; this
# module reads that text back and tells the error by the reason and by
# nothing else.
#
# HTTP 401 is always a denial; a throttle reason is a throttle whatever the
# status, and HTTP 429 is a throttle; a 403 is a denial unless its reason is
# `quotaExceeded`; any other answer is told by its reason. When the answer
# names a status and no reason, the canonical code's name stands in for the
# reason; an answer that names neither is unreadable. A transport that timed
# out is `Timeout`, any other failure below HTTP is `Transport`.
# =============================================================================

from .error import ApiError, ErrorReason

# The reason of a throttle that carries no reason of its own (HTTP 429).
comptime _RATE_LIMIT = "RATE_LIMIT_EXCEEDED"
# The reason of a 401 that carries no reason of its own.
comptime _UNAUTHENTICATED = "UNAUTHENTICATED"
# The reason of a 403 that carries no reason of its own.
comptime _FORBIDDEN = "forbidden"
# The reason that says a limit of the project is used up: a refusal at a 403,
# never a denial.
comptime _QUOTA_EXCEEDED = "quotaExceeded"
# The most characters of a transport failure that an error quotes.
comptime _QUOTED: Int = 200
# What komira writes after the code of an answer that named no status.
comptime _NO_ENVELOPE = ", no google.rpc.Status envelope"
comptime _NOT_JSON = ", body is not a JSON document"
comptime _NO_STATUS = ", error.status absent or not a status token"


def last_segment(url: String) -> String:
    """The text after the last `/` of `url` (a resource URL's name), the whole
    text when it holds none."""
    var at = -1
    var bytes = url.as_bytes()
    for i in range(len(bytes)):
        if bytes[i] == 0x2F:
            at = i
    if at < 0:
        return url
    return String(url[byte = at + 1 : url.byte_length()])


def _number_at(text: String, start: Int) -> Int:
    """The decimal number that starts at byte `start` of `text`, or -1."""
    var bytes = text.as_bytes()
    var n = 0
    var i = start
    while i < len(bytes) and bytes[i] >= 0x30 and bytes[i] <= 0x39 and i - start < 9:
        n = n * 10 + Int(bytes[i] - 0x30)
        i += 1
    if i == start:
        return -1
    return n


def _token_at(text: String, start: Int) -> String:
    """The run of letters, digits and `_` that starts at byte `start`."""
    var bytes = text.as_bytes()
    var i = start
    while i < len(bytes):
        var b = bytes[i]
        var word = (b >= 0x30 and b <= 0x39) or (b >= 0x41 and b <= 0x5A) or (b >= 0x61 and b <= 0x7A) or b == 0x5F
        if not word:
            break
        i += 1
    return String(text[byte=start:i])


def _refusal(status: Int, reason: Optional[String]) -> ApiError:
    """The error of an answer of HTTP status `status` whose reason is
    `reason`, if it has one."""
    if status == 401:
        return ApiError.Denied(ErrorReason.new(reason.value() if reason else String(_UNAUTHENTICATED)))
    if reason:
        var answered = ApiError.answered(reason.value())
        if answered.kind == ApiError.THROTTLED:
            return answered^
    if status == 429:
        return ApiError.Throttled(ErrorReason.new(String(_RATE_LIMIT)))
    if status == 403 and reason and reason.value() == _QUOTA_EXCEEDED:
        return ApiError.answered(reason.value())
    if status == 403:
        return ApiError.Denied(ErrorReason.new(reason.value() if reason else String(_FORBIDDEN)))
    if reason:
        return ApiError.answered(reason.value())
    return ApiError.Unreadable(String("an error answer with no reason (HTTP ", status, ")"))


def cut(text: String, max: Int) -> String:
    """`text` cut to its first `max` characters (code points)."""
    var bytes = text.as_bytes()
    var seen = 0
    var end = len(bytes)
    for i in range(len(bytes)):
        if (bytes[i] & 0xC0) != 0x80:
            if seen == max:
                end = i
                break
            seen += 1
    return String(unsafe_from_utf8=bytes[0:end])


def classify(text: String) -> ApiError:
    """The error that the text `text` of a failed call is: komira's status
    error (`<VERB> <Rpc>: HTTP <n>, <CODE> (code <k>)...`), or the text of a
    failure below HTTP (`HttpError[...]`)."""
    if text.startswith("HttpError[TIMEOUT]") or text.startswith("HttpError[CONNECT_TIMEOUT]"):
        return ApiError.Timeout()
    var head = text.find(": HTTP ").or_else(-1)
    if head < 0:
        return ApiError.Transport(cut(text, _QUOTED))
    var status = _number_at(text, head + 7)
    var code = text.find(" (code ").or_else(-1)
    var name_at = text.find(", ", head + 7).or_else(-1)
    if status < 0 or code < 0 or name_at < 0 or name_at + 2 > code:
        return ApiError.Transport(cut(text, _QUOTED))
    var close = text.find(")", code).or_else(-1)
    var after = close + 1
    var tail = String(text[byte = after : text.byte_length()])
    var reason = Optional[String]()
    if tail.startswith(", reason "):
        reason = Optional[String](_token_at(tail, 9))
    elif not (tail.startswith(_NO_ENVELOPE) or tail.startswith(_NOT_JSON) or tail.startswith(_NO_STATUS)):
        # The answer names a status and no reason: the canonical code's name
        # stands in for the reason.
        reason = Optional[String](String(text[byte = name_at + 2 : code]))
    return _refusal(status, reason)
