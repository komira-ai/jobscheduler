//! The job bound: what the agent does with the jobs it holds when the server has been silent
//! for as long as the limit its welcome told leaves it (the server's `silence_limit_ms`, `L`).
//!
//! The server ends the jobs of a host `LOST` at `L` after the last beat it applied. The agent
//! counts from the same beat, which it knows as the last 200 welcome or 200 heartbeat answer
//! (the session stamps it on the *heard* [`Contact`], which a 503 or a 409 never moves), and
//! stops its jobs at `A = L - stop grace - `[`SILENCE_MARGIN`], so that none runs when the
//! server gives the job away.
//!
//! - At `A` every job the agent holds that is live (running, waiting to start, or creating)
//!   is asked to stop for the silence, its fence is retired and written to the state root,
//!   and a finding says so. Then every container that runs is stopped together
//!   ([`Runtime::stop_all`](crate::lifecycle::Runtime::stop_all)): SIGTERM to all, one stop
//!   grace for all, then a kill of the survivors. A waiting job ends `failed_to_start`, a
//!   running one `killed`, each with the detail `silence-stop`. A job whose create is under
//!   way keeps the cause, so it is stopped as soon as its create answers. A job that exited
//!   by itself first keeps its own end. A stop that failed is made again, alone, by the next
//!   step, as any stop is.
//! - Without a limit (a welcome without the field clears it) nothing is stopped.
//! - The age of the silence is the larger of two: the age on the lifecycle's own clock, and
//!   the age by the wall clock from the Unix time the stamp was seen at (when the clock has
//!   one). A suspended machine, whose own clock may stand still, or a step of the wall clock,
//!   can so only make the agent stop early, never late.
//! - The heard time and the limit are kept in the state root (`silence_record`) whenever
//!   they change, and a new process that is given the contact applies them before its first
//!   hello, so a restart cannot reset the count. Without a record the count starts when the
//!   process arms the bound.
//! - The bound also cuts the intake bound: `--silence-stop` is used as the least of itself
//!   and `A` less a second, and a finding says so once when it is cut.

use std::path::Path;
use std::time::Duration;

use super::Lifecycle;
use super::job::{Cause, Stage};
use super::silence_record::{self, Record};
use crate::lifecycle::runtime::{RunHandle, Status};
use crate::lifecycle::silence::{fits_limit, job_bound_ms};
use crate::lifecycle::{Contact, Event, Finding, code};

/// What the lifecycle keeps to stop its jobs after a silence of the server.
#[derive(Default)]
pub(super) struct JobBound {
    /// When the server last applied a beat of this host, as the session heard it; the bound
    /// is armed once this is set.
    heard: Option<Contact>,
    /// When the bound was armed, on the clock: the silence counts from here until the first
    /// stamp, when no record says earlier.
    armed_ms: u64,
    /// The limit `L` in milliseconds, from the last welcome, or from the record until one
    /// comes; none when the last welcome told none.
    limit_ms: Option<u64>,
    /// A welcome told the limit, so the record's no longer applies.
    told: bool,
    /// The stamp last seen on the contact.
    seen: Option<u64>,
    /// The Unix time in milliseconds of that stamp, from the clock when the stamp was seen,
    /// or from the record before any stamp.
    heard_unix_ms: Option<u64>,
    /// The start of the silence the jobs were last stopped for: once for each.
    stopped_for: Option<u64>,
    /// What the state root holds.
    written: Record,
    /// A failure to write the record was reported, and no write has passed since.
    write_told: bool,
    /// The intake bound a finding was last made for, when `--silence-stop` was cut to it.
    clamp_told: Option<u64>,
}

impl JobBound {
    /// Arms the bound on `heard` at `now_ms`, from `record` when the state root held one.
    fn arm(&mut self, heard: Contact, now_ms: u64, record: Option<Record>) {
        let record = record.unwrap_or_default();
        self.heard_unix_ms = record.heard_unix_ms;
        if !self.told {
            self.limit_ms = record.limit_ms;
        }
        self.written = record;
        self.heard = Some(heard);
        self.armed_ms = now_ms;
        self.seen = None;
        self.stopped_for = None;
    }

