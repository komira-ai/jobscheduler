# =============================================================================
# test_booking.mojo: `Held`, `Candidate` and `HostCapacity`, the records of
# what a host holds. The Rust file has no tests of its own; these show that
# each record keeps what it is built with and compares by all of it.
# =============================================================================

from std.testing import assert_equal, assert_true, assert_false

from js_types import (
    Candidate,
    HostCapacity,
    HostId,
    Held,
    LeaseId,
    MemoryHeadroom,
    Resources,
    Shape,
    TextMap,
)


def _resources(cpu: UInt64) raises -> Resources:
    return Resources.new(cpu, 1024, 0, Optional[String]())


def _shape(cpu: UInt64) raises -> Shape:
    return Shape.new(_resources(cpu), TextMap())


def test_a_held_lease_keeps_what_it_books() raises:
    """A `Held` reads back its lease, its resources and whether it books the
    whole host, and differs from one that differs in any of the three."""
    var held = Held(LeaseId.new(1, 2), _resources(500), False)
    assert_true(held.lease == LeaseId.new(1, 2))
    assert_true(held.resources == _resources(500))
    assert_false(held.whole)
    assert_true(held == held.copy())
    assert_false(held == Held(LeaseId.new(1, 3), _resources(500), False))
    assert_false(held == Held(LeaseId.new(1, 2), _resources(501), False))
    assert_false(held == Held(LeaseId.new(1, 2), _resources(500), True))


def test_a_candidate_keeps_its_leases_in_booking_order() raises:
    """A `Candidate` reads back its host, its shape and its leases in the order
    they were booked."""
    var leases: List[Held] = [
        Held(LeaseId.new(1, 1), _resources(100), False),
        Held(LeaseId.new(1, 2), _resources(200), True),
    ]
    var candidate = Candidate(HostId.new("gpu-01"), _shape(4000), leases^)
    assert_true(candidate.host == HostId.new("gpu-01"))
    assert_true(candidate.shape == _shape(4000))
    assert_equal(len(candidate.leases), 2)
    assert_true(candidate.leases[0].lease == LeaseId.new(1, 1))
    assert_true(candidate.leases[1].whole)
    assert_true(candidate == candidate.copy())
    var other = candidate.copy()
    other.leases.reverse()
    assert_false(candidate == other)


def test_a_free_host_holds_no_lease() raises:
    """A `HostCapacity` of a free host has no first lease and no leases."""
    var free = HostCapacity(
        HostId.new("gpu-01"),
        _shape(4000),
        MemoryHeadroom.full(1024),
        Optional[LeaseId](),
        List[LeaseId](),
    )
    assert_false(Bool(free.leased_to))
    assert_equal(len(free.leases), 0)
    assert_true(free == free.copy())


def test_a_booked_host_names_its_first_lease_and_all_of_them() raises:
    """A `HostCapacity` of a booked host reads back the lease booked first and
    every lease in booking order, and compares by all of its fields."""
    var booked = HostCapacity(
        HostId.new("gpu-01"),
        _shape(4000),
        MemoryHeadroom.full(1024),
        Optional[LeaseId](LeaseId.new(1, 1)),
        [LeaseId.new(1, 1), LeaseId.new(1, 2)],
    )
    assert_true(booked.leased_to.value() == LeaseId.new(1, 1))
    assert_equal(len(booked.leases), 2)
    assert_true(booked.leases[1] == LeaseId.new(1, 2))
    assert_true(booked.memory == MemoryHeadroom.full(1024))
    var fewer = booked.copy()
    fewer.leases.pop()
    assert_false(booked == fewer)
    var other_memory = booked.copy()
    other_memory.memory = MemoryHeadroom.full(2048)
    assert_false(booked == other_memory)


def main() raises:
    test_a_held_lease_keeps_what_it_books()
    test_a_candidate_keeps_its_leases_in_booking_order()
    test_a_free_host_holds_no_lease()
    test_a_booked_host_names_its_first_lease_and_all_of_them()
    print("test_booking: PASS")
