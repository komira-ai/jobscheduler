# =============================================================================
# test_binding_store.mojo: the host bindings kept in a store that servers
# share: each write conditional on the version of its row that the server last
# read or wrote, a cordon end stored on the store's clock and read on each
# server's own, a taint's commit that is refused when the row changed, and the
# rows that cannot be read as a binding.
#
# The port of crates/js-lease-server/src/agent_state_conditional_tests.rs (the
# three tests a_save_that_loses_a_version_keeps_the_row_and_writes_the_others,
# a_put_over_a_deleted_row_is_made_again_and_a_delete_over_a_rewritten_row_is_
# not_made and a_restore_is_refused_over_a_row_another_server_wrote_since_the_
# scan) and of crates/js-lease-server/src/agent_state_clock_tests.rs (the three
# tests a_cordon_end_is_stored_on_the_store_clock_and_read_on_each_servers_own,
# a_save_of_unchanged_bindings_writes_nothing_when_the_skew_moves and a_store_
# that_cannot_read_its_clock_moves_no_binding_between_the_clocks), with the
# tests of the failures of `fetch`, `commit_taint` and `restore`, and of a host
# a server still serves.
#
# Differences from the Rust tests: two binding stores over one `Under` store
# stand for two servers, a server's clock is a `ManualClock` a test advances,
# and a write of another server is `commit_one` of the change the other store
# worked out; the store's clock is set by the clock the store was opened on.
#
# Catches a save that puts at any version, which erases the taint the other
# server stored, and one that gives up the whole save for one lost row; a
# delete at any version, which takes a binding another server now serves; a
# restore at any version, which puts the job taints' bindings over a taint
# another server stored; a cordon end stored as one server's clock reads, read
# back without moving it onto the reader's clock, or put on the store's clock
# by a reading that failed; a save that rewrites every cordoned binding at each
# tick; a taint another server stored that a clear overwrites; a row that
# cannot be read as a binding that is taken for none.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from json import JsonValue, parse_json_bytes
from js_jobs_suite.hooks import Hook
from js_jobs_suite.shared import Shared
from js_registry import Binding
from js_registry.credential import Credential
from js_registry.ordered import OrderedMap
from js_server_passes.binding_store import BindingStore, Change, HostServed, NoneServed, commit_one
from js_server_passes.binding_value import ExtraField, key_of, stored_value
from js_server_passes.testing_rig import Under
from js_state import Cond, Flaw, Revision, StoreError, Txn
from js_state_conformance import FakeBackend
from js_types import HostId
from js_wire import Taint

comptime _Keeper = BindingStore[Under, ManualClock]

comptime _STORE_MS: UInt64 = 10_000_000
comptime _LEFT_MS: UInt64 = 60_000
comptime _MS: UInt64 = 1_000_000


struct _Served(HostServed, Copyable, Movable):
    """Every host is served by another server."""

    def __init__(out self):
        pass

    def served(self, host: HostId) -> Bool:
        return True


def _shared(store_ms: UInt64) raises -> ArcPointer[Under]:
    """A store shared by servers, its clock at `store_ms` milliseconds."""
    var clock = ManualClock(store_ms * _MS)
    return ArcPointer[Under](Under(Shared[FakeBackend.S](FakeBackend(Flaw.NONE).open(clock))))


def _server(store: ArcPointer[Under], ms: UInt64 = 0) raises -> _Keeper:
    """A server over `store`, its clock at `ms` milliseconds, which reads the
    rows the store holds."""
    return _Keeper.in_store(store.copy(), ManualClock(ms * _MS))


def _host(name: String = "host-a") raises -> HostId:
    return HostId.new(name)


def _bound(token: String, taint: Bool = False) -> Binding:
    """The binding to `token`, tainted when `taint`."""
    var held = Optional[Taint]()
    if taint:
        held = Optional[Taint](Taint(String("residue"), None, None))
    return Binding(Credential.of_token(token), None).with_taint(held^)


def _cordoned(until_ms: UInt64) -> Binding:
    return Binding(Credential.of_token("token-a"), None).with_cordon(Optional[UInt64](until_ms))


def _stored_taint(store: ArcPointer[Under]) raises -> Optional[String]:
    """The reason of the taint the store's row of `host-a` holds."""
    var found = store[].get(String("hosts/binding/host-a"))
    var value = parse_json_bytes(found.value().value)
    if not value.has("taint_reason"):
        return Optional[String]()
    return Optional[String](value.get("taint_reason").as_string())


