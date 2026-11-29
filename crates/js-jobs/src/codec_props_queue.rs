//! The strategies of a job's queue trail (its status and events), for the codec's properties.

use super::*;

fn queue_code() -> impl Strategy<Value = js_types::QueueCode> {
    use js_types::QueueCode as C;
    prop_oneof![
        Just(C::Unspecified),
        Just(C::WaitingForCapacity),
        Just(C::WaitingForWholeHost),
        Just(C::QuotaBackoff),
        Just(C::FailingOver),
        Just(C::Placed),
        Just(C::WaitingForMachine),
        Just(C::WaitingForRetry),
    ]
}

fn event_kind() -> impl Strategy<Value = js_types::JobEventKind> {
    use js_types::JobEventKind as K;
    prop_oneof![
        Just(K::Unspecified),
        Just(K::WaitingForCapacity),
        Just(K::WaitingForWholeHost),
        Just(K::QuotaBackoff),
        Just(K::FailingOver),
        Just(K::Placed),
        Just(K::Requeued),
        Just(K::WaitingForMachine),
        Just(K::RetryScheduled),
    ]
}

fn job_event() -> impl Strategy<Value = crate::JobEvent> {
    (
        store_time(),
        event_kind(),
        ".{0,12}",
        proptest::option::of(host_id()),
    )
        .prop_map(|(at, kind, detail, host)| crate::JobEvent {
            at,
            kind,
            detail,
            host,
        })
}

/// A queue trail as a row could hold it: any code, detail and time, with up to a few more
/// events than the bound.
pub(super) fn queue_trail() -> impl Strategy<Value = crate::QueueTrail> {
    (
        (queue_code(), ".{0,12}", proptest::option::of(store_time())),
        any::<u32>(),
        vec(job_event(), 0..crate::MAX_JOB_EVENTS + 3),
        any::<u32>(),
    )
        .prop_map(|(status, attempts, events, dropped)| {
            crate::QueueTrail::of_row(status, attempts, events, dropped)
        })
}
