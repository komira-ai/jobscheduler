# =============================================================================
# profile_kit.mojo: what the tests of the profile store share: a store over the
# in-memory fake that fails and interferes on cue, and the runs and checks the
# Rust tests build.
#
# Test support, part of the package for the reason `js_usage.testkit` is. The
# port of the helpers of the test module of crates/js-usage/src/profile_store.rs
# (`pk`, `open`, `run`, `learn`, `learn_one`, `stored`, `row_bytes`) and of
# `profile_store/tests/shared.rs` (`one`, `one_run_row`), over the `Rig` below in
# the place of Rust's `TestStore`.
#
# Differences from the Rust code: `Rig.store` is the `Wrapped` store the profile
# store is given and `Rig.fake` the fake underneath, which the tests write to
# directly (Rust's `store.fake`); the curves of a profile store are read by profile
# name (`curve_of_name`), as the mapping from a scheduler key is the curves' own
# test.
# =============================================================================

from std.memory import ArcPointer

from js_state import Fake, Store

from .codec import encode
from .curves import ProfileCurves
from .key import ProfileKey
from .profile_store import KEY_PREFIX, ProfileError, ProfileStore
from .ring import Ring, RunSeries
from .testkit import Wrapped, fresh_fake, keys_under, series

# The profile store the tests run, over a `Wrapped` fake.
comptime PS = ProfileStore[Wrapped[Fake]]


@fieldwise_init
struct Rig(Copyable, Movable):
    """A fake store, and the `Wrapped` store over it the profile store is given:
    the tests write to the fake directly, and switch failures on the wrapper."""

    var fake: ArcPointer[Fake]
    var store: ArcPointer[Wrapped[Fake]]


def rig() -> Rig:
    """A fresh, empty store."""
    var fake = fresh_fake()
    var store = ArcPointer[Wrapped[Fake]](Wrapped[Fake](fake.copy()))
    return Rig(fake=fake^, store=store^)


def pk(text: String) raises -> ProfileKey:
    """The profile key `text`."""
    return ProfileKey.parse(text)


def open_ps(r: Rig, budget: UInt64, day: UInt64) raises ProfileError -> PS:
    """A profile store over the rig, with fresh curves."""
    return PS.open(r.store.copy(), ProfileCurves(), budget, day)


def run() -> RunSeries:
    """The run the tests learn from: two minutes."""
    var minutes = List[Tuple[UInt32, UInt64]]()
    minutes.append((UInt32(100), UInt64(10)))
    minutes.append((UInt32(200), UInt64(20)))
    return series(minutes)


def learn(mut ps: PS, key: String, day: UInt64) raises:
    """Three runs of a key, on `day`: enough for a curve."""
    for _ in range(3):
        learn_one(ps, key, day)


def learn_one(mut ps: PS, key: String, day: UInt64) raises:
    """One run of a key, on `day`, which enters the ring."""
    _ = ps.run_ended(pk(key), run(), day)


def stored(r: Rig) raises -> List[String]:
    """The names of the profile rows in the store, in key order."""
    var keys = keys_under(r.fake, KEY_PREFIX)
    var out = List[String]()
    for i in range(len(keys)):
        out.append(
            String(keys[i][byte=KEY_PREFIX.byte_length() : keys[i].byte_length()])
        )
    return out^


def row_bytes(r: Rig, key: String) raises -> UInt64:
    """The size of the stored row of `key`."""
    var held = r.fake[].get(KEY_PREFIX + key)
    if not held:
        raise Error("no row")
    return UInt64(len(held.value().value))


def one_row_size() raises -> UInt64:
    """The size of a row of one run."""
    var probe = rig()
    var ps = open_ps(probe, 1 << 20, 10)
    learn_one(ps, "x", 10)
    return ps.total_bytes()


def one_run_row(day: UInt64) -> List[UInt8]:
    """The bytes of a stored row of one run on `day`."""
    var ring = Ring()
    _ = ring.push(run())
    return encode(day, ring)


def run_err(
    mut ps: PS, key: String, runs: RunSeries, day: UInt64
) raises -> ProfileError:
    """The error `run_ended` fails with; fails the test when it does not."""
    var name = pk(key)
    try:
        _ = ps.run_ended(name, runs, day)
    except e:
        return e^
    raise Error("the run did not fail")


def persist_err(mut ps: PS) raises -> ProfileError:
    """The error `persist_touches` fails with; fails the test when it does not."""
    try:
        _ = ps.persist_touches()
    except e:
        return e^
    raise Error("the persist did not fail")


def profile_err(ps: PS, key: String) raises -> ProfileError:
    """The error `profile` fails with; fails the test when it does not."""
    var name = pk(key)
    try:
        _ = ps.profile(name)
    except e:
        return e^
    raise Error("the profile did not fail")
