# =============================================================================
# cordons.mojo: the cordon table of the job store.
#
# The port of crates/js-jobs/src/suite/cordons.rs: `cordon_host` places,
# renews, extends and takes over a cordon by the rule of `js_types.cordon` and
# writes nothing when the cordon is another holder's, `uncordon_host` lifts by
# the same rule, a cordon lapses with the store's clock, a request that races
# another is a conflict, a row that cannot be read is refused, `cordons` lists
# the cordons in force and `restore_cordon` never overwrites one; and a
# placement of every kind commits nothing on a cordoned host and commits once
# the cordon has lapsed or been lifted.
#
# Differences from the Rust code:
# - A `Duration` is a `UInt64` of nanoseconds (`secs` of fixtures.mojo is
#   `Duration::from_secs`); `Cordon<Duration>` is `Cordon[UInt64]`.
# - Rust compares `Result`s with `assert_eq!`; the operations here answer a
#   private `Answer` (the value rendered as text, or the `JobStoreError`), and
#   `same` compares two of them, so a failed assertion shows both sides. A value
#   is compared by its rendering, a refusal by `JobStoreError`'s own equality.
# - The closures given to `before_next` are `Hook` values (hooks.mojo); the
#   second writer they commit on is opened when they run, so no check builds
#   `rig.other()`.
# - An error that a helper of the harness raises (Rust's `expect`) reaches the
#   caller of a check as `"<check name>: <text>"`.
# - `Duration::MAX` (a cordon row with no expiry) is `UInt64.MAX` nanoseconds.
# =============================================================================

from js_jobs._ordered import OrderedMap
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import LATER_FORMAT
from js_jobs.codec.host_fields import encode_cordon
from js_jobs.error import JobStoreError
from js_jobs.keys import CORDONS_RESTORED
from js_jobs.keys import cordon as cordon_key
from js_state import StoreTime, Versioned
from js_state_conformance import Backend
from js_types import CordonHolder, HostId
from js_types.cordon import Asker, Cordon

from .common_marks import now
from .common_whole import injected
from .cordons_support import (
    Answer,
    by,
    cordon_by,
    cordon_host,
    cordon_of,
    cordons_len,
    cordons_of,
    count,
    expect_ok,
    holder,
    lifted,
    none_in_force,
    one,
    only,
    place,
    place_claimed,
    place_with,
    restore,
    restore_all,
    same,
    show_map,
    still_queued,
    uncordon_host,
    want_lift,
    want_write,
    written,
    yes,
    named,
)
from .fixtures import host, secs
from .harness import rig as make_rig
from .hooks import Hook
from .say import check, expect_eq, expect_ne, expect_opt_eq


# ---- the checks ---------------------------------------------------------------


def _placed_and_renewed[B: Backend](backend: B, name: String) raises:
    var rig = make_rig(backend)
    var a = host("host-a")
    var key = cordon_key(a)
    var before = written(rig)
    var opened = now(rig)
    same(
        cordon_host(rig, a, secs(100), by("req-1")),
        want_write(cordon_by(100, "req-1"), False),
        name,
        "a cordon with none in force",
    )
    expect_ne(
        written(rig),
        before,
        name,
        "the cordon did not move the written mark",
    )
    var row = rig.raw(key)
    check(row is not None, name, "the cordon is a row")
    expect_opt_eq[StoreTime](
        row.value().expires_at,
        Optional[StoreTime](opened.saturating_add(secs(100))),
        name,
        "the row does not expire with the cordon",
    )
    rig.clock.advance_ns(secs(30))
    same(
        cordon_host(rig, a, secs(50), by("req-1")),
        want_write(cordon_by(70, "req-1"), True),
        name,
        "a renewal shorter than the time left shortened it",
    )
    same(
        cordon_host(rig, a, secs(200), by("req-1")),
        want_write(cordon_by(200, "req-1"), True),
        name,
        "the holder's renewal did not extend it",
    )
    same(
        cordon_host(rig, a, secs(10), Asker.Unnamed()),
        want_write(cordon_by(200, "req-1"), True),
        name,
        "a request that names no holder and does not extend it changed the holder",
    )
    same(
        cordon_host(rig, a, secs(500), Asker.Unnamed()),
        want_write(cordon_of(500), True),
        name,
        "a request that names no holder extended it and left it the holder's",
    )
    same(
        cordons_of(rig),
        only(a, cordon_of(500)),
        name,
        "the row does not hold the cordon in force",
    )


