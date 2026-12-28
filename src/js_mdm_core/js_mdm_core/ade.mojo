# =============================================================================
# ade.mojo: the Automated Device Enrollment profile NanoDEP defines at Apple.
#
# The port of `AdeProfile` of crates/js-mdm-core/src/profile.rs. It is built from the settings, `AdeProfile.parse` reads
# one back and refuses an unknown key and a profile a device could leave: one that is not supervised, not mandatory,
# removable, or that sends the device anywhere but `https://<MDM_DNS_NAME>/enroll`.
#
# What differs from the Rust crate: the Rust profile derives `serde`; here `parse` reads the text with komira's `json`
# (every one of the twelve fields required, an unknown field, a repeated key, a wrong type and text after the value
# refused) and `to_json` writes what `serde_json::to_vec_pretty` writes (two spaces, `"key": value`, `[]` for an empty
# array, a newline at the end). `serde` also reads a JSON array of the twelve values as the struct; `parse` refuses it. The
# text of a JSON refusal is the package's own.
# =============================================================================

from json import (
    JSON_ARRAY,
    JSON_BOOL,
    JSON_OBJECT,
    JSON_STRING,
    JsonValue,
    parse_json_value,
    refuse_duplicate_keys,
)

from ._text import _hex_of
from .config import MdmConfig
from .profile_error import ProfileError


def _quoted(text: String) -> String:
    """`text` as `serde_json` writes a string: `\\\"`, `\\\\`, `\\n`, `\\r`, `\\t`, `\\b`, `\\f`, the other control
    characters below 0x20 as `\\u00xx`, everything else as it is."""
    var out = String('"')
    for c in text.codepoints():
        var cp = Int(c.to_u32())
        if cp == 34:
            out += '\\"'
        elif cp == 92:
            out += "\\\\"
        elif cp == 10:
            out += "\\n"
        elif cp == 13:
            out += "\\r"
        elif cp == 9:
            out += "\\t"
        elif cp == 8:
            out += "\\b"
        elif cp == 12:
            out += "\\f"
        elif cp < 32:
            var h = _hex_of(cp)
            out += "\\u00" + String("0" if h.byte_length() < 2 else "") + h
        else:
            out += String(c)
    out += '"'
    return out^


def _bool_text(value: Bool) -> String:
    if value:
        return "true"
    return "false"


def _list_text(items: List[String]) -> String:
    """A pretty-printed array at the top level of the document: `[]` when empty, else one item to a line."""
    if len(items) == 0:
        return "[]"
    var out = String("[\n")
    for i in range(len(items)):
        out += "    " + _quoted(items[i])
        if i + 1 < len(items):
            out += ","
        out += "\n"
    out += "  ]"
    return out^


def _fields() -> List[String]:
    return [
        "profile_name",
        "url",
        "is_supervised",
        "is_mandatory",
        "is_mdm_removable",
        "await_device_configured",
        "auto_advance_setup",
        "org_magic",
        "language",
        "region",
        "anchor_certs",
        "skip_setup_items",
    ]


def _tree(text: String) raises ProfileError -> JsonValue:
    """The JSON tree of `text`, refused when it is not one document or names a member twice."""
    try:
        var tree = parse_json_value(text)
        refuse_duplicate_keys(tree)
        return tree^
    except e:
        raise ProfileError.json(String(e))


def _string_of(tree: JsonValue, name: String) raises ProfileError -> String:
    var member = _member(tree, name)
    if member.kind != JSON_STRING:
        raise ProfileError.json("invalid type for `" + name + "`, expected a string")
    return member.text


def _bool_of(tree: JsonValue, name: String) raises ProfileError -> Bool:
    var member = _member(tree, name)
    if member.kind != JSON_BOOL:
        raise ProfileError.json("invalid type for `" + name + "`, expected a boolean")
    return member.bool_val


def _strings_of(tree: JsonValue, name: String) raises ProfileError -> List[String]:
    var member = _member(tree, name)
    if member.kind != JSON_ARRAY:
        raise ProfileError.json("invalid type for `" + name + "`, expected a sequence")
    var out = List[String]()
    for i in range(len(member.children)):
        var item = member.children[i].copy()
        if item.kind != JSON_STRING:
            raise ProfileError.json("invalid type for an item of `" + name + "`, expected a string")
        out.append(item.text)
    return out^


def _member(tree: JsonValue, name: String) raises ProfileError -> JsonValue:
    for i in range(len(tree.obj_keys)):
        if tree.obj_keys[i] == name:
            return tree.children[i].copy()
    raise ProfileError.json("missing field `" + name + "`")


