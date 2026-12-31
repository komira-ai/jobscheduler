# =============================================================================
# credentials.mojo: the user name and password a registry's token realm takes
# as HTTP basic auth.
#
# The port of crates/js-oci/src/credentials.rs. A `Credentials` holds only the
# header value it sends. Printing it (`String(...)`, `repr(...)`) shows
# `Credentials(<redacted>)` and nothing of the user or password, so a value
# that holds one is safe to log, and no `OciError` carries either.
# =============================================================================

from encoding.base64 import base64_encode

from .error import OciError, credentials_error


def _has_control(text: String) -> Bool:
    """Whether `text` holds a control character (U+0000 to U+001F, U+007F to
    U+009F)."""
    for cp in text.codepoints():
        var c = Int(cp)
        if c < 0x20 or (c >= 0x7F and c <= 0x9F):
            return True
    return False


struct Credentials(Copyable, Equatable, Movable, Writable):
    """A user name and password that an allow-list entry sends to its
    registry's token realm as HTTP basic auth."""

    var _header: String

    def __init__(out self, user: String, password: String) raises OciError:
        """The credentials of `user` with `password`.

        The user may not be empty or hold a colon (basic auth separates the
        two at the first one); the password may not be empty. Neither may hold
        a control character (a line break would end the header).

        Raises:
            `OciError` of kind `CREDENTIALS` saying which rule the text
            breaks, and never holding it.
        """
        var user_bad = user.byte_length() == 0 or user.find(":").or_else(-1) >= 0 or _has_control(user)
        var password_bad = password.byte_length() == 0 or _has_control(password)
        if user_bad:
            raise credentials_error("the user name is empty or holds a colon or a control character")
        if password_bad:
            raise credentials_error("the password is empty or holds a control character")
        var pair = user + ":" + password
        self._header = "Basic " + base64_encode(pair.as_bytes())

    def header(self) -> String:
        """The `Authorization` header value."""
        return self._header.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._header == other._header

    def __ne__(self, other: Self) -> Bool:
        return self._header != other._header

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Credentials(<redacted>)")

    def write_repr_to(self, mut writer: Some[Writer]):
        writer.write("Credentials(<redacted>)")
