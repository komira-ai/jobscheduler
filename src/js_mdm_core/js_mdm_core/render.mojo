# =============================================================================
# render.mojo: the kit's systemd units and Caddyfile, rendered from the templates with the settings (the strict `@KEY@`
# rules of `render_template`).
#
# The port of crates/js-mdm-core/src/render.rs. Every unit is named `<MDM_UNIT_PREFIX>-<part>.<kind>` and the slice is
# `MDM_SLICE` (`UnitNames`). The render is a pure function of the settings: the same settings give the same bytes, which
# `manifest` hashes for comparison with an installed host.
#
# `compare_with_installed` is the function the Rust test `installed_host.rs` (`#[ignore]`d, it reads the files of a real
# host) runs; it has no Rust counterpart in the library.
# =============================================================================

from crypto import hex_lower, sha256

from ._templates import (
    CADDYFILE_TEXT,
    CERT_SERVICE_TEXT,
    CERT_TIMER_TEXT,
    DEPSERVER_TEXT,
    DEPSYNCER_TEXT,
    NANOHUB_TEXT,
    PROXY_RELOAD_PATH_TEXT,
    PROXY_RELOAD_SERVICE_TEXT,
    PROXY_TEXT,
    SCEP_TEXT,
    SLICE_TEXT,
)
from ._text import lines_of, starts_with_hash_after_space
from .acme import Acme
from .config import MdmConfig
from .template import TemplateError, Values, render_template

comptime CADDYFILE_NAME = "Caddyfile"
"""The name the Caddyfile is installed under, in `MDM_ETC`."""


struct UnitNames(Copyable, Equatable, Movable):
    """The unit names of one kit."""

    var slice: String
    """The slice that caps the services (`MDM_SLICE`)."""
    var scep: String
    """The SCEP server."""
    var nanohub: String
    """NanoHUB."""
    var depserver: String
    """NanoDEP's depserver."""
    var depsyncer: String
    """NanoDEP's depsyncer."""
    var proxy: String
    """The HTTPS proxy."""
    var cert_service: String
    """The certificate job."""
    var cert_timer: String
    """The certificate job's timer."""
    var reload_path: String
    """The path unit that restarts the proxy when the certificate changes."""
    var reload_service: String
    """The service that restart runs."""

    def __init__(out self, c: MdmConfig):
        var p = c.unit_prefix
        self.slice = c.slice
        self.scep = p + "-scep.service"
        self.nanohub = p + "-nanohub.service"
        self.depserver = p + "-depserver.service"
        self.depsyncer = p + "-depsyncer.service"
        self.proxy = p + "-proxy.service"
        self.cert_service = p + "-cert.service"
        self.cert_timer = p + "-cert.timer"
        self.reload_path = p + "-proxy-reload.path"
        self.reload_service = p + "-proxy-reload.service"

    @staticmethod
    def new(c: MdmConfig) -> Self:
        """The names for the settings `c`."""
        return Self(c)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.slice == other.slice
            and self.scep == other.scep
            and self.nanohub == other.nanohub
            and self.depserver == other.depserver
            and self.depsyncer == other.depsyncer
            and self.proxy == other.proxy
            and self.cert_service == other.cert_service
            and self.cert_timer == other.cert_timer
            and self.reload_path == other.reload_path
            and self.reload_service == other.reload_service
        )


struct Unit(Copyable, Equatable, Movable):
    """A file to install: its name and its text."""

    var name: String
    """The file name."""
    var text: String
    """The text."""

    def __init__(out self, name: String, text: String):
        self.name = name
        self.text = text

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.text == other.text


struct Rendered(Copyable, Equatable, Movable):
    """The files the install verb renders."""

    var units: List[Unit]
    """The slice and the five services, in the order they are installed."""
    var caddyfile: String
    """The Caddyfile, installed as `CADDYFILE_NAME`."""

    def __init__(out self, var units: List[Unit], caddyfile: String):
        self.units = units^
        self.caddyfile = caddyfile

    def files(self) -> List[Unit]:
        """The units and then the Caddyfile (as `CADDYFILE_NAME`), for `manifest`."""
        var files = self.units.copy()
        files.append(Unit(CADDYFILE_NAME, self.caddyfile))
        return files^

    def __eq__(self, other: Self) -> Bool:
        return self.units == other.units and self.caddyfile == other.caddyfile


def _values(c: MdmConfig) -> Values:
    var v = Values()
    v.set("PREFIX", c.unit_prefix)
    v.set("SLICE", c.slice)
    v.set("USER", c.user)
    v.set("STATE", c.state.as_str())
    v.set("ETC", c.etc.as_str())
    v.set("BIN", c.bin.as_str())
    v.set("NANOHUB_PORT", String(c.nanohub_port))
    v.set("SCEP_PORT", String(c.scep_port))
    v.set("DEP_PORT", String(c.dep_port))
    v.set("DEP_NAME", c.dep_name)
    v.set("LAN_CIDR", String(c.lan))
    v.set("BIND", String(c.bind))
    v.set("DNS_NAME", c.dns_name)
    v.set("MEMORY_MAX", c.memory_max)
    v.set("CPU_QUOTA", c.cpu_quota)
    v.set("TASKS_MAX", c.tasks_max)
    return v^


