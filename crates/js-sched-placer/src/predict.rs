//! What each placement of a walk predicts, kept for its commit (`js_types::Prediction`): under
//! `--placement-curves shadow` and `on`, when the walk places a job on a host, the job's own CPU
//! and memory (its class's curve, or its flat number and why), its kind's curve when its class
//! and target class have no curve and its kind has one (`--placement-kind-curves`), and the host's
//! CPU sum and
//! memory sum ([`super::memory_room::HostCharge`]) as the walk held them before the job was
//! added. The stored prediction keeps its 65 slots (the first 64 of 2 s and one of the rest), so
//! what is written is read by the build before: a job's CPU curve is its largest figure in each
//! slot, the 65th being the largest figure from 128 s on, and the host's CPU is the largest total
//! of its sum over each slot, less what the scheduler holds beyond its jobs, which the projection
//! keeps as its residual, with the host's cores as its limit. The host's memory is the same for
//! its memory sum, in MiB rounded up, with the memory the host can book as its limit. Nothing is
//! predicted under `off`. The prediction places, books and refuses nothing: it rides in the
//! placement's commit.
//! A placement with a kind curve also logs one line, under the target
//! `js_sched_placer::sizes::profile`, with the kind mode and whether its host booked it by curve
//! (under `--placement-kind-curves on`, by the kind's).

use js_jobs::{Booked, JobId, Placement};
use js_types::sched::FarmTime;
use js_types::{
    CurveMode, HostId, HostProjection, MemoryBasis, MemoryPrediction, Prediction as Predicted,
    Slots,
};
use tracing::info;

use super::{Engine, Walker};
use crate::sizes::Curves;

/// One mebibyte.
const MIB: u64 = 1 << 20;

/// A table of `charges` with its `residual` and `limit` as a projection; `None` unless it has
/// the prediction's slots.
fn projection(charges: &[u64], residual: u64, limit: u64) -> Option<HostProjection> {
    Slots::new(charges.to_vec()).map(|charged| HostProjection {
        charged,
        residual,
        limit,
    })
}

impl Engine {
    /// Keeps the prediction of `walker`'s placement on `host` at `now`, to be committed with it
    /// ([`Engine::decided`]). Called before the job is added to the host's tables. Nothing under
    /// [`Curves::Off`].
    pub(super) fn predict(&mut self, walker: &Walker, host: &HostId, now: FarmTime) {
        let mode = match self.curves {
            Curves::Off => return,
            Curves::Shadow => CurveMode::Shadow,
            Curves::On => CurveMode::On,
        };
        let booked_by_curve = self.books_by_curve(host) & walker.curve.is_some();
        let kind = walker.kind_curve.as_ref();
        if let Some(kind) = kind {
            info!(
                target: "js_sched_placer::sizes::profile",
                job = %walker.job,
                class = %walker.class.as_deref().unwrap_or_default(),
                kind = %kind.name,
                %host,
                kind_mode = %self.sizes.kind_curves().as_str(),
                booked_by_curve,
                // The words predate curves booked from a class's first run, when the class had no
                // passing curve; they stay the same so a search of the logs finds both releases'.
                "placement curves: a job whose class has no passing curve has its kind's curve"
            );
        }
        let cpu = js_types::CpuPrediction {
            flat_millis: walker.request.resources.cpu_millis,
            basis: walker.cpu_basis.clone(),
            booked_by_curve,
            kind_curve: kind.map(|kind| kind.slots.clone()),
        };
        let flat_bytes = walker.charge.memory_bytes;
        let basis = match self.memory_key_of(&walker.job) {
            Some(key) => self.sizes.memory_basis(&key, flat_bytes, now),
            None => MemoryBasis::Named,
        };
        let memory = MemoryPrediction {
            flat_mib: flat_bytes.div_ceil(MIB),
            basis,
        };
        let host_cpu = self.book.tables.get(host);
        let host_cpu = host_cpu.and_then(|t| projection(&t.projected(), t.leases(), t.limit()));
        let host_memory = self.remaining.charges.get(host).and_then(|charge| {
            let held: Vec<u64> = charge.projected().iter().map(|b| b.div_ceil(MIB)).collect();
            projection(
                &held,
                charge.leases().div_ceil(MIB),
                charge.limit().div_ceil(MIB),
            )
        });
        let prediction = Predicted {
            at_ms: now.as_millis(),
            mode,
            cpu,
            memory,
            host_cpu,
            host_memory,
        };
        self.book.predictions.insert(walker.job.clone(), prediction);
    }

    /// The placement of the walk's `walker` on `host` as the commit takes it: the job, its host,
    /// what it books and the prediction made of it, when one was.
    pub(in super::super) fn decided(
        &mut self,
        walker: Walker,
        host: HostId,
    ) -> (JobId, HostId, Booked, Placement) {
        let prediction = self.book.predictions.remove(&walker.job);
        let placement = Placement {
            prediction,
            ..Placement::default()
        };
        (walker.job, host, walker.booked, placement)
    }
}
