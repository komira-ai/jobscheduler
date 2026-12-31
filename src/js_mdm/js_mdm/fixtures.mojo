# =============================================================================
# fixtures.mojo: what the tests and the README examples share: text and byte helpers, archives built in memory (a zip
# written by hand with a CRC of 0 and damage on request, a gzip-compressed tar), a kit of one archive per pinned tool with
# the pins for it, a fake network and random sources, and hosts that look like a machine ready for `install` or one that
# `install` and `tls` have left running.
#
# The port of crates/js-mdm/tests/common/mod.rs and of `installed()` of crates/js-mdm/tests/verify.rs. It is part of the
# library so that every test file can use it (a test file is a program of its own); nothing else imports it.
# =============================================================================

from crypto import hex_lower, sha256
from js_host_step import FakeHost, GETENT, HostError, Ids, Kind, Node, SYSTEMCTL, octal4
from js_host_step import Account
from js_mdm_core import Pins, Tool
from std.os import abort
from js_mdm_core import render, render_tls
from js_mdm_core.testing import acme, config
from tar import TarHeader, TarKind, write_end, write_entry
from zlib import ZLIB_WINDOW_BITS_GZIP, ZLIB_WINDOW_BITS_RAW, zlib_compress_bound, zlib_deflate_into

from ._text import joined as _joined
from .env import Download, Env, RandomSource
from .error import MdmError
from .verify import Verify

comptime SVC: Int = 900
"""The service user's id on the fake host."""
comptime RANDOM_BYTE: UInt8 = 0xAB
"""What the fake random source fills with."""
comptime KIT_VERSION: String = "1.0.0"
"""The version every test pin has."""
comptime BIND_LINE: String = "2: eth0    inet 10.0.0.10/24 brd 10.0.0.255 scope global eth0\\       valid_lft forever\n"
"""What `ip -o -4 addr show` prints on the ready host."""
comptime _UNITS: String = "/etc/systemd/system"
comptime _ETC: String = "/etc/js-mdm"
comptime _STATE: String = "/var/lib/js-mdm"
comptime _CERT: String = "/var/lib/js-mdm/lego/certificates/mdm.example.com.crt"
comptime _NOW: Int = 1_700_000_000


# --- text and bytes --------------------------------------------------------------------------------------------------


def argv(*items: String) -> List[String]:
    """The words `items` as a list."""
    var out = List[String]()
    for i in range(len(items)):
        out.append(items[i])
    return out^


