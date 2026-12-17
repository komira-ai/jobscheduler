//! [`FakeJobs`]: a job service in memory that the skill's examples run `js` against. It keeps
//! the jobs a run submits and answers four calls as the real service does for a job that no
//! host ever takes:
//!
//! - `SubmitJob` records the job as queued at [`NOW_MS`] for the client `default`, and answers
//!   it. The same id with the same job (every field but the priority) answers the job already
//!   recorded; the same id with another job is refused `job-id-conflict`. In the server's order,
//!   a request without a job is `INVALID_ARGUMENT` (`field: spec`), so is a job whose image is
//!   not pinned by digest, `NAME[:TAG]@sha256:<64 hex>` (`field: spec.image`), and a job with no
//!   wall limit, or one of 0, is refused `wall-time-not-positive`. The fake checks no other
//!   field, and admits every job: it answers as a server whose pool could serve any job and
//!   none of whose hosts takes one.
//! - `GetJob` answers the job, or `NOT_FOUND` (`unknown-job`).
//! - `ListJobs` answers every job, in the order of their ids, or those in one of `states` when
//!   the request names any; one page.
//! - `CancelJob` ends a queued job cancelled at [`NOW_MS`] and answers it; a job already ended
//!   is answered as it is. An unknown id is `NOT_FOUND`.
//!
//! Every other call answers `UNIMPLEMENTED`. The clock never moves, so an answer is the same
//! bytes on every run.

use std::collections::BTreeMap;
use std::io;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use js_client::jobs::{Dialer, Io};
use js_proto::refusal::refusal_status;
use js_proto::v1::job_service_server::{JobService, JobServiceServer};
use js_proto::v1::{
    CancelJobRequest, CancelJobResponse, GetJobRequest, GetJobResponse, Job, JobSpec, JobState,
    JobTimes, ListJobsRequest, ListJobsResponse, RefusalCode, SubmitJobRequest, SubmitJobResponse,
};
use tonic::codegen::tokio_stream;
use tonic::transport::Server;
use tonic::{Request, Response, Status};

/// The instant every job is queued, and a cancelled one ended: a fixed time in milliseconds
/// since the Unix epoch.
pub const NOW_MS: u64 = 1_798_761_600_000;

/// The client every job is recorded for: the name the real service gives the client of its
/// own `--token-file`.
pub const CLIENT: &str = "default";

/// The bytes each direction of a connection's in-memory stream buffers.
const BUFFER: usize = 64 * 1024;

/// The job service in memory. Clones share the jobs.
#[derive(Debug, Clone, Default)]
pub struct FakeJobs {
    jobs: Arc<Mutex<BTreeMap<String, Job>>>,
}

impl FakeJobs {
    /// A service that holds no job.
    #[must_use]
    pub fn new() -> Self {
        Self::default()
    }

    /// A dialer whose every connection is a new in-memory stream that this service serves,
    /// on the runtime of the caller that dials. No port is opened and no name is resolved:
    /// the host and port dialed are ignored.
    #[must_use]
    pub fn dialer(&self) -> Dialer {
        let jobs = self.clone();
        Dialer::new(move |_host, _port| {
            let (client, server) = tokio::io::duplex(BUFFER);
            let incoming = tokio_stream::once(Ok::<_, io::Error>(server));
            let service = JobServiceServer::new(jobs.clone());
            tokio::spawn(Server::builder().serve_with_incoming(service, incoming));
            Box::pin(async move { Ok(Box::new(client) as Box<dyn Io>) })
        })
    }

