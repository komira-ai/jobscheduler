# =============================================================================
# dropped.mojo: what a submit's answer says the server dropped.
#
# The port of `jobs/dropped.rs` of the Rust crate js-client. A server released
# before `JobSpec.retry` (field 70) and `JobSpec.callback` (field 71) skips
# them as unknown fields: it takes the job, runs it once and calls nothing
# back, and the spec its answer echoes carries neither. A server that knows
# them echoes each it took, the callback with its signing key empty, so the
# callback is judged by the message's presence alone.
# =============================================================================

from js_proto.service import SubmitJobRequest, SubmitJobResponse


@fieldwise_init
struct DroppedPolicy(Equatable, ImplicitlyCopyable, Movable, Writable):
    """A field of a submitted job's spec that the request set and the
    answer's spec does not carry: the server dropped it, and the job runs
    without it. `RETRY` (`spec.retry`): the job runs once, whatever its
    policy said. `CALLBACK` (`spec.callback`): the job's end is never called
    back. It writes `field()`."""

    var value: Int

    comptime RETRY = DroppedPolicy(0)
    comptime CALLBACK = DroppedPolicy(1)

    def field(self) -> String:
        """The spec field's name, as the gateway's JSON names it: `retry` or
        `callback`."""
        if self.value == 0:
            return String("retry")
        return String("callback")

    def __eq__(self, other: Self) -> Bool:
        return self.value == other.value

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.field())


def dropped_policies(
    sent: SubmitJobRequest, answered: SubmitJobResponse
) -> List[DroppedPolicy]:
    """The policies `sent` set that the job spec of `answered` does not
    carry, the retry policy before the callback; empty when the server kept
    every one it was sent, or none was sent. An answer without a job or a spec
    carries none, so every policy sent is reported."""
    var asked_retry = False
    var asked_callback = False
    if sent.spec:
        asked_retry = Bool(sent.spec.value().retry)
        asked_callback = Bool(sent.spec.value().callback)
    var echoed_retry = False
    var echoed_callback = False
    if answered.job and answered.job.value().spec:
        echoed_retry = Bool(answered.job.value().spec.value().retry)
        echoed_callback = Bool(answered.job.value().spec.value().callback)
    var out = List[DroppedPolicy]()
    if asked_retry and not echoed_retry:
        out.append(DroppedPolicy.RETRY)
    if asked_callback and not echoed_callback:
        out.append(DroppedPolicy.CALLBACK)
    return out^
