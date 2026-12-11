//! Starts, stops and listings keyed by job id: `Command::JobStart` and `Command::JobStop`
//! in a reply, `jobs` and `retired_jobs` in a heartbeat, `job_acks` and `retired_acks` in
//! the reply that answers it (see `js_agent_wire::per_job`).
//!
//! A job start is made into a [`JobSpec`] (the run id is the job id, the lease id the
//! allocation id, and the limits are the booked resources with the job's wall limit) and goes
//! through the one start: admission, mounts, slots, refusals and the wall clock. The job is
//! listed in `jobs` with its result inside and acknowledged by `job_acks`.

use std::collections::BTreeMap;

use js_agent_wire::{
    HeldJob, HeldState, JobResult, JobResultAck, JobSpec, JobStartSpec, Limits, RunResult,
    StartKind, StartSizing, StopReason, limits,
};

use super::Lifecycle;
use super::RETIRED_CAP;
use super::job::{Cause, Given, Job};
use crate::lifecycle::{Event, JobFs, code};
use crate::logs::Sink;

/// The most retired job ids a heartbeat lists in `retired_jobs`. Each is at most
/// [`limits::MAX_ID_LEN`] bytes, so the list weighs at most a quarter of the heartbeat body
/// whatever the ids: the stops of a server that sends many and acknowledges none cannot make
/// a heartbeat the server refuses. The tails of the results give way to it (`tails`).
pub const RETIRED_LISTED: usize = 96;
const _: () = assert!(
    RETIRED_LISTED * (limits::MAX_ID_LEN + 3) <= limits::HEARTBEAT_BODY_BUDGET / 4,
    "the retired job ids must fit a quarter of a heartbeat"
);
const _: () = assert!(RETIRED_LISTED < RETIRED_CAP);
const _: () = assert!(RETIRED_LISTED <= limits::MAX_HELD);

/// The start a job start stands for: one job, confined as the start says (`isolation`), with
/// no mounts and no labels of its own, bounded by what its allocation booked and by its own wall limit, with the network
/// and ports it asked for, which the shared admission holds to the runtime's ceiling.
fn run_of(spec: &JobStartSpec) -> JobSpec {
    JobSpec {
        run_id: spec.job_id.clone(),
        lease_id: spec.allocation_id.clone(),
        image: spec.image.clone(),
        run: spec.run.clone(),
        os: spec.os,
        arch: spec.arch,
        native: None,
        args: spec.command.clone(),
        limits: Limits {
            cpu_millis: spec.booked.cpu_millis,
            memory_bytes: spec.booked.memory_bytes,
            disk_bytes: spec.booked.disk_bytes,
            pids: None,
            wall_ms: spec.wall_ms,
        },
        gpu_indices: spec.booked.gpu_indices.clone(),
        mounts: Vec::new(),
        files: spec.files.clone(),
        isolation: spec.isolation,
        labels: BTreeMap::new(),
        heartbeat_seq: 0,
        bundle: None,
        network: spec.network,
        ports: spec.ports.clone(),
    }
}

/// The result `result` of the job `job`, keyed by job id, as its listing carries it, with what
/// the capture saw of its streams (`logs`) when the runtime uploaded them, the code of the
/// host's input that failed (`input_failure`), when one did, what its control group used
/// (`usage`), its CPU and non-file memory second by second (`cpu_series`, `memory_series`),
/// and whether its host's memory killed it (`host_memory`).
pub(super) fn job_result(job: &Job, result: &RunResult) -> JobResult {
    JobResult {
        job_id: result.run_id.clone(),
        allocation_id: result.lease_id.clone(),
        outcome: result.outcome,
        exit_code: result.exit_code,
        detail: result.detail.clone(),
        log_tail: result.log_tail.clone(),
        logs: job.logs,
        input_failure: job.input_failure.clone(),
        usage: job.usage,
        cpu_series: job.cpu_series.clone(),
        memory_series: job.memory_series.clone(),
        host_memory: job.host_memory,
    }
}

impl Lifecycle {
    /// Acts on a job start. It is idempotent on the job id: a start for a job the agent holds changes nothing, and one whose fence
    /// (the job id with the allocation id) is retired is skipped (`Skip::FenceRetired`); the
    /// same job under a new allocation is new work. The job's environment goes to the
    /// runtime by name in order ([`RunSpec::env`](crate::lifecycle::RunSpec::env)); whether
    /// the runtime can carry it is the runtime's to say, never the lifecycle's. So does its
    /// live-log sink once checked ([`Sink::of_start`]); a sink that fails the check costs the
    /// job its live logs and one note ([`code::LOG_SINK_IGNORED`]), and nothing else.
    pub(super) fn start_job(
        &mut self,
        spec: &JobStartSpec,
        received: u64,
        events: &mut Vec<Event>,
    ) {
        let run = run_of(spec);
        if self.may_start(&run, events) {
            let sink = Sink::of_start(spec);
            let given = Given {
                env: spec.env.clone().into_iter().collect(),
                log_sink: sink.clone().ok().flatten(),
                vm: spec.kind == StartKind::Vm,
                host_ports: spec.host_ports.clone(),
                fs: JobFs {
                    layers: spec.layers.clone(),
                    mounts: spec.mounts.clone(),
                },
                placed_at_ms: spec.placed_at_ms,
                fuse: spec.fuse,
                fuse_device: spec.fuse_device,
                xcode: spec.xcode.clone(),
                open_files: spec.booked.open_files,
                sizing: spec.sizing.clone().map(StartSizing::checked),
                egress_class: spec.egress_class,
                principal: spec.principal,
                vm_outputs: spec.vm_outputs.clone(),
            };
            self.admit_and_start(&run, &given, received, events);
            // The start always leaves its job last, running or refused.
            if let Err(why) = sink {
                let job = self.jobs.last_mut().into_iter();
                job.for_each(|job| job.note(code::LOG_SINK_IGNORED, why.clone(), events));
            }
        }
    }

