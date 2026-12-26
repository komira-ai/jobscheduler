# =============================================================================
# node_report.mojo: whether a pool's shape can be taken as a node.
#
# The port of `check_pool` (crates/js-lease-server/src/config/placement.rs)
# with the two checks of it that can fail: `js_sched_placer::map::host`, which
# renders a shape as the node report its host would send, and
# `js_caps::NodeCaps::from_report`, which reads that report
# (crates/js-caps/src/report.rs). Only the entries the shape's capabilities
# decide can refuse: the entries the resources and the accelerator write
# (`cpus`, `mem_gib`, `gpu`, `gpu.kind`, `accelerator.*`, the drivers) are
# valid by construction, and the capabilities of those names are dropped, as
# `map::host` drops them.
# =============================================================================

from js_types import Arch, Shape, accel_keys

from js_config.pool_settings import PoolSettings
from js_config.refusal import StartupError
from js_config.text import contains_word, quoted, rust_u64, sorted_words

comptime _REFUSED_HEAD = "the pool's shape cannot be taken as a node by the scheduler (shape does not describe a node: "
comptime _REFUSED_TAIL = "); give the pool capabilities with an arch"


def check_pool(pool: PoolSettings, place: String) raises StartupError:
    """Refuses a pool whose shape the placement engine cannot take as a node
    (a shape with no `arch`, an unknown one, or a capability the node report
    cannot read): no lease could be placed on it. A pool that places each
    host by what its hello reported (`places_by_hello`, an elastic pool) is
    not refused for its shape. `place` names the pool's flag or file; the
    refusal is `StartupError.at(place, ...)`."""
    if pool.places_by_hello:
        return
    var why = node_report_refusal(pool.shape)
    if why:
        raise StartupError.at(
            place, String(_REFUSED_HEAD) + why.value() + String(_REFUSED_TAIL)
        )


def node_report_refusal(shape: Shape) -> Optional[String]:
    """Why the node report of `shape` is not a node, as `ReportError`'s
    Display writes it, or none when it describes one. The entries are read in
    the order of the capabilities' keys (byte order) and the first bad one
    wins; a missing or unknown `arch` is judged last."""
    var caps = shape.capabilities()
    var dropped = List[String]()
    dropped.append(String("cpus"))
    dropped.append(String("mem_gib"))
    dropped.append(String("gpu"))
    dropped.append(String("gpu.kind"))
    for key in accel_keys():
        dropped.append(key.copy())
    var arch = Optional[String]()
    for key in sorted_words(caps.keys()):
        if contains_word(dropped, key):
            continue
        var value = caps.get(key).value().copy()
        if key == "arch":
            arch = Optional[String](value.copy())
        elif key == "ios.device":
            if not _device_ok(value):
                return Optional[String](
                    "node report entry ios.device="
                    + quoted(value)
                    + " is not a comma-separated list of k=v fields with an id"
                )
        elif key == "vm.image":
            if not _image_ok(value):
                return Optional[String](
                    "node report entry vm.image="
                    + quoted(value)
                    + " names no digest; the form is <name>@sha256:<64 lowercase hex digits>"
                )
        elif (
            key == "vm.slots"
            or key == "vm.max_cpus"
            or key == "vm.max_mem_gib"
            or key == "nvme_gib"
            or key == "disk-gib"
        ):
            if not rust_u64(value):
                return Optional[String](
                    "node report entry "
                    + key
                    + "="
                    + quoted(value)
                    + " is not a whole number"
                )
    if not arch:
        return Optional[String](String('the node report has no "arch" entry'))
    try:
        _ = Arch.parse(arch.value())
    except e:
        return Optional[String](String(e))
    return Optional[String]()


def _split(text: String, sep: UInt8) -> List[String]:
    """`text` cut at each `sep` byte, as Rust's `split` cuts it: an empty
    text is one empty piece."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var start = 0
    for i in range(len(bytes)):
        if bytes[i] == sep:
            out.append(String(text[byte=start:i]))
            start = i + 1
    out.append(String(text[byte=start : len(bytes)]))
    return out^


def _first_at(text: String, needle: UInt8) -> Int:
    """The byte index of the first `needle` in `text`, or -1."""
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        if bytes[i] == needle:
            return i
    return -1


def _device_ok(value: String) -> Bool:
    """Whether `value` is one `ios.device` entry: comma-separated `k=v`
    fields (a comma starts a new field only where `=` follows before the next
    comma), every key non-empty and once, every value non-empty and free of
    `=`, with an `id`."""
    var keys = List[String]()
    var values = List[String]()
    var equals = UInt8(ord("="))
    for piece in _split(value, UInt8(ord(","))):
        var at = _first_at(piece, equals)
        if at >= 0:
            var key = String(piece[byte=0:at])
            var rest = String(piece[byte = at + 1 : piece.byte_length()])
            if key.byte_length() == 0 or _first_at(rest, equals) >= 0:
                return False
            keys.append(key^)
            values.append(rest^)
        else:
            if len(keys) == 0:
                return False
            values[len(values) - 1] = values[len(values) - 1] + "," + piece
    var seen = List[String]()
    for i in range(len(keys)):
        if values[i].byte_length() == 0 or contains_word(seen, keys[i]):
            return False
        seen.append(keys[i].copy())
    return contains_word(seen, String("id"))


def _is_space(v: UInt32) -> Bool:
    """Rust's `char::is_whitespace`."""
    return (
        (v >= 0x09 and v <= 0x0D)
        or v == 0x20
        or v == 0x85
        or v == 0xA0
        or v == 0x1680
        or (v >= 0x2000 and v <= 0x200A)
        or v == 0x2028
        or v == 0x2029
        or v == 0x202F
        or v == 0x205F
        or v == 0x3000
    )


def _image_ok(value: String) -> Bool:
    """Whether `value` is `<name>@sha256:<64 lowercase hex digits>`: a
    non-empty name with no whitespace, split at the first `@`."""
    var at = _first_at(value, UInt8(ord("@")))
    if at < 0:
        return False
    var name = String(value[byte=0:at])
    var digest = String(value[byte = at + 1 : value.byte_length()])
    if not digest.startswith("sha256:"):
        return False
    var hex = String(digest[byte = 7 : digest.byte_length()])
    if name.byte_length() == 0 or hex.byte_length() != 64:
        return False
    for c in name.codepoints():
        if _is_space(c.to_u32()):
            return False
    for b in hex.as_bytes():
        var digit = b >= UInt8(ord("0")) and b <= UInt8(ord("9"))
        var lower = b >= UInt8(ord("a")) and b <= UInt8(ord("f"))
        if not (digit or lower):
            return False
    return True
