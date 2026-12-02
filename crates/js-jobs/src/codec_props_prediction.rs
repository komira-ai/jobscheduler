//! The generator of the predictions an allocation row may hold: every basis of the CPU and of
//! the memory, either mode, and a host's projection for each resource or none.

use js_types::{
    CpuBasis, CpuPrediction, CurveChecks, CurveMode, HostProjection, MemoryBasis, MemoryPrediction,
    PREDICTION_SLOTS, Prediction, Slots,
};
use proptest::collection::vec;
use proptest::prelude::*;

/// Exactly [`PREDICTION_SLOTS`] values of any size.
fn slots() -> impl Strategy<Value = Slots> {
    vec(any::<u64>(), PREDICTION_SLOTS)
        .prop_map(|values| Slots::new(values).expect("the right count of slots"))
}

/// A host's projection of one resource.
fn projection() -> impl Strategy<Value = HostProjection> {
    (slots(), any::<u64>(), any::<u64>()).prop_map(|(charged, residual, limit)| HostProjection {
        charged,
        residual,
        limit,
    })
}

/// The basis of a CPU prediction, of every kind.
fn cpu_basis() -> impl Strategy<Value = CpuBasis> {
    prop_oneof![
        slots().prop_map(CpuBasis::Curve),
        Just(CpuBasis::Named),
        Just(CpuBasis::NoProfile),
        any::<[bool; 4]>().prop_map(|[scored, shaped, calibrated, usable]| {
            CpuBasis::Gated(CurveChecks {
                scored,
                shaped,
                calibrated,
                usable,
            })
        }),
    ]
}

/// The basis of a memory prediction, of every kind.
fn memory_basis() -> impl Strategy<Value = MemoryBasis> {
    prop_oneof![
        slots().prop_map(MemoryBasis::Curve),
        Just(MemoryBasis::Named),
        Just(MemoryBasis::NoProfile),
        Just(MemoryBasis::Unscored),
        Just(MemoryBasis::HeldOut),
    ]
}

/// A prediction of any shape.
pub(super) fn prediction() -> impl Strategy<Value = Prediction> {
    (
        (
            any::<u64>(),
            prop::sample::select(vec![CurveMode::Shadow, CurveMode::On]),
        ),
        (
            any::<u64>(),
            cpu_basis(),
            any::<bool>(),
            any::<u64>(),
            memory_basis(),
            proptest::option::of(slots()),
        ),
        (
            proptest::option::of(projection()),
            proptest::option::of(projection()),
        ),
    )
        .prop_map(
            |(
                (at_ms, mode),
                (flat_millis, basis, booked_by_curve, flat_mib, memory, kind_curve),
                (host_cpu, host_memory),
            )| Prediction {
                at_ms,
                mode,
                cpu: CpuPrediction {
                    flat_millis,
                    basis,
                    booked_by_curve,
                    kind_curve,
                },
                memory: MemoryPrediction {
                    flat_mib,
                    basis: memory,
                },
                host_cpu,
                host_memory,
            },
        )
}
