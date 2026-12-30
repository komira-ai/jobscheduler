# =============================================================================
# own.mojo: telling the instances this scheduler launched from every other
# instance of the account. Two markers carry the claim: tags and a name prefix.
# An instance is ours, and may be terminated, only when both are whole. An
# instance with some of the marks (a renamed one, one whose tags were replaced)
# is a suspect: it still bills, so it counts like ours, and nothing touches it.
#
# The port of the part of `own.rs` of the Rust crate js-provider-lambdalabs that
# the watcher uses, and of `held_of` of its `provider.rs`. Not here (step J30):
# the tags of a launch, the labels and their errors, `owns_name`.
# =============================================================================

from js_elastic import Claim, Held, HostName, SchedulerId

from .model import Instance

comptime SCHEDULER_TAG: StaticString = "jobscheduler:scheduler"
"""The tag that holds the id of the scheduler that launched the instance."""

comptime ACQUIRE_TAG: StaticString = "jobscheduler:acquire"
"""The tag that holds the id of the acquire the instance was launched for."""

comptime POOL_TAG: StaticString = "jobscheduler:pool"
"""The tag that holds the name of the pool."""


struct Owner(Copyable, Movable):
    """How this scheduler recognises what it launched."""

    # The scheduler.
    var scheduler: SchedulerId
    # The prefix every host name of the scheduler starts with.
    var prefix: String

    def __init__(out self, var scheduler: SchedulerId, var prefix: String):
        self.scheduler = scheduler^
        self.prefix = prefix^

    @staticmethod
    def new(scheduler: SchedulerId) -> Owner:
        """The owner for `scheduler`: its prefix is the one its host names
        carry."""
        return Owner(scheduler.copy(), HostName.prefix(scheduler))

    def claim(self, instance: Instance) -> Claim:
        """What the markers of `instance` say: `Ours` when it carries this
        scheduler's tag, an acquire tag and the name prefix; `Suspect` when it
        carries some of them (an acquire tag with no scheduler tag counts: someone
        removed half); `Foreign` when none."""
        var scheduler = Optional[String]()
        var acquire = Optional[String]()
        for tag in instance.tags:
            if tag.key == SCHEDULER_TAG and not scheduler:
                scheduler = Optional[String](tag.value)
            if tag.key == ACQUIRE_TAG and not acquire:
                acquire = Optional[String](tag.value)
        var tagged = Bool(scheduler) and scheduler.value() == self.scheduler.as_str()
        var named = Bool(instance.name) and instance.name.value().startswith(self.prefix)
        var orphaned_acquire = Bool(acquire) and not scheduler
        if tagged and Bool(acquire) and named:
            return Claim.Ours
        if tagged or named or orphaned_acquire:
            return Claim.Suspect
        return Claim.Foreign

    @staticmethod
    def acquire_of(instance: Instance) -> Optional[String]:
        """The acquire id in the tags of `instance`, as written: the value of
        the first acquire tag."""
        for tag in instance.tags:
            if tag.key == ACQUIRE_TAG:
                return Optional[String](tag.value)
        return None


def held_of(instance: Instance) -> Held:
    """The scheduler's view of an instance."""
    var acquire = Owner.acquire_of(instance)
    return Held(
        id=instance.id.host_ref(),
        acquire=acquire.value() if acquire else String(),
        name=instance.name.copy(),
        offer=instance.instance_type.copy(),
        zone=Optional[String](instance.region),
        status=instance.status.copy(),
        ends_unix_seconds=Optional[UInt64](),
    )
