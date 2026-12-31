# =============================================================================
# test_block.mojo: an acquire of a Capacity Block offer: the purchase, the launch
# into the block, the end the machine carries, and every way the purchase can go
# wrong.
#
# The port of the twelve tests of crates/js-provider-ec2/tests/offline/block.rs
# that run a provider; the thirteenth, the_block_actions_carry_the_clouds_names,
# is part of test_error.mojo (it reads Action names and no provider).
#
# The rig is js_provider_ec2.rig, whose API test_acquire.mojo lists. A block
# offer is `ask_block`, over an `account_with_block()`: the account that offers
# the rig's block. The hold of an unknown purchase is the rig's ManualClock,
# moved by `advance_ns`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Acquired, Held, HostStatus, Reason, Refusal, RefusalCode

from js_provider_ec2.api import Action
from js_provider_ec2.error import ApiError
from js_provider_ec2.launch import (
    BLOCK_END_TAG,
    BlockPurchase,
    InstanceState,
    LaunchPurchase,
    ReservationState,
    Tag,
)
from js_provider_ec2.rig import (
    BLOCK_END,
    BLOCK_OFFERING,
    HOLD_MS,
    SCHEDULER,
    ZONE,
    Account,
    Rig,
    account_with_block,
    ask,
    ask_block,
    block_offer,
    config,
    live,
    marks,
    ours,
    rig,
    rig_over,
    row,
    stranger,
    tag,
)

comptime _SECOND_NS: UInt64 = 1_000_000_000
comptime _HOLD_NS: UInt64 = 600_000_000_000


def _refused(code: RefusalCode, var reason: Reason) -> Acquired:
    return Acquired.Refused(Refusal(code=code, reason=reason^))


def _count(account: Account, action: Action) -> Int:
    """How many times the account was asked for `action`."""
    var n = 0
    for called in account.fake.actions():
        if called == action:
            n += 1
    return n


def _unresolved_count(r: Rig) -> Int:
    return len(r.provider.unresolved())


def test_a_block_acquire_buys_the_block_then_launches_into_it() raises:
    """An acquire of a block offer reads the instances and the reservations of
    the acquire, buys the block with the scheduler and acquire tags, and
    launches into the reservation it bought, in that order; the launch names the
    reservation and carries the block's end in the js-block-end tag; the machine
    answered holds that end, and a list gives it again with the instance type as
    its offer. It catches an acquire of a block offer that is refused as not
    allowed, or launched as on demand."""
    var r = rig_over(account_with_block(), live(2))
    var request = ask_block("a1")
    var answer = r.provider.acquire(request)
    assert_true(answer.is_accepted(), String(answer))
    assert_equal(len(answer.extras), 0)
    var held = answer.held.value().copy()
    var actions = r.account.fake.actions()
    assert_equal(len(actions), 4)
    assert_true(actions[0] == Action.DescribeInstances())
    assert_true(actions[1] == Action.DescribeCapacityReservations())
    assert_true(actions[2] == Action.PurchaseCapacityBlock())
    assert_true(actions[3] == Action.RunInstances())
    var bought = r.account.fake.reservations()
    assert_equal(len(bought), 1)
    assert_true(bought[0].state == ReservationState.Active())
    assert_equal(bought[0].end_unix_seconds, BLOCK_END)
    var purchases = r.account.fake.purchases()
    assert_equal(len(purchases), 1)
    var tags = List[Tag]()
    tags.append(tag("js-scheduler", SCHEDULER))
    tags.append(tag("js-acquire-id", "a1"))
    assert_true(purchases[0] == BlockPurchase(offering=String(BLOCK_OFFERING), tags=tags^))
    var runs = r.account.fake.run_requests()
    assert_equal(len(runs), 1)
    assert_true(runs[0].purchase == LaunchPurchase.CapacityBlock(bought[0].id.copy()))
    assert_equal(runs[0].instance_type.name, "m9.large")
    assert_equal(runs[0].zone.name, ZONE)
    var carried = False
    for t in runs[0].tags:
        if t == tag(BLOCK_END_TAG, String(BLOCK_END)):
            carried = True
    assert_true(carried)
    var want = Held(
        id=r.account.fake.instances()[0].id.host_ref(),
        acquire="a1",
        name=Optional[String](request.name.as_str()),
        offer=block_offer().id,
        zone=Optional[String](String(ZONE)),
        status=HostStatus.Booting(),
        ends_unix_seconds=Optional[UInt64](BLOCK_END),
    )
    assert_true(held == want)
    # A list does not know the offer an instance was launched from, only its type.
    var listed_want = want.copy()
    listed_want.offer = "m9.large"
    var listed = r.provider.list()
    assert_equal(len(listed), 1)
    assert_true(listed[0] == listed_want)