def a_cordon_is_placed_and_renewed_by_its_holder[B: Backend](backend: B) raises:
    """A cordon is placed with the holder it names and a row that expires with
    it, a request of the holder renews it, a request that names none extends it
    and leaves its holder, neither shortens it, and every write moves the
    written mark."""
    var name = String("a_cordon_is_placed_and_renewed_by_its_holder")
    try:
        _placed_and_renewed(backend, name)
    except e:
        raise named(name, String(e))


def _left_as_it_was[B: Backend](backend: B, name: String) raises:
    var rig = make_rig(backend)
    var a = host("host-a")
    expect_ok(cordon_host(rig, a, secs(100), by("req-1")), "cordons")
    rig.clock.advance_ns(secs(10))
    var row = rig.raw(cordon_key(a))
    var commits = rig.store[].commit_stats().txns
    var mark = written(rig)
    same(
        cordon_host(rig, a, secs(1000), by("req-2")),
        want_write(cordon_by(90, "req-1"), True, True),
        name,
        "the answer",
    )
    expect_opt_eq[Versioned](
        rig.raw(cordon_key(a)),
        row,
        name,
        "the row, its version or its expiry changed",
    )
    expect_eq(
        rig.store[].commit_stats().txns,
        commits,
        name,
        "a request that changes nothing made a commit",
    )
    expect_eq(written(rig), mark, name, "the written mark moved")


def another_holders_cordon_is_left_as_it_was[B: Backend](backend: B) raises:
    """A request of another holder changes nothing: the row, its version and
    its expiry stay, no commit is made and the written mark does not move; the
    answer says the cordon is held by another and gives it with the time it has
    left."""
    var name = String("another_holders_cordon_is_left_as_it_was")
    try:
        _left_as_it_was(backend, name)
    except e:
        raise named(name, String(e))


def _take_over[B: Backend](backend: B, name: String) raises:
    var rig = make_rig(backend)
    var a = host("host-a")
    var b = host("host-b")
    expect_ok(cordon_host(rig, a, secs(100), by("req-1")), "cordons")
    same(
        cordon_host(rig, a, secs(40), Asker.TakeOver(holder("req-2"))),
        want_write(cordon_by(100, "req-2"), True),
        name,
        "a take-over",
    )
    same(
        cordon_host(rig, a, secs(10), by("req-1")),
        want_write(cordon_by(100, "req-2"), True, True),
        name,
        "the earlier holder still renews",
    )
    same(
        cordon_host(rig, b, secs(60), Asker.Unnamed()),
        want_write(cordon_of(60), False),
        name,
        "an unnamed cordon",
    )
    same(
        cordon_host(rig, b, secs(10), by("req-3")),
        want_write(cordon_of(60), True, True),
        name,
        "a holder renewed a cordon that has none",
    )


def a_take_over_makes_the_cordon_the_askers[B: Backend](backend: B) raises:
    """A take-over makes the cordon the asker's and extends it as a renewal
    does, and a cordon that no request named a holder for has none, whoever
    asks to renew it."""
    var name = String("a_take_over_makes_the_cordon_the_askers")
    try:
        _take_over(backend, name)
    except e:
        raise named(name, String(e))


