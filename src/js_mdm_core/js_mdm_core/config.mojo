# =============================================================================
# config.mojo: the kit's settings, `KEY=VALUE` lines over `keys()`, checked into an `MdmConfig` before anything reads the
# host.
#
# The port of crates/js-mdm-core/src/config.rs. The keys that name a site (the DNS name, the LAN, the user and
# directories, the organisation, the profile identifier) have no default; the keys that name the kit's own parts have a
# default derived from the unit prefix and the organisation. The ACME keys are read by `Acme`; `MDM_ERASE_STATE`,
# `MDM_ERASE_PRINCIPAL` and `MDM_ERASE_MAX_AGE` are accepted and not read here, so one file serves the whole kit.
#
# What differs from the Rust crate: `ConfigError.Bad` holds its key and reason as `String`s (Rust: `&'static str`); the
# checks run in the order of config.rs, so the first failing one is the message.
# =============================================================================

from ._text import (
    contains_byte,
    find_byte,
    is_ascii_alnum,
    is_ascii_digit,
    is_ascii_lower,
    is_ascii_upper,
    is_control,
    parse_u16,
    parse_u32,
    parse_u8,
    slice_of,
    split_white_space,
)
from .ipv4 import Cidr, Ipv4, lan_address
from .path import AbsPath
from .settings import Settings, SettingsError

comptime DEFAULT_UNIT_PREFIX = "js-mdm"
"""The default unit prefix: the kit's own name."""

comptime _SETTINGS: UInt8 = 0
comptime _BAD: UInt8 = 1


def keys() -> List[String]:
    """Every key the settings file may set, in the order of the Rust crate's `KEYS`."""
    return [
        "MDM_DNS_NAME",
        "MDM_BIND",
        "MDM_LAN_CIDR",
        "MDM_USER",
        "MDM_STATE",
        "MDM_ETC",
        "MDM_BIN",
        "MDM_ERASE_STATE",
        "MDM_NANOHUB_PORT",
        "MDM_SCEP_PORT",
        "MDM_DEP_PORT",
        "MDM_MEMORY_MAX",
        "MDM_CPU_QUOTA",
        "MDM_TASKS_MAX",
        "MDM_UNIT_PREFIX",
        "MDM_SLICE",
        "MDM_DEP_NAME",
        "MDM_ORG",
        "MDM_PROFILE_ID",
        "MDM_PROFILE_DISPLAY_NAME",
        "MDM_ADE_PROFILE_NAME",
        "MDM_ADE_ORG_MAGIC",
        "MDM_ADE_SKIP_ITEMS",
        "MDM_LANGUAGE",
        "MDM_REGION",
        "MDM_SCEP_CA_CN",
        "MDM_SCEP_CA_OU",
        "MDM_SCEP_CA_YEARS",
        "MDM_DEP_CERT_CN",
        "MDM_DEP_CERT_DAYS",
        "MDM_ACME_EMAIL",
        "MDM_ACME_SERVER",
        "MDM_ACME_DNS_PROVIDER",
        "MDM_ACME_RESOLVERS",
        "MDM_ACME_PROPAGATION_WAIT",
        "MDM_SIGNATURE_NAMESPACE",
        "MDM_ERASE_PRINCIPAL",
        "MDM_ERASE_MAX_AGE",
    ]


def default_skip_items() -> List[String]:
    """The Setup Assistant panes an enrolled Mac skips unless `MDM_ADE_SKIP_ITEMS` says otherwise."""
    return [
        "Accessibility",
        "Appearance",
        "AppleID",
        "AppStore",
        "Biometric",
        "Diagnostics",
        "DisplayTone",
        "FileVault",
        "iCloudDiagnostics",
        "iCloudStorage",
        "Intelligence",
        "Privacy",
        "ScreenTime",
        "Siri",
        "TermsOfAddress",
        "TOS",
        "UnlockWithWatch",
        "Wallpaper",
    ]