struct AdeProfile(Copyable, Equatable, Movable):
    """The Automated Device Enrollment profile, as Apple's `define profile` call takes it. The fields are in the order
    they are sent."""

    var profile_name: String
    """The profile's name at Apple."""
    var url: String
    """Where a device is sent to enroll."""
    var is_supervised: Bool
    """Whether the device is supervised."""
    var is_mandatory: Bool
    """Whether a person must take the profile."""
    var is_mdm_removable: Bool
    """Whether a person may remove the MDM."""
    var await_device_configured: Bool
    """Whether Setup Assistant waits for the MDM to finish configuring the device."""
    var auto_advance_setup: Bool
    """Whether Setup Assistant advances by itself."""
    var org_magic: String
    """The `org_magic`."""
    var language: String
    """The language."""
    var region: String
    """The region."""
    var anchor_certs: List[String]
    """Certificates the device trusts during enrollment."""
    var skip_setup_items: List[String]
    """The Setup Assistant panes skipped."""

    def __init__(
        out self,
        *,
        profile_name: String,
        url: String,
        is_supervised: Bool,
        is_mandatory: Bool,
        is_mdm_removable: Bool,
        await_device_configured: Bool,
        auto_advance_setup: Bool,
        org_magic: String,
        language: String,
        region: String,
        var anchor_certs: List[String],
        var skip_setup_items: List[String],
    ):
        self.profile_name = profile_name
        self.url = url
        self.is_supervised = is_supervised
        self.is_mandatory = is_mandatory
        self.is_mdm_removable = is_mdm_removable
        self.await_device_configured = await_device_configured
        self.auto_advance_setup = auto_advance_setup
        self.org_magic = org_magic
        self.language = language
        self.region = region
        self.anchor_certs = anchor_certs^
        self.skip_setup_items = skip_setup_items^

    @staticmethod
    def from_config(c: MdmConfig) -> Self:
        """The profile for the settings `c`: supervised, mandatory, not removable, sending devices to
        `https://<MDM_DNS_NAME>/enroll`."""
        return Self(
            profile_name=c.ade.profile_name,
            url="https://" + c.dns_name + "/enroll",
            is_supervised=True,
            is_mandatory=True,
            is_mdm_removable=False,
            await_device_configured=False,
            auto_advance_setup=False,
            org_magic=c.ade.org_magic,
            language=c.ade.language,
            region=c.ade.region,
            anchor_certs=List[String](),
            skip_setup_items=c.ade.skip_items.copy(),
        )

    @staticmethod
    def parse(text: String, dns_name: String) raises ProfileError -> Self:
        """`text` read as a profile for the MDM at `dns_name`, refused unless a device it enrolls is supervised, cannot
        skip it, cannot remove the MDM, and is sent to this MDM."""
        var tree = _tree(text)
        if tree.kind != JSON_OBJECT:
            raise ProfileError.json("invalid type, expected struct AdeProfile")
        var names = _fields()
        for i in range(len(tree.obj_keys)):
            var key = tree.obj_keys[i]
            var known = False
            for j in range(len(names)):
                if names[j] == key:
                    known = True
            if not known:
                raise ProfileError.json("unknown field `" + key + "`")
        var p = Self(
            profile_name=_string_of(tree, "profile_name"),
            url=_string_of(tree, "url"),
            is_supervised=_bool_of(tree, "is_supervised"),
            is_mandatory=_bool_of(tree, "is_mandatory"),
            is_mdm_removable=_bool_of(tree, "is_mdm_removable"),
            await_device_configured=_bool_of(tree, "await_device_configured"),
            auto_advance_setup=_bool_of(tree, "auto_advance_setup"),
            org_magic=_string_of(tree, "org_magic"),
            language=_string_of(tree, "language"),
            region=_string_of(tree, "region"),
            anchor_certs=_strings_of(tree, "anchor_certs"),
            skip_setup_items=_strings_of(tree, "skip_setup_items"),
        )
        var want = "https://" + dns_name + "/enroll"
        if p.url != want:
            raise ProfileError.url(p.url, want)
        if not p.is_supervised:
            raise ProfileError.not_supervised()
        if not p.is_mandatory:
            raise ProfileError.not_mandatory()
        if p.is_mdm_removable:
            raise ProfileError.removable()
        return p^

    def to_json(self) -> String:
        """The text sent to Apple: pretty JSON in field order, ending in a newline."""
        var out = String("{\n")
        out += '  "profile_name": ' + _quoted(self.profile_name) + ",\n"
        out += '  "url": ' + _quoted(self.url) + ",\n"
        out += '  "is_supervised": ' + _bool_text(self.is_supervised) + ",\n"
        out += '  "is_mandatory": ' + _bool_text(self.is_mandatory) + ",\n"
        out += '  "is_mdm_removable": ' + _bool_text(self.is_mdm_removable) + ",\n"
        out += '  "await_device_configured": ' + _bool_text(self.await_device_configured) + ",\n"
        out += '  "auto_advance_setup": ' + _bool_text(self.auto_advance_setup) + ",\n"
        out += '  "org_magic": ' + _quoted(self.org_magic) + ",\n"
        out += '  "language": ' + _quoted(self.language) + ",\n"
        out += '  "region": ' + _quoted(self.region) + ",\n"
        out += '  "anchor_certs": ' + _list_text(self.anchor_certs) + ",\n"
        out += '  "skip_setup_items": ' + _list_text(self.skip_setup_items) + "\n"
        out += "}\n"
        return out^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.profile_name == other.profile_name
            and self.url == other.url
            and self.is_supervised == other.is_supervised
            and self.is_mandatory == other.is_mandatory
            and self.is_mdm_removable == other.is_mdm_removable
            and self.await_device_configured == other.await_device_configured
            and self.auto_advance_setup == other.auto_advance_setup
            and self.org_magic == other.org_magic
            and self.language == other.language
            and self.region == other.region
            and self.anchor_certs == other.anchor_certs
            and self.skip_setup_items == other.skip_setup_items
        )