    /// The job bound `A` in milliseconds, when the bound is armed and a limit gives one.
    fn bound_ms(&self, stop_grace: Duration) -> Option<u64> {
        self.heard.as_ref()?;
        self.limit_ms
            .and_then(|limit| job_bound_ms(limit, stop_grace))
    }

    /// The bound on starting work: `flag_ms` (`--silence-stop`), or `A` less a second when
    /// that is less.
    pub(super) fn intake_ms(&self, flag_ms: u64, stop_grace: Duration) -> u64 {
        self.bound_ms(stop_grace)
            .map_or(flag_ms, |bound| flag_ms.min(bound.saturating_sub(1000)))
    }

    /// Takes the stamp of the contact when it moved: the Unix time of the stamp is the clock's
    /// now less how long ago the stamp was made.
    fn observe(&mut self, now_ms: u64, unix_ms: Option<u64>) {
        let stamp = self.heard.as_ref().and_then(Contact::last);
        if stamp == self.seen {
            return;
        }
        self.seen = stamp;
        if let (Some(stamp), Some(unix)) = (stamp, unix_ms) {
            self.heard_unix_ms = Some(unix.saturating_sub(now_ms.saturating_sub(stamp)));
        }
    }

    /// How long the server has been silent, the larger of the age on the lifecycle's clock and
    /// the age by the Unix time, and the start of the silence on the lifecycle's clock.
    fn age(&self, now_ms: u64, unix_ms: Option<u64>) -> (u64, u64) {
        let since = self.seen.unwrap_or(self.armed_ms);
        let own = now_ms.saturating_sub(since);
        let wall = unix_ms.zip(self.heard_unix_ms);
        let wall = wall.map_or(0, |(now, heard)| now.saturating_sub(heard));
        (own.max(wall), since)
    }

    /// The record the state root should hold: the heard time and the limit while there is a
    /// limit, nothing otherwise (a server that tells none is never counted against).
    fn wanted(&self) -> Record {
        match self.limit_ms {
            Some(limit) => Record {
                heard_unix_ms: self.heard_unix_ms,
                limit_ms: Some(limit),
            },
            None => Record::default(),
        }
    }

    /// Writes the record to the state root `root` when it is not what is there. A failure is
    /// reported once and tried again at the next step.
    fn save(&mut self, root: &Path, events: &mut Vec<Event>) {
        let wanted = self.wanted();
        if wanted == self.written {
            return;
        }
        match silence_record::write(root, &wanted) {
            Ok(()) => {
                self.written = wanted;
                self.write_told = false;
            }
            Err(why) if !self.write_told => {
                self.write_told = true;
                events.push(Event::Finding(Finding {
                    run_id: None,
                    code: code::SILENCE_RECORD_FAILED,
                    message: format!("the record of the silence could not be written: {why}"),
                }));
            }
            Err(_) => {}
        }
    }

    /// The intake bound `--silence-stop` (`flag_ms`) is cut to by the job bound `bound_ms`,
    /// the first time it is cut to that.
    fn newly_clamped(&mut self, flag_ms: u64, bound_ms: u64) -> Option<u64> {
        let cut = bound_ms.saturating_sub(1000);
        (cut < flag_ms && self.clamp_told != Some(cut)).then(|| {
            self.clamp_told = Some(cut);
            cut
        })
    }
}

impl Lifecycle {
    /// Arms the job bound: from now on the server's silence is counted on `heard`, which the
    /// session stamps only at a 200 welcome or a 200 heartbeat answer. It counts from the
    /// stamp; before the first one, from the record in the state root of when the server was
    /// last heard (so a restart cannot reset the count, and a job taken over past the bound is
    /// stopped at the first step); without a record, from this call. The limit the record held
    /// applies until a welcome tells one ([`Lifecycle::set_silence_limit`]). Without a limit
    /// nothing is stopped.
    pub fn stop_jobs_on_silence(&mut self, heard: Contact) {
        let record = silence_record::read(self.config.state.path());
        let now = self.clock.now_ms();
        self.job_bound.arm(heard, now, record);
    }

