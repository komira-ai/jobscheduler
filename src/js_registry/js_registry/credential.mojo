# =============================================================================
# credential.mojo: what a host proves it is, and what a host id is bound to.
#
# The port of crates/js-registry/src/credential.rs. A `Credential` is the
# SHA-256 of a join token, or of a label and a host id for a host certificate;
# the registry keeps and compares digests, never tokens. A `Binding` is what
# one host id is bound to: the credential of its first hello, the instance it
# named, and the taint and cordon a restart puts back.
#
# Differences from Rust:
#   - A credential holds its 32 bytes as a `List[UInt8]`.
#   - A `Binding` holds its taint as `Optional[Taint]` and compares it field
#     for field with `taint_eq`, because the wire `Taint` has no `__eq__`.
#   - `Credential` does not derive `Hash`: nothing hashes it.
#   - `Binding.taint`, `credential` and `instance` answer copies.
# =============================================================================

from crypto import sha256
from js_types import HostId
from js_wire import InstanceIdentity, Taint

from ._eq import opt_eq, opt_taint_eq
from .session import secret_text


def _label() -> List[UInt8]:
    """The label of a host certificate's credential: the bytes
    `\\0js-registry/host-certificate/v1\\0`, a zero byte at each end."""
    var name = String("js-registry/host-certificate/v1")
    var out = List[UInt8]()
    out.append(0)
    for b in name.as_bytes():
        out.append(b)
    out.append(0)
    return out^


def _digest_list(data: List[UInt8]) -> List[UInt8]:
    """The SHA-256 of `data` as a list of 32 bytes."""
    var digest = sha256(Span(data))
    var out = List[UInt8]()
    for i in range(32):
        out.append(UInt8(digest[i]))
    return out^


def _nibble(digit: UInt8) -> Int:
    """The value of the lower-case hexadecimal digit `digit`, or -1."""
    if digit >= 0x30 and digit <= 0x39:
        return Int(digit) - 0x30
    if digit >= 0x61 and digit <= 0x66:
        return Int(digit) - 0x61 + 10
    return -1


struct Credential(Copyable, Movable, Equatable, Writable):
    """What a host presents to be admitted: the SHA-256 of its join token, or
    of its host certificate's label and host id. It writes `Credential(..)`,
    never its digest."""

    # The 32 bytes of the digest.
    var _bytes: List[UInt8]

    def __init__(out self, *, _bytes: List[UInt8]):
        self._bytes = _bytes.copy()

    @staticmethod
    def of_token(token: String) -> Self:
        """The credential of a join token: the SHA-256 of its text."""
        var data = List[UInt8]()
        for b in token.as_bytes():
            data.append(b)
        return Self(_bytes=_digest_list(data))

    @staticmethod
    def of_host_certificate(host: HostId) -> Self:
        """The credential of the host certificate that names `host`: the
        SHA-256 of a label then the host id, so it belongs to the host alone
        whatever the certificate's key, and is no token's digest."""
        var data = _label()
        for b in host.as_str().as_bytes():
            data.append(b)
        return Self(_bytes=_digest_list(data))

    def to_hex(self) -> String:
        """The 64 lower-case hexadecimal characters of the digest."""
        return secret_text(self._bytes)

    @staticmethod
    def from_hex(text: String) -> Optional[Self]:
        """The credential that `text` is the hexadecimal text of: exactly 64
        lower-case digits, else `None`."""
        var digits = text.as_bytes()
        if len(digits) != 64:
            return Optional[Self]()
        var out = List[UInt8]()
        for i in range(32):
            var high = _nibble(digits[2 * i])
            var low = _nibble(digits[2 * i + 1])
            if high < 0 or low < 0:
                return Optional[Self]()
            out.append(UInt8(high * 16 + low))
        return Optional[Self](Self(_bytes=out))

    def __eq__(self, other: Self) -> Bool:
        if len(self._bytes) != len(other._bytes):
            return False
        for i in range(len(self._bytes)):
            if self._bytes[i] != other._bytes[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Credential(..)`."""
        writer.write("Credential(..)")


struct Binding(Copyable, Movable, Equatable):
    """What one host id is bound to: the credential and the instance of its
    first hello, and the taint and the cordon the registry keeps for it so a
    restart can put them back."""

    var _credential: Credential
    var _instance: Optional[InstanceIdentity]
    var _taint: Optional[Taint]
    var _cordon_until_ms: Optional[UInt64]

    def __init__(out self, var credential: Credential, var instance: Optional[InstanceIdentity]):
        """The binding to `credential` and `instance`, with no taint and no
        cordon."""
        self._credential = credential^
        self._instance = instance^
        self._taint = Optional[Taint]()
        self._cordon_until_ms = Optional[UInt64]()

    def with_cordon(var self, until_ms: Optional[UInt64]) -> Self:
        """This binding with the cordon that lapses at `until_ms`, in
        milliseconds since the epoch, or with none."""
        self._cordon_until_ms = until_ms
        return self^

    def cordon_until_ms(self) -> Optional[UInt64]:
        """When the cordon lapses, in milliseconds since the epoch."""
        return self._cordon_until_ms

    def with_taint(var self, var taint: Optional[Taint]) -> Self:
        """This binding with `taint`, or with none."""
        self._taint = taint^
        return self^

    def taint(self) -> Optional[Taint]:
        """The taint the host is held with."""
        return self._taint.copy()

    def credential(self) -> Credential:
        """The credential the host id is bound to."""
        return self._credential.copy()

    def instance(self) -> Optional[InstanceIdentity]:
        """The instance the host id is bound to, when it names one."""
        return self._instance.copy()

    def admits(self, credential: Credential, instance: Optional[InstanceIdentity]) -> Bool:
        """Whether a hello with `credential` and `instance` may take the host
        id: the credential is the bound one, and when the binding names an
        instance, the hello names the same."""
        var same_credential = self._credential == credential
        var same_instance = True
        if self._instance:
            same_instance = Bool(instance) and self._instance.value() == instance.value()
        return same_credential and same_instance

    def __eq__(self, other: Self) -> Bool:
        return (
            self._credential == other._credential
            and opt_eq(self._instance, other._instance)
            and opt_taint_eq(self._taint, other._taint)
            and opt_eq(self._cordon_until_ms, other._cordon_until_ms)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
