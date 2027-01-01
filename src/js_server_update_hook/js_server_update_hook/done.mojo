# =============================================================================
# done.mojo: how a step ended and what it tells the updater.
#
# Ports `Done` of crates/js-lease-server/src/update_hook/mod.rs and the
# constructors of step/mod.rs (`success`, `success_with`, `failure`,
# `environment`, `halt`, `irreversible`).
#
# Differences from the Rust code: `killed` is new. A step that a kill point ends
# (a test's: the machine has none) raises a `Done` that says so, in the place of
# the panic the Rust tests catch; it carries no outcome anyone reads.
# =============================================================================

from hostkeeper_hook import Class, Outcome

from .reason import Reason, Report


struct Done(Copyable, Movable):
    """How a step ended and what it tells the updater."""

    var outcome: Outcome
    """The exit status."""
    var report: Report
    """The last line."""
    var killed: Bool
    """The step was ended by a kill point: a process killed there (tests
    only)."""

    def __init__(out self, outcome: Outcome, var report: Report):
        self.outcome = outcome
        self.report = report^
        self.killed = False

    @staticmethod
    def success() -> Done:
        """A step that ended with nothing to tell."""
        return Done(Outcome.SUCCESS, Report())

    @staticmethod
    def success_with(detail: String) -> Done:
        """A success that says why nothing was done."""
        var done = Done.success()
        done.report.detail = Optional[String](detail.copy())
        return done^

    @staticmethod
    def failure(reason: Reason, var detail: String) -> Done:
        """A failure of the step's own: exit 1, a `release` matter."""
        return Done(Outcome.FAILURE, Report.failure(reason, detail^))

    @staticmethod
    def environment(reason: Reason, var detail: String) -> Done:
        """A failure of something shared (the store, the host): exit 1, not
        the release's doing."""
        var done = Done.failure(reason, detail^)
        done.report.class_ = Class.ENVIRONMENT
        return done^

    @staticmethod
    def halt(reason: Reason, var detail: String) -> Done:
        """No version can repair this: exit 76."""
        return Done(Outcome.HALT, Report.failure(reason, detail^))

    @staticmethod
    def kill() -> Done:
        """The step was ended by a kill point."""
        var done = Done.success()
        done.killed = True
        return done^

    def irreversible(mut self):
        """Every ending of a step past its commit says so."""
        self.report.reversible = False