    fn lock(&self) -> MutexGuard<'_, BTreeMap<String, Job>> {
        self.jobs.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn submit(&self, request: SubmitJobRequest) -> Result<Job, Status> {
        let spec = request
            .spec
            .ok_or_else(|| Status::invalid_argument("field: spec"))?;
        if !pinned(&spec.image) {
            return Err(Status::invalid_argument("field: spec.image"));
        }
        if spec.wall_limit_seconds.unwrap_or(0) == 0 {
            return Err(refusal_status(
                RefusalCode::WallTimeNotPositive,
                "the job has no wall limit, or one of 0",
            ));
        }
        let mut jobs = self.lock();
        let Some(held) = jobs.get(&spec.job_id) else {
            let job = queued(spec);
            jobs.insert(job.id.clone(), job.clone());
            return Ok(job);
        };
        match key(held.spec.clone().unwrap_or_default()) == key(spec) {
            true => Ok(held.clone()),
            false => Err(refusal_status(
                RefusalCode::JobIdConflict,
                "the job id names a different job",
            )),
        }
    }

    fn find(&self, id: &str) -> Result<Job, Status> {
        let jobs = self.lock();
        jobs.get(id)
            .cloned()
            .ok_or_else(|| Status::not_found("unknown-job"))
    }

    fn cancel(&self, id: &str) -> Result<Job, Status> {
        let mut jobs = self.lock();
        let job = jobs
            .get_mut(id)
            .ok_or_else(|| Status::not_found("unknown-job"))?;
        if job.state() == JobState::Queued {
            job.set_state(JobState::Cancelled);
            let times = job.times.get_or_insert_default();
            times.ended_at_ms = Some(NOW_MS);
        }
        Ok(job.clone())
    }

    fn list(&self, request: &ListJobsRequest) -> Vec<Job> {
        let wanted = |job: &&Job| request.states.is_empty() || request.states.contains(&job.state);
        self.lock().values().filter(wanted).cloned().collect()
    }
}

/// The job `spec` makes: queued at [`NOW_MS`] for [`CLIENT`], in its first attempt.
fn queued(spec: JobSpec) -> Job {
    Job {
        id: spec.job_id.clone(),
        spec: Some(spec),
        state: JobState::Queued.into(),
        times: Some(JobTimes {
            queued_at_ms: NOW_MS,
            ..JobTimes::default()
        }),
        client: Some(CLIENT.to_owned()),
        attempt: 1,
        ..Job::default()
    }
}

/// Whether `image` is pinned by digest: a name, then `@sha256:` and 64 lower-case hex digits.
fn pinned(image: &str) -> bool {
    let digest = image
        .split_once("@sha256:")
        .filter(|(name, _)| !name.is_empty());
    digest.is_some_and(|(_, hex)| {
        hex.len() == 64
            && hex
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    })
}

/// What a submit of the same id is compared by: the job without its priority.
fn key(spec: JobSpec) -> JobSpec {
    JobSpec {
        priority: 0,
        ..spec
    }
}

#[tonic::async_trait]
impl JobService for FakeJobs {
    async fn submit_job(
        &self,
        request: Request<SubmitJobRequest>,
    ) -> Result<Response<SubmitJobResponse>, Status> {
        let job = self.submit(request.into_inner())?;
        Ok(Response::new(SubmitJobResponse { job: Some(job) }))
    }

    async fn get_job(
        &self,
        request: Request<GetJobRequest>,
    ) -> Result<Response<GetJobResponse>, Status> {
        let job = self.find(&request.into_inner().job_id)?;
        Ok(Response::new(GetJobResponse { job: Some(job) }))
    }

    async fn list_jobs(
        &self,
        request: Request<ListJobsRequest>,
    ) -> Result<Response<ListJobsResponse>, Status> {
        let jobs = self.list(request.get_ref());
        Ok(Response::new(ListJobsResponse {
            jobs,
            next_page_token: String::new(),
        }))
    }

    async fn cancel_job(
        &self,
        request: Request<CancelJobRequest>,
    ) -> Result<Response<CancelJobResponse>, Status> {
        let job = self.cancel(&request.into_inner().job_id)?;
        Ok(Response::new(CancelJobResponse { job: Some(job) }))
    }
}
