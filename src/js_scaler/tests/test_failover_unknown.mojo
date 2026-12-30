# =============================================================================
# test_failover_unknown.mojo: an answer that is no answer launches nothing
# else, against the elastic fake on a manual clock.
#
# The port of the first half of
# crates/js-scaler/tests/failover.rs::an_unknown_answer_never_launches_a_second_instance
# (the half that defers a launch is test_a_deferral_never_launches_a_second_instance
# in test_failover_answers.mojo). A lost answer for a launch that landed, against
# a cloud that lists two offers and whose list lags ten minutes: no acquire for
# any offer follows while the record is Unresolved, the cloud makes one machine
# of the first offer only, and when the list shows it the record is that
# machine, with no second acquire.
#
# Catches: an unknown answer taken for a refusal that fails over to the next
# offer, which would make a second machine for one request.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_elastic import Offer
from js_elastic_fake import Billing, Call, Step
from js_scaler import Phase
from js_scaler.fixtures import offer, settings
from js_scaler.testing_cloud import Sim, phase_text, pool_name


# (ported)
def test_a_lost_answer_never_launches_a_second_instance() raises:
    var both = List[Offer]()
    both.append(offer("a10", 60))
    both.append(offer("b", 90))
    var sim = Sim(settings(pool_name()), Billing.Lambda)
    sim.use_offers(both^)
    sim.lag_list(10 * 60000)
    var steps = List[Step]()
    steps.append(Step.Lost(True))
    sim.fake.script(Call.Acquire, steps)
    sim.waiting = 1

    sim.run(2)
    assert_equal(sim.phase_text(), phase_text(Phase.Unresolved))
    sim.run(5)
    assert_equal(sim.phase_text(), phase_text(Phase.Unresolved))
    assert_equal(sim.acquires(), 1)
    assert_equal(sim.fake.launched(), 1)

    sim.run(30)
    assert_equal(sim.phase_text(), phase_text(Phase.Registered))
    assert_equal(sim.acquires(), 1)
    assert_equal(sim.fake.launched(), 1)
    assert_equal(len(sim.answers), 1)
    assert_true(sim.answers[0].is_unknown())
    var truth = sim.fake.truth()
    for i in range(len(truth)):
        assert_equal(truth[i].offer, "a10")


def main() raises:
    test_a_lost_answer_never_launches_a_second_instance()
    print("test_a_lost_answer_never_launches_a_second_instance: PASS")