def render(c: MdmConfig) raises TemplateError -> Rendered:
    """The slice, the five services and the Caddyfile for the settings `c`."""
    var n = UnitNames.new(c)
    var values = _values(c)
    var names: List[String] = [n.slice, n.scep, n.nanohub, n.depserver, n.depsyncer, n.proxy]
    var templates: List[String] = [SLICE_TEXT, SCEP_TEXT, NANOHUB_TEXT, DEPSERVER_TEXT, DEPSYNCER_TEXT, PROXY_TEXT]
    var units = List[Unit]()
    for i in range(len(names)):
        units.append(Unit(names[i], render_template(names[i], templates[i], values)))
    var caddyfile = render_template(CADDYFILE_NAME, CADDYFILE_TEXT, values)
    return Rendered(units^, caddyfile)


def render_tls(c: MdmConfig, acme: Acme) raises TemplateError -> List[Unit]:
    """The certificate job, its timer and the proxy's reload on renewal, in the order they are installed."""
    var n = UnitNames.new(c)
    var values = _values(c)
    values.set("ACME_EMAIL", acme.email)
    values.set("ACME_SERVER", String(acme.server))
    values.set("DNS_PROVIDER", String(acme.provider))
    values.set("DNS_RESOLVERS", acme.resolvers_arg())
    values.set("PROPAGATION_WAIT", acme.propagation_wait_arg())
    var names: List[String] = [n.cert_service, n.cert_timer, n.reload_path, n.reload_service]
    var templates: List[String] = [CERT_SERVICE_TEXT, CERT_TIMER_TEXT, PROXY_RELOAD_PATH_TEXT, PROXY_RELOAD_SERVICE_TEXT]
    var units = List[Unit]()
    for i in range(len(names)):
        units.append(Unit(names[i], render_template(names[i], templates[i], values)))
    return units^


struct Comments(ImplicitlyCopyable, Copyable, Equatable, Movable):
    """Whether `manifest` hashes a file as it is or without its comment lines."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    comptime Keep = Comments(_v=0)
    """The text as rendered."""
    comptime Strip = Comments(_v=1)
    """Without the lines whose first non-blank character is `#`. The comments are the only wording that differs between
    this package's templates and the earlier installer's templates they were ported from, so this is the form to compare
    with a host that installer put its files on."""

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v


def strip_comments(text: String) -> String:
    """`text` without the lines whose first non-blank character is `#`; every kept line ends in a newline."""
    var out = String()
    var all = lines_of(text)
    for i in range(len(all)):
        if not starts_with_hash_after_space(all[i]):
            out += all[i]
            out += "\n"
    return out^


def manifest(files: List[Unit], comments: Comments) -> String:
    """One line per file, `<sha256 hex>  <name>`, in the order given: what `sha256sum` prints for the same bytes, so an
    installed host can be compared with a render."""
    var out = String()
    for i in range(len(files)):
        var text = files[i].text
        if comments == Comments.Strip:
            text = strip_comments(text)
        out += hex_lower(sha256(text.as_bytes())) + "  " + files[i].name + "\n"
    return out^


def _config_of(text: String) raises -> MdmConfig:
    try:
        return MdmConfig.parse(text)
    except e:
        raise Error(String(e))


def _acme_of(text: String) raises -> Acme:
    try:
        return Acme.parse(text)
    except e:
        raise Error(String(e))


def _files_of(c: MdmConfig, acme: Acme) raises -> List[Unit]:
    """The files `render` and then `render_tls` give."""
    try:
        var files = render(c).files()
        var tls = render_tls(c, acme)
        for i in range(len(tls)):
            files.append(tls[i].copy())
        return files^
    except e:
        raise Error(String(e))


def compare_with_installed(site_conf: String, installed_sha256: String) raises -> List[String]:
    """The lines of this package's manifest of the render of `site_conf` (comments stripped: the files in the order
    `render` then `render_tls` give them) that differ from the line at the same position of `installed_sha256`, the
    `sha256sum` lines of the installed files with their comment lines removed. When the line counts differ, one more
    entry `line count: <rendered> rendered, <installed> installed` follows. A `site_conf` that is not valid raises the
    message of its refusal."""
    var c = _config_of(site_conf)
    var acme = _acme_of(site_conf)
    var files = _files_of(c, acme)
    var ours = lines_of(manifest(files, Comments.Strip))
    var theirs = lines_of(installed_sha256)
    var differ = List[String]()
    var common = len(ours)
    if len(theirs) < common:
        common = len(theirs)
    for i in range(common):
        if ours[i] != theirs[i]:
            differ.append(ours[i])
    if len(ours) != len(theirs):
        differ.append("line count: " + String(len(ours)) + " rendered, " + String(len(theirs)) + " installed")
    return differ^