    /// Takes the limit the last welcome carried; `None` clears it, and then no job is stopped
    /// for silence. The job bound is the limit less the stop grace less
    /// [`SILENCE_MARGIN`](crate::lifecycle::SILENCE_MARGIN).
    ///
    /// # Errors
    ///
    /// The stop grace plus the margin is not below the limit, so there is no time to stop the
    /// jobs; the text names `--stop-grace`. The caller ends the session, as it does for a
    /// grace the silence bound does not outlast, and the limit is not taken.
    pub fn set_silence_limit(&mut self, limit: Option<Duration>) -> Result<(), String> {
        fits_limit(limit, self.config.stop_grace)?;
        let millis = |limit: Duration| u64::try_from(limit.as_millis()).unwrap_or(u64::MAX);
        self.job_bound.limit_ms = limit.map(millis);
        self.job_bound.told = true;
        Ok(())
    }

    /// At every step, before the jobs are advanced: keeps the heard time, and when the server
    /// has been silent for the job bound, stops every job once for this silence (see the
    /// module).
    pub(super) fn watch_job_bound(&mut self, events: &mut Vec<Event>) {
        let (now, unix) = (self.clock.now_ms(), self.clock.unix_ms());
        let grace = self.config.stop_grace;
        let flag = self.silence.as_ref().map(|watch| watch.bound_ms);
        let bound = &mut self.job_bound;
        if bound.heard.is_none() {
            return;
        }
        bound.observe(now, unix);
        bound.save(self.config.state.path(), events);
        let Some(limit) = bound.bound_ms(grace) else {
            return;
        };
        if let Some(cut) = flag.and_then(|flag| bound.newly_clamped(flag, limit)) {
            let message = format!(
                "--silence-stop is above the job bound of {limit} ms (the server's silence limit \
                 less the stop grace and the margin): the agent stops starting work at {cut} ms"
            );
            events.push(Event::Finding(Finding {
                run_id: None,
                code: code::SILENCE_STOP_CLAMPED,
                message,
            }));
        }
        let (silent, since) = bound.age(now, unix);
        if silent < limit || bound.stopped_for == Some(since) {
            return;
        }
        bound.stopped_for = Some(since);
        self.stop_jobs_for_silence(silent, events);
    }

    /// Stops every live job for the silence: asked to stop (a cause already set stays), its
    /// fence retired and written down, a finding; then the containers that run are stopped
    /// together.
    fn stop_jobs_for_silence(&mut self, silent: u64, events: &mut Vec<Event>) {
        let Self { jobs, retired, .. } = self;
        for job in jobs.iter_mut() {
            if !job.request_stop_for(Cause::Silenced) {
                continue;
            }
            retired.insert_with(&job.run_id, Some(&job.lease_id));
            let message = format!(
                "the server was not heard for {silent} ms: the job is stopped before the server \
                 ends it"
            );
            job.note(code::SILENCE_STOP, message, events);
        }
        // The fences are on disk before any container is signalled.
        self.persist_held(events);
        let mut picked: Vec<(usize, RunHandle)> = Vec::new();
        for (index, job) in self.jobs.iter().enumerate() {
            if let Stage::Running(id) = &job.stage
                && !job.stop_sent
            {
                picked.push((index, id.clone()));
            }
        }
        // A job that exited by itself, or whose end the runtime holds, keeps its own end.
        let runtime = &mut self.runtime;
        picked.retain(|(_, id)| {
            !runtime.ends_held(id) && matches!(runtime.poll(id), Ok(Status::Running))
        });
        if picked.is_empty() {
            return;
        }
        let ids: Vec<RunHandle> = picked.iter().map(|(_, id)| id.clone()).collect();
        let answers = self.runtime.stop_all(&ids, self.config.stop_grace);
        for ((index, _), answer) in picked.iter().zip(answers) {
            let job = &mut self.jobs[*index];
            match answer {
                Ok(()) => job.stop_sent = true,
                Err(why) => job.note(code::STOP_FAILED, why.to_string(), events),
            }
        }
    }
}
