# =============================================================================
# js_job_conformance/suite.mojo -- the 15 scenarios, in order, and a run of them
# =============================================================================
#
# `Scenario::ALL` of crates/js-conformance/src/jobs/scenarios.rs (`scenario_
# names`, in the same order), `run_scenario` (the match of `Scenario::run`) and
# `run_all` (`jobs::run`: each scenario on a fresh harness from `H.fresh()`).
# A scenario that fails is a verdict `<ScenarioName>: <note>; <note>...`; a
# scenario whose harness raises something unexpected is a verdict with that
# error's text. `Report` is `JobsReport`.
# =============================================================================

from js_job_conformance.harness import JobHarness
from js_job_conformance.scenarios import (
    cancel_follows_the_state,
    client_is_recorded,
    errors_are_stable,
    illegal_moves,
    result_is_recorded,
    result_waits,
    retention,
    same_id_other_spec,
    states_move_in_order,
    submit_is_idempotent,
)
from js_job_conformance.scenarios_retry import (
    callback_once,
    not_on_cancel,
    not_on_nonzero_exit,
    on_host_loss,
    on_start_failure,
)

comptime SCENARIO_COUNT = 15
"""How many scenarios the suite has."""


def scenario_names() -> List[String]:
    """The 15 scenarios, in the order `run_all` runs them: `Scenario::ALL`."""
    return [
        "SubmitIsIdempotent",
        "SameIdOtherSpecIsRefused",
        "StatesMoveInOrder",
        "IllegalMovesAreRefused",
        "CancelFollowsTheState",
        "ResultWaitsForTheEnd",
        "ResultIsTheRecordedOne",
        "RetentionHoldsUntilItsBound",
        "ErrorsHaveStableCodes",
        "ClientIsRecorded",
        "RetryOnHostLoss",
        "RetryOnStartFailure",
        "NoRetryOnNonzeroExit",
        "NoRetryOnCancel",
        "CallbackOnceAfterRetries",
    ]


def run_scenario[H: JobHarness](mut h: H, index: Int) raises:
    """Runs scenario `index` of `scenario_names` on `h`; raises its verdict
    when it failed."""
    if index == 0:
        submit_is_idempotent(h)
    elif index == 1:
        same_id_other_spec(h)
    elif index == 2:
        states_move_in_order(h)
    elif index == 3:
        illegal_moves(h)
    elif index == 4:
        cancel_follows_the_state(h)
    elif index == 5:
        result_waits(h)
    elif index == 6:
        result_is_recorded(h)
    elif index == 7:
        retention(h)
    elif index == 8:
        errors_are_stable(h)
    elif index == 9:
        client_is_recorded(h)
    elif index == 10:
        on_host_loss(h)
    elif index == 11:
        on_start_failure(h)
    elif index == 12:
        not_on_nonzero_exit(h)
    elif index == 13:
        not_on_cancel(h)
    elif index == 14:
        callback_once(h)
    else:
        raise Error("no scenario " + String(index))


struct Report(Movable):
    """The verdicts of one run, in `scenario_names` order."""

    var names: List[String]
    """Each scenario's name."""
    var verdicts: List[String]
    """Each scenario's verdict: empty when it passed, else its failure's
    text."""

    def __init__(out self):
        self.names = List[String]()
        self.verdicts = List[String]()

    def failed(self) -> List[String]:
        """The names of the scenarios that failed."""
        var failed = List[String]()
        for i in range(len(self.names)):
            if self.verdicts[i].byte_length() > 0:
                failed.append(self.names[i].copy())
        return failed^

    def verdict_of(self, name: String) -> String:
        """The verdict of the scenario `name`: empty when it passed (or none
        has the name)."""
        for i in range(len(self.names)):
            if self.names[i] == name:
                return self.verdicts[i].copy()
        return String("")

    def text(self) -> String:
        """Every scenario with its verdict, a line each."""
        var text = String("")
        for i in range(len(self.names)):
            text += self.names[i] + ": "
            if self.verdicts[i].byte_length() == 0:
                text += "passed\n"
            else:
                text += "FAILED " + self.verdicts[i] + "\n"
        return text^


def run_all[H: JobHarness]() raises -> Report:
    """Runs every scenario, each on a fresh harness from `H.fresh()`."""
    var report = Report()
    var names = scenario_names()
    for i in range(SCENARIO_COUNT):
        var harness = H.fresh()
        var verdict = String("")
        try:
            run_scenario(harness, i)
        except e:
            verdict = String(e)
            if verdict.byte_length() == 0:
                verdict = names[i] + ": failed with no text"
        report.names.append(names[i].copy())
        report.verdicts.append(verdict^)
    return report^