def _stored_end(store: ArcPointer[Under]) raises -> Optional[UInt64]:
    """The `cordon_until_ms` the store's row of `host-a` holds."""
    var found = store[].get(String("hosts/binding/host-a"))
    var value = parse_json_bytes(found.value().value)
    if not value.has("cordon_until_ms"):
        return Optional[UInt64]()
    return Optional[UInt64](value.get("cordon_until_ms").as_uint64())


def _store_ms(store: ArcPointer[Under]) raises -> UInt64:
    return store[].now().ns // _MS


def _one(name: String, binding: Binding) raises -> OrderedMap[HostId, Binding]:
    var out = OrderedMap[HostId, Binding]()
    out.insert(_host(name), binding.copy())
    return out^


def _commit(mut keeper: _Keeper, store: ArcPointer[Under], change: Change) raises:
    """Commits `change` as another server does, and holds it."""
    var revision = commit_one(store[], change.writes[0])
    keeper.applied(change, Optional[Revision](revision))


def test_a_cordon_end_is_stored_on_the_store_clock_and_read_on_each_servers_own() raises:
    """A server whose clock is 6 000 s behind the store's commits a binding with
    a minute left, and the row holds the store's clock plus that minute; a second
    server, 3 000 s behind, reads the minute left on its own clock at its start
    and by key; and the save of a renewed cordon, made after the first server's
    clock was stepped an hour on, stores the store's time again."""
    var store = _shared(_STORE_MS)
    var first_clock = ManualClock(4_000_000 * _MS)
    var a = _Keeper.in_store(store.copy(), first_clock.copy())
    var change = a.change(_host(), _cordoned(4_000_000 + _LEFT_MS))
    var revision = commit_one(store[], change.writes[0])
    a.applied(change, Optional[Revision](revision))
    assert_equal(_stored_end(store).value(), _STORE_MS + _LEFT_MS)

    var left = _STORE_MS + _LEFT_MS - _store_ms(store)
    var b = _server(store, 7_000_000)
    assert_equal(b.written.bindings.get(_host()).value().cordon_until_ms().value(), 7_000_000 + left)
    var by_key = b.stored(_host()).value().copy()
    assert_equal(by_key.cordon_until_ms().value(), 7_000_000 + left)

    first_clock.advance_ns(3_600_000 * _MS)
    var renewed = _cordoned(4_000_000 + 3_600_000 + 2 * _LEFT_MS)
    var saved_at = _store_ms(store)
    _ = a.save(_one("host-a", renewed), NoneServed())
    assert_equal(_stored_end(store).value(), saved_at + 2 * _LEFT_MS)


def test_a_save_of_unchanged_bindings_writes_nothing_when_the_skew_moves() raises:
    """The bindings held are compared on the server's clock, so a skew read
    again at each save does not rewrite a cordoned binding."""
    var store = _shared(_STORE_MS)
    var clock = ManualClock(4_000_000 * _MS)
    var a = _Keeper.in_store(store.copy(), clock.copy())
    assert_equal(len(a.written.bindings), 0)
    var bindings = _one("host-a", _cordoned(4_000_000 + _LEFT_MS))
    _ = a.save(bindings, NoneServed())
    var txns = store[].commit_stats().txns
    clock.advance_ns(250 * _MS)
    _ = a.save(bindings, NoneServed())
    assert_equal(store[].commit_stats().txns, txns)


def test_a_store_that_cannot_read_its_clock_moves_no_binding_between_the_clocks() raises:
    """A store that cannot read its clock refuses the start's read, a read by
    key, a measure and a save, and writes nothing; once the clock reads again the
    save writes."""
    var store = _shared(_STORE_MS)
    var clock = ManualClock(4_000_000 * _MS)
    var a = _Keeper.in_store(store.copy(), clock.copy())
    var stopped = StoreError.disconnected("the database is stopped")
    store[].fail_with(stopped.copy())
    store[].fail_clock(True)
    var before = len(store[].scan_prefix(""))

    var started = String()
    try:
        _ = _Keeper.in_store(store.copy(), clock.copy())
    except e:
        started = e.message.copy()
    assert_equal(started, String(stopped))
    var refused = 0
    try:
        _ = a.stored(_host())
    except:
        refused += 1
    try:
        a.measure()
    except:
        refused += 1
    try:
        _ = a.save(_one("host-a", _cordoned(4_000_000 + _LEFT_MS)), NoneServed())
    except:
        refused += 1
    assert_equal(refused, 3)
    assert_equal(len(store[].scan_prefix("")), before)

    store[].fail_clock(False)
    var saved_at = _store_ms(store)
    _ = a.save(_one("host-a", _cordoned(4_000_000 + _LEFT_MS)), NoneServed())
    assert_equal(_stored_end(store).value(), saved_at + _LEFT_MS)


