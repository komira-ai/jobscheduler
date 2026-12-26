# =============================================================================
# host_rows.mojo: the rows of a host that a placement's own transaction reads
# beside its booking, and the scale-down mark.
#
# The port of crates/js-jobs/src/store/host_rows.rs. A host is refused on what
# the commit finds and not on a picture one server holds (design
# `multi-instance.md`, G7): the host's taint (`taint/<host>`, and the taint its
# binding `hosts/binding/<host>` holds), its scale-down mark
# (`hostmark/<host>`, `ScaleMark`) and the host ports its live allocations
# hold.
#
# The scale-down mark is written by whoever marks the host, at the version it
# read (`mark_host`, `unmark_host`), and listed whole (`host_marks`). The table
# is additive: a store written before it has no `hostmark/` rows, and no `idx/`
# space names one.
#
# Differences from the Rust code:
#   - The `impl JobStore` methods are free functions over the store core
#     (CONVENTIONS.md, "The job store").
#   - `(ScaleMark, Version)` is the struct `HostMarkRead`; `BTreeMap` is
#     `OrderedMap` and `BTreeSet` is `OrderedSet`.
#   - The `(id, host)` tuple parameters of `untainted` and `refuse_host` are
#     two parameters; the `&mut dyn TxnRead` is a generic `mut read: R`.
#   - `binding_tainted` reads the binding with komira's `json`, which keeps
#     duplicate members in document order. Rust's `serde_json` keeps the last
#     of a duplicate member, so here the LAST `taint_reason` member decides,
#     the same as Rust. The nesting limit is komira's default (128 levels),
#     which is serde_json's recursion limit too; a binding nested deeper is
#     `Corrupt` in both.
#   - `allocation_at` of store.rs is a private copy here (`_allocation_at`).
#   - The warning of `host_marks` is written as the sink's line with the fields
#     `key` and `error`.
#   - `trim_start_matches` is a loop that strips the prefix as often as it
#     repeats.
# =============================================================================

from js_state import Cond, Store, Txn, TxnRead, Version, Versioned
from js_types import HostId
from json import parse_json_bytes

from .._log import LogField, LogLevel
from .._ordered import OrderedMap, OrderedSet
from ..codec.alloc_row import decode_allocation
from ..codec.error import DecodeError
from ..codec.host_fields import decode_hostmark, encode_hostmark
from ..error import JobStoreError
from ..ids import IdSource, JobId
from ..keys import (
    HOSTMARK as keys_HOSTMARK,
    allocation as keys_allocation,
    binding as keys_binding,
    hostmark as keys_hostmark,
    indexed_row as keys_indexed_row,
    on_host_prefix as keys_on_host_prefix,
    taint as keys_taint,
)
from ..record_rows import AllocationRecord
from ..states import AllocationStep, ScaleMark
from ._io import get_row, scan_prefix, view_get, view_scan_prefix, write
from .core import _Core


struct HostMarkRead(Copyable, Movable):
    """A host's scale-down mark with the version of its row: Rust's
    `(ScaleMark, Version)`."""

    # The mark.
    var mark: ScaleMark
    # The version of the `hostmark/<host>` row it was read at.
    var version: Version

    def __init__(out self, mark: ScaleMark, var version: Version):
        """A mark read at `version`."""
        self.mark = mark
        self.version = version^


def _allocation_at(
    key: String, value: List[UInt8]
) raises JobStoreError -> AllocationRecord:
    """The allocation the row `key` holds (Rust's `allocation_at` of store.rs;
    a private copy, so this module does not wait for the topic that ports it)."""
    try:
        var allocation = decode_allocation(value)
        if key != keys_allocation(allocation.job):
            raise DecodeError.wrong_key()
        return allocation^
    except why:
        raise JobStoreError.row(key, why^)


def _trim_start_matches(key: String, prefix: String) -> String:
    """`key` without `prefix` at its start, as often as it repeats (Rust's
    `str::trim_start_matches`)."""
    var text = key
    var width = prefix.byte_length()
    while width > 0 and text.startswith(prefix):
        var next = String(text[byte=width:])
        text = next^
    return text


