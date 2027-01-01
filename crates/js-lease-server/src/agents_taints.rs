//! The taint of a host job on the host's binding: written after the pass that placed the job
//! ([`Agents::keep_taints`]) and put back at start from the job store's taint rows
//! ([`restore_job_taints`]); the operator's clear of a host's taint ([`Agents::clear_taint`]);
//! and the log lines of a host's taint: stored from a heartbeat, cleared by the agent's report
//! of the clear (`by="agent"`), by its saying it holds none (`by="agent-holds-none"`, which
//! names the taint the registry held before the beat) or by the operator, and put back.
//!
//! The placement commit writes `taint/<host>` in the job store, and the host's binding lives
//! in another store (the `--store` state store, or the `.agents` file), so the two cannot be
//! one transaction. The job store's row holds the taint until the binding does: once the
//! binding with the taint is written, the row is deleted ([`js_jobs::JobStore::drop_taints`]),
//! so the binding is the taint's one record from then on, as it is for every other taint. A
//! crash between the two writes, or a write that fails, leaves the row, and the next start puts
//! it on the binding.

use std::collections::BTreeMap;
use std::sync::Arc;

use js_agent_wire::Taint;
use js_jobs::{HOST_JOB_TAINT, JobId};
use js_registry::{Binding, Registry};
use js_types::HostId;
use tracing::{error, info, warn};

use super::{Agents, CordonFault};
use crate::agent_state::BindingStore;
use crate::error::StartupError;
use crate::host_lane::on_host_lane;
use crate::job_store::ServerJobs;
use crate::store::names::TAINTS;
use crate::util::blocking;

impl Agents {
    /// Writes the bindings of `hosts`, the hosts a pass over the queued jobs tainted
    /// ([`Agents::place_jobs`]), each with the job whose placement tainted it, with the taint
    /// the registry now holds for them: committed in
    /// one transaction with the store, saved to the file without it, under
    /// [`Agents::host_writes`] ([`Agents::save_bindings`]); then deletes the job store's taint
    /// rows of those of them that have a binding, each while it still names its job. Nothing for
    /// no hosts. A write that fails is
    /// logged and leaves the rows: the tick's save writes the bindings again, and the next start
    /// puts each row left on its binding and deletes it.
    pub(crate) async fn keep_taints(self: &Arc<Self>, hosts: Vec<(HostId, JobId)>) {
        if hosts.is_empty() {
            return;
        }
        if !self.save_bindings().await {
            warn!(
                ?hosts,
                "a host job's taint is not written to the binding; the next tick writes it"
            );
            return;
        }
        let bound = self.registry.bindings();
        let kept: Vec<(HostId, JobId)> = hosts
            .into_iter()
            .filter(|(host, _)| bound.contains_key(host))
            .collect();
        let this = Arc::clone(self);
        let dropped = blocking(move || {
            let dropped = || {
                this.jobs
                    .as_ref()
                    .map_or(Ok(()), |jobs| jobs.drop_taints(&kept))
            };
            js_state::named(TAINTS, dropped)
        })
        .await;
        if let Err(error) = dropped {
            warn!(%error, "a host job's taint row is not deleted; the next start deletes it");
        }
    }

    /// Takes the taint the store holds for `host` into the registry
    /// ([`Registry::take_stored_taint`]) after [`Agents::keep_taint`] failed for a beat's taint:
    /// the commit is conditional on the taint the registry holds, which another server's change
    /// can leave behind the store's, and a registry that stays behind fails every beat of that
    /// agent that reaches this server the same way. The failure does not say whether the store
    /// was out or held another taint, so this runs after either: for an outage the read fails
    /// too and the registry is left as it was, and when the store was back or only the commit
    /// failed the store holds what the registry does and nothing changes. A host with no
    /// binding row in the store (or in file mode) is left as it is, as is a taint the server
    /// made itself. Logs one line when the registry took a taint or ended one. The caller holds
    /// [`Agents::host_writes`] and answers the beat with the error it got.
    pub(super) async fn resync_taint(self: &Arc<Self>, host: &HostId) {
        let this = Arc::clone(self);
        let named = host.clone();
        let Ok(Some(binding)) = blocking(move || this.store.stored(&named)).await else {
            return;
        };
        let stored = binding.taint().cloned();
        let reason = stored.as_ref().map(|taint| taint.reason.clone());
        if self.registry.take_stored_taint(host, stored) {
            info!(
                %host,
                reason,
                "the taint another server stored is taken into the registry after a refused commit"
            );
        }
    }