def _lapses[B: Backend](backend: B, name: String) raises:
    var rig = make_rig(backend)
    var a = host("host-a")
    expect_ok(cordon_host(rig, a, secs(60), by("req-1")), "cordons")
    rig.clock.advance_ns(secs(59))
    same(cordons_len(rig), count(1), name, "a cordon with a second left was gone")
    rig.clock.advance_ns(secs(1))
    same(cordons_of(rig), none_in_force(), name, "listed")
    check(rig.raw(cordon_key(a)) is None, name, "the row is still read")
    same(
        uncordon_host(rig, a, Optional[CordonHolder]()),
        want_lift(False, False, Optional[Cordon[UInt64]]()),
        name,
        "a lift of a lapsed cordon",
    )
    same(
        cordon_host(rig, a, secs(30), by("req-2")),
        want_write(cordon_by(30, "req-2"), False),
        name,
        "another holder's request after the lapse",
    )


def a_cordon_lapses_with_the_store_clock[B: Backend](backend: B) raises:
    """A cordon lapses when the store's clock reaches its end: the row is gone,
    no cordon is listed, a request places a new one (`already` false) and a
    lift finds nothing."""
    var name = String("a_cordon_lapses_with_the_store_clock")
    try:
        _lapses(backend, name)
    except e:
        raise named(name, String(e))


def _lift_rule[B: Backend](backend: B, name: String) raises:
    var rig = make_rig(backend)
    var a = host("host-a")
    var nobody = Optional[CordonHolder]()
    var commits = rig.store[].commit_stats().txns
    same(
        uncordon_host(rig, a, Optional[CordonHolder](holder("req-1"))),
        want_lift(False, False, Optional[Cordon[UInt64]]()),
        name,
        "a lift with no cordon",
    )
    expect_eq(
        rig.store[].commit_stats().txns,
        commits,
        name,
        "a lift of nothing made a commit",
    )
    expect_ok(cordon_host(rig, a, secs(100), by("req-1")), "cordons")
    var row = rig.raw(cordon_key(a))
    same(
        uncordon_host(rig, a, Optional[CordonHolder](holder("req-2"))),
        want_lift(False, True, Optional[Cordon[UInt64]](cordon_by(100, "req-1"))),
        name,
        "another holder's lift",
    )
    expect_opt_eq[Versioned](rig.raw(cordon_key(a)), row, name, "the lift wrote")
    var before = written(rig)
    same(
        uncordon_host(rig, a, Optional[CordonHolder](holder("req-1"))),
        want_lift(True, False, Optional[Cordon[UInt64]]()),
        name,
        "the holder's lift",
    )
    expect_ne(
        written(rig),
        before,
        name,
        "the lift did not move the written mark",
    )
    check(rig.raw(cordon_key(a)) is None, name, "the row stayed")
    expect_ok(cordon_host(rig, a, secs(100), by("req-1")), "cordons")
    same(lifted(rig, a, nobody), yes(True), name, "a lift that names no holder")
    same(cordons_of(rig), none_in_force(), name, "left")


def a_lift_ends_a_cordon_by_the_rule[B: Backend](backend: B) raises:
    """A lift ends a cordon by the rule: one that names no holder ends any, one
    that names the holder ends its cordon, one that names another leaves it and
    says so, and a lift with none in force writes nothing."""
    var name = String("a_lift_ends_a_cordon_by_the_rule")
    try:
        _lift_rule(backend, name)
    except e:
        raise named(name, String(e))