def test_a_repeated_block_acquire_buys_once() raises:
    """A repeat of an acquire that was answered buys no second block and
    launches no second instance, and answers the machine with the end it was
    launched with. It catches a retry that buys again."""
    var r = rig_over(account_with_block(), live(2))
    var first = r.provider.acquire(ask_block("a1"))
    var second = r.provider.acquire(ask_block("a1"))
    assert_true(first.is_accepted() and second.is_accepted())
    assert_true(first.held.value().id == second.held.value().id)
    assert_equal(second.held.value().ends_unix_seconds.value(), BLOCK_END)
    assert_equal(len(r.account.fake.purchases()), 1)
    assert_equal(r.account.fake.launched(), 1)


def test_a_refused_purchase_launches_nothing() raises:
    """A purchase the account refuses by a code in the refusal table launches
    nothing, is refused under the code's constant with the code as the reason,
    leaves the acquire unresolved nowhere; the retry of the same acquire buys
    and launches. It catches a refused purchase that is launched anyway, or kept
    as unknown."""
    var r = rig_over(account_with_block(), live(2))
    r.account.fake.fail_next(Action.PurchaseCapacityBlock(), ApiError.answered("UnauthorizedOperation"))
    assert_equal(
        r.provider.acquire(ask_block("a1")),
        _refused(RefusalCode.Denied, Reason.Api("UnauthorizedOperation")),
    )
    assert_equal(_count(r.account, Action.RunInstances()), 0)
    assert_equal(len(r.account.fake.reservations()), 0)
    assert_equal(_unresolved_count(r), 0)
    assert_true(r.provider.acquire(ask_block("a1")).is_accepted())
    assert_equal(len(r.account.fake.purchases()), 1)


def test_a_purchase_of_an_unknown_offering_is_refused_as_shape() raises:
    """An offering the account does not offer is refused by the account's
    InvalidParameterValue as a shape error, with nothing launched."""
    var r = rig(live(2))
    assert_equal(
        r.provider.acquire(ask_block("a1")),
        _refused(RefusalCode.Shape, Reason.Api("InvalidParameterValue")),
    )
    assert_equal(r.account.fake.launched(), 0)


def test_a_purchase_with_no_answer_is_unknown_and_the_retry_reuses_the_block() raises:
    """A purchase that fails with no account answer (a timeout) is unknown,
    launches nothing and keeps the acquire unresolved; a retry while the hold
    lasts is deferred and does not buy; and, when the purchase had landed, the
    retry after the hold finds the reservation by its tags, buys nothing more
    and launches into it. It catches a retry that buys a second block."""
    var r = rig_over(account_with_block(), live(2))
    r.account.fake.lose_after_next(Action.PurchaseCapacityBlock(), ApiError.Timeout())
    assert_equal(r.provider.acquire(ask_block("a1")), Acquired.Unknown())
    assert_equal(_count(r.account, Action.RunInstances()), 0)
    assert_equal(_unresolved_count(r), 1)
    assert_equal(len(r.account.fake.purchases()), 1)
    assert_equal(r.provider.acquire(ask_block("a1")), Acquired.Deferred(HOLD_MS))
    assert_equal(_count(r.account, Action.PurchaseCapacityBlock()), 1)

    r.clock.advance_ns(_HOLD_NS + _SECOND_NS)
    var answer = r.provider.acquire(ask_block("a1"))
    assert_true(answer.is_accepted(), String(answer))
    assert_equal(answer.held.value().ends_unix_seconds.value(), BLOCK_END)
    assert_equal(len(r.account.fake.purchases()), 1)
    assert_equal(len(r.account.fake.reservations()), 1)
    var runs = r.account.fake.run_requests()
    assert_true(runs[0].purchase == LaunchPurchase.CapacityBlock(r.account.fake.reservations()[0].id.copy()))


