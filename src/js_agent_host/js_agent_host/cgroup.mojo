# =============================================================================
# cgroup.mojo: what the process may use of the machine, when that is less than
# the machine has: the limits of its cgroup (version 2) and the CPUs it may run
# on.
#
# The port of crates/js-agent/src/container.rs. Linux only; each function reads
# through the `FileReader` seam and answers none for "no limit found", which is
# also what an absent, unreadable or unparseable file means.
# =============================================================================

from .seams import FileReader
from .text import (
    parse_u64,
    rust_lines,
    rust_trim,
    split_on,
    split_whitespace,
)

# Where the cgroup v2 hierarchy is mounted.
comptime _CGROUP_ROOT: StaticString = "/sys/fs/cgroup"
# The file of the cgroups the process is in.
comptime _OWN_CGROUP: StaticString = "/proc/self/cgroup"
# Which parser `_lowest` reads a file with.
comptime _QUOTA: Int = 0
comptime _LIMIT: Int = 1


def _read[R: FileReader](files: R, path: String) -> Optional[String]:
    """The text of `path`, none when it cannot be read."""
    try:
        return Optional[String](files.read(path))
    except e:
        return None


def warning[R: FileReader](files: R) -> Optional[String]:
    """A warning when `/proc/self/cgroup` has cgroup v1 lines and no version 2
    line: the limits such a process may be under are not read, so the offer is
    the machine's totals. None otherwise."""
    var text = _read(files, String(_OWN_CGROUP))
    if not text:
        return None
    var seen = 0
    for line in rust_lines(text.value()):
        if rust_trim(line).byte_length() == 0:
            continue
        seen += 1
        if line.startswith("0::"):
            return None
    if seen == 0:
        return None
    return Optional[String](
        "/proc/self/cgroup is cgroup v1, whose limits are not read; offering"
        " the machine's totals"
    )


def _cgroup_dirs[R: FileReader](files: R) -> List[String]:
    """The directories of the cgroup the process is in and of each cgroup
    above it, up to the root, the deepest first: a limit on any of them binds
    the process. Empty when `/proc/self/cgroup` has no version 2 line
    (`0::<path>`)."""
    var out = List[String]()
    var text = _read(files, String(_OWN_CGROUP))
    if not text:
        return out^
    var own = Optional[String]()
    for line in rust_lines(text.value()):
        if line.startswith("0::"):
            var rest = String(unsafe_from_utf8=line.as_bytes()[3:])
            own = Optional[String](rest^)
            break
    if not own:
        return out^
    var parts = List[String]()
    for part in split_on(own.value(), UInt8(ord("/"))):
        if part.byte_length() > 0:
            parts.append(part.copy())
    var depth = len(parts)
    while depth >= 0:
        var below = String()
        for k in range(depth):
            below += "/" + parts[k]
        out.append(String(_CGROUP_ROOT) + below)
        depth -= 1
    return out^


def _lowest[
    R: FileReader
](files: R, name: String, which: Int) -> Optional[UInt64]:
    """The lowest value the parser `which` reads from the file `name` of any
    of the cgroup directories."""
    var best = Optional[UInt64]()
    for folder in _cgroup_dirs(files):
        var text = _read(files, folder + "/" + name)
        if not text:
            continue
        var value = Optional[UInt64]()
        if which == _QUOTA:
            value = quota_millis(text.value())
        else:
            value = limit_bytes(text.value())
        if not value:
            continue
        if not best or value.value() < best.value():
            best = value
    return best


def cpu_millis[R: FileReader](files: R) -> Optional[UInt64]:
    """The CPUs the process may use, in thousandths of a core: the lowest of
    the CPU quotas on its cgroup path and the number of CPUs it may run on.
    None when neither is found."""
    var best = _lowest(files, "cpu.max", _QUOTA)
    var status = _read(files, "/proc/self/status")
    if status:
        var cpus = allowed_cpus(status.value())
        if cpus:
            var pinned = _saturating_mul(cpus.value(), 1000)
            if not best or pinned < best.value():
                best = Optional[UInt64](pinned)
    return best


def memory_bytes[R: FileReader](files: R) -> Optional[UInt64]:
    """The memory the process may use, in bytes: the lowest `memory.max` on
    its cgroup path. None when there is no limit."""
    return _lowest(files, "memory.max", _LIMIT)


def _saturating_mul(a: UInt64, b: UInt64) -> UInt64:
    """`a * b`, or `u64::MAX` when it does not fit."""
    if b != 0 and a > UInt64.MAX // b:
        return UInt64.MAX
    return a * b


def quota_millis(text: String) -> Optional[UInt64]:
    """The quota of a `cpu.max` text in thousandths of a core: the file is
    `<quota> <period>` in microseconds, or `max <period>` for no quota (none
    here). A period of zero is none."""
    var words = split_whitespace(text)
    if len(words) < 2:
        return None
    var quota = parse_u64(words[0])
    var period = parse_u64(words[1])
    if not quota or not period or period.value() == 0:
        return None
    var millis = _saturating_mul(quota.value(), 1000) // period.value()
    return Optional[UInt64](millis)


def limit_bytes(text: String) -> Optional[UInt64]:
    """The limit of a `memory.max` text: a number of bytes, or `max` (none
    here)."""
    return parse_u64(rust_trim(text))


def allowed_cpus(status: String) -> Optional[UInt64]:
    """The number of CPUs in the `Cpus_allowed_list` line of
    `/proc/self/status`, a list of CPU numbers and ranges such as
    `0-3,8,10-11`, saturating. None when the line is absent or an entry is
    not a number or a range (`4-2` is not)."""
    for line in rust_lines(status):
        if not line.startswith("Cpus_allowed_list:"):
            continue
        var members = rust_trim(String(unsafe_from_utf8=line.as_bytes()[18:]))
        var total = UInt64(0)
        for entry in split_on(members, UInt8(ord(","))):
            var n = cpus_in(entry)
            if not n:
                return None
            if total > UInt64.MAX - n.value():
                total = UInt64.MAX
            else:
                total += n.value()
        return Optional[UInt64](total)
    return None


def cpus_in(entry: String) -> Optional[UInt64]:
    """The CPUs in one entry of the list: `5` is one, `2-4` is three, `4-2`
    is none. None when a side is not a number."""
    var dash = entry.find("-").or_else(-1)
    var low_text = entry.copy()
    var high_text = entry.copy()
    if dash >= 0:
        low_text = String(unsafe_from_utf8=entry.as_bytes()[0:dash])
        high_text = String(unsafe_from_utf8=entry.as_bytes()[dash + 1 :])
    var low = parse_u64(low_text)
    var high = parse_u64(high_text)
    if not low or not high or low.value() > high.value():
        return None
    var span = high.value() - low.value()
    if span == UInt64.MAX:
        return Optional[UInt64](span)
    return Optional[UInt64](span + 1)