    /// Acts on a job stop. A held job is asked to stop (the stop grace, then a kill) and ends
    /// `killed`; a second stop changes nothing. Its fence is retired
    /// at once, so the list in the state root names it before the stop is reported.
    /// A job the agent does not hold is listed in `retired_jobs` until the server
    /// acknowledges it ([`Lifecycle::answer_stop`]), and its fences are retired as that says.
    /// The stop's `reason`, when it names one, is reported
    /// once ([`Event::StopReasoned`]); it changes nothing of what is stopped, and only which
    /// fences a stop of a job the agent does not hold retires.
    pub(super) fn stop_job(
        &mut self,
        job_id: &str,
        reason: Option<StopReason>,
        events: &mut Vec<Event>,
    ) {
        let held = self.jobs.iter_mut().find(|job| job.run_id == job_id);
        let first = match held {
            Some(job) => {
                let unasked = job.cause.is_none();
                let live = job.request_stop_for(Cause::Stopped);
                self.retired.insert_with(&job.run_id, Some(&job.lease_id));
                unasked & live
            }
            None => self.answer_stop(job_id, reason),
        };
        if let Some(reason) = reason.filter(|_| first) {
            events.push(Event::StopReasoned {
                run_id: job_id.to_owned(),
                reason,
            });
        }
    }

    /// Answers a stop of `job_id`, a job the agent does not hold, and lists it in
    /// `retired_jobs`, once; whether this stop is the one that listed it. The list keeps the
    /// newest [`RETIRED_LISTED`] ids; an older one is listed again when the server resends
    /// its stop.
    ///
    /// The stop names no allocation, and every fence of the job is retired, so a start of it
    /// that arrives after the stop (a cancel that overtook its start) runs nothing; but for
    /// one stop. A stop that says the job's attempt here was replaced
    /// ([`StopReason::Replaced`]), of a job with a fence retired under an allocation it names
    /// (`Retired::attempt_retired`: an attempt the agent held ended here), is for that ended
    /// attempt: the server built it from a listing of the job sent before the agent dropped it
    /// (a reply the worker had not yet applied when the next heartbeat was read), and it
    /// retires nothing more. A late start of that attempt stays fenced by its own allocation,
    /// and the job placed here again under a new allocation runs
    /// (komira-ai/jobscheduler#1295). A cancel, an end, or a stop with no reason or one this
    /// version does not know retires every fence, whatever the agent held.
    fn answer_stop(&mut self, job_id: &str, reason: Option<StopReason>) -> bool {
        let replaced = reason == Some(StopReason::Replaced);
        if !(replaced && self.retired.attempt_retired(job_id)) {
            self.retired.insert(job_id);
        }
        if self.answered.iter().any(|id| id == job_id) {
            return false;
        }
        self.answered.push(job_id.to_owned());
        if self.answered.len() > RETIRED_LISTED {
            self.answered.remove(0);
        }
        true
    }

    /// Reports the jobs a heartbeat reply names unknown to the server (`unknown`) when they
    /// differ from the last reply's ([`Event::UnknownToServer`]). They are not stopped: the
    /// server holds no record of them, which is no reason to end them.
    pub(super) fn note_unknown(&mut self, unknown: &[String], events: &mut Vec<Event>) {
        if self.unknown_here == unknown {
            return;
        }
        self.unknown_here = unknown.to_vec();
        events.push(Event::UnknownToServer {
            run_ids: self.unknown_here.clone(),
        });
    }

    /// Drops the result of the job a `job_acks` entry names, on a verdict the agent knows.
    pub(super) fn acknowledge_job(&mut self, ack: &JobResultAck) {
        self.drop_result(&ack.job_id, ack.ack);
    }

    /// Stops listing the retired job ids the server recorded.
    pub(super) fn acknowledge_retired(&mut self, acked: &[String]) {
        self.answered.retain(|id| !acked.contains(id));
    }

    /// The jobs the agent holds, for the `jobs` of the next heartbeat: adopted ones first,
    /// then in the order they started, each with its result once it has ended and the
    /// heartbeat has room for it (`listing`: oldest first; a result that waits is carried by a
    /// later heartbeat, its job listed without it meanwhile), and a running one with what it
    /// held at the last step that saw it running, at most [`limits::MAX_MEMORY_BYTES`]. A job
    /// is listed until its container and scratch are gone and its result is acknowledged.
    pub fn held_jobs(&self) -> Vec<HeldJob> {
        let fit = self.fit();
        self.jobs
            .iter()
            .zip(fit.carried)
            .map(|(job, carried)| HeldJob {
                job_id: job.run_id.clone(),
                state: job.held_state(),
                memory_bytes: job
                    .memory_now
                    .filter(|_| job.held_state() == HeldState::Running)
                    .map(|bytes| bytes.min(limits::MAX_MEMORY_BYTES)),
                result: job
                    .result
                    .as_ref()
                    .filter(|_| carried)
                    .map(|result| job_result(job, result)),
            })
            .collect()
    }

    /// The job ids retired on a stop for a job the agent did not hold, for the
    /// `retired_jobs` of the next heartbeat, oldest first, until acknowledged: as many as
    /// the heartbeat has room for beside its jobs, ahead of the results (`listing`); the
    /// others are listed by a later heartbeat.
    pub fn retired_jobs(&self) -> Vec<String> {
        let fit = self.fit();
        self.answered.iter().take(fit.retired).cloned().collect()
    }
}
