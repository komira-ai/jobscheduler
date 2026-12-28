# =============================================================================
# profile.mojo: the enrollment profile a Mac installs (a `.mobileconfig`), its payload UUIDs, its SCEP challenge and its
# push topic.
#
# The port of the first half of crates/js-mdm-core/src/profile.rs (the ADE profile is in ade.mojo). The enrollment
# profile holds two payloads: a SCEP payload, through which the Mac gets its identity certificate from
# `https://<MDM_DNS_NAME>/scep` with the SCEP challenge, and the MDM payload, which names that certificate (its
# `IdentityCertificateUUID` is the SCEP payload's `PayloadUUID`), the server `https://<MDM_DNS_NAME>/mdm` and the push
# topic. Its identifiers are `MDM_PROFILE_ID` (`.scep` and `.mdm` for the payloads). Its three payload UUIDs are derived
# from `MDM_PROFILE_ID` (`payload_uuids`), so a render with the same settings is the same profile, not a second one, and
# two sites never share a payload UUID.
#
# What differs from the Rust crate: the profile is written by the package's own `_plist_out.mojo` and returned as text
# (the UTF-8 bytes); SHA-1 is komira's `crypto.sha1`, not a function of the crate.
# =============================================================================

from crypto import hex_upper, sha1

from ._plist_out import PlistOut
from ._text import find_byte, is_ascii_alnum, slice_of
from .config import MdmConfig
from .profile_error import ProfileError

comptime _ACCESS_RIGHTS = 8191
"""Every MDM right (`AccessRights`, bits 1 to 4096)."""
comptime _KEY_SIZE = 2048
"""The SCEP key: RSA 2048."""
comptime _KEY_USAGE = 5
"""For signing and encryption (`Key Usage` 1 | 4)."""


def _namespace() -> List[UInt8]:
    """The namespace of the payload UUIDs: a fixed UUID of this kit, the first input of the version 5 derivation."""
    return [0x6F, 0x1D, 0x2A, 0x4E, 0x8C, 0x3B, 0x4E, 0x57, 0x9A, 0x10, 0x5D, 0x2B, 0x7C, 0x9E, 0x4F, 0x13]


struct PayloadUuids(Copyable, Equatable, Movable):
    """The three payload UUIDs of the enrollment profile."""

    var profile: String
    """The profile itself."""
    var scep: String
    """The SCEP payload, which the MDM payload names as its identity."""
    var mdm: String
    """The MDM payload."""

    def __init__(out self, profile: String, scep: String, mdm: String):
        self.profile = profile
        self.scep = scep
        self.mdm = mdm

    def __eq__(self, other: Self) -> Bool:
        return self.profile == other.profile and self.scep == other.scep and self.mdm == other.mdm


def uuid_v5(namespace: List[UInt8], name: String) -> String:
    """The version 5 UUID (RFC 4122: SHA-1 of the namespace and the name) as 36 upper-case characters."""
    var input = namespace.copy()
    input.extend(name.as_bytes())
    var digest = sha1(input)
    var b = List[UInt8]()
    for i in range(16):
        b.append(digest[i])
    b[6] = (b[6] & 0x0F) | 0x50
    b[8] = (b[8] & 0x3F) | 0x80
    var h = hex_upper(b)
    return (
        slice_of(h, 0, 8)
        + "-"
        + slice_of(h, 8, 12)
        + "-"
        + slice_of(h, 12, 16)
        + "-"
        + slice_of(h, 16, 20)
        + "-"
        + slice_of(h, 20, 32)
    )


def payload_uuids(profile_id: String) -> PayloadUuids:
    """The payload UUIDs for the profile identifier `profile_id`: for each role (`profile`, `scep`, `mdm`) the version 5
    UUID of the name `<profile_id>/<role>` in this kit's namespace, written in upper case. The same identifier always
    gives the same UUIDs, so a re-render is the same profile, and two sites with different identifiers share none."""
    var ns = _namespace()
    return PayloadUuids(
        uuid_v5(ns, profile_id + "/profile"), uuid_v5(ns, profile_id + "/scep"), uuid_v5(ns, profile_id + "/mdm")
    )