struct ConfigError(Copyable, Equatable, Movable, Writable):
    """Why the settings were refused: the file is not `KEY=VALUE` over the closed key set or lacks a required key (the
    error of the settings), or a key's value is not acceptable. It writes the message of the Rust crate's `ConfigError`."""

    var _kind: UInt8
    var _settings: SettingsError
    var _key: String
    var _value: String
    var _why: String

    def __init__(
        out self,
        *,
        _kind: UInt8,
        _settings: SettingsError,
        _key: String = String(),
        _value: String = String(),
        _why: String = String(),
    ):
        self._kind = _kind
        self._settings = _settings.copy()
        self._key = _key
        self._value = _value
        self._why = _why

    @staticmethod
    def settings(e: SettingsError) -> Self:
        """The refusal of the settings file."""
        return Self(_kind=_SETTINGS, _settings=e)

    @staticmethod
    def bad(key: String, value: String, why: String) -> Self:
        """A key whose value is not acceptable: `key` is written without its `MDM_` prefix."""
        return Self(_kind=_BAD, _settings=SettingsError.malformed(0), _key=key, _value=value, _why=why)

    def is_settings(self) -> Bool:
        """Whether this is the refusal of the settings file."""
        return self._kind == _SETTINGS

    def settings_error(self) -> SettingsError:
        """The refusal of the settings file (meaningful when `is_settings`)."""
        return self._settings.copy()

    def __eq__(self, other: Self) -> Bool:
        return (
            self._kind == other._kind
            and self._settings == other._settings
            and self._key == other._key
            and self._value == other._value
            and self._why == other._why
        )


    def write_to(self, mut writer: Some[Writer]):
        if self._kind == _SETTINGS:
            writer.write(self._settings)
        else:
            writer.write("MDM_", self._key, "=", self._value, ": ", self._why)


struct AdeSettings(Copyable, Equatable, Movable):
    """The ADE profile's settings."""

    var profile_name: String
    """The profile's name at Apple."""
    var org_magic: String
    """The profile's `org_magic`."""
    var language: String
    """The language, two lower-case letters."""
    var region: String
    """The region, two upper-case letters."""
    var skip_items: List[String]
    """The Setup Assistant panes skipped, in the order given."""

    def __init__(out self, profile_name: String, org_magic: String, language: String, region: String, var skip_items: List[String]):
        self.profile_name = profile_name
        self.org_magic = org_magic
        self.language = language
        self.region = region
        self.skip_items = skip_items^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.profile_name == other.profile_name
            and self.org_magic == other.org_magic
            and self.language == other.language
            and self.region == other.region
            and self.skip_items == other.skip_items
        )


struct ScepCa(Copyable, Equatable, Movable):
    """The SCEP CA's subject and validity. The CA is the issuer of every Mac's MDM identity certificate, so it is fixed
    before the first Mac enrolls."""

    var common_name: String
    """The common name."""
    var organizational_unit: String
    """The organizational unit."""
    var years: UInt32
    """The validity in years."""

    def __init__(out self, common_name: String, organizational_unit: String, years: UInt32):
        self.common_name = common_name
        self.organizational_unit = organizational_unit
        self.years = years

    def __eq__(self, other: Self) -> Bool:
        return (
            self.common_name == other.common_name
            and self.organizational_unit == other.organizational_unit
            and self.years == other.years
        )


struct DepCert(Copyable, Equatable, Movable):
    """The DEP token certificate's name and validity."""

    var common_name: String
    """The common name."""
    var days: UInt32
    """The validity in days."""

    def __init__(out self, common_name: String, days: UInt32):
        self.common_name = common_name
        self.days = days

    def __eq__(self, other: Self) -> Bool:
        return self.common_name == other.common_name and self.days == other.days


def bad(key: String, value: String, why: String) -> ConfigError:
    """The refusal of `value` of `key` with `why`."""
    return ConfigError.bad(key, value, why)


def check(key: String, value: String, ok: Bool, why: String) raises ConfigError:
    """Refuse `value` of `key` with `why` unless `ok`."""
    if not ok:
        raise ConfigError.bad(key, value, why)


def read_get(s: Settings, key: String) raises ConfigError -> String:
    """A required key's value; `key` is written without its `MDM_` prefix."""
    try:
        return s.require("MDM_" + key)
    except e:
        raise ConfigError.settings(e)


def read_get_or(s: Settings, key: String, default: String) raises ConfigError -> String:
    """A key's value, `default` when the file does not set it; `key` is written without its `MDM_` prefix."""
    try:
        return s.get_or("MDM_" + key, default)
    except e:
        raise ConfigError.settings(e)


def read_settings(text: String) raises ConfigError -> Settings:
    """The settings of `text` over `keys()`."""
    try:
        return Settings.parse(text, keys())
    except e:
        raise ConfigError.settings(e)


