# =============================================================================
# sign.mojo: what a callback carries besides its URL (sections 5.5 and 5.6 of
# docs/design/job-retry-and-completion-callback.md): the `webhook-signature`
# value (`sign`), in the Standard Webhooks form, and the opaque `webhook-id` the
# store mints for a job's callback once, at submit (`mint_webhook_id`).
#
# The port of crates/js-callback/src/sign.rs. The signature is `v1,` and the
# standard base64 of HMAC-SHA256 under the key's raw bytes of
# `id "." timestamp "." body`. The body is always empty, so the signed text ends
# at the second dot. A receiver's Standard Webhooks library takes the key as
# `whsec_` followed by the standard base64 of those bytes. `signature` is
# public so the specification's own test vector, whose body is not empty, can
# run against it.
# =============================================================================

from crypto import hmac_sha256
from encoding.base64 import base64_encode, base64_url_encode_nopad

from js_types import SigningKey

comptime WEBHOOK_ID_BYTES: Int = 16
"""How many bytes from the server's id source a `webhook-id` is minted from."""


def sign(key: SigningKey, webhook_id: String, timestamp: UInt64) -> String:
    """The `webhook-signature` value of a call with `webhook_id` at `timestamp`
    (seconds since the epoch) and an empty body, signed with `key`:
    `v1,<base64 HMAC-SHA256(key, id "." timestamp ".")>`."""
    return signature(key.as_bytes(), webhook_id, timestamp, List[UInt8]())


def signature(
    key: List[UInt8], webhook_id: String, timestamp: UInt64, body: List[UInt8]
) -> String:
    """The Standard Webhooks signature of `body` sent with `webhook_id` at
    `timestamp`, under `key` (HMAC takes a key of any length)."""
    var signed = List[UInt8]()
    for byte in webhook_id.as_bytes():
        signed.append(byte)
    signed.append(0x2E)
    for byte in String(timestamp).as_bytes():
        signed.append(byte)
    signed.append(0x2E)
    for byte in body:
        signed.append(byte)
    var digest = hmac_sha256(Span[UInt8](key), Span[UInt8](signed))
    return "v1," + base64_encode(Span[UInt8](digest))


def mint_webhook_id(random: Array[UInt8, WEBHOOK_ID_BYTES]) -> String:
    """The `webhook-id` of a job's callback, minted from `random`,
    `WEBHOOK_ID_BYTES` bytes the caller draws from its id source: their
    base64url, with no padding. It is made of those bytes alone, so it says
    nothing of the job, and a job id used again gets another."""
    var bytes = List[UInt8]()
    for i in range(WEBHOOK_ID_BYTES):
        bytes.append(random[i])
    return base64_url_encode_nopad(Span[UInt8](bytes))
