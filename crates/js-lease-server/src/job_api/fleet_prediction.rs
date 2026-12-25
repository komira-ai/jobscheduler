//! A placement's prediction as `GetUsage` tells it ([`wire::PlacementPrediction`]), mapped from
//! the [`js_types::Prediction`] an ended booking keeps.

use js_proto::v1 as wire;
use js_types::{CpuBasis, CurveMode, HostProjection, MemoryBasis, Prediction, Slots};

/// The prediction as the wire has it: the mode, the job's CPU and memory with their bases (the
/// curve's 65 values only for a curve basis, the failed checks only for a gated one), the 65
/// values of its kind's curve when the prediction recorded one, and the host's CPU and memory
/// projections when the placer had them.
pub(super) fn wire_of(prediction: &Prediction) -> wire::PlacementPrediction {
    let mode = match prediction.mode {
        CurveMode::Shadow => wire::PredictionMode::Shadow,
        CurveMode::On => wire::PredictionMode::On,
    };
    let (cpu_basis, cpu_curve, failed) = match &prediction.cpu.basis {
        CpuBasis::Curve(slots) => (wire::PredictionBasis::Curve, values(slots), Vec::new()),
        CpuBasis::Named => (wire::PredictionBasis::Named, Vec::new(), Vec::new()),
        CpuBasis::NoProfile => (wire::PredictionBasis::NoProfile, Vec::new(), Vec::new()),
        CpuBasis::Gated(checks) => (
            wire::PredictionBasis::Gated,
            Vec::new(),
            checks.failed().into_iter().map(str::to_owned).collect(),
        ),
    };
    let (memory_basis, memory_curve) = match &prediction.memory.basis {
        MemoryBasis::Curve(slots) => (wire::PredictionBasis::Curve, values(slots)),
        MemoryBasis::Named => (wire::PredictionBasis::Named, Vec::new()),
        MemoryBasis::NoProfile => (wire::PredictionBasis::NoProfile, Vec::new()),
        MemoryBasis::Unscored => (wire::PredictionBasis::Unscored, Vec::new()),
        MemoryBasis::HeldOut => (wire::PredictionBasis::HeldOut, Vec::new()),
    };
    wire::PlacementPrediction {
        at_ms: prediction.at_ms,
        mode: i32::from(mode),
        cpu: Some(wire::CpuPrediction {
            flat_millis: prediction.cpu.flat_millis,
            basis: i32::from(cpu_basis),
            curve_millis: cpu_curve,
            failed_checks: failed,
            judged_by_curve: prediction.cpu.booked_by_curve,
            kind_curve_millis: prediction
                .cpu
                .kind_curve
                .as_ref()
                .map(values)
                .unwrap_or_default(),
        }),
        memory: Some(wire::MemoryPrediction {
            flat_mib: prediction.memory.flat_mib,
            basis: i32::from(memory_basis),
            curve_mib: memory_curve,
        }),
        host_cpu: prediction.host_cpu.as_ref().map(projection),
        host_memory: prediction.host_memory.as_ref().map(projection),
    }
}

/// The 65 values of a curve.
fn values(slots: &Slots) -> Vec<u64> {
    slots.as_slice().to_vec()
}

/// A host's projection as the wire has it.
fn projection(host: &HostProjection) -> wire::HostProjection {
    wire::HostProjection {
        charged: values(&host.charged),
        residual: host.residual,
        limit: host.limit,
    }
}

#[cfg(test)]
#[path = "fleet_prediction_tests.rs"]
mod tests;
