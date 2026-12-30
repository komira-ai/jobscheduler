# =============================================================================
# text.mojo: the text rules of a request: percent-decoding, the grammar of a
# job id and the check of a path variable.
#
# The port of the helpers of crates/js-api-gateway/src/input.rs: `unescape`,
# `job_id_fault`, `is_id_byte`, `is_job_id` and `path_value_ok`. The decoding
# works on bytes, as the Rust crate's `percent_decode_str` does, and a decoded
# text that is not UTF-8 is refused; the Rust crate leans on the standard
# library for that and here `valid_utf8` is the rule (RFC 3629: no overlong
# form, no surrogate, nothing past U+10FFFF).
# =============================================================================

comptime MAX_JOB_ID: Int = 100
"""The most bytes in a job id (`js_types::MAX_JOB_ID_LEN`)."""

comptime _PERCENT: UInt8 = 37
comptime _PLUS: UInt8 = 43
comptime _SPACE: UInt8 = 32


def _hex(byte: UInt8) -> Int:
    """The value of the hexadecimal digit `byte`, or -1 when it is none."""
    if byte >= UInt8(ord("0")) and byte <= UInt8(ord("9")):
        return Int(byte) - ord("0")
    if byte >= UInt8(ord("a")) and byte <= UInt8(ord("f")):
        return Int(byte) - ord("a") + 10
    if byte >= UInt8(ord("A")) and byte <= UInt8(ord("F")):
        return Int(byte) - ord("A") + 10
    return -1


def valid_utf8(bytes: List[UInt8]) -> Bool:
    """Whether `bytes` are UTF-8 as RFC 3629 defines it: no overlong form, no
    surrogate and nothing past U+10FFFF."""
    var i = 0
    var n = len(bytes)
    while i < n:
        var lead = Int(bytes[i])
        if lead < 0x80:
            i += 1
            continue
        var extra = 0
        var low = 0x80
        var high = 0xBF
        if lead >= 0xC2 and lead <= 0xDF:
            extra = 1
        elif lead == 0xE0:
            extra = 2
            low = 0xA0
        elif lead >= 0xE1 and lead <= 0xEC:
            extra = 2
        elif lead == 0xED:
            extra = 2
            high = 0x9F
        elif lead >= 0xEE and lead <= 0xEF:
            extra = 2
        elif lead == 0xF0:
            extra = 3
            low = 0x90
        elif lead >= 0xF1 and lead <= 0xF3:
            extra = 3
        elif lead == 0xF4:
            extra = 3
            high = 0x8F
        else:
            return False
        if i + extra >= n:
            return False
        var second = Int(bytes[i + 1])
        if second < low or second > high:
            return False
        for k in range(2, extra + 1):
            var next = Int(bytes[i + k])
            if next < 0x80 or next > 0xBF:
                return False
        i += extra + 1
    return True


def unescape(text: String, plus_is_space: Bool) -> Optional[String]:
    """`text` percent-decoded once, with `+` read as a space when
    `plus_is_space` (a query, not a path). None when a `%` is not followed by
    two hexadecimal digits or the decoded bytes are not UTF-8."""
    var bytes = text.as_bytes()
    var n = len(bytes)
    var out = List[UInt8]()
    var i = 0
    while i < n:
        var byte = bytes[i]
        if byte == _PERCENT:
            if i + 2 >= n:
                return None
            var high = _hex(bytes[i + 1])
            var low = _hex(bytes[i + 2])
            if high < 0 or low < 0:
                return None
            out.append(UInt8(high * 16 + low))
            i += 3
            continue
        if plus_is_space and byte == _PLUS:
            out.append(_SPACE)
        else:
            out.append(byte)
        i += 1
    if not valid_utf8(out):
        return None
    return Optional[String](String(unsafe_from_utf8=Span(out)))


def is_id_byte(byte: UInt8) -> Bool:
    """Whether `byte` is in the job id alphabet: letters, digits, `.`, `_`
    and `-`."""
    return (
        (byte >= UInt8(ord("a")) and byte <= UInt8(ord("z")))
        or (byte >= UInt8(ord("A")) and byte <= UInt8(ord("Z")))
        or (byte >= UInt8(ord("0")) and byte <= UInt8(ord("9")))
        or byte == UInt8(ord("."))
        or byte == UInt8(ord("_"))
        or byte == UInt8(ord("-"))
    )


def job_id_fault(text: String) -> Optional[String]:
    """Why `text` is not a job id, if it is not: 1 to 100 bytes of letters,
    digits, dot, underscore and dash. The words are the job service's own: the
    offset of the first byte outside the alphabet (judged before the length),
    else that the text is empty or too long. They never hold the text."""
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        if not is_id_byte(bytes[i]):
            return Optional[String](
                "has a byte other than a letter, a digit, '.', '_' or '-' at offset " + String(i)
            )
    if len(bytes) == 0:
        return Optional[String]("is empty")
    if len(bytes) > MAX_JOB_ID:
        return Optional[String]("is " + String(len(bytes)) + " bytes, more than " + String(MAX_JOB_ID))
    return None


def path_value_ok(field: String, value: String) -> Bool:
    """Whether `value` may set the path variable `field`: a job id (`job_id`)
    in its grammar, any other field (such as `host_id`, which the service
    judges) any text but the empty one."""
    if field == "job_id":
        return not job_id_fault(value)
    return value.byte_length() > 0
