# =============================================================================
# _scan.mojo: reading the 512-byte tar headers and the PAX records of a layer.
#
# Internal to the package. komira's `TarReader` is not used here: it stops at
# an entry larger than the archive before the caller can refuse it at its
# header, it reads the mode and size of the records that precede an entry, and
# it cannot say where the first end block is, while the extractor must refuse
# an entry at its header, say where the stream ended, and apply the
# `tar` crate's reading of a raw entry (crates/js-bundle/src/unpack.rs reads
# the archive with `Archive::entries().raw(true)`):
#   - a block of zeros is the end of the archive; its checksum is the sum of
#     the block with the checksum field read as spaces;
#   - a numeric field is octal text (up to its first NUL, spaces around it
#     trimmed) or, when its first byte has the high bit, a big-endian number;
#   - the path of a ustar header is its prefix, a `/`, and its name;
#   - a PAX body is lines of `<length> <key>=<value>`.
# =============================================================================

comptime BLOCK: Int = 512
comptime NAME_FIELD: Int = 100
comptime TYPE_OFFSET: Int = 156
comptime LINK_OFFSET: Int = 157
comptime MODE_OFFSET: Int = 100
comptime SIZE_OFFSET: Int = 124
comptime CKSUM_OFFSET: Int = 148
comptime MAGIC_OFFSET: Int = 257
comptime PREFIX_OFFSET: Int = 345


def is_zero(block: Span[UInt8, _]) -> Bool:
    """Whether every byte of `block` is zero."""
    for b in block:
        if b != 0:
            return False
    return True


def _truncate(field: Span[UInt8, _]) -> Int:
    """The length of `field` up to its first NUL."""
    for i in range(len(field)):
        if field[i] == 0:
            return i
    return len(field)


def _is_space(b: UInt8) -> Bool:
    return b == 0x20 or b == 0x09 or b == 0x0A or b == 0x0B or b == 0x0C or b == 0x0D


def number(field: Span[UInt8, _]) -> Optional[UInt64]:
    """The value of a numeric header field, or None when it is not a number:
    octal text, or (high bit of the first byte set) a big-endian number whose
    first byte is `0x80` and whose value fits 64 bits."""
    if len(field) > 0 and (field[0] & 0x80) != 0:
        if field[0] != 0x80:
            return Optional[UInt64](None)
        var value = UInt64(0)
        for i in range(1, len(field)):
            if value >> 56 != 0:
                return Optional[UInt64](None)
            value = (value << 8) | UInt64(field[i])
        return Optional[UInt64](value)
    var end = _truncate(field)
    var start = 0
    while start < end and _is_space(field[start]):
        start += 1
    while end > start and _is_space(field[end - 1]):
        end -= 1
    if start < end and field[start] == UInt8(ord("+")):
        start += 1
    if start == end:
        return Optional[UInt64](None)
    var value = UInt64(0)
    for i in range(start, end):
        var digit = field[i]
        if digit < UInt8(ord("0")) or digit > UInt8(ord("7")):
            return Optional[UInt64](None)
        if value >> 61 != 0:
            return Optional[UInt64](None)
        value = (value << 3) | UInt64(digit - UInt8(ord("0")))
    return Optional[UInt64](value)


def checksum_of(block: Span[UInt8, _]) -> UInt64:
    """The sum of the bytes of the header with the checksum field read as
    spaces."""
    var sum = UInt64(0)
    for i in range(len(block)):
        if i >= CKSUM_OFFSET and i < CKSUM_OFFSET + 8:
            sum += 0x20
        else:
            sum += UInt64(block[i])
    return sum


def _is_ustar(block: Span[UInt8, _]) -> Bool:
    var magic = "ustar".as_bytes()
    for i in range(5):
        if block[MAGIC_OFFSET + i] != magic[i]:
            return False
    return (
        block[MAGIC_OFFSET + 5] == 0
        and block[MAGIC_OFFSET + 6] == UInt8(ord("0"))
        and block[MAGIC_OFFSET + 7] == UInt8(ord("0"))
    )


def header_path(block: Span[UInt8, _]) -> List[UInt8]:
    """The path a header holds: its name up to the first NUL, and for a ustar
    header with a prefix, the prefix, a `/` and the name."""
    var out = List[UInt8]()
    var name_len = _truncate(block[0:NAME_FIELD])
    if _is_ustar(block):
        var prefix = block[PREFIX_OFFSET : PREFIX_OFFSET + 155]
        var prefix_len = _truncate(prefix)
        if prefix_len > 0:
            out.extend(prefix[0:prefix_len])
            out.append(UInt8(ord("/")))
    out.extend(block[0:name_len])
    return out^


def header_link(block: Span[UInt8, _]) -> List[UInt8]:
    """The link name a header holds: its field up to the first NUL."""
    var field = block[LINK_OFFSET : LINK_OFFSET + NAME_FIELD]
    return List[UInt8](field[0 : _truncate(field)])


def agrees(effective: Span[UInt8, _], header: Span[UInt8, _]) -> Bool:
    """Whether the `effective` path (or link name) of an entry and the one in
    its header agree: equal, or the header holds the first bytes of one too
    long for it."""
    var same = len(effective) == len(header)
    if same:
        for i in range(len(header)):
            if effective[i] != header[i]:
                same = False
                break
    if same:
        return True
    if len(effective) <= NAME_FIELD or len(header) > len(effective):
        return False
    for i in range(len(header)):
        if effective[i] != header[i]:
            return False
    return True


def trim_nul(bytes: List[UInt8]) -> List[UInt8]:
    """`bytes` without the one NUL that ends a GNU long name."""
    var out = bytes.copy()
    if len(out) > 0 and out[len(out) - 1] == 0:
        _ = out.pop()
    return out^


@fieldwise_init
struct PaxRecord(Copyable, Movable):
    """One `key=value` record of a PAX body."""

    var key: List[UInt8]
    """The key."""
    var value: List[UInt8]
    """The value."""


def pax_records(data: Span[UInt8, _], mut out: List[PaxRecord]) -> Bool:
    """Reads the records of a PAX body into `out`: lines split at `\\n`, empty
    lines skipped, each `<length> <key>=<value>`. False when a line is not of
    that form."""
    var start = 0
    for end in range(len(data) + 1):
        if end < len(data) and data[end] != 0x0A:
            continue
        var line = data[start:end]
        start = end + 1
        if len(line) == 0:
            continue
        var space = -1
        for i in range(len(line)):
            if line[i] == 0x20:
                space = i
                break
        if space < 0:
            return False
        var rest = line[space + 1 :]
        var equals = -1
        for i in range(len(rest)):
            if rest[i] == UInt8(ord("=")):
                equals = i
                break
        if equals < 0:
            return False
        out.append(PaxRecord(List[UInt8](rest[0:equals]), List[UInt8](rest[equals + 1 :])))
    return True