def _races_or_fails[B: Backend](backend: B, name: String) raises:
    var rig = make_rig(backend)
    var a = host("host-a")
    var nobody = Optional[CordonHolder]()
    var conflict = JobStoreError.cordon_conflict(a)
    rig.store[].before_next(Hook.cordon_host(a, secs(10), by("req-2")))
    same(
        cordon_host(rig, a, secs(100), by("req-1")),
        Answer.err(conflict.copy()),
        name,
        "a cordon over a row written since its read",
    )
    same(
        cordons_of(rig),
        only(a, cordon_by(10, "req-2")),
        name,
        "the lost cordon wrote",
    )
    rig.store[].before_next(Hook.cordon_host(a, secs(500), Asker.Unnamed()))
    same(
        cordon_host(rig, a, secs(20), by("req-2")),
        Answer.err(conflict.copy()),
        name,
        "a renewal over a row written since its read",
    )
    rig.store[].before_next(Hook.cordon_host(a, secs(900), Asker.Unnamed()))
    same(
        uncordon_host(rig, a, nobody),
        Answer.err(conflict.copy()),
        name,
        "a lift over a row written since its read",
    )
    same(cordons_len(rig), count(1), name, "the lost lift deleted")
    rig.store[].before_next(Hook.uncordon_host(a))
    same(
        uncordon_host(rig, a, nobody),
        Answer.err(conflict^),
        name,
        "a lift of a row another lifted",
    )

    rig.store[].fail_next()
    same(
        cordon_host(rig, a, secs(5), Asker.Unnamed()),
        Answer.err(injected()),
        name,
        "a failed cordon",
    )
    expect_ok(cordon_host(rig, a, secs(5), Asker.Unnamed()), "cordons")
    rig.store[].fail_next()
    same(
        uncordon_host(rig, a, nobody),
        Answer.err(injected()),
        name,
        "a failed lift",
    )
    rig.store[].fail_next()
    same(
        restore(rig, a, cordon_of(5)),
        Answer.err(injected()),
        name,
        "a failed restore",
    )
    rig.store[].fail_read_after(0)
    same(
        cordon_host(rig, a, secs(5), Asker.Unnamed()),
        Answer.err(injected()),
        name,
        "a failed read",
    )
    same(cordons_len(rig), count(1), name, "the failures changed the cordon")


def a_cordon_request_that_races_or_fails_writes_nothing[
    B: Backend
](backend: B) raises:
    """A cordon, a lift or a restore that loses to a write of the row is a
    conflict that writes nothing, and a commit the store fails is the store's
    error, for each."""
    var name = String("a_cordon_request_that_races_or_fails_writes_nothing")
    try:
        _races_or_fails(backend, name)
    except e:
        raise named(name, String(e))


def _unreadable[B: Backend](backend: B, name: String) raises:
    var rig = make_rig(backend)
    var a = host("host-a")
    var key = cordon_key(a)
    var nobody = Optional[CordonHolder]()
    rig.put_raw(key, one(0))
    same(
        cordon_host(rig, a, secs(5), Asker.Unnamed()),
        Answer.err(JobStoreError.corrupt(key, DecodeError.bad_format())),
        name,
        "a row that does not parse",
    )
    same(
        uncordon_host(rig, a, nobody),
        Answer.err(JobStoreError.corrupt(key, DecodeError.bad_format())),
        name,
        "a lift over a row that does not parse",
    )
    rig.put_raw(key, one(LATER_FORMAT))
    same(
        cordon_host(rig, a, secs(5), Asker.Unnamed()),
        Answer.err(JobStoreError.unknown_row(key)),
        name,
        "a later build's row",
    )
    var no_expiry: List[UInt8]
    try:
        no_expiry = encode_cordon(Optional[CordonHolder]())
    except e:
        raise Error("encodes: " + String(e))
    rig.put_raw(key, no_expiry)
    same(
        cordon_host(rig, a, secs(5), Asker.Unnamed()),
        Answer.err(JobStoreError.corrupt(key, DecodeError.missing(0))),
        name,
        "a live row with no expiry",
    )
    var for_ever = Cordon[UInt64](until=UInt64.MAX, holder=Optional[CordonHolder]())
    same(
        cordons_of(rig),
        only(a, for_ever),
        name,
        "the list over a row with no expiry keeps the host out",
    )
    var kept = rig.raw(key)
    check(
        kept is not None and kept.value().value == no_expiry,
        name,
        "a refused request wrote",
    )
    var unread = List[List[UInt8]]()
    unread.append(one(0))
    unread.append(one(LATER_FORMAT))
    for i in range(len(unread)):
        rig.put_raw(key, unread[i])
        same(
            cordons_of(rig),
            only(a, for_ever),
            name,
            "the list over a row it cannot read keeps the host out",
        )
    rig.delete_raw(key)
    var stray = String("cordon/not a host")
    rig.put_raw(stray, one(LATER_FORMAT))
    same(
        cordons_of(rig),
        none_in_force(),
        name,
        "a row under a key that names no host is no host's cordon",
    )