def test_a_save_that_loses_a_version_keeps_the_row_and_writes_the_others() raises:
    """A save that loses the version of a row (another server wrote it since
    this one read it) writes nothing for that host, answers the binding the row
    holds, and writes the host's next binding at the version it then read; the
    host's neighbour, saved with it, is written all the same."""
    var store = _shared(0)
    var a = _server(store)
    var b = _server(store)
    var other = _host("host-b")
    var both = OrderedMap[HostId, Binding]()
    both.insert(_host(), _bound("a"))
    both.insert(other.copy(), _bound("b"))
    assert_equal(len(a.save(both, NoneServed())), 0)

    # The other server stores a taint in the row this server wrote.
    _ = b.stored(_host())
    var change = b.change(_host(), _bound("a", True))
    _commit(b, store, change)
    assert_equal(_stored_taint(store).value(), "residue")

    var changed = OrderedMap[HostId, Binding]()
    changed.insert(_host(), _bound("a").with_cordon(Optional[UInt64](9_000)))
    changed.insert(other.copy(), _bound("c"))
    var lost = a.save(changed, NoneServed())
    assert_equal(len(lost), 1)
    assert_true(lost[0][0] == _host(), "the host that lost")
    assert_true(Bool(lost[0][1].taint()), "the binding the row holds")
    assert_equal(_stored_taint(store).value(), "residue")
    var neighbour = parse_json_bytes(store[].get(String("hosts/binding/host-b")).value().value)
    assert_equal(neighbour.get("credential").as_string(), Credential.of_token("c").to_hex())

    var again = OrderedMap[HostId, Binding]()
    again.insert(_host(), _bound("a", True).with_cordon(Optional[UInt64](9_000)))
    again.insert(other^, _bound("c"))
    assert_equal(len(a.save(again, NoneServed())), 0)
    assert_true(Bool(_stored_end(store)), "the cordon is written at the version read")
    assert_equal(_stored_taint(store).value(), "residue")


def test_a_put_over_a_deleted_row_is_made_again_and_a_delete_over_a_rewritten_row_is_not_made() raises:
    """A put that loses its version to another server's delete of the row reads
    it absent and is written at `Cond.absent()` by the next save; a delete that
    loses its version (another server wrote the row of a host this registry let
    go of) leaves that row and stops holding the host."""
    var store = _shared(0)
    var a = _server(store)
    _ = a.save(_one("host-a", _bound("a")), NoneServed())
    _ = _ = store[].inner()[].txn(Txn().delete(String("hosts/binding/host-a"), Cond.any()))
    var cordoned = _one("host-a", _bound("a").with_cordon(Optional[UInt64](9_000)))
    assert_equal(len(a.save(cordoned, NoneServed())), 0)
    assert_false(Bool(store[].get(String("hosts/binding/host-a"))), "the put lost")
    assert_equal(len(a.save(cordoned, NoneServed())), 0)
    assert_true(Bool(store[].get(String("hosts/binding/host-a"))), "and is made again")

    # Another server rewrites the row; this registry lets the host go.
    var b = _server(store)
    _ = b.stored(_host())
    var change = b.change(_host(), _bound("a", True))
    _commit(b, store, change)
    var lost = a.save(OrderedMap[HostId, Binding](), NoneServed())
    assert_equal(len(lost), 1)
    assert_equal(_stored_taint(store).value(), "residue")
    var commits = store[].commit_stats().txns
    assert_equal(len(a.save(OrderedMap[HostId, Binding](), NoneServed())), 0)
    assert_equal(store[].commit_stats().txns, commits)


def test_a_host_a_server_still_serves_keeps_its_row() raises:
    """A host this registry let go of that a server still serves keeps its row
    and is no longer held: nothing is written for it."""
    var store = _shared(0)
    var a = _server(store)
    _ = a.save(_one("host-a", _bound("a")), NoneServed())
    var commits = store[].commit_stats().txns
    assert_equal(len(a.save(OrderedMap[HostId, Binding](), _Served())), 0)
    assert_equal(store[].commit_stats().txns, commits)
    assert_true(Bool(store[].get(String("hosts/binding/host-a"))), "the row stays")
    assert_equal(len(a.written.held), 0)


