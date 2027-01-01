# =============================================================================
# pins.mojo: the kit's upstream binaries: one pin per tool (version, download URL, sha256 of the download), the text of
# `pins.txt` built in, and what each archive holds.
#
# The port of crates/js-mdm-core/src/pins.rs. The pins file is read strictly, so a pin moved in part is refused rather
# than installed. Each line is `<tool> <version> <url> <sha256>`, separated by white space; blank lines and lines
# starting with `#` are skipped. Refused: a tool not in `Tool`, a tool pinned twice or not at all, a version that is not
# dotted numbers, a URL that is not `https://`, does not hold `/v<version>/`, or does not end in a `.zip` or `.tar.gz`
# file name, and a sha256 that is not 64 lower-case hex digits.
#
# What differs from the Rust crate: `Tool.named` gives an `Optional` (the Rust `Err` text is written by the parser);
# `BUILT_IN` is the literal of `_templates.mojo`, which tests/test_embedded.mojo holds to `pins.txt`.
# =============================================================================

from crypto import hex_lower
from std.os import abort

from ._templates import PINS_TEXT
from ._text import debug_quote, is_ascii_alnum, is_ascii_digit, is_blank, lines_of, split_white_space
from .https import HttpsUrl

comptime BUILT_IN = PINS_TEXT
"""The pins built into this package: the text of crates/js-mdm-core/pins.txt."""


struct Member(Copyable, Equatable, Movable):
    """One file of a tool's archive: its path in the archive and the name it is installed under."""

    var path: String
    """The archive member."""
    var installed: String
    """The installed name."""

    def __init__(out self, path: String, installed: String):
        self.path = path
        self.installed = installed

    def __eq__(self, other: Self) -> Bool:
        return self.path == other.path and self.installed == other.installed


struct Tool(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """A tool the kit installs."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    comptime Nanohub = Tool(_v=0)
    """NanoHUB: the MDM server."""
    comptime Nanodep = Tool(_v=1)
    """NanoDEP: the Apple Business Manager side."""
    comptime Scepserver = Tool(_v=2)
    """The SCEP server."""
    comptime Caddy = Tool(_v=3)
    """Caddy: the HTTPS proxy."""
    comptime Lego = Tool(_v=4)
    """The lego ACME client."""
    comptime Mdmctl = Tool(_v=5)
    """The mdmctl command line of MicroMDM."""

    @staticmethod
    def all() -> List[Tool]:
        """Every tool, in the order of the pins."""
        return [Tool.Nanohub, Tool.Nanodep, Tool.Scepserver, Tool.Caddy, Tool.Lego, Tool.Mdmctl]

    def name(self) -> String:
        """The tool's name in the pins file and on the command line."""
        var names: List[String] = ["nanohub", "nanodep", "scepserver", "caddy", "lego", "mdmctl"]
        return names[Int(self._v)]

    @staticmethod
    def named(name: String) -> Optional[Tool]:
        """The tool named `name`, for `--only`."""
        var all = Tool.all()
        for i in range(len(all)):
            if all[i].name() == name:
                return Optional[Tool](all[i])
        return None

    def members(self, version: String) -> List[Member]:
        """The archive members of the tool's archive at `version`, with the names they are installed under."""
        var v = version
        if self == Tool.Nanohub:
            return [Member("nanohub-linux-amd64-v" + v + "/nanohub-linux-amd64", "nanohub")]
        if self == Tool.Nanodep:
            return [
                Member("nanodep-linux-amd64-v" + v + "/depserver-linux-amd64", "depserver"),
                Member("nanodep-linux-amd64-v" + v + "/depsyncer-linux-amd64", "depsyncer"),
            ]
        if self == Tool.Scepserver:
            return [Member("scepserver-linux-amd64", "scepserver")]
        if self == Tool.Caddy:
            return [Member("caddy", "caddy")]
        if self == Tool.Lego:
            return [Member("lego", "lego")]
        return [Member("build/linux/mdmctl", "mdmctl")]

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v


    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.name())


struct Packing(ImplicitlyCopyable, Copyable, Equatable, Movable):
    """How an archive is packed, from its file name."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    comptime Zip = Packing(_v=0)
    """A `.zip`."""
    comptime TarGz = Packing(_v=1)
    """A `.tar.gz`."""

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v


struct Pin(Copyable, Equatable, Movable):
    """One tool's pin."""

    var tool: Tool
    """The tool."""
    var version: String
    """Its version, dotted numbers."""
    var url: HttpsUrl
    """Where the archive is downloaded from."""
    var sha256: List[UInt8]
    """The sha256 of the download."""
    var packing: Packing
    """How the archive is packed."""

    def __init__(out self, tool: Tool, version: String, url: HttpsUrl, var sha256: List[UInt8], packing: Packing):
        self.tool = tool
        self.version = version
        self.url = url.copy()
        self.sha256 = sha256^
        self.packing = packing

    def archive(self) -> String:
        """The download's file name, the URL's last part."""
        return self.url.file_name()

    def members(self) -> List[Member]:
        """The archive members of the pinned archive, with the names they are installed under."""
        return self.tool.members(self.version)

    def sha256_hex(self) -> String:
        """The sha256 as 64 lower-case hex digits."""
        return hex_lower(self.sha256)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.tool == other.tool
            and self.version == other.version
            and self.url == other.url
            and self.sha256 == other.sha256
            and self.packing == other.packing
        )


comptime _LINE: UInt8 = 0
comptime _MISSING: UInt8 = 1


