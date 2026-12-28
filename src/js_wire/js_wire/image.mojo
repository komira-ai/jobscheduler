# =============================================================================
# image.mojo: the image reference grammar, `name[:tag][@digest]`, as the OCI
# distribution specification and the docker reference grammar define it.
#
# The port of crates/js-agent-wire/src/image.rs. A bare character set is not
# enough: `oci:/var/lib/x` and `dir:/etc` use only allowed characters, yet a
# tool such as podman or skopeo reads them as a local transport and a host
# path, not as a registry reference. The grammar below has no place for either.
#
# The grammar works on bytes: every byte it accepts is ASCII, and the text is
# only ever cut at an ASCII byte (`:`, `@`, `/`, `.`), so a cut never falls
# inside a character.
# =============================================================================

from js_types import BundleRef, ImageDigestRef

from .check import At, ascii_alnum, lower_alnum, split_parts
from .error import Rule, ValidationError
from .limits import MAX_IMAGE_LEN

# The longest tag, in bytes.
comptime MAX_TAG_LEN: Int = 128

# The fewest hex digits of a digest.
comptime MIN_DIGEST_HEX: Int = 32

comptime _COLON: UInt8 = 0x3A
comptime _AT: UInt8 = 0x40
comptime _SLASH: UInt8 = 0x2F
comptime _DOT: UInt8 = 0x2E
comptime _DASH: UInt8 = 0x2D
comptime _UNDERSCORE: UInt8 = 0x5F


def _transports() -> List[String]:
    """Names a container tool reads as a transport when one is followed by
    `:`. A reference that starts `<transport>:` is refused even where the rest
    would parse as a tag (`containers-storage:foo`), because the tool would
    not read it as one."""
    var out: List[String] = [
        "containers-storage",
        "dir",
        "docker",
        "docker-archive",
        "docker-daemon",
        "oci",
        "oci-archive",
        "ostree",
        "sif",
        "tarball",
    ]
    return out^


def image(at: At, value: String) raises ValidationError:
    """A non-empty reference of at most `MAX_IMAGE_LEN` bytes in all (name, tag
    and digest together; not docker's 255-character name limit) that follows
    the grammar and names no transport."""
    if value.byte_length() == 0:
        raise at.fail(Rule.Empty)
    if value.byte_length() > MAX_IMAGE_LEN:
        raise at.fail(Rule.TooLong)
    if not _is_reference(value):
        raise at.fail(Rule.BadChars)


def pinned(at: At, value: String) raises ValidationError:
    """The reference pins its content: `@sha256:` and 64 lower case hex
    digits, checked by `js_types.ImageDigestRef`. The caller has already run
    `image`, so the grammar of the name holds; a reference this refuses may
    still be a valid tag-only one."""
    try:
        _ = ImageDigestRef.parse(value)
    except:
        raise at.fail(Rule.NotPinned)


def bundle(at: At, value: String) raises ValidationError:
    """The bundle's name and digest follow the grammar an image reference
    does, so a bundle is held to the same text rules; this is `image` under the
    bundle's own field and code."""
    image(at, value)


def bundle_pinned(at: At, value: String) raises ValidationError:
    """The bundle pins its content, checked by `js_types.BundleRef` (the
    parser behind `pinned` too). The caller has already run `bundle`."""
    try:
        _ = BundleRef.parse(value)
    except:
        raise at.fail(Rule.NotPinned)


def _sub(text: String, start: Int, end: Int) -> String:
    """The bytes `start` to `end` of `text`, both on ASCII cuts."""
    return String(text[byte=start:end])


def _find(text: String, byte: UInt8) -> Int:
    """The index of the first `byte` of `text`, or -1."""
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        if bytes[i] == byte:
            return i
    return -1


def _rfind(text: String, byte: UInt8) -> Int:
    """The index of the last `byte` of `text`, or -1."""
    var bytes = text.as_bytes()
    var i = len(bytes) - 1
    while i >= 0:
        if bytes[i] == byte:
            return i
        i -= 1
    return -1


def _is_reference(value: String) -> Bool:
    """`[transport:]` is refused, then `rest[@digest]` with `rest` as
    `name[:tag]`."""
    var colon = _find(value, _COLON)
    var transport = False
    if colon >= 0:
        var head = _sub(value, 0, colon)
        for t in _transports():
            if head == t:
                transport = True
    var rest = value.copy()
    var digest = Optional[String](None)
    var at = _find(value, _AT)
    if at >= 0:
        rest = _sub(value, 0, at)
        digest = _sub(value, at + 1, value.byte_length())
    var name = rest.copy()
    var tag = Optional[String](None)
    var slash = _rfind(rest, _SLASH)
    var start = slash + 1
    var tail_colon = _rfind(_sub(rest, start, rest.byte_length()), _COLON)
    if tail_colon >= 0:
        # The tag follows a `:` after the last `/`, so the `:` of a registry
        # port (which sits in the first component, before a `/`) is not a tag
        # separator.
        name = _sub(rest, 0, start + tail_colon)
        tag = _sub(rest, start + tail_colon + 1, rest.byte_length())
    if transport:
        return False
    if digest and not _is_digest(digest.value()):
        return False
    if tag and not _is_tag(tag.value()):
        return False
    return _is_name(name)


