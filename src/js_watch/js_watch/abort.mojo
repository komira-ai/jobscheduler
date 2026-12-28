# =============================================================================
# abort.mojo: the abort: end everything that carries one scheduler's marks, on
# the operator's word.
#
# The port of crates/js-watch/src/abort.rs. A dry run is the default and calls
# nothing that changes anything: it prints what would be stopped and what it
# costs per hour. `apply` stops each instance through the target's own stop,
# which refuses what is not wholly the scheduler's and reads the instance
# back. There is no force. Instances with some of the marks, not all, are
# listed and never touched.
# =============================================================================

from js_elastic import SchedulerId
from js_provider_lambdalabs import AbortPlan, Aborter, HttpApi, LambdaApi, Listed

from ._money import dollars
from .client import Failure, aborter, refused
from .config import Config, LambdaTable
from .output import Output, put


@fieldwise_init
struct Doomed(Copyable, Movable, Equatable):
    """An instance the abort would stop (or leave alone)."""

    var id: String
    """The cloud's id for it."""
    var kind: String
    """Its type."""
    var region: String
    """The region or zone it runs in."""
    var cents_per_hour: Optional[UInt64]
    """What it costs per hour in US cents, when known."""

    def __eq__(self, other: Self) -> Bool:
        """Whether both are the same instance."""
        if self.id != other.id or self.kind != other.kind or self.region != other.region:
            return False
        if self.cents_per_hour and other.cents_per_hour:
            return self.cents_per_hour.value() == other.cents_per_hour.value()
        return (not self.cents_per_hour) and (not other.cents_per_hour)

    def __ne__(self, other: Self) -> Bool:
        """Whether the instances differ."""
        return not (self == other)


struct Plan(Copyable, Movable):
    """What an abort would do."""

    var doomed: List[Doomed]
    """Instances wholly the scheduler's and still running: these are stopped."""
    var left_alone: List[Doomed]
    """Instances with some of the marks, not all: listed, never touched."""

    def __init__(out self):
        """A plan that does nothing."""
        self.doomed = List[Doomed]()
        self.left_alone = List[Doomed]()


@fieldwise_init
struct TargetError(Copyable, Movable, Equatable, Writable):
    """A call to the target failed. The words hold no secret."""

    var message: String
    """The words."""

    def __eq__(self, other: Self) -> Bool:
        """Whether the words are equal."""
        return self.message == other.message

    def __ne__(self, other: Self) -> Bool:
        """Whether the words differ."""
        return self.message != other.message

    def write_to(self, mut writer: Some[Writer]):
        """Writes the words."""
        writer.write(self.message)


trait Target(Movable, Deinitable):
    """A cloud that can be aborted. `plan` reads; only `stop` changes anything,
    and `abort` calls it only when told to apply."""

    def cloud(self) -> String:
        """The cloud's name."""
        ...

    def plan(self) raises TargetError -> Plan:
        """What an abort would do now. Raises `TargetError` when the cloud
        cannot be listed whole."""
        ...

    def stop(mut self, id: String) raises TargetError:
        """Stops one instance, if it is wholly the scheduler's. Raises
        `TargetError` when the instance was refused or the answer is not
        known; run the abort again."""
        ...


struct Outcome(Copyable, Movable):
    """What an abort printed and did."""

    var lines: List[String]
    """The lines to print, in order."""
    var stopped: Int
    """How many stops the cloud took (always 0 in a dry run)."""
    var failed: Int
    """How many stops failed."""

    def __init__(out self):
        """An outcome with nothing printed and nothing done."""
        self.lines = List[String]()
        self.stopped = 0
        self.failed = 0


def _price(cents: UInt64) -> String:
    return dollars(cents) + " USD"


def _describe(each: Doomed) -> String:
    var cost = String("price unknown")
    if each.cents_per_hour:
        cost = _price(each.cents_per_hour.value()) + "/h"
    return String(each.id, " ", each.kind, " ", each.region, " ", cost)