struct Challenge(Copyable, Equatable, Movable, Writable):
    """The SCEP challenge the enrollment profile carries: letters, digits, `_` and `-`, at least one. It writes
    `Challenge(..)`, never its value."""

    var _text: String

    def __init__(out self, *, _text: String):
        self._text = _text

    @staticmethod
    def parse(text: String) raises ProfileError -> Self:
        """`text` as a challenge, or why it is not one."""
        var bytes = text.as_bytes()
        if len(bytes) == 0:
            raise ProfileError.challenge()
        for b in bytes:
            if not (is_ascii_alnum(b) or b == 95 or b == 45):
                raise ProfileError.challenge()
        return Self(_text=text)

    def expose(self) -> String:
        """The value, for the one place it goes (the profile)."""
        return self._text

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text


    def write_to(self, mut writer: Some[Writer]):
        writer.write("Challenge(..)")


def _is_hex_group(group: String, length: Int) -> Bool:
    var bytes = group.as_bytes()
    if len(bytes) != length:
        return False
    for b in bytes:
        if not ((b >= 48 and b <= 57) or (b >= 97 and b <= 102) or (b >= 65 and b <= 70)):
            return False
    return True


struct Topic(Copyable, Equatable, Movable, Writable):
    """An MDM push topic, `com.apple.mgmt.External.<uuid>`: the subject UID of an APNs MDM push certificate."""

    var _text: String

    def __init__(out self, *, _text: String):
        self._text = _text

    @staticmethod
    def parse(text: String) raises ProfileError -> Self:
        """`text` as a topic, or why it is not one."""
        var prefix = "com.apple.mgmt.External."
        if not text.startswith(prefix):
            raise ProfileError.topic(text)
        # 8-4-4-4-12 hexadecimal digits.
        var groups = slice_of(text, prefix.byte_length(), text.byte_length()).split("-")
        var sizes: List[Int] = [8, 4, 4, 4, 12]
        if len(groups) != 5:
            raise ProfileError.topic(text)
        for i in range(5):
            if not _is_hex_group(String(groups[i]), sizes[i]):
                raise ProfileError.topic(text)
        return Self(_text=text)

    def as_str(self) -> String:
        """The topic as text."""
        return self._text

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text


    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._text)


def enrollment(c: MdmConfig, topic: Topic, challenge: Challenge) raises ProfileError -> String:
    """The enrollment profile for the MDM at `MDM_DNS_NAME`, named `MDM_PROFILE_ID` and `MDM_PROFILE_DISPLAY_NAME`, as
    the text of an XML property list ending in a newline."""
    var uuids = payload_uuids(c.profile_id)
    var id = c.profile_id
    var o = PlistOut()
    o.open_dict()
    o.key("PayloadContent")
    o.open_array()
    # The SCEP payload.
    o.open_dict()
    o.key("PayloadContent")
    o.open_dict()
    o.key("Key Type")
    o.string("RSA")
    o.key("Challenge")
    o.string(challenge.expose())
    o.key("Key Usage")
    o.integer(_KEY_USAGE)
    o.key("Keysize")
    o.integer(_KEY_SIZE)
    o.key("URL")
    o.string("https://" + c.dns_name + "/scep")
    o.close_dict()
    o.key("PayloadIdentifier")
    o.string(id + ".scep")
    o.key("PayloadType")
    o.string("com.apple.security.scep")
    o.key("PayloadUUID")
    o.string(uuids.scep)
    o.key("PayloadVersion")
    o.integer(1)
    o.close_dict()
    # The MDM payload.
    o.open_dict()
    o.key("AccessRights")
    o.integer(_ACCESS_RIGHTS)
    o.key("CheckOutWhenRemoved")
    o.boolean(True)
    o.key("IdentityCertificateUUID")
    o.string(uuids.scep)
    o.key("PayloadIdentifier")
    o.string(id + ".mdm")
    o.key("PayloadType")
    o.string("com.apple.mdm")
    o.key("PayloadUUID")
    o.string(uuids.mdm)
    o.key("PayloadVersion")
    o.integer(1)
    o.key("ServerCapabilities")
    o.open_array()
    o.string("com.apple.mdm.per-user-connections")
    o.string("com.apple.mdm.bootstraptoken")
    o.string("com.apple.mdm.token")
    o.close_array()
    o.key("ServerURL")
    o.string("https://" + c.dns_name + "/mdm")
    o.key("SignMessage")
    o.boolean(True)
    o.key("Topic")
    o.string(topic.as_str())
    o.close_dict()
    o.close_array()
    o.key("PayloadDisplayName")
    o.string(c.profile_display_name)
    o.key("PayloadIdentifier")
    o.string(id)
    o.key("PayloadOrganization")
    o.string(c.org)
    o.key("PayloadType")
    o.string("Configuration")
    o.key("PayloadUUID")
    o.string(uuids.profile)
    o.key("PayloadVersion")
    o.integer(1)
    o.close_dict()
    return o.finish()