def is_word(text: String, extra: String) -> Bool:
    """Only letters, digits and the characters of `extra`."""
    for b in text.as_bytes():
        if not (is_ascii_alnum(b) or contains_byte(extra, b)):
            return False
    return True


def is_name(text: String, extra: String) -> Bool:
    """A word that does not start with `-` (a flag to the program that takes it) or `.` (a path step in the URL that
    carries it)."""
    return is_word(text, extra) and not text.startswith("-") and not text.startswith(".")


def _path(s: Settings, key: String) raises ConfigError -> AbsPath:
    var text = read_get(s, key)
    check(key, text, is_word(text, "/._-"), "a path the units cannot carry (letters, digits, / . _ -)")
    try:
        return AbsPath.parse(text)
    except:
        raise bad(key, text, "not an absolute path with no empty, . or .. part")


def _port(s: Settings, key: String) raises ConfigError -> UInt16:
    var text = read_get(s, key)
    var port = parse_u16(text)
    if not port or port.value() == 0:
        raise bad(key, text, "not a port from 1 to 65535")
    return port.value()


def _capped(s: Settings, key: String, suffixes: String, why: String) raises ConfigError -> String:
    """A systemd cap: digits from 1 (no leading zero), then one of `suffixes`."""
    var text = read_get(s, key)
    check(key, text, _is_count(text, suffixes), why)
    return text


def _number(s: Settings, key: String, default: UInt32, max: UInt32) raises ConfigError -> UInt32:
    """A whole number in `1..=max`, `default` when the file does not set it."""
    var text = read_get_or(s, key, String(default))
    var n = parse_u32(text)
    if not n or n.value() < 1 or n.value() > max:
        raise bad(key, text, "not a whole number in the allowed range")
    return n.value()


def _name(s: Settings, key: String, default: String, extra: String, why: String) raises ConfigError -> String:
    """A name of letters, digits and `extra`, `default` when the file does not set it."""
    var text = read_get_or(s, key, default)
    check(key, text, is_name(text, extra), why)
    return text


def _text(s: Settings, key: String, default: String) raises ConfigError -> String:
    """Free text without a control character, `default` when the file does not set it."""
    var text = read_get_or(s, key, default)
    check(key, text, not _has_control(text), "holds a control character")
    return text


def _has_control(text: String) -> Bool:
    for c in text.codepoints():
        if is_control(Int(c.to_u32())):
            return True
    return False


def _is_count(text: String, suffixes: String) -> Bool:
    """A whole number from 1, without leading zeros, then one of `suffixes` (none when `suffixes` is empty)."""
    var digits = text
    if suffixes.byte_length() > 0:
        var n = text.byte_length()
        if n == 0 or not contains_byte(suffixes, text.as_bytes()[n - 1]):
            return False
        digits = slice_of(text, 0, n - 1)
    if digits.byte_length() == 0 or digits.startswith("0"):
        return False
    for b in digits.as_bytes():
        if not is_ascii_digit(b):
            return False
    return True


def _is_dns_name(name: String) -> Bool:
    """A lower-case DNS name with at least one dot; no label starts or ends with `-`."""
    var labels = name.split(".")
    if len(labels) < 2:
        return False
    for i in range(len(labels)):
        var label = String(labels[i])
        if label.byte_length() == 0 or label.startswith("-") or label.endswith("-"):
            return False
        for b in label.as_bytes():
            if not (is_ascii_lower(b) or is_ascii_digit(b) or b == 45):
                return False
    return True


def _is_user_name(name: String) -> Bool:
    var bytes = name.as_bytes()
    if len(bytes) == 0 or len(bytes) > 31:
        return False
    if not (is_ascii_lower(bytes[0]) or bytes[0] == 95):
        return False
    for i in range(1, len(bytes)):
        var b = bytes[i]
        if not (is_ascii_lower(b) or is_ascii_digit(b) or b == 95 or b == 45):
            return False
    return True


def _is_unit_stem(name: String) -> Bool:
    """Lower-case letters, digits and `-`, starting with a letter, at most 40 characters: what a systemd unit name's
    stem is made of here."""
    var bytes = name.as_bytes()
    if len(bytes) == 0 or len(bytes) > 40 or name.endswith("-") or name.find("--").or_else(-1) >= 0:
        return False
    if not is_ascii_lower(bytes[0]):
        return False
    for i in range(1, len(bytes)):
        var b = bytes[i]
        if not (is_ascii_lower(b) or is_ascii_digit(b) or b == 45):
            return False
    return True