struct PinsError(Copyable, Equatable, Movable, Writable):
    """Why a pins file was refused. Line numbers count from 1. It writes the message of the Rust crate's `PinsError`."""

    var _kind: UInt8
    var _line: Int
    var _why: String
    var _tool: Tool

    def __init__(out self, *, _kind: UInt8, _line: Int, _why: String, _tool: Tool):
        self._kind = _kind
        self._line = _line
        self._why = _why
        self._tool = _tool

    @staticmethod
    def line(line: Int, why: String) -> Self:
        """A line that is not a valid pin."""
        return Self(_kind=_LINE, _line=line, _why=why, _tool=Tool.Nanohub)

    @staticmethod
    def missing(tool: Tool) -> Self:
        """A tool with no pin."""
        return Self(_kind=_MISSING, _line=0, _why=String(), _tool=tool)

    def __eq__(self, other: Self) -> Bool:
        return (
            self._kind == other._kind
            and self._line == other._line
            and self._why == other._why
            and self._tool == other._tool
        )


    def write_to(self, mut writer: Some[Writer]):
        if self._kind == _LINE:
            writer.write("pins line ", self._line, ": ", self._why)
        else:
            writer.write("the pins have no ", self._tool)


def _hex_value(b: UInt8) -> Int:
    if b >= 48 and b <= 57:
        return Int(b) - 48
    if b >= 97 and b <= 102:
        return Int(b) - 87
    return -1


def _decode_sha256(sum: String) -> Optional[List[UInt8]]:
    """The 32 bytes of 64 lower-case hex digits, or none."""
    var bytes = sum.as_bytes()
    if len(bytes) != 64:
        return None
    var out = List[UInt8]()
    for i in range(32):
        var hi = _hex_value(bytes[2 * i])
        var lo = _hex_value(bytes[2 * i + 1])
        if hi < 0 or lo < 0:
            return None
        out.append(UInt8(hi * 16 + lo))
    return Optional[List[UInt8]](out^)


def _url(text: String, line: Int) raises PinsError -> HttpsUrl:
    try:
        return HttpsUrl.parse(text)
    except e:
        raise PinsError.line(line, String(e))


def _pin(raw: String, line: Int) raises PinsError -> Pin:
    """The pin on `raw`, which is line `line`, or why it is refused."""
    var fields = split_white_space(raw)
    if len(fields) != 4:
        raise PinsError.line(line, String(len(fields)) + " fields, not 4 (tool version url sha256)")
    var name = fields[0]
    var version = fields[1]
    var tool = Tool.named(name)
    if not tool:
        raise PinsError.line(line, debug_quote(name) + " is not a pinned tool")
    var parts = version.split(".")
    for i in range(len(parts)):
        var part = String(parts[i])
        var ok = part.byte_length() > 0
        for b in part.as_bytes():
            if not is_ascii_digit(b):
                ok = False
        if not ok:
            raise PinsError.line(line, "version " + debug_quote(version) + " is not dotted numbers")
    var url = _url(fields[2], line)
    if url.path().find("/v" + version + "/").or_else(-1) < 0:
        raise PinsError.line(
            line, String(url) + " does not hold /v" + version + "/: move the version and the URL together"
        )
    var file = url.file_name()
    var plain = not file.startswith(".")
    for b in file.as_bytes():
        if not (is_ascii_alnum(b) or b == 46 or b == 95 or b == 45):
            plain = False
    var packing = Packing.Zip
    if plain and file.endswith(".zip"):
        packing = Packing.Zip
    elif plain and file.endswith(".tar.gz"):
        packing = Packing.TarGz
    else:
        raise PinsError.line(line, String(url) + " does not end in a .zip or .tar.gz file name")
    var sum = _decode_sha256(fields[3])
    if not sum:
        raise PinsError.line(line, "sha256 " + debug_quote(fields[3]) + " is not 64 lower-case hex digits")
    return Pin(tool.value(), version, url, sum.value().copy(), packing)


struct Pins(Copyable, Equatable, Movable):
    """Every tool's pin, in `Tool.all()` order."""

    var _pins: List[Pin]

    def __init__(out self, var pins: List[Pin]):
        self._pins = pins^

    @staticmethod
    def built_in() -> Pins:
        """The pins built into this package."""
        try:
            return Pins.parse(BUILT_IN)
        except e:
            abort("pins.txt is not valid: " + String(e))

    @staticmethod
    def parse(text: String) raises PinsError -> Pins:
        """The pins in `text`, one per tool, or why the text is refused."""
        var found = List[Pin]()
        var found_line = List[Int]()
        var all = lines_of(text)
        for i in range(len(all)):
            var line = i + 1
            var raw = all[i].copy()
            if is_blank(raw) or raw.startswith("#"):
                continue
            var pin = _pin(raw, line)
            for j in range(len(found)):
                if found[j].tool == pin.tool:
                    raise PinsError.line(line, String(pin.tool) + " is already pinned on line " + String(found_line[j]))
            found.append(pin^)
            found_line.append(line)
        var ordered = List[Pin]()
        var tools = Tool.all()
        for t in range(len(tools)):
            var at = -1
            for j in range(len(found)):
                if found[j].tool == tools[t]:
                    at = j
            if at < 0:
                raise PinsError.missing(tools[t])
            ordered.append(found[at].copy())
        return Pins(ordered^)

    def all(self) -> List[Pin]:
        """Every pin, in `Tool.all()` order."""
        return self._pins.copy()

    def get(self, tool: Tool) -> Pin:
        """The pin of `tool`."""
        return self._pins[Int(tool._v)].copy()

    def __eq__(self, other: Self) -> Bool:
        return self._pins == other._pins