def _hostmark_at(
    key: String, row: Versioned
) raises JobStoreError -> Tuple[HostId, ScaleMark]:
    """The host and mark the row `key` holds."""
    var host: HostId
    try:
        host = HostId.new(_trim_start_matches(key, String(keys_HOSTMARK)))
    except:
        raise JobStoreError.row(key, DecodeError.wrong_key())
    var mark: ScaleMark
    try:
        mark = decode_hostmark(row.value)
    except why:
        raise JobStoreError.row(key, why^)
    return Tuple[HostId, ScaleMark](host^, mark)


def _taint_reason(value: List[UInt8]) raises -> Int:
    """What the binding `value` holds as its `taint_reason`: 0 for none (absent
    or null), 1 for text, 2 for anything else, 3 when the value is not a JSON
    object. Raises when it does not parse. The last member of that name
    decides, as in `serde_json`."""
    var parsed = parse_json_bytes(value)
    if not parsed.is_object():
        return 3
    var found = -1
    for i in range(parsed.num_members()):
        if parsed.key_at(i) == "taint_reason":
            found = i
    if found < 0:
        return 0
    var reason = parsed.value_at(found)
    if reason.is_null():
        return 0
    if reason.is_string():
        return 1
    return 2


def binding_tainted(
    key: String, value: List[UInt8]
) raises JobStoreError -> Bool:
    """Whether the binding row `key`, whose value is `value`, holds a taint: a
    JSON object whose `taint_reason` is text. A value that is not a JSON object,
    or whose `taint_reason` is neither text nor null, is `Corrupt`, so a
    placement is never made on a binding it cannot read. For the store."""
    var kind = 3
    try:
        kind = _taint_reason(value)
    except:
        kind = 3
    if kind == 0:
        return False
    if kind == 1:
        return True
    raise JobStoreError.row(key, DecodeError.bad_value(0))


def _ports_held[
    R: TxnRead
](mut read: R, host: HostId) raises JobStoreError -> OrderedSet[UInt16]:
    """The host ports that the live allocations on `host` hold, as the reads of
    `read` show them: the rows of the host's on-host entries."""
    var entries = view_scan_prefix(read, keys_on_host_prefix(host))
    var rows = OrderedSet[String]()
    for i in range(len(entries)):
        var row = keys_indexed_row(entries[i].key)
        if row:
            _ = rows.insert(row.value())
    var held = OrderedSet[UInt16]()
    for at in range(len(rows)):
        var key = rows.key_at(at)
        var row = view_get(read, key)
        if not row:
            continue
        var allocation = _allocation_at(key, row.value().value)
        if allocation.host == host and allocation.step != AllocationStep.Freed:
            for p in range(len(allocation.host_ports)):
                _ = held.insert(allocation.host_ports[p])
    return held^


def untainted(
    id: JobId,
    host: HostId,
    taint: Optional[Versioned],
    binding: Optional[Versioned],
) raises JobStoreError -> Tuple[String, Cond]:
    """The check a commit makes of the binding row of `host` (its key and the
    condition of the version read) when neither `taint`, the host's `taint/<host>`
    row as read, nor `binding`, its binding row as read, holds a taint;
    otherwise `host_tainted` for the job `id`, and nothing is written. For the
    store."""
    if taint:
        raise JobStoreError.host_tainted(id.copy(), host.copy())
    var binding_key = keys_binding(host)
    if binding:
        if binding_tainted(binding_key, binding.value().value):
            raise JobStoreError.host_tainted(id.copy(), host.copy())
        return Tuple[String, Cond](
            binding_key^, Cond.version(binding.value().version)
        )
    return Tuple[String, Cond](binding_key^, Cond.absent())