def _word(byte: UInt8) -> Bool:
    """`[A-Za-z0-9_]`."""
    return ascii_alnum(byte) or byte == _UNDERSCORE


def _is_tag(tag: String) -> Bool:
    """`[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}`."""
    var bytes = tag.as_bytes()
    var n = len(bytes)
    if n < 1 or n > MAX_TAG_LEN:
        return False
    if not _word(bytes[0]):
        return False
    for b in bytes:
        if not (_word(b) or b == _DOT or b == _DASH):
            return False
    return True


def _is_hex_digit(byte: UInt8) -> Bool:
    """`[0-9a-f]`."""
    return (byte >= 0x30 and byte <= 0x39) or (byte >= 0x61 and byte <= 0x66)


def _is_digest(digest: String) -> Bool:
    """`algorithm:hex`: the algorithm is `[a-z0-9]+` parts joined by one of
    `+._-`, the hex is at least `MIN_DIGEST_HEX` lower-case hex digits."""
    var colon = _find(digest, _COLON)
    if colon < 0:
        return False
    var algorithm = _sub(digest, 0, colon)
    var hex = _sub(digest, colon + 1, digest.byte_length())
    # A part is a run of `[a-z0-9]`, non-empty; the separators are the other
    # bytes allowed between parts.
    var run = 0
    for b in algorithm.as_bytes():
        if lower_alnum(b):
            run += 1
        elif b == 0x2B or b == _DOT or b == _UNDERSCORE or b == _DASH:
            if run == 0:
                return False
            run = 0
        else:
            return False
    if run == 0:
        return False
    for b in hex.as_bytes():
        if not _is_hex_digit(b):
            return False
    return hex.byte_length() >= MIN_DIGEST_HEX


def _is_name(name: String) -> Bool:
    """`[domain/]path`: a first component of several is a domain (with an
    optional port) or a path component; every other component is a path
    component."""
    var slash = _find(name, _SLASH)
    if slash < 0:
        return _is_path_component(name)
    var first = _sub(name, 0, slash)
    if not (_is_domain(first) or _is_path_component(first)):
        return False
    for component in split_parts(_sub(name, slash + 1, name.byte_length()), _SLASH):
        if not _is_path_component(component):
            return False
    return True


def _is_path_component(component: String) -> Bool:
    """`[a-z0-9]+` runs joined by one separator: `.`, `_`, `__` or any number
    of `-`."""
    var bytes = component.as_bytes()
    var n = len(bytes)
    if n == 0:
        return False
    if not (lower_alnum(bytes[0]) and lower_alnum(bytes[n - 1])):
        return False
    var i = 0
    while i < n:
        if lower_alnum(bytes[i]):
            i += 1
            continue
        var j = i
        while j < n and not lower_alnum(bytes[j]):
            j += 1
        var run = j - i
        var dashes = True
        for k in range(i, j):
            if bytes[k] != _DASH:
                dashes = False
        var lone = run == 1 and (bytes[i] == _DOT or bytes[i] == _UNDERSCORE)
        var double = run == 2 and bytes[i] == _UNDERSCORE and bytes[i + 1] == _UNDERSCORE
        if not (dashes or lone or double):
            return False
        i = j
    return True


def _is_domain(component: String) -> Bool:
    """Dot-separated host labels (`[A-Za-z0-9]`, `-` inside) and an optional
    `:port` of digits."""
    var colon = _find(component, _COLON)
    var host = component.copy()
    if colon >= 0:
        host = _sub(component, 0, colon)
        var port = _sub(component, colon + 1, component.byte_length())
        if port.byte_length() == 0:
            return False
        for b in port.as_bytes():
            if b < 0x30 or b > 0x39:
                return False
    for label in split_parts(host, _DOT):
        if not _is_host_label(label):
            return False
    return True


def _is_host_label(label: String) -> Bool:
    """`[A-Za-z0-9]` at both ends and `[A-Za-z0-9-]` inside."""
    var bytes = label.as_bytes()
    var n = len(bytes)
    if n == 0:
        return False
    if not (ascii_alnum(bytes[0]) and ascii_alnum(bytes[n - 1])):
        return False
    for b in bytes:
        if not (ascii_alnum(b) or b == _DASH):
            return False
    return True