def bytes_of(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def text_of(bytes: List[UInt8]) -> String:
    """`bytes` as text, a byte that is not UTF-8 shown as U+FFFD."""
    return String(from_utf8_lossy=bytes)


def joined(items: List[String], sep: String) -> String:
    """`items` joined with `sep`."""
    return _joined(items, sep)


def occurrences(text: String, needle: String) -> Int:
    """How many times `needle` (not empty) occurs in `text`, not overlapping."""
    var count = 0
    var at = 0
    var raw = text.as_bytes()
    var step = needle.byte_length()
    while at + step <= len(raw):
        var found = text.find(needle, at).or_else(-1)
        if found < 0:
            break
        count += 1
        at = found + step
    return count


def text_lines(text: String) -> List[String]:
    """The lines of `text`, split at each line feed, with no empty last one."""
    var out = List[String]()
    var raw = text.as_bytes()
    var start = 0
    for i in range(len(raw)):
        if raw[i] == 10:
            out.append(String(text[byte=start:i]))
            start = i + 1
    if start < len(raw):
        out.append(String(text[byte=start : len(raw)]))
    return out^


def lines_starting(text: String, prefix: String) -> Int:
    """How many lines of `text` start with `prefix`."""
    var count = 0
    var all = text_lines(text)
    for i in range(len(all)):
        if all[i].startswith(prefix):
            count += 1
    return count


def sha_hex(text: String) -> String:
    """The sha256 of the bytes of `text`, as lower-case hex."""
    var sum = sha256(text.as_bytes())
    return hex_lower(Span(sum))


def random_hex() -> String:
    """The secret value the fake random source makes: 32 bytes as hex."""
    return String("ab") * 32


def binary_bytes(name: String) -> List[UInt8]:
    """What a test binary holds: the tool's installed name and some bytes."""
    return bytes_of("binary " + name + " \u0001\u0002")


def bytes_equal(a: List[UInt8], b: List[UInt8]) -> Bool:
    """Whether the two byte lists are equal."""
    return a == b


def all_zero(b: List[UInt8]) -> Bool:
    """Whether every byte of `b` is zero."""
    for i in range(len(b)):
        if b[i] != 0:
            return False
    return True


def assert_bytes(got: List[UInt8], want: List[UInt8], what: String) raises:
    """Raises when `got` is not `want`, naming `what`, the lengths and the first byte that differs."""
    if got == want:
        return
    var at = 0
    while at < len(got) and at < len(want) and got[at] == want[at]:
        at += 1
    raise Error(what + ": " + String(len(got)) + " bytes, want " + String(len(want)) + "; they differ at byte " + String(at))


def assert_strings(got: List[String], want: List[String]) raises:
    """Raises when the lists differ, naming the first difference."""
    var n = min(len(got), len(want))
    for i in range(n):
        if got[i] != want[i]:
            raise Error("item " + String(i) + ": got `" + got[i] + "`, want `" + want[i] + "`")
    if len(got) != len(want):
        raise Error(
            "got " + String(len(got)) + " items, want " + String(len(want)) + "; got [" + _joined(got, " | ") + "]"
        )


# --- archives --------------------------------------------------------------------------------------------------------


struct Entry(Copyable, Movable):
    """A name and its bytes: a member of an archive, an archive of a kit, a URL of a network."""

    var name: String
    """The name."""
    var bytes: List[UInt8]
    """The bytes."""

    def __init__(out self, name: String, var bytes: List[UInt8]):
        """An entry."""
        self.name = name
        self.bytes = bytes^


struct Tweak(Copyable, Movable):
    """Pieces of a zip a test can damage: each is the value written in the central directory (the signatures also in the
    local header) in place of the right one."""

    var method: Optional[Int]
    """The compression method."""
    var plain: Optional[Int]
    """The uncompressed size."""
    var packed: Optional[Int]
    """The compressed size."""
    var name_len: Optional[Int]
    """The length of the name."""
    var central_sig: Optional[Int]
    """The signature of a central directory header."""
    var local_sig: Optional[Int]
    """The signature of a local header."""

    def __init__(out self):
        """No damage."""
        self.method = None
        self.plain = None
        self.packed = None
        self.name_len = None
        self.central_sig = None
        self.local_sig = None


def _le(mut out: List[UInt8], v: Int, n: Int):
    """Appends the `n` low bytes of `v`, little-endian."""
    for i in range(n):
        out.append(UInt8((v >> (8 * i)) & 0xFF))


def _deflated(data: List[UInt8], window_bits: Int32) -> List[UInt8]:
    """`data` compressed at level 1 and framed by `window_bits`."""
    try:
        var room = List[UInt8](length=zlib_compress_bound(len(data), window_bits), fill=UInt8(0))
        var n = zlib_deflate_into(Span(room), Span(data), 1, window_bits)
        room.resize(n, UInt8(0))
        return room^
    except e:
        abort("fixtures: deflate failed: " + String(e))


def zip_raw(members: List[Entry], deflate: Bool, tweak: Tweak) -> List[UInt8]:
    """A zip of `members`, deflated or stored, the central and local headers written by hand with a CRC-32 of 0, damaged as
    `tweak` says."""
    var out = List[UInt8]()
    var central = List[UInt8]()
    for i in range(len(members)):
        var name = members[i].name
        var bytes = members[i].bytes.copy()
        var method = 0
        var data = bytes.copy()
        if deflate:
            method = 8
            data = _deflated(bytes, ZLIB_WINDOW_BITS_RAW)
        var offset = len(out)
        _le(out, tweak.local_sig.or_else(0x04034B50), 4)
        _le(out, 20, 2)
        _le(out, 0, 2)
        _le(out, method, 2)
        _le(out, 0, 4)
        _le(out, 0, 4)
        _le(out, len(data), 4)
        _le(out, len(bytes), 4)
        _le(out, name.byte_length(), 2)
        _le(out, 0, 2)
        out.extend(Span(name.as_bytes()))
        out.extend(Span(data))

        _le(central, tweak.central_sig.or_else(0x02014B50), 4)
        _le(central, 20, 2)
        _le(central, 20, 2)
        _le(central, 0, 2)
        _le(central, tweak.method.or_else(method), 2)
        _le(central, 0, 4)
        _le(central, 0, 4)
        _le(central, tweak.packed.or_else(len(data)), 4)
        _le(central, tweak.plain.or_else(len(bytes)), 4)
        _le(central, tweak.name_len.or_else(name.byte_length()), 2)
        _le(central, 0, 2)
        _le(central, 0, 2)
        _le(central, 0, 2)
        _le(central, 0, 2)
        _le(central, 0, 4)
        _le(central, offset, 4)
        central.extend(Span(name.as_bytes()))
    var cd_offset = len(out)
    out.extend(Span(central))
    _le(out, 0x06054B50, 4)
    _le(out, 0, 2)
    _le(out, 0, 2)
    _le(out, len(members), 2)
    _le(out, len(members), 2)
    _le(out, len(central), 4)
    _le(out, cd_offset, 4)
    _le(out, 0, 2)
    return out^


def zip_of(members: List[Entry]) -> List[UInt8]:
    """A deflated zip of `members`."""
    return zip_raw(members, True, Tweak())


def tar_gz_of(members: List[Entry]) -> List[UInt8]:
    """A gzip-compressed tar of `members` (GNU headers, mode 0755)."""
    var tar = List[UInt8]()
    try:
        for i in range(len(members)):
            write_entry(tar, TarHeader(members[i].name, TarKind.REGULAR, 0o755), Span(members[i].bytes))
    except e:
        abort("fixtures: tar failed: " + String(e))
    write_end(tar)
    return _deflated(tar, ZLIB_WINDOW_BITS_GZIP)


# --- the kit: one archive per pinned tool ----------------------------------------------------------------------------


struct FakeNet(Download):
    """Downloads from a list of URLs; any other URL is a 404. It records each URL asked."""

    var urls: List[Entry]
    """The URL and the body each answers."""
    var asked: List[String]
    """The URLs asked so far, in order."""

    def __init__(out self, var urls: List[Entry]):
        """A network that serves `urls`."""
        self.urls = urls^
        self.asked = List[String]()

    @staticmethod
    def empty() -> FakeNet:
        """A network that serves nothing."""
        return FakeNet(List[Entry]())

    def get(mut self, url: String, limit: Int) raises -> List[UInt8]:
        """The body of `url`, or the text of why not: `answered 404` for an unknown URL, `too large` over `limit`."""
        self.asked.append(url)
        for i in range(len(self.urls)):
            if self.urls[i].name == url:
                if len(self.urls[i].bytes) > limit:
                    raise Error("too large")
                return self.urls[i].bytes.copy()
        raise Error("answered 404")


struct FixedRandom(RandomSource):
    """A random source that fills with `RANDOM_BYTE`."""

    def __init__(out self):
        """The source."""
        pass

    def fill(mut self, mut buf: List[UInt8]) raises HostError:
        """Fills `buf` with `RANDOM_BYTE`."""
        for i in range(len(buf)):
            buf[i] = RANDOM_BYTE


struct BrokenRandom(RandomSource):
    """A random source that fails."""

    def __init__(out self):
        """The source."""
        pass

    def fill(mut self, mut buf: List[UInt8]) raises HostError:
        """Fails with `no entropy`."""
        raise HostError.other("no entropy")


struct Kit(Copyable, Movable):
    """An archive per tool holding its members, the pins text for them, and the downloads."""

    var archives: List[Entry]
    """The archive file name and its bytes, sorted by name."""
    var urls: List[Entry]
    """The URL and the bytes it serves."""
    var pins: Pins
    """The pins of the archives."""

    def __init__(out self, var archives: List[Entry], var urls: List[Entry], var pins: Pins):
        """A kit."""
        self.archives = archives^
        self.urls = urls^
        self.pins = pins^

    def net(self) -> FakeNet:
        """A network that serves the kit's URLs."""
        return FakeNet(self.urls.copy())

    def net_with(self, url: String, bytes: List[UInt8]) -> FakeNet:
        """A network that serves the kit's URLs with the body of `url` replaced by `bytes`."""
        var urls = self.urls.copy()
        for i in range(len(urls)):
            if urls[i].name == url:
                urls[i].bytes = bytes.copy()
        return FakeNet(urls^)


def kit_with_binary(name: String, bytes: List[UInt8]) -> Kit:
    """A kit whose binary installed as `name` holds `bytes` in its archive; the pins follow."""
    var archives = List[Entry]()
    var urls = List[Entry]()
    var text = String()
    var tools = Tool.all()
    for t in range(len(tools)):
        var tool = tools[t]
        var members = List[Entry]()
        var listed = tool.members(KIT_VERSION)
        for m in range(len(listed)):
            var held = binary_bytes(listed[m].installed)
            if listed[m].installed == name:
                held = bytes.copy()
            members.append(Entry(listed[m].path, held^))
        var file: String
        var archive: List[UInt8]
        if tool == Tool.Caddy or tool == Tool.Lego:
            file = tool.name() + "-v" + KIT_VERSION + ".tar.gz"
            archive = tar_gz_of(members)
        else:
            file = tool.name() + "-v" + KIT_VERSION + ".zip"
            archive = zip_of(members)
        var url = "https://downloads.example.org/" + tool.name() + "/v" + KIT_VERSION + "/" + file
        var sum = sha256(Span(archive))
        text += tool.name() + " " + KIT_VERSION + " " + url + " " + hex_lower(Span(sum)) + "\n"
        urls.append(Entry(url, archive.copy()))
        # Sorted by file name, as the Rust crate's map is.
        var at = len(archives)
        for k in range(len(archives)):
            if file < archives[k].name:
                at = k
                break
        archives.insert(at, Entry(file, archive^))
    try:
        return Kit(archives^, urls^, Pins.parse(text))
    except e:
        abort("fixtures: the test pins are not valid: " + String(e))


def kit() -> Kit:
    """A kit of the pristine test binaries."""
    return kit_with_binary("", List[UInt8]())


# --- environments and hosts ------------------------------------------------------------------------------------------

comptime FakeEnv = Env[FakeHost, FakeNet, FixedRandom]
"""The environment of the tests: a fake host, a fake network and a fixed random source."""


def fake_env(var host: FakeHost, var net: FakeNet) -> FakeEnv:
    """An environment over `host` and `net` whose clock reads 1,700,000,000."""
    return FakeEnv(host^, net^, FixedRandom(), _NOW)


def ready_host(k: Kit) -> FakeHost:
    """A machine ready for `install`: root, the service user, the bind address on an interface, nothing listening, every
    unit disabled and inactive, and the archives of `k` in `/srv/fetch`."""
    var host = FakeHost(0)
    host.add_user("js-mdm", SVC)
    host.reply(argv("/usr/bin/ip", "-o", "-4", "addr", "show"), 0, BIND_LINE)
    host.reply(argv("/usr/bin/ss", "-Hltn"), 0, "")
    host.reply_prefix(argv(SYSTEMCTL, "is-enabled"), 1, "disabled\n")
    host.reply_prefix(argv(SYSTEMCTL, "is-active"), 3, "inactive\n")
    host.reply_prefix(argv(SYSTEMCTL, "daemon-reload"), 0, "")
    host.reply_prefix(argv(SYSTEMCTL, "enable"), 0, "")
    host.reply_prefix(argv(SYSTEMCTL, "start"), 0, "")
    host.reply_prefix(argv(SYSTEMCTL, "restart"), 0, "")
    host.reply_prefix(argv(SYSTEMCTL, "disable"), 0, "")
    host.reply_prefix(argv("/usr/sbin/runuser"), 0, "")
    for i in range(len(k.archives)):
        host.put_file("/srv/fetch/" + k.archives[i].name, 0o644, Ids(1000, 1000), k.archives[i].bytes)
    return host^


def installed_host() raises -> FakeHost:
    """A host exactly as `install` and `tls` leave it, everything running."""
    var host = ready_host(kit())
    var rendered = render(config())
    var units = rendered.units.copy()
    units.extend(render_tls(config(), acme()))
    for i in range(len(units)):
        host.put_file(_UNITS + "/" + units[i].name, 0o644, Ids(0, 0), bytes_of(units[i].text))
    host.put_file(_ETC + "/Caddyfile", 0o640, Ids(0, SVC), bytes_of(rendered.caddyfile))
    var active = argv(
        "js-mdm-scep.service",
        "js-mdm-nanohub.service",
        "js-mdm-depserver.service",
        "js-mdm-proxy.service",
        "js-mdm-cert.timer",
        "js-mdm-proxy-reload.path",
    )
    for i in range(len(active)):
        host.reply(argv(SYSTEMCTL, "is-active", active[i]), 0, "active\n")
    host.reply(
        argv("/usr/bin/ss", "-Hltn"),
        0,
        "LISTEN 0 4096 127.0.0.1:9004 0.0.0.0:*\nLISTEN 0 4096 127.0.0.1:9005 0.0.0.0:*\nLISTEN 0 4096 127.0.0.1:9001"
        " 0.0.0.0:*\nLISTEN 0 4096 10.0.0.10:443 0.0.0.0:*\nLISTEN 0 4096 [::]:22 [::]:*\n",
    )
    host.put_file(_CERT, 0o644, Ids(SVC, SVC), bytes_of("CERT"))
    host.reply(argv("/usr/bin/openssl", "x509", "-noout", "-checkend", "1814400", "-in", _CERT), 0, "")
    host.put_dir(_STATE, 0o700, Ids(SVC, SVC))
    host.put_dir(_ETC, 0o750, Ids(0, SVC))
    var secrets = argv("nanohub.env", "nanodep.env", "scep.env", "dns.env")
    for i in range(len(secrets)):
        host.put_file(_ETC + "/" + secrets[i], 0o600, Ids(0, 0), bytes_of("K=v\n"))
    return host^


def changes(host: FakeHost) -> List[String]:
    """The commands recorded that are not account lookups or queries, each as one line."""
    var out = List[String]()
    var calls = host.calls()
    for i in range(len(calls)):
        var c = calls[i].copy()
        if c[0] == GETENT:
            continue
        if c[0] == SYSTEMCTL and len(c) > 1 and c[1].startswith("is-"):
            continue
        out.append(_joined(c, " "))
    return out^


# --- what a run left -------------------------------------------------------------------------------------------------


struct Ran(Copyable, Movable):
    """What one run of a verb did: its error, if it failed, and what it printed."""

    var error: Optional[MdmError]
    """The error, when the run failed."""
    var shown: String
    """What the run printed."""

    def __init__(out self, var error: Optional[MdmError], shown: String):
        """A run's result."""
        self.error = error^
        self.shown = shown

    def expect_ok(self) raises:
        """Raises the error's text when the run failed."""
        if self.error:
            raise Error("the run failed: " + self.error.value().text() + "\noutput:\n" + self.shown)

    def failed(self) raises -> MdmError:
        """The error of the run; raises when the run succeeded."""
        if not self.error:
            raise Error("the run succeeded, output:\n" + self.shown)
        return self.error.value().copy()


struct Verified(Copyable, Movable):
    """What one run of `verify` did: whether every check passed, and what it printed."""

    var ok: Bool
    """Whether every check passed."""
    var shown: String
    """What it printed."""

    def __init__(out self, ok: Bool, shown: String):
        """A run's result."""
        self.ok = ok
        self.shown = shown


def verify_of(acme_on: Bool, ignore: List[String]) raises -> Verify:
    """The verification of the example settings: with the ACME settings when `acme_on`, leaving out the lines `ignore`."""
    var settings = Optional[type_of(acme())]()
    if acme_on:
        settings = Optional[type_of(acme())](acme())
    return Verify(config(), settings^, ignore.copy())


# --- checks on the fake host -----------------------------------------------------------------------------------------


def must_node(host: FakeHost, path: String) raises -> Node:
    """The node at `path`; raises when it is not there."""
    var node = host.node(path)
    if not node:
        raise Error(path + " is missing")
    return node.take()


def assert_node(host: FakeHost, path: String, mode: Int, uid: Int, gid: Int) raises:
    """Raises unless `path` is there with this mode and owner."""
    var node = must_node(host, path)
    if node.mode != mode or node.uid != uid or node.gid != gid:
        raise Error(
            path
            + " is "
            + octal4(node.mode)
            + " "
            + String(node.uid)
            + ":"
            + String(node.gid)
            + ", want "
            + octal4(mode)
            + " "
            + String(uid)
            + ":"
            + String(gid)
        )


def assert_file(host: FakeHost, path: String, mode: Int, uid: Int, gid: Int, bytes: List[UInt8]) raises:
    """Raises unless `path` is there with this mode, owner and content."""
    assert_node(host, path, mode, uid, gid)
    assert_bytes(must_node(host, path).bytes, bytes, path)


def snapshot_of(host: FakeHost, path: String) -> String:
    """One text for `path`: its kind, mode, owner and content in hex; `missing` when it is not there."""
    var node = host.node(path)
    if not node:
        return "missing"
    var n = node.take()
    return (
        path
        + " "
        + String(n.kind)
        + " "
        + octal4(n.mode)
        + " "
        + String(n.uid)
        + ":"
        + String(n.gid)
        + " "
        + hex_lower(Span(n.bytes))
    )


def snapshot(host: FakeHost) -> List[String]:
    """One text per path of the host, in the order of the paths."""
    var out = List[String]()
    var paths = host.paths()
    for i in range(len(paths)):
        out.append(snapshot_of(host, paths[i]))
    return out^
