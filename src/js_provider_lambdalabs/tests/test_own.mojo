# =============================================================================
# test_own.mojo: the ownership marks: which instances of an account are this
# scheduler's.
#
# The port of an_instance_is_ours_only_with_the_scheduler_tag_an_acquire_tag_
# and_the_name_prefix (crates/js-provider-lambdalabs/tests/offline/own.rs). The
# Rust test reaches the claim through a provider's release; here `Owner.claim`
# is called on the instance. The tag labels and `tags` of the Rust module are
# not in this slice.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_elastic import AcquireId, Claim, HostName, HostStatus, SchedulerId

from js_provider_lambdalabs import (
    ACQUIRE_TAG,
    POOL_TAG,
    SCHEDULER_TAG,
    Instance,
    InstanceId,
    Owner,
    Tag,
)

comptime _SCHEDULER = "sched-one"


def _tag(key: String, value: String) -> Tag:
    return Tag(key, value)


def _instance(name: Optional[String], var tags: List[Tag]) raises -> Instance:
    return Instance(
        id=InstanceId.new("i-1"),
        name=name,
        status=HostStatus.Active(),
        region="region-a",
        instance_type="gpu_1x_h100_sxm5",
        ip=Optional[String](),
        private_ip=Optional[String](),
        hostname=Optional[String](),
        first_healthy=Optional[Int64](),
        tags=tags^,
    )


def _own_name() raises -> String:
    """The name the scheduler gives acquire `x`."""
    return HostName.derive(SchedulerId.new(_SCHEDULER), AcquireId.new("x")).as_str()


def _claim(name: Optional[String], var tags: List[Tag]) raises -> Claim:
    var owner = Owner.new(SchedulerId.new(_SCHEDULER))
    return owner.claim(_instance(name, tags^))


def _ours() -> List[Tag]:
    var tags = List[Tag]()
    tags.append(_tag(SCHEDULER_TAG, _SCHEDULER))
    tags.append(_tag(ACQUIRE_TAG, "x"))
    return tags^


def _only(key: String, value: String) -> List[Tag]:
    var tags = List[Tag]()
    tags.append(_tag(key, value))
    return tags^


def test_the_tag_keys_are_the_ones_the_scheduler_writes() raises:
    """The three keys of the marks a launch carries."""
    assert_equal(SCHEDULER_TAG, "jobscheduler:scheduler")
    assert_equal(ACQUIRE_TAG, "jobscheduler:acquire")
    assert_equal(POOL_TAG, "jobscheduler:pool")


def test_an_instance_is_ours_only_with_the_scheduler_tag_an_acquire_tag_and_the_name_prefix() raises:
    """All three marks make an instance ours; each missing, renamed or foreign
    one of them makes it a suspect; none of this scheduler's makes it foreign.
    A suspect is never claimed as ours."""
    var own = Optional[String](_own_name())
    var renamed = Optional[String]("renamed")
    var none = Optional[String]()
    assert_true(_claim(own, _ours()) == Claim.Ours, "all three")
    assert_true(_claim(none, _ours()) == Claim.Suspect, "no name")
    assert_true(_claim(renamed, _ours()) == Claim.Suspect, "renamed")
    assert_true(_claim(own, _only(SCHEDULER_TAG, _SCHEDULER)) == Claim.Suspect, "no acquire tag")
    assert_true(_claim(own, _only(ACQUIRE_TAG, "x")) == Claim.Suspect, "no scheduler tag")
    assert_true(_claim(own, List[Tag]()) == Claim.Suspect, "no tags, our name")
    assert_true(_claim(renamed, _only(SCHEDULER_TAG, _SCHEDULER)) == Claim.Suspect, "scheduler tag only")
    assert_true(_claim(renamed, _only(ACQUIRE_TAG, "x")) == Claim.Suspect, "acquire tag only")
    var other = List[Tag]()
    other.append(_tag(SCHEDULER_TAG, "sched-two"))
    other.append(_tag(ACQUIRE_TAG, "x"))
    assert_true(_claim(own, other.copy()) == Claim.Suspect, "another scheduler's tag, our name")
    var theirs = Optional[String]("js-ffffffffffff-000000000000")
    assert_true(_claim(theirs, other^) == Claim.Foreign, "another scheduler's tags and name")
    assert_true(_claim(Optional[String]("someone"), List[Tag]()) == Claim.Foreign, "nothing")
    assert_true(_claim(none, List[Tag]()) == Claim.Foreign, "no name, no tags")


def test_the_pool_tag_and_other_tags_do_not_change_the_claim() raises:
    """Tags beside the two marks, the pool tag among them, are ignored."""
    var tags = _ours()
    tags.append(_tag(POOL_TAG, "pool-a"))
    tags.append(_tag("team", "ml"))
    assert_true(_claim(Optional[String](_own_name()), tags^) == Claim.Ours)


def test_the_acquire_of_an_instance_is_the_value_of_its_acquire_tag() raises:
    """The acquire id is read from the tag, and an instance without the tag
    has none."""
    var tags = _ours()
    tags.append(_tag(ACQUIRE_TAG, "second"))
    assert_equal(Owner.acquire_of(_instance(Optional[String](), tags^)).value(), "x")
    assert_true(not Bool(Owner.acquire_of(_instance(Optional[String](), List[Tag]()))))
    assert_true(not Bool(Owner.acquire_of(_instance(Optional[String](), _only(SCHEDULER_TAG, _SCHEDULER)))))


def test_the_owner_names_the_prefix_of_its_schedulers_hosts() raises:
    """The prefix is the one every host name of the scheduler starts with."""
    var scheduler = SchedulerId.new(_SCHEDULER)
    var owner = Owner.new(scheduler.copy())
    assert_equal(owner.prefix, HostName.prefix(scheduler))
    assert_true(_own_name().startswith(owner.prefix))


def main() raises:
    test_the_tag_keys_are_the_ones_the_scheduler_writes()
    test_an_instance_is_ours_only_with_the_scheduler_tag_an_acquire_tag_and_the_name_prefix()
    test_the_pool_tag_and_other_tags_do_not_change_the_claim()
    test_the_acquire_of_an_instance_is_the_value_of_its_acquire_tag()
    test_the_owner_names_the_prefix_of_its_schedulers_hosts()
    print("test_own: PASS")
