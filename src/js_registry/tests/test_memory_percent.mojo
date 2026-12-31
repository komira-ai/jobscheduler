# Ported from crates/js-registry/tests/memory_percent.rs. The placer that
# records what it is told is `TestPlacer` of `js_registry.testing`: Rust's
# `Told` placer records the memory of each `host_up` shape, which is read here
# from `TestPlacer.up_shapes`.

from std.testing import assert_equal, assert_true

from js_registry import PoolConfig
from js_registry.testing import Fixture, TestPlacer, config, cred, fixture, fixture_of, hello, map
from js_types import ExecMode, MemoryPercent
from js_wire import Hello

comptime LISTED: UInt64 = UInt64(8) << 30
comptime NINETY: UInt64 = LISTED * 90 // 100
comptime CLAIMED: UInt64 = UInt64(16) << 30
comptime CLAIMED_NINETY: UInt64 = CLAIMED * 90 // 100


def percent(value: UInt64) raises -> MemoryPercent:
    return MemoryPercent.new(value)


def ninety() raises -> PoolConfig:
    return config(4)^.with_memory_percent(percent(90))


# (ported)
def test_ninety_percent_books_exactly_the_cut_of_the_claimed_memory() raises:
    assert_equal(NINETY, UInt64(7_730_941_132))
    assert_equal(CLAIMED_NINETY, UInt64(15_461_882_265))
    var fx = fixture_of(ninety())
    _ = fx.join("a", "t")
    var view = fx.registry.hosts()[0].copy()
    assert_equal(view.shape.resources().memory_bytes(), CLAIMED_NINETY)
    assert_equal(view.memory.bookable_bytes(), CLAIMED_NINETY)
    assert_equal(view.claim.value().resources().memory_bytes(), CLAIMED)


# (ported)
def test_the_default_books_all_of_the_claimed_memory() raises:
    var fx = fixture(4)
    _ = fx.join("a", "t")
    var view = fx.registry.hosts()[0].copy()
    assert_equal(view.shape.resources().memory_bytes(), CLAIMED)
    assert_equal(view.memory.bookable_bytes(), CLAIMED)
    assert_true(config(4).memory_percent() == MemoryPercent.FULL)


# (ported)
def test_a_larger_claim_is_booked_at_its_claim() raises:
    var fx = fixture_of(ninety())
    var big = hello("big")
    big.shape.memory_bytes = UInt64(512) << 30
    _ = fx.hello(big, cred("t"))
    var claimed = UInt64(512) << 30
    var told = fx.placer.up_shapes()
    assert_equal(len(told), 1)
    assert_equal(told[0].resources().memory_bytes(), claimed)
    var view = fx.registry.hosts()[0].copy()
    assert_equal(view.shape.resources().memory_bytes(), claimed * 90 // 100)
    assert_equal(view.memory.bookable_bytes(), claimed * 90 // 100)


# (ported)
def test_a_hello_reporting_less_memory_is_booked_the_percent_of_it() raises:
    var fx = fixture_of(ninety())
    var names = List[String]()
    var memories = List[UInt64]()
    names.append("short")
    memories.append(NINETY)
    names.append("under")
    memories.append(LISTED - 1)
    names.append("exact")
    memories.append(LISTED)
    for i in range(len(names)):
        var claim = hello(names[i])
        claim.shape.memory_bytes = memories[i]
        _ = fx.hello(claim, cred("t"))
        var found = False
        for view in fx.registry.hosts():
            if view.id.as_str() == names[i]:
                found = True
                var cut = memories[i] * 90 // 100
                assert_equal(view.memory.configured_bytes(), memories[i])
                assert_equal(view.memory.bookable_bytes(), cut)
                assert_equal(view.shape.resources().memory_bytes(), cut)
        assert_true(found)
    var told = fx.placer.up_shapes()
    assert_equal(len(told), 3)
    assert_equal(told[0].resources().memory_bytes(), NINETY)
    assert_equal(told[1].resources().memory_bytes(), LISTED - 1)
    assert_equal(told[2].resources().memory_bytes(), LISTED)
    assert_equal(len(fx.registry.hosts()), 3)


# (ported)
def test_the_view_shows_claimed_percent_and_bookable_memory() raises:
    var fx = fixture_of(ninety())
    _ = fx.join("a", "t")
    var view = fx.registry.hosts()[0].copy()
    assert_equal(view.memory.configured_bytes(), CLAIMED)
    assert_equal(Int(view.memory.percent().get()), 90)
    assert_equal(view.memory.bookable_bytes(), CLAIMED_NINETY)
    var plain = fixture(4)
    _ = plain.join("a", "t")
    var plain_view = plain.registry.hosts()[0].copy()
    assert_true(plain_view.memory.percent() == MemoryPercent.FULL)
    assert_equal(plain_view.memory.bookable_bytes(), CLAIMED)


# (ported)
def test_the_percent_and_the_mode_may_be_set_in_either_order() raises:
    var a = config(4)^.with_memory_percent(percent(90))^.with_exec(ExecMode.Container)
    var b = config(4)^.with_exec(ExecMode.Container)^.with_memory_percent(percent(90))
    assert_true(a == b)
    var fx = fixture_of(a^)
    var claim = hello("a")
    claim.capabilities.insert("runtime", "container")
    claim.shape.memory_bytes = LISTED
    _ = fx.hello(claim, cred("t"))
    var booked = fx.registry.hosts()[0].shape.copy()
    assert_equal(booked.resources().memory_bytes(), NINETY)
    assert_equal(booked.capabilities().get("exec").value(), "container")


def main() raises:
    test_ninety_percent_books_exactly_the_cut_of_the_claimed_memory()
    test_the_default_books_all_of_the_claimed_memory()
    test_a_larger_claim_is_booked_at_its_claim()
    test_a_hello_reporting_less_memory_is_booked_the_percent_of_it()
    test_the_view_shows_claimed_percent_and_bookable_memory()
    test_the_percent_and_the_mode_may_be_set_in_either_order()
    print("test_memory_percent: PASS")