def test_a_save_deletes_the_row_of_a_host_the_registry_let_go_of() raises:
    """A host the registry held and let go of has its row deleted, and a later
    save writes nothing for it."""
    var store = _shared(0)
    var a = _server(store)
    _ = a.save(_one("host-a", _bound("a")), NoneServed())
    assert_equal(len(a.save(OrderedMap[HostId, Binding](), NoneServed())), 0)
    assert_false(Bool(store[].get(String("hosts/binding/host-a"))), "the row is deleted")


def test_a_restore_is_refused_over_a_row_another_server_wrote_since_the_scan() raises:
    """A start's restore writes each binding at the version the start read and
    is refused, writing nothing, when another server wrote one of the rows
    since."""
    var store = _shared(0)
    var first = _server(store)
    _ = first.save(_one("host-a", _bound("a")), NoneServed())
    var starting = _server(store)
    var rival = _server(store)
    _ = rival.stored(_host())
    var change = rival.change(_host(), _bound("a", True))
    _commit(rival, store, change)

    var restored = _one("host-a", _bound("a").with_cordon(Optional[UInt64](9_000)))
    var refused = String()
    try:
        starting.restore(restored)
    except e:
        refused = e.message.copy()
        assert_true(Bool(e.refused_key), "the key is named")
    assert_true("refused" in refused, refused)
    assert_equal(_stored_taint(store).value(), "residue")


def test_a_restore_writes_the_bindings_that_differ_in_one_transaction() raises:
    """A restore puts only the bindings that differ from what the store holds,
    in one transaction, at the versions the start read; a second restore of the
    same bindings writes nothing; a store that fails the commit refuses it."""
    var store = _shared(0)
    var first = _server(store)
    var both = OrderedMap[HostId, Binding]()
    both.insert(_host(), _bound("a"))
    both.insert(_host("host-b"), _bound("b"))
    _ = first.save(both, NoneServed())
    var starting = _server(store)
    var restored = OrderedMap[HostId, Binding]()
    restored.insert(_host(), _bound("a", True))
    restored.insert(_host("host-b"), _bound("b"))
    var commits = store[].commit_stats().txns
    starting.restore(restored)
    assert_equal(store[].commit_stats().txns, commits + 1)
    assert_equal(_stored_taint(store).value(), "residue")
    starting.restore(restored)
    assert_equal(store[].commit_stats().txns, commits + 1)

    restored.insert(_host("host-b"), _bound("b", True))
    store[].fail_next()
    var failed = False
    try:
        starting.restore(restored)
    except:
        failed = True
    assert_true(failed, "the failed commit refuses the restore")


def test_a_row_that_cannot_be_read_as_a_binding_is_refused() raises:
    """A row that is not a binding refuses the start's read, a read by key and a
    taint's commit, naming the key and nothing of the value; a store that cannot
    be read refuses a read by key."""
    var store = _shared(0)
    var bad = String('{"version":1,"credential":"abc"}')
    _ = store[].inner()[].txn(Txn().put(key_of(_host()), bad, Cond.any()))
    var started = String()
    try:
        _ = _Keeper.in_store(store.copy(), ManualClock())
    except e:
        started = e.message.copy()
    assert_equal(started, "hosts/binding/host-a: a credential is not 64 lower-case hex digits")

    var good = _shared(0)
    var keeper = _server(good)
    _ = good[].inner()[].txn(Txn().put(key_of(_host()), bad, Cond.any()))
    var by_key = String()
    var host = _host()
    try:
        _ = keeper.stored(host)
    except e:
        by_key = e.message.copy()
    assert_equal(by_key, "hosts/binding/host-a: a credential is not 64 lower-case hex digits")

    good[].fail_read_after(0)
    var unread = String()
    try:
        _ = keeper.stored(host)
    except e:
        unread = e.message.copy()
    assert_true("injected" in unread, unread)


def test_a_row_the_store_loses_is_put_again_and_a_row_with_unknown_fields_keeps_them() raises:
    """A host read by key that another server dropped is held as not stored, so
    the next save puts it again; the fields of a row this build does not know
    are written back with the binding."""
    var store = _shared(0)
    var a = _server(store)
    var bound = _bound("a")
    var kept = List[ExtraField]()
    var written = stored_value(bound, kept)
    var text = parse_json_bytes(written)
    text.set_member("note", JsonValue.from_string(String("x")))
    var bytes = List[UInt8]()
    bytes.extend(Span(text.serialize().as_bytes()))
    _ = store[].inner()[].txn(Txn().put(key_of(_host()), bytes^, Cond.any()))
    var seen = a.stored(_host())
    assert_true(Bool(seen), "the row is read")
    var change = a.change(_host(), _bound("a", True))
    _commit(a, store, change)
    var value = parse_json_bytes(store[].get(String("hosts/binding/host-a")).value().value)
    assert_equal(value.get("note").as_string(), "x")
    assert_equal(value.get("taint_reason").as_string(), "residue")

    _ = store[].inner()[].txn(Txn().delete(key_of(_host()), Cond.any()))
    assert_false(Bool(a.stored(_host())), "the row is gone")
    assert_false(Bool(a.written.bindings.get(_host())), "and is not held as stored")


