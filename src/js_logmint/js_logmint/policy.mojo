# =============================================================================
# policy.mojo: the session policy of a host credential.
#
# The port of crates/js-logmint/src/policy.rs. Exactly one statement: `Effect` `Allow`, `Action` `s3:PutObject` and
# `s3:DeleteObject`, and `Resource` `arn:aws:s3:::BUCKET/L*`, where `L` is the host's prefix with its trailing `/` (the
# resource is `arn:aws:s3:::BUCKET/*` for an empty one). Because `L` ends in `/`, the pattern of the prefix `a/b` matches
# `a/b/...` and never `a/bc/...`. The trailing `*` is the resource's only wildcard: the names are checked so that they
# hold no `*`, `?`, `$` or `{`, and no character JSON would have to escape. There is no other action, no `NotResource`
# and no condition.
#
# What differs from the Rust crate: serde_json builds the text there; here it is written by hand in the order serde_json
# writes it (the keys of an object sorted, no space), with its string escapes (`"` and `\` with a backslash, `\n`, `\r`,
# `\t`, `\b`, `\f`, the other controls below 0x20 as `\u00xx` in lower-case hex, every other character as it is), so
# whatever the resource holds it cannot end the string or add a member.
# =============================================================================

from .names import Bucket, LogPrefix

comptime POLICY_VERSION: String = "2012-10-17"
"""The version of the IAM policy language every session policy is written in: the identifier AWS defines for the current
version of the language, which has the form of a calendar date and must be sent exactly as AWS spells it."""

comptime _HEX = "0123456789abcdef"


def _quoted(text: String) -> String:
    """`text` as a JSON string, quotes included."""
    var out = String('"')
    var hex = String(_HEX).as_bytes()
    var bytes = text.as_bytes()
    var plain_from = 0
    for i in range(len(bytes)):
        var b = bytes[i]
        var escape = String("")
        if b == UInt8(ord('"')):
            escape = String('\\"')
        elif b == UInt8(ord("\\")):
            escape = String("\\\\")
        elif b == UInt8(10):
            escape = String("\\n")
        elif b == UInt8(13):
            escape = String("\\r")
        elif b == UInt8(9):
            escape = String("\\t")
        elif b == UInt8(8):
            escape = String("\\b")
        elif b == UInt8(12):
            escape = String("\\f")
        elif b < UInt8(32):
            escape = String("\\u00") + chr(Int(hex[Int(b >> 4)])) + chr(Int(hex[Int(b & 15)]))
        if escape.byte_length() > 0:
            out += String(text[byte=plain_from:i])
            out += escape
            plain_from = i + 1
    out += String(text[byte=plain_from : text.byte_length()])
    out += '"'
    return out^


def policy_document(resource: String) -> String:
    """The policy document of one statement that allows putting and deleting `resource`, as serde_json writes it."""
    return (
        String('{"Statement":[{"Action":["s3:PutObject","s3:DeleteObject"],"Effect":"Allow","Resource":')
        + _quoted(resource)
        + String('}],"Version":')
        + _quoted(POLICY_VERSION)
        + String("}")
    )


def policy(bucket: Bucket, prefix: LogPrefix) -> String:
    """The session policy that allows `s3:PutObject` and `s3:DeleteObject` on the objects of `bucket` under `prefix` (a
    host's prefix, as the minters give it), and nothing else."""
    return policy_document("arn:aws:s3:::" + bucket.as_str() + "/" + prefix.as_str() + "*")