def abort[T: Target](mut target: T, scheduler: String, apply: Bool) raises TargetError -> Outcome:
    """Stops everything `target` plans to stop when `apply` is true, and only
    prints what it would stop when it is false. Raises `TargetError` when the
    plan cannot be made; nothing was stopped."""
    var plan = target.plan()
    var mode = String("APPLY") if apply else String("dry run")
    var verb = String("stopping") if apply else String("would stop")
    var outcome = Outcome()
    outcome.lines.append(String("abort (", mode, "): cloud ", target.cloud(), ", scheduler ", scheduler))
    for ref each in plan.doomed:
        outcome.lines.append(String(verb, " ", _describe(each)))
        if not apply:
            continue
        try:
            target.stop(each.id)
            outcome.stopped += 1
        except e:
            outcome.failed += 1
            outcome.lines.append(String("  FAILED ", each.id, ": ", e))
    for ref each in plan.left_alone:
        outcome.lines.append(String("left alone (some marks, not all; never touched): ", _describe(each)))
    var known = UInt64(0)
    var unpriced = 0
    for ref each in plan.doomed:
        if each.cents_per_hour:
            known += each.cents_per_hour.value()
        else:
            unpriced += 1
    outcome.lines.append(
        String("total: ", len(plan.doomed), " instance(s), ", _price(known), "/hour (", unpriced, " without a price)")
    )
    if apply:
        outcome.lines.append(String("stopped ", outcome.stopped, ", failed ", outcome.failed, "; list again to see them gone"))
    else:
        outcome.lines.append("dry run: nothing was stopped; run again with --apply to stop them")
    return outcome^


struct LambdaTarget[A: LambdaApi](Target, Movable):
    """Lambda, through the provider's aborter: the release the scaler uses,
    which ends only an instance whose tags and name are both the scheduler's
    and reads it back."""

    var _aborter: Aborter[Self.A]

    def __init__(out self, var aborter: Aborter[Self.A]):
        """A target over `aborter`."""
        self._aborter = aborter^

    def cloud(self) -> String:
        """`lambda`."""
        return "lambda"

    def plan(self) raises TargetError -> Plan:
        """What the account holds of the scheduler: the running instances are
        to be stopped, the half marked ones left alone. Raises the words of the
        API's error when the account cannot be listed."""
        var found: AbortPlan
        try:
            found = self._aborter.plan()
        except e:
            raise TargetError(String(e))
        var plan = Plan()
        for ref listed in found.running:
            plan.doomed.append(_doomed(listed))
        for ref listed in found.partial:
            plan.left_alone.append(_doomed(listed))
        return plan^

    def stop(mut self, id: String) raises TargetError:
        """Ends the instance `id` if it is wholly the scheduler's, and reads it
        back. Raises the words of the refusal or `no answer; run the abort
        again`."""
        try:
            self._aborter.stop(id)
        except e:
            raise TargetError(String(e))


def _doomed(listed: Listed) -> Doomed:
    return Doomed(listed.id.copy(), listed.kind.copy(), listed.region.copy(), listed.cents_per_hour)


def _report[T: Target, O: Output](mut target: T, scheduler: String, apply: Bool, mut out: O) raises Failure:
    """Runs the abort on `target` and prints it."""
    var outcome: Outcome
    try:
        outcome = abort(target, scheduler, apply)
    except e:
        raise Failure(1, String(e))
    for ref line in outcome.lines:
        try:
            put(out, line + "\n")
        except:
            pass
    if outcome.failed > 0:
        raise Failure(1, String(outcome.failed, " instance(s) were not stopped; run it again"))


def command[O: Output](config: String, scheduler: String, apply: Bool, mut out: O) raises Failure:
    """The `abort` command: reads the configuration, checks that `scheduler`
    is the one it names, builds the Lambda target and prints what the abort
    did. Raises the failure that gives exit status 2 for a refused input, and 1
    when the plan cannot be made or an instance was not stopped."""
    var loaded: Config
    try:
        loaded = Config.load(config)
    except e:
        raise refused(e)
    if loaded.scheduler_id != scheduler:
        raise refused(
            String(
                "--scheduler-id ",
                scheduler,
                " differs from scheduler_id ",
                loaded.scheduler_id,
                " in the configuration; an abort is for the scheduler the file names",
            )
        )
    var id: SchedulerId
    try:
        id = SchedulerId.new(scheduler)
    except e:
        raise refused(e)
    var table: LambdaTable
    try:
        table = loaded.lambda_table()
    except e:
        raise refused(e)
    var target = LambdaTarget(aborter(table, id))
    _report(target, scheduler, apply, out)