def _is_letters(text: String, upper: Bool) -> Bool:
    """Exactly two ASCII letters, both upper case or both lower case."""
    var bytes = text.as_bytes()
    if len(bytes) != 2:
        return False
    for i in range(2):
        if upper and not is_ascii_upper(bytes[i]):
            return False
        if not upper and not is_ascii_lower(bytes[i]):
            return False
    return True


def _nested(a: String, b: String) -> Bool:
    """Whether `a` and `b` are the same directory or one is inside the other."""
    return a == b or a.startswith(b + "/") or b.startswith(a + "/")


def _cidr(text: String) -> Optional[Cidr]:
    var slash = find_byte(text, 47)
    if slash < 0:
        return None
    var addr = lan_address(slice_of(text, 0, slash))
    if not addr:
        return None
    # The network must stay inside the private block the address is in: a /8 of 192.168.0.0 would be read by systemd
    # as 192.0.0.0/8, which is public space.
    var first = Int(addr.value().value() >> 24)
    var block_bits = 16
    if first == 10:
        block_bits = 8
    elif first == 172:
        block_bits = 12
    var bits = parse_u8(slice_of(text, slash + 1, text.byte_length()))
    if not bits or Int(bits.value()) < block_bits or Int(bits.value()) > 30:
        return None
    return Optional[Cidr](Cidr(addr.value(), bits.value()))


def _skip_items(text: String) raises ConfigError -> List[String]:
    """The skipped panes: words of letters and digits, at least one."""
    var items = split_white_space(text)
    var ok = len(items) > 0
    for i in range(len(items)):
        if not is_word(items[i], ""):
            ok = False
    check("ADE_SKIP_ITEMS", text, ok, "not Setup Assistant pane names (letters and digits) separated by spaces")
    return items^


def _join(items: List[String], sep: String) -> String:
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += sep
        out += items[i]
    return out^