def a_cordon_row_that_cannot_be_read_is_refused_and_kept_in_force[
    B: Backend
](backend: B) raises:
    """A cordon row that does not parse, that a later build wrote, or that is
    live with no expiry is refused by a cordon and a lift of its host, and
    nothing is written over it; the list of cordons keeps such a host out of
    placement (for ever for a row with no expiry), and passes over a key that
    names no host, so one row it cannot read stops no other host's
    placement."""
    var name = String("a_cordon_row_that_cannot_be_read_is_refused_and_kept_in_force")
    try:
        _unreadable(backend, name)
    except e:
        raise named(name, String(e))


def _restore_once[B: Backend](backend: B, name: String) raises:
    var rig = make_rig(backend)
    var a = host("host-a")
    var b = host("host-b")
    same(cordons_of(rig), none_in_force(), name, "empty")
    var mark = written(rig)
    same(
        restore(rig, a, cordon_by(100, "req-1")),
        yes(True),
        name,
        "a restore with none in force",
    )
    expect_ne(
        written(rig),
        mark,
        name,
        "the restore did not move the written mark",
    )
    same(
        restore(rig, b, cordon_of(30)),
        yes(True),
        name,
        "a cordon with no holder",
    )
    var row = rig.raw(cordon_key(a))
    same(
        restore(rig, a, cordon_by(900, "req-9")),
        yes(False),
        name,
        "a restore over a cordon in force",
    )
    expect_opt_eq[Versioned](rig.raw(cordon_key(a)), row, name, "it overwrote")
    var both = OrderedMap[HostId, Cordon[UInt64]]()
    _ = both.insert(a.copy(), cordon_by(100, "req-1"))
    _ = both.insert(b.copy(), cordon_of(30))
    same(cordons_of(rig), Answer.ok(show_map(both)), name, "the list")
    rig.clock.advance_ns(secs(40))
    same(
        cordons_of(rig),
        only(a, cordon_by(60, "req-1")),
        name,
        "a lapsed cordon was listed",
    )
    same(
        restore(rig, b, cordon_by(10, "req-2")),
        yes(True),
        name,
        "a restore after the lapse",
    )


def restore_cordon_writes_once_and_never_overwrites[B: Backend](backend: B) raises:
    """`cordons` lists the live rows by host with the time each has left, and
    none that lapsed; `restore_cordon` writes a cordon for the time it has left
    when none is in force, answers `false` and leaves the cordon in force
    otherwise, and writes again once the cordon has lapsed."""
    var name = String("restore_cordon_writes_once_and_never_overwrites")
    try:
        _restore_once(backend, name)
    except e:
        raise named(name, String(e))


def _restore_bindings[B: Backend](backend: B, name: String) raises:
    var rig = make_rig(backend)
    var a = host("host-a")
    var b = host("host-b")
    var first = OrderedMap[HostId, Cordon[UInt64]]()
    _ = first.insert(a.copy(), cordon_by(100, "req-1"))
    same(restore_all(rig, first), yes(True), name, "the first")
    same(
        cordons_of(rig),
        Answer.ok(show_map(first)),
        name,
        "the first restore wrote its cordons",
    )
    check(
        rig.raw(String(CORDONS_RESTORED)) is not None,
        name,
        "the store is not marked",
    )
    same(
        lifted(rig, a, Optional[CordonHolder](holder("req-1"))),
        yes(True),
        name,
        "the lift",
    )
    var again = OrderedMap[HostId, Cordon[UInt64]]()
    _ = again.insert(a.copy(), cordon_by(100, "req-1"))
    _ = again.insert(b.copy(), cordon_of(30))
    same(restore_all(rig, again), yes(False), name, "again")
    same(
        cordons_of(rig),
        none_in_force(),
        name,
        "a later restore wrote a cordon back",
    )