def test_a_taint_commit_is_refused_over_another_taint_a_missing_row_or_a_lost_version() raises:
    """A taint's commit writes nothing when the store holds the binding with
    the taint already; it fails when the row is gone, cannot be read, is not a
    binding, holds another taint than the one expected, when the store fails the
    commit, and when another server wrote the row between the read and the
    commit."""
    var store = _shared(0)
    var a = _server(store)
    _ = a.save(_one("host-a", _bound("a")), NoneServed())
    var same = a.change(_host(), _bound("a"))
    assert_equal(len(same.writes), 0)
    assert_false(Bool(a.commit_taint(same, None)), "nothing to commit")

    var change = a.change(_host(), _bound("a", True))
    assert_equal(len(change.writes), 1)
    var revision = a.commit_taint(change, None)
    assert_true(Bool(revision), "the taint is committed")
    a.applied(change, revision)
    assert_equal(_stored_taint(store).value(), "residue")

    var held = Optional[Taint](Taint(String("residue"), None, None))
    var cleared = a.change(_host(), _bound("a"))
    var other = Optional[Taint](Taint(String("other"), None, None))
    var said = String()
    try:
        _ = a.commit_taint(cleared, other)
    except e:
        said = e.message.copy()
    assert_true("holds another taint than this server's" in said, said)
    try:
        _ = a.commit_taint(cleared, None)
    except e:
        said = e.message.copy()
    assert_true("holds another taint than this server's" in said, said)

    store[].fail_next()
    var failed = String()
    try:
        _ = a.commit_taint(cleared, held.copy())
    except e:
        failed = e.message.copy()
    assert_true("injected" in failed, failed)

    store[].fail_read_after(0)
    var unread = String()
    try:
        _ = a.commit_taint(cleared, held.copy())
    except e:
        unread = e.message.copy()
    assert_true("injected" in unread, unread)

    # Another server writes the row between the read and the commit.
    var rewritten = stored_value(_bound("a", True).with_cordon(Optional[UInt64](5)), List[ExtraField]())
    store[].before_next(Hook.put(key_of(_host()), rewritten^))
    var lost = String()
    var named = False
    try:
        _ = a.commit_taint(cleared, held.copy())
    except e:
        lost = e.message.copy()
        named = Bool(e.refused_key)
    assert_true(named, "the lost version names the key")
    assert_true("the store refused the write of" in lost, lost)

    var gone = a.change(_host("host-z"), _bound("z", True))
    var absent = String()
    try:
        _ = a.commit_taint(gone, None)
    except e:
        absent = e.message.copy()
    assert_equal(absent, "hosts/binding/host-z is not in the store")

    var bad = String('{"version":1,"credential":"abc"}')
    _ = store[].inner()[].txn(Txn().put(key_of(_host("host-z")), bad, Cond.any()))
    var unreadable = String()
    try:
        _ = a.commit_taint(gone, None)
    except e:
        unreadable = e.message.copy()
    assert_equal(unreadable, "a credential is not 64 lower-case hex digits")


def main() raises:
    test_a_cordon_end_is_stored_on_the_store_clock_and_read_on_each_servers_own()
    test_a_save_of_unchanged_bindings_writes_nothing_when_the_skew_moves()
    test_a_store_that_cannot_read_its_clock_moves_no_binding_between_the_clocks()
    test_a_save_that_loses_a_version_keeps_the_row_and_writes_the_others()
    test_a_put_over_a_deleted_row_is_made_again_and_a_delete_over_a_rewritten_row_is_not_made()
    test_a_host_a_server_still_serves_keeps_its_row()
    test_a_save_deletes_the_row_of_a_host_the_registry_let_go_of()
    test_a_restore_is_refused_over_a_row_another_server_wrote_since_the_scan()
    test_a_restore_writes_the_bindings_that_differ_in_one_transaction()
    test_a_row_that_cannot_be_read_as_a_binding_is_refused()
    test_a_row_the_store_loses_is_put_again_and_a_row_with_unknown_fields_keeps_them()
    test_a_taint_commit_is_refused_over_another_taint_a_missing_row_or_a_lost_version()
    print("test_binding_store: PASS")