struct MdmConfig(Copyable, Equatable, Movable):
    """The settings the unit, profile and command builders read, checked. `MdmConfig.parse` is the only entry that
    checks: a value built field by field skips every check."""

    var dns_name: String
    """The name the Macs dial; the TLS certificate is for it."""
    var bind: Ipv4
    """The LAN address the HTTPS proxy binds: private, inside `lan`."""
    var lan: Cidr
    """The LAN, the only network besides loopback the proxy talks to."""
    var user: String
    """The services' system user."""
    var state: AbsPath
    """State: database, SCEP CA, DEP token, TLS key."""
    var etc: AbsPath
    """Unit inputs and the env files."""
    var bin: AbsPath
    """The pinned binaries."""
    var nanohub_port: UInt16
    """NanoHUB's loopback port."""
    var scep_port: UInt16
    """The SCEP server's loopback port."""
    var dep_port: UInt16
    """NanoDEP's depserver loopback port."""
    var memory_max: String
    """The slice's memory cap, as systemd writes it: `1G`."""
    var cpu_quota: String
    """The slice's CPU cap: `100%`."""
    var tasks_max: String
    """The slice's task cap: `256`."""
    var unit_prefix: String
    """The prefix of every unit name."""
    var slice: String
    """The slice's name, ending in `.slice`."""
    var dep_name: String
    """NanoDEP's name for the Apple Business Manager token."""
    var org: String
    """The organisation shown with the SCEP CA and the profiles."""
    var profile_id: String
    """The enrollment profile's identifier, reverse-DNS (`com.example.mdm`)."""
    var profile_display_name: String
    """The enrollment profile's name in System Settings."""
    var ade: AdeSettings
    """The ADE profile: name, org_magic, language, region, skipped panes."""
    var scep_ca: ScepCa
    """The SCEP CA's subject and validity."""
    var dep_cert: DepCert
    """The DEP token certificate's name and validity."""
    var signature_namespace: String
    """The ssh signature namespace of an erase request."""

    def __init__(
        out self,
        *,
        dns_name: String,
        bind: Ipv4,
        lan: Cidr,
        user: String,
        state: AbsPath,
        etc: AbsPath,
        bin: AbsPath,
        nanohub_port: UInt16,
        scep_port: UInt16,
        dep_port: UInt16,
        memory_max: String,
        cpu_quota: String,
        tasks_max: String,
        unit_prefix: String,
        slice: String,
        dep_name: String,
        org: String,
        profile_id: String,
        profile_display_name: String,
        ade: AdeSettings,
        scep_ca: ScepCa,
        dep_cert: DepCert,
        signature_namespace: String,
    ):
        self.dns_name = dns_name
        self.bind = bind.copy()
        self.lan = lan.copy()
        self.user = user
        self.state = state.copy()
        self.etc = etc.copy()
        self.bin = bin.copy()
        self.nanohub_port = nanohub_port
        self.scep_port = scep_port
        self.dep_port = dep_port
        self.memory_max = memory_max
        self.cpu_quota = cpu_quota
        self.tasks_max = tasks_max
        self.unit_prefix = unit_prefix
        self.slice = slice
        self.dep_name = dep_name
        self.org = org
        self.profile_id = profile_id
        self.profile_display_name = profile_display_name
        self.ade = ade.copy()
        self.scep_ca = scep_ca.copy()
        self.dep_cert = dep_cert.copy()
        self.signature_namespace = signature_namespace

    @staticmethod
    def parse(text: String) raises ConfigError -> MdmConfig:
        """Check the settings in `text`."""
        var s = read_settings(text)
        var dns_name = read_get(s, "DNS_NAME")
        check("DNS_NAME", dns_name, _is_dns_name(dns_name), "not a lower-case DNS name with a dot")
        var bind_text = read_get(s, "BIND")
        var bind = lan_address(bind_text)
        if not bind:
            raise bad(
                "BIND",
                bind_text,
                "not a private LAN address (an RFC 1918 range): the proxy binds the LAN only, never 0.0.0.0, loopback"
                " or another range",
            )
        var lan_text = read_get(s, "LAN_CIDR")
        var lan = _cidr(lan_text)
        if not lan:
            raise bad(
                "LAN_CIDR",
                lan_text,
                "not a private IPv4 network in CIDR form inside one RFC 1918 block (at least 8 bits in 10/8, 12 in"
                " 172.16/12, 16 in 192.168/16; at most 30)",
            )
        check(
            "BIND",
            String(bind.value()),
            lan.value().contains(bind.value()),
            "not inside MDM_LAN_CIDR (a container bridge's or another network's address?)",
        )
        var user = read_get(s, "USER")
        check("USER", user, _is_user_name(user), "not a user name ([a-z_][a-z0-9_-]{0,30})")
        # The units' sandboxing assumes an account without privilege.
        check("USER", user, user != "root" and user != "toor", "a superuser account: the services run unprivileged")
        var state = _path(s, "STATE")
        var etc = _path(s, "ETC")
        var bin = _path(s, "BIN")
        # The state is the service user's to write: no other directory may be inside it, or equal to it, or contain it
        # (a binary the user can replace is not pinned).
        check("ETC", etc.as_str(), not _nested(etc.as_str(), state.as_str()), "equal to, inside or around MDM_STATE")
        check("BIN", bin.as_str(), not _nested(bin.as_str(), state.as_str()), "equal to, inside or around MDM_STATE")
        check("BIN", bin.as_str(), not _nested(bin.as_str(), etc.as_str()), "equal to, inside or around MDM_ETC")
        var nanohub_port = _port(s, "NANOHUB_PORT")
        var scep_port = _port(s, "SCEP_PORT")
        var dep_port = _port(s, "DEP_PORT")
        var memory_max = _capped(s, "MEMORY_MAX", "KMG", "not like 1G")
        var cpu_quota = _capped(s, "CPU_QUOTA", "%", "not like 100%")
        var tasks_max = _capped(s, "TASKS_MAX", "", "not a number from 1")
        var unit_prefix = read_get_or(s, "UNIT_PREFIX", DEFAULT_UNIT_PREFIX)
        check(
            "UNIT_PREFIX",
            unit_prefix,
            _is_unit_stem(unit_prefix),
            "not lower-case letters, digits and - from a letter, at most 40 characters",
        )
        var slice = read_get_or(s, "SLICE", unit_prefix + ".slice")
        var stem = String()
        if slice.endswith(".slice"):
            stem = slice_of(slice, 0, slice.byte_length() - 6)
        check(
            "SLICE",
            slice,
            _is_unit_stem(stem),
            "not a slice name: lower-case letters, digits and - from a letter, then .slice",
        )
        # systemd's own slices (`system`, `user`, `machine`, `init`, and what nests in them) are not the kit's to cap;
        # the kit's slice is its prefix or below it.
        var dash = find_byte(stem, 45)
        var top = stem
        if dash >= 0:
            top = slice_of(stem, 0, dash)
        check(
            "SLICE",
            slice,
            top != "system" and top != "user" and top != "machine" and top != "init",
            "a slice of systemd's own",
        )
        check(
            "SLICE",
            slice,
            stem == unit_prefix or stem.startswith(unit_prefix + "-"),
            "not MDM_UNIT_PREFIX or a slice below it (MDM_UNIT_PREFIX-...)",
        )
        var dep_name = read_get(s, "DEP_NAME")
        var name_why = "not a name of letters, digits, . _ - that starts with a letter or digit"
        check("DEP_NAME", dep_name, is_name(dep_name, "._-"), name_why)
        var org = read_get(s, "ORG")
        check("ORG", org, not _has_control(org), "holds a control character")
        var profile_id = read_get(s, "PROFILE_ID")
        check(
            "PROFILE_ID",
            profile_id,
            _is_dns_name(profile_id),
            "not a reverse-DNS identifier (lower-case labels joined by dots)",
        )
        var profile_display_name = _text(s, "PROFILE_DISPLAY_NAME", org + " MDM")
        var ade_profile_name = _text(s, "ADE_PROFILE_NAME", org + " MDM")
        var ade_org_magic = _name(s, "ADE_ORG_MAGIC", unit_prefix, "._-", name_why)
        var language = read_get_or(s, "LANGUAGE", "en")
        var region = read_get_or(s, "REGION", "US")
        var skip_items = _skip_items(read_get_or(s, "ADE_SKIP_ITEMS", _join(default_skip_items(), " ")))
        check("LANGUAGE", language, _is_letters(language, False), "not two lower-case letters")
        check("REGION", region, _is_letters(region, True), "not two upper-case letters")
        var scep_ca = ScepCa(
            _text(s, "SCEP_CA_CN", org + " MDM SCEP CA"),
            _text(s, "SCEP_CA_OU", unit_prefix),
            _number(s, "SCEP_CA_YEARS", 10, 30),
        )
        var dep_cert = DepCert(_name(s, "DEP_CERT_CN", unit_prefix, "._-", name_why), _number(s, "DEP_CERT_DAYS", 7, 365))
        var signature_namespace = _name(s, "SIGNATURE_NAMESPACE", unit_prefix + "-erase", "._-", name_why)
        return MdmConfig(
            dns_name=dns_name,
            bind=bind.value(),
            lan=lan.value(),
            user=user,
            state=state,
            etc=etc,
            bin=bin,
            nanohub_port=nanohub_port,
            scep_port=scep_port,
            dep_port=dep_port,
            memory_max=memory_max,
            cpu_quota=cpu_quota,
            tasks_max=tasks_max,
            unit_prefix=unit_prefix,
            slice=slice,
            dep_name=dep_name,
            org=org,
            profile_id=profile_id,
            profile_display_name=profile_display_name,
            ade=AdeSettings(ade_profile_name, ade_org_magic, language, region, skip_items^),
            scep_ca=scep_ca,
            dep_cert=dep_cert,
            signature_namespace=signature_namespace,
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.dns_name == other.dns_name
            and self.bind == other.bind
            and self.lan == other.lan
            and self.user == other.user
            and self.state == other.state
            and self.etc == other.etc
            and self.bin == other.bin
            and self.nanohub_port == other.nanohub_port
            and self.scep_port == other.scep_port
            and self.dep_port == other.dep_port
            and self.memory_max == other.memory_max
            and self.cpu_quota == other.cpu_quota
            and self.tasks_max == other.tasks_max
            and self.unit_prefix == other.unit_prefix
            and self.slice == other.slice
            and self.dep_name == other.dep_name
            and self.org == other.org
            and self.profile_id == other.profile_id
            and self.profile_display_name == other.profile_display_name
            and self.ade == other.ade
            and self.scep_ca == other.scep_ca
            and self.dep_cert == other.dep_cert
            and self.signature_namespace == other.signature_namespace
        )