def test_a_purchase_that_never_landed_is_bought_by_the_retry() raises:
    """A purchase that fails with no account answer and did not land is
    unknown too, and after the hold the retry buys once. It catches a retry
    that never buys."""
    var r = rig_over(account_with_block(), live(2))
    r.account.fake.fail_next(Action.PurchaseCapacityBlock(), ApiError.Timeout())
    assert_equal(r.provider.acquire(ask_block("a1")), Acquired.Unknown())
    assert_equal(len(r.account.fake.purchases()), 0)
    r.clock.advance_ns(_HOLD_NS + _SECOND_NS)
    assert_true(r.provider.acquire(ask_block("a1")).is_accepted())
    assert_equal(len(r.account.fake.purchases()), 1)


def test_a_reservation_that_is_not_active_launches_nothing() raises:
    """A reservation that is not active (scheduled, payment pending, and a
    state this release does not know) launches nothing and is refused as a
    capacity refusal with the state as the account spells it; the acquire is
    left unresolved nowhere; the retry finds the same reservation, buys nothing,
    refuses again while it is not active, and launches into it once it is. It
    catches a launch into a block that has not started."""
    var states = List[ReservationState]()
    states.append(ReservationState.Scheduled())
    states.append(ReservationState.PaymentPending())
    states.append(ReservationState.Other("brand-new"))
    for state in states:
        var r = rig_over(account_with_block(), live(2))
        r.account.fake.buy_blocks_as(state.copy())
        var expected = _refused(RefusalCode.Capacity, Reason.Api(state.name()))
        assert_equal(r.provider.acquire(ask_block("a1")), expected)
        assert_equal(_count(r.account, Action.RunInstances()), 0)
        assert_equal(_unresolved_count(r), 0)
        assert_equal(r.provider.acquire(ask_block("a1")), expected)
        assert_equal(len(r.account.fake.purchases()), 1)
        assert_equal(_count(r.account, Action.RunInstances()), 0)

        var reservation = r.account.fake.reservations()[0].id.copy()
        r.account.fake.set_reservation_state(reservation, ReservationState.Active())
        assert_true(r.provider.acquire(ask_block("a1")).is_accepted())
        assert_equal(len(r.account.fake.purchases()), 1)
        assert_true(r.account.fake.run_requests()[0].purchase == LaunchPurchase.CapacityBlock(reservation^))


def test_a_failed_reservation_read_buys_and_launches_nothing() raises:
    """A read of the reservations that fails answers Unknown, buys nothing,
    launches nothing and leaves no unresolved acquire, so the next try reads
    again and buys. It catches a purchase made without knowing whether the block
    was already bought."""
    var r = rig_over(account_with_block(), live(2))
    r.account.fake.fail_next(Action.DescribeCapacityReservations(), ApiError.Transport("reset"))
    assert_equal(r.provider.acquire(ask_block("a1")), Acquired.Unknown())
    assert_equal(_count(r.account, Action.PurchaseCapacityBlock()), 0)
    assert_equal(_count(r.account, Action.RunInstances()), 0)
    assert_equal(_unresolved_count(r), 0)
    assert_true(r.provider.acquire(ask_block("a1")).is_accepted())
    assert_equal(len(r.account.fake.purchases()), 1)