    /// Logs that a heartbeat of `host` ended the taint the registry holds for it by saying the
    /// agent holds none (`tainted` false), with the reason of the taint held, before the
    /// registry records the beat. The caller has committed the clear; nothing is logged for a
    /// host the registry does not hold.
    pub(super) fn log_agent_holds_none(&self, host: &HostId) {
        let held = self.registry.own_host(host).and_then(|own| own.host.taint);
        held.iter()
            .for_each(|taint| log_cleared(host, taint, "agent-holds-none"));
    }

    /// Clears the taint the registry holds for `host`, as the operator's `ClearHostTaint`
    /// asks, and returns the taint it cleared; `None`, with nothing written, for a host that
    /// has none (in file mode the file is still saved, which writes nothing when it is current,
    /// so a repeat after a failed save is the retry). It is the clear of a heartbeat's `taint_cleared` made without the agent's
    /// report, in the same order and under the same gate: under [`Agents::host_writes`] the
    /// binding without the taint is committed first, by the compare-and-set of
    /// [`Agents::keep_taint`] (refused when the store holds another taint than this server's),
    /// then the registry forgets the taint, then in file mode the file is saved. It does not
    /// reach the agent, which reports its own taint again if its marker still holds it. A host
    /// job's taint row still in the job store is put back at the next start, so the clear
    /// follows that start.
    ///
    /// # Errors
    ///
    /// [`CordonFault::NotHeld`] for a host the registry does not hold and the rows do not
    /// know ([`Agents::take_from_rows`]); [`CordonFault::Unsaved`] when the rows could not be
    /// read, the commit failed or was refused (nothing changed), or in
    /// file mode when the save after it did (the clear holds on this server).
    pub(crate) async fn clear_taint(
        self: &Arc<Self>,
        host: &HostId,
    ) -> Result<Option<Taint>, CordonFault> {
        // On the host lane, as everything under the gate ([`crate::host_lane`]).
        on_host_lane(self.clear_taint_on_lane(host)).await
    }

    /// [`Agents::clear_taint`], its store work on the host lane.
    async fn clear_taint_on_lane(
        self: &Arc<Self>,
        host: &HostId,
    ) -> Result<Option<Taint>, CordonFault> {
        let gate = self.host_writes.lock().await;
        self.take_from_rows(host).await?;
        let held = self.registry.own_host(host).ok_or(CordonFault::NotHeld)?;
        if held.host.taint.is_none() {
            drop(gate);
            self.saved().await?;
            return Ok(None);
        }
        self.keep_taint(host, None).await.map_err(|error| {
            error!(%error, "cannot commit the clearing of a host's taint");
            CordonFault::Unsaved
        })?;
        let cleared = self.registry.clear_taint(host);
        cleared
            .iter()
            .for_each(|taint| log_cleared(host, taint, "operator"));
        drop(gate);
        self.saved().await?;
        Ok(cleared)
    }
}

/// Logs that the taint a heartbeat brought for `host` is committed.
pub(super) fn log_stored(host: &HostId, taint: &Taint) {
    info!(
        %host,
        reason = taint.reason.as_str(),
        check = taint.check.as_deref(),
        run_id = taint.run_id.as_deref(),
        "a host's taint is stored from its heartbeat"
    );
}

/// Logs that the taint `taint` of `host` is cleared, `by` the `agent` (its report of the
/// clear), the `agent-holds-none` (its saying it holds no taint) or the `operator`.
pub(super) fn log_cleared(host: &HostId, taint: &Taint, by: &'static str) {
    info!(%host, reason = taint.reason.as_str(), by, "a host's taint is cleared");
}

