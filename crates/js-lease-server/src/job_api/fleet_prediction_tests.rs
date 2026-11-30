//! A prediction's kind curve as `GetUsage` tells it ([`super::wire_of`]).

use js_types::{
    CpuBasis, CpuPrediction, CurveMode, MemoryBasis, MemoryPrediction, PREDICTION_SLOTS,
    Prediction, Slots,
};

use super::wire_of;

/// Slots of `value` at every slot.
fn slots(value: u64) -> Slots {
    Slots::new(vec![value; PREDICTION_SLOTS]).unwrap()
}

/// The wire CPU prediction of a job whose CPU basis is `basis` and whose kind curve is `kind`.
fn told_cpu(basis: CpuBasis, kind: Option<Slots>) -> js_proto::v1::CpuPrediction {
    let prediction = Prediction {
        at_ms: 9_000,
        mode: CurveMode::On,
        cpu: CpuPrediction {
            flat_millis: 1_500,
            basis,
            booked_by_curve: false,
            kind_curve: kind,
        },
        memory: MemoryPrediction {
            flat_mib: 256,
            basis: MemoryBasis::NoProfile,
        },
        host_cpu: None,
        host_memory: None,
    };
    wire_of(&prediction).cpu.unwrap()
}

/// Asserts that a prediction is told with the curve of its job's kind when it holds one,
/// whatever the basis (the kind's 65 values beside a curve basis that booked it, and beside a
/// basis that booked nothing, whose own curve stays empty), and with none when it holds none.
/// Catches a kind curve dropped on the wire, and one told only beside a curve basis.
#[test]
fn a_prediction_is_told_with_the_curve_of_its_kind_when_it_has_one() {
    let booked = told_cpu(CpuBasis::Curve(slots(6)), Some(slots(6)));
    assert_eq!(
        (booked.curve_millis, booked.kind_curve_millis),
        (vec![6; 65], vec![6; 65])
    );
    let recorded = told_cpu(CpuBasis::NoProfile, Some(slots(8)));
    assert_eq!(
        (recorded.curve_millis, recorded.kind_curve_millis),
        (Vec::new(), vec![8; 65])
    );
    let none = told_cpu(CpuBasis::Named, None);
    assert_eq!(none.kind_curve_millis, Vec::<u64>::new());
}