def test_a_refused_launch_into_a_bought_block_is_retried_without_buying() raises:
    """A launch into the block that the account refuses leaves the block
    bought and refuses the acquire; the retry launches into the same block
    without buying another. It catches a retry that pays for a second block."""
    var r = rig_over(account_with_block(), live(2))
    r.account.fake.fail_next(Action.RunInstances(), ApiError.answered("InsufficientInstanceCapacity"))
    assert_equal(
        r.provider.acquire(ask_block("a1")),
        _refused(RefusalCode.Capacity, Reason.Api("InsufficientInstanceCapacity")),
    )
    assert_true(r.provider.acquire(ask_block("a1")).is_accepted())
    assert_equal(len(r.account.fake.purchases()), 1)


def test_a_dry_run_purchases_nothing() raises:
    """A dry run buys nothing and asks the account nothing for a block offer,
    and is refused as a dry run."""
    var r = rig_over(account_with_block(), config(2).enable())
    assert_equal(r.provider.acquire(ask_block("a1")), _refused(RefusalCode.Denied, Reason.DryRun()))
    assert_equal(len(r.account.fake.actions()), 0)


def test_the_guards_come_before_the_purchase() raises:
    """The machine cap and an instance already launched for the acquire are
    answered before anything is bought: at the cap a block offer is refused with
    no purchase and no reservation read, and an acquire whose instance exists
    answers it without buying again."""
    var r = rig_over(account_with_block(), live(1))
    assert_true(r.provider.acquire(ask("a0")).is_accepted())
    assert_equal(
        r.provider.acquire(ask_block("a1")),
        _refused(RefusalCode.Denied, Reason.AtMaxMachines(1, 1)),
    )
    assert_equal(_count(r.account, Action.DescribeCapacityReservations()), 0)
    assert_equal(len(r.account.fake.purchases()), 0)

    var existing = rig_over(account_with_block(), live(2))
    existing.account.fake.add_instance(ours(stranger(2), InstanceState.Running, "a2"))
    var answer = existing.provider.acquire(ask_block("a2"))
    assert_true(answer.is_accepted(), String(answer))
    assert_equal(answer.held.value().id.as_str(), stranger(2))
    assert_equal(len(existing.account.fake.purchases()), 0)


def _tagged(end: String, acquire: String) raises -> List[Tag]:
    var tags = marks(SCHEDULER, acquire)
    tags.append(tag(BLOCK_END_TAG, end))
    return tags^


def test_a_list_reads_the_block_end_from_the_tag() raises:
    """A list reads the end of the block from the js-block-end tag, and has
    none for an instance with no such tag or a tag that is not a whole number of
    seconds. It catches a list that drops the end of a machine in a block."""
    var r = rig(live(5))
    r.account.fake.add_instance(row(stranger(1), InstanceState.Running, _tagged("1800086400", "a1")))
    r.account.fake.add_instance(row(stranger(2), InstanceState.Running, _tagged("soon", "a2")))
    r.account.fake.add_instance(ours(stranger(3), InstanceState.Running, "a3"))
    var listed = r.provider.list()
    assert_equal(len(listed), 3)
    assert_equal(listed[0].ends_unix_seconds.value(), UInt64(1_800_086_400))
    assert_false(Bool(listed[1].ends_unix_seconds))
    assert_false(Bool(listed[2].ends_unix_seconds))


def main() raises:
    test_a_block_acquire_buys_the_block_then_launches_into_it()
    test_a_repeated_block_acquire_buys_once()
    test_a_refused_purchase_launches_nothing()
    test_a_purchase_of_an_unknown_offering_is_refused_as_shape()
    test_a_purchase_with_no_answer_is_unknown_and_the_retry_reuses_the_block()
    test_a_purchase_that_never_landed_is_bought_by_the_retry()
    test_a_reservation_that_is_not_active_launches_nothing()
    test_a_failed_reservation_read_buys_and_launches_nothing()
    test_a_refused_launch_into_a_bought_block_is_retried_without_buying()
    test_a_dry_run_purchases_nothing()
    test_the_guards_come_before_the_purchase()
    test_a_list_reads_the_block_end_from_the_tag()
    print("test_block: PASS")