/// Puts `binding` of `host` back on the registry ([`Registry::restore_tainted`]), `when` that
/// is at `start` or at the `hello` of a host the registry did not know, and logs what it put
/// back: the taint's reason, check and run id and the end of the cordon. The caller has found
/// the registry without the host, so a host it holds after the call was put back here;
/// nothing is logged when the registry took nothing (a binding with neither a taint nor a
/// cordon still to run).
pub(crate) fn put_back(registry: &Registry, host: &HostId, binding: &Binding, when: &'static str) {
    registry.restore_tainted(host, binding.clone());
    if registry.own_host(host).is_none() {
        return;
    }
    let taint = binding.taint();
    info!(
        %host,
        when,
        reason = taint.map(|taint| taint.reason.as_str()),
        check = taint.and_then(|taint| taint.check.as_deref()),
        run_id = taint.and_then(|taint| taint.run_id.as_deref()),
        cordon_until_ms = binding.cordon_until_ms(),
        "a host's stored taint or cordon is put back"
    );
}

/// Takes what the store holds in `binding`, the row of `host` as read `when`, into the registry:
/// [`put_back`] for a host the registry does not know, and for one it knows the taint of the
/// binding when the registry holds none ([`Registry::taint_host`]; the first taint a host has
/// stands, so a taint the registry holds is not replaced). A write of the host's binding made
/// from what the registry holds would otherwise put a binding without the taint over the row
/// that holds it.
pub(crate) fn take_in(registry: &Registry, host: &HostId, binding: &Binding, when: &'static str) {
    if registry.own_host(host).is_none() {
        put_back(registry, host, binding, when);
        return;
    }
    let taint = binding.taint().cloned();
    if taint.is_some_and(|taint| registry.taint_host(host, taint)) {
        info!(%host, when, "a taint another server stored is taken into the registry");
    }
}

/// Puts each taint row of the job store on the binding of its host, when that binding holds
/// no taint: reason [`HOST_JOB_TAINT`], the row's job as the run id. A taint the binding
/// holds already stands (the first taint of a host does). The bindings are then written (in
/// one transaction with the store, to the file without it) and the rows of every host that
/// has a binding deleted, so the bindings hold the taints from here on. A row whose host has
/// no binding is logged, skipped and kept. `flag` is the job service's, which a refusal names,
/// as the job store's own refusals do.
///
/// # Errors
///
/// The taint rows could not be read or deleted, or the bindings could not be written: the
/// start is refused, and `bindings` is left as it was when the bindings could not be written.
pub(super) fn restore_job_taints(
    jobs: &ServerJobs,
    store: &BindingStore,
    bindings: &mut BTreeMap<HostId, Binding>,
    flag: &'static str,
) -> Result<(), StartupError> {
    let rows = jobs.host_taints().map_err(StartupError::because(flag))?;
    let mut merged = bindings.clone();
    let mut kept = Vec::new();
    for (host, row) in rows {
        let Some(bound) = merged.get_mut(&host) else {
            warn!(
                %host,
                job = %row.job,
                "a host job tainted a host with no binding; its taint is not restored"
            );
            continue;
        };
        if bound.taint().is_none() {
            let taint = Taint {
                reason: HOST_JOB_TAINT.to_owned(),
                run_id: Some(row.job.to_string()),
                check: None,
            };
            info!(%host, job = %row.job, "a host job's taint is put back on the host's binding");
            *bound = bound.clone().with_taint(Some(taint));
        }
        kept.push((host, row.job));
    }
    store.restore(&merged).map_err(|error| {
        StartupError::new(flag, format!("cannot write the host bindings: {error}"))
    })?;
    *bindings = merged;
    jobs.drop_taints(&kept).map_err(StartupError::because(flag))
}

#[cfg(test)]
#[path = "agents_taints_tests.rs"]
mod tests;
