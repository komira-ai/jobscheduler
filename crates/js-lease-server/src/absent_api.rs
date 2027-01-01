//! The operator's settlement of a host that has no `node/` row, by name.
//!
//! ```text
//! POST /v1/hosts/{host}/absent/settle
//!
//! 200 {"host": "host-a", "lost": ["job-a", "job-b"]}
//! ```
//!
//! The job pass ends the jobs of a host that holds a live allocation and has no `node/` row
//! ([`crate::job_loss::lose_absent`]), except while the brake on mass absence holds: more than
//! one host, and more than half of the hosts that hold a live allocation, read absent in one
//! pass, which says the store's rows are wrong, not the hosts ([`crate::job_loss::brakes`]).
//! The brake releases by itself only when rows come back; no clock releases it. This route is
//! how an operator settles a host they know is gone while it holds: the host's allocations are
//! settled at once, as the pass settles an absent host's (each job lost, or queued for its next
//! attempt when its retry policy leaves one, its allocation freed), each in a commit that checks
//! the host's row is still absent ([`crate::job_loss::settle_absent`]). It settles a host the
//! same way when the brake does not hold, a settlement the next pass would make anyway.
//! `docs/runbooks/absent-rows.md` says when to use it.
//!
//! The route is behind the client token, like the brake reset of a pool
//! ([`crate::brake_api`]) and the end of an orphan ([`crate::orphan_api`]). Its answers:
//!
//! - 200 `{host, lost}`: the jobs of the host that were lost, in id order (a job retried is not
//!   listed: it is queued for its next attempt);
//! - 401: no client token;
//! - 404 `unknown-host`: a server without the job service, or a name that is no host id;
//! - 404 `nothing-held`: the host has no row and holds no live allocation, so there is nothing
//!   to settle (a host settled before, or a name that is no host's);
//! - 409 `host-present`: the host has a `node/` row; it is not absent, and nothing is written;
//! - 409 `row-moved`: the host's row came back (a hello) during the settlement; what was settled
//!   before it stays, and the host's first listing judges the rest;
//! - 503 `state-write-failed`: the store failed; what was settled before the failure stays, and
//!   asking again settles the rest.

use std::sync::Arc;

use axum::Json;
use axum::Router;
use axum::extract::{Path, State};
use axum::http::StatusCode;
use axum::middleware::from_fn_with_state;
use axum::response::{IntoResponse, Response};
use axum::routing::post;
use js_jobs::JobStoreError;
use js_types::HostId;
use serde::Serialize;
use tracing::{info, warn};

use crate::agents::Agents;
use crate::api::{Shared, authenticate};
use crate::job_loss::{self, Settlement};
use crate::job_store::ServerJobs;
use crate::store::names::ABSENT_SETTLE;
use crate::wire::ApiError;

/// The route, behind the client token, over the job tables and the meter of `agents`.
pub(crate) fn router(shared: Arc<Shared>, agents: Arc<Agents>) -> Router {
    Router::new()
        .route("/v1/hosts/{host}/absent/settle", post(settle))
        .layer(from_fn_with_state(shared, authenticate))
        .with_state(agents)
}

/// The 200 body.
#[derive(Serialize)]
struct Settled {
    host: String,
    lost: Vec<String>,
}

async fn settle(
    State(agents): State<Arc<Agents>>,
    Path(host): Path<String>,
) -> Result<Response, ApiError> {
    let unknown = || ApiError::coded(StatusCode::NOT_FOUND, "unknown-host");
    let jobs: Arc<ServerJobs> = agents.jobs.clone().ok_or_else(unknown)?;
    let host = HostId::new(&host).map_err(|_| unknown())?;
    let asked = host.clone();
    let settled = crate::util::blocking(move || {
        let settle = || job_loss::settle_absent(&jobs, &asked, agents.meter().sink());
        js_state::named(ABSENT_SETTLE, settle)
    })
    .await;
    let lost = match settled {
        Ok(Settlement::Lost(lost)) => lost,
        Ok(Settlement::Present) => {
            return Err(ApiError::coded(StatusCode::CONFLICT, "host-present"));
        }
        Ok(Settlement::NothingHeld) => {
            return Err(ApiError::coded(StatusCode::NOT_FOUND, "nothing-held"));
        }
        Err(JobStoreError::NodeMoved { .. }) => {
            info!(%host, "the host's row came back while an operator settled its jobs; the rest are kept");
            return Err(ApiError::coded(StatusCode::CONFLICT, "row-moved"));
        }
        Err(error) => {
            warn!(%host, %error, "an operator's settlement of an absent host failed");
            let unavailable = StatusCode::SERVICE_UNAVAILABLE;
            return Err(ApiError::coded(unavailable, "state-write-failed"));
        }
    };
    info!(%host, lost = lost.len(), "an operator settled the jobs of a host with no node row");
    let body = Settled {
        host: host.as_str().to_owned(),
        lost: lost.iter().map(ToString::to_string).collect(),
    };
    Ok((StatusCode::OK, Json(body)).into_response())
}

#[cfg(test)]
#[path = "absent_api_tests.rs"]
mod tests;