def restore_cordons_carries_the_bindings_once[B: Backend](backend: B) raises:
    """`restore_cordons` carries the cordons given into the table, and marks
    the store, the first time; a later call writes nothing, so a cordon lifted
    since (here, by a lift of its own holder) is not written back, and a
    cordon given anew is not written either."""
    var name = String("restore_cordons_carries_the_bindings_once")
    try:
        _restore_bindings(backend, name)
    except e:
        raise named(name, String(e))


def _no_placement[B: Backend](backend: B, name: String) raises:
    var rig = make_rig(backend)
    var a = host("host-a")
    var id = rig.queue("cd-1")
    expect_ok(cordon_host(rig, a, secs(100), by("req-1")), "cordons")
    var commits = rig.store[].commit_stats().txns
    same(
        place(rig, id, a),
        Answer.err(JobStoreError.stale(id)),
        name,
        "place",
    )
    still_queued(rig, id, "place")
    same(
        place_with(rig, id, a),
        Answer.err(JobStoreError.stale(id)),
        name,
        "place_with",
    )
    still_queued(rig, id, "place_with")
    same(
        place_claimed(rig, id, a),
        Answer.err(JobStoreError.host_cordoned(id, a)),
        name,
        "place_claimed",
    )
    still_queued(rig, id, "place_claimed")
    expect_eq(
        rig.store[].commit_stats().txns,
        commits,
        name,
        "a refused placement made a commit",
    )

    expect_ok(place(rig, id, host("host-b")), "another host is placed on")
    var lapse = rig.queue("cd-2")
    rig.clock.advance_ns(secs(100))
    expect_ok(place(rig, lapse, a), "a lapsed cordon does not hold")
    var lifted_id = rig.queue("cd-3")
    expect_ok(cordon_host(rig, a, secs(100), Asker.Unnamed()), "cordons")
    expect_ok(uncordon_host(rig, a, Optional[CordonHolder]()), "lifts")
    expect_ok(place_with(rig, lifted_id, a), "a lifted cordon does not hold")
    var claimed = rig.queue_portless("cd-4")
    expect_ok(cordon_host(rig, a, secs(100), Asker.Unnamed()), "cordons")
    rig.clock.advance_ns(secs(100))
    expect_ok(
        place_claimed(rig, claimed, a),
        "a lapsed cordon does not hold a claimed placement",
    )


def a_placement_on_a_cordoned_host_commits_nothing[B: Backend](backend: B) raises:
    """Placing a job (`place`, `place_with` or `place_claimed`) on a cordoned
    host commits nothing and leaves the job queued, a placement on another
    host is made, and the same placement is made once the cordon has lapsed and
    once it was lifted."""
    var name = String("a_placement_on_a_cordoned_host_commits_nothing")
    try:
        _no_placement(backend, name)
    except e:
        raise named(name, String(e))


def _taken_during[B: Backend](backend: B, name: String) raises:
    var rig = make_rig(backend)
    var a = host("host-a")
    var id = rig.queue("cr-1")
    rig.store[].before_next(Hook.cordon_host(a, secs(100), by("req-1")))
    same(
        place(rig, id, a),
        Answer.err(JobStoreError.stale(id)),
        name,
        "a placement over a cordon taken since its read",
    )
    still_queued(rig, id, name)
    expect_ok(uncordon_host(rig, a, Optional[CordonHolder]()), "lifts")
    var claimed = rig.queue("cr-2")
    rig.store[].before_next(Hook.cordon_host(a, secs(100), by("req-1")))
    same(
        place_claimed(rig, claimed, a),
        Answer.err(JobStoreError.host_cordoned(claimed, a)),
        name,
        "a claimed placement decided over a cordon another server took",
    )
    still_queued(rig, claimed, name)


def a_cordon_taken_during_a_placement_makes_it_stale[B: Backend](backend: B) raises:
    """A cordon another server took between `place`'s reads and its commit
    makes the placement stale and writes nothing, and one taken before a
    claimed placement decides makes it answer that the host is cordoned and
    write nothing."""
    var name = String("a_cordon_taken_during_a_placement_makes_it_stale")
    try:
        _taken_during(backend, name)
    except e:
        raise named(name, String(e))