def refuse_host[
    R: TxnRead
](
    mut read: R, id: JobId, host: HostId, ports: OrderedSet[UInt16]
) raises JobStoreError -> Tuple[String, Cond]:
    """The check the commit makes of the host's binding row (its key and the
    condition of the version read) once the rows of `host` that `read` shows let
    the job `id`, which declares the host ports `ports`, be placed there;
    otherwise the refusal, and nothing is written:

    - a `taint/<host>` row is `host_tainted` (the commit also checks it absent
      for a contained job, and puts it at its absence for a host job);
    - a binding that holds a taint is `host_tainted`; the commit checks the
      binding row at the version read, so a taint stored in between makes it
      conflict;
    - a `hostmark/<host>` row is `host_marked` (the commit checks it absent);
    - a host port of the job that a live allocation on the host holds is
      `port_taken`, naming the first.

    For the store."""
    var taint = view_get(read, keys_taint(host))
    var binding = view_get(read, keys_binding(host))
    var checked = untainted(id, host, taint^, binding^)
    if view_get(read, keys_hostmark(host)):
        raise JobStoreError.host_marked(id.copy(), host.copy())
    if len(ports) > 0:
        var held = _ports_held(read, host)
        for i in range(len(ports)):
            var port = ports.key_at(i)
            if held.contains(port):
                raise JobStoreError.port_taken(id.copy(), host.copy(), port)
    return checked^


def host_marks[
    S: Store, I: IdSource
](core: _Core[S, I]) raises JobStoreError -> OrderedMap[HostId, HostMarkRead]:
    """Every host's scale-down mark, with the version of its row, by host. A row
    this build cannot read (a later build's, one that does not parse, or one
    under a key that names no host) is left out and logged; every placement's
    transaction still finds the row and refuses the host. Raises `store`."""
    var marks = OrderedMap[HostId, HostMarkRead]()
    var rows = scan_prefix(core, String(keys_HOSTMARK))
    for i in range(len(rows)):
        var key = rows[i].key
        try:
            var found = _hostmark_at(key, rows[i].row)
            _ = marks.insert(
                found[0].copy(), HostMarkRead(found[1], rows[i].row.version.copy())
            )
        except error:
            core.say_fields(
                LogLevel.Warn,
                "a host mark this build cannot read is skipped",
                [
                    LogField(String("key"), key),
                    LogField(String("error"), String(error)),
                ],
            )
    return marks^


def read_host_mark[
    S: Store, I: IdSource
](core: _Core[S, I], host: HostId) raises JobStoreError -> Optional[
    HostMarkRead
]:
    """The scale-down mark of `host`, with the version of its row, or nothing
    when it has none. Raises `unknown_row` when a later build wrote the row,
    `corrupt` when it does not parse; `store`."""
    var key = keys_hostmark(host)
    var row = get_row(core, key)
    if not row:
        return Optional[HostMarkRead]()
    var found = _hostmark_at(key, row.value())
    return Optional[HostMarkRead](HostMarkRead(found[1], row.value().version.copy()))


def mark_host[
    S: Store, I: IdSource
](
    core: _Core[S, I], host: HostId, mark: ScaleMark, seen: Optional[Version]
) raises JobStoreError -> Bool:
    """Puts the scale-down mark `mark` on `host`, at the version `seen` (the
    version the caller read the row at, or nothing for a row it read absent):
    `True` when it was written, `False` when the row changed since, and nothing
    was written. Raises `store`."""
    var cond = Cond.absent()
    if seen:
        cond = Cond.version(seen.value())
    var txn = Txn().put(keys_hostmark(host), encode_hostmark(mark), cond)
    return write(core, txn^).is_ok()


def unmark_host[
    S: Store, I: IdSource
](core: _Core[S, I], host: HostId, at: Version) raises JobStoreError -> Bool:
    """Deletes the scale-down mark of `host` if its row is still at `at`: `True`
    when it was deleted, `False` when the row is absent or was written since,
    and nothing was deleted. Raises `store`."""
    var txn = Txn().delete(keys_hostmark(host), Cond.version(at))
    return write(core, txn^).is_ok()
