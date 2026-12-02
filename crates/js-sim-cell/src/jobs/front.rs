//! The job front: one unit of work as a job, through the job service's HTTP/JSON gateway
//! (`/v1/jobs`), which every cell's server serves in process.
//!
//! An item submits one job under an id of its own, `sim-job-<n>` ([`JOB_PREFIX`] and the
//! item's number), so a submit sent again is the same job (the service answers a repeat
//! with the job as it stands). The job runs [`SIM_RUN_IMAGE`] with the work's duration in
//! milliseconds as its one argument, asks for the work's cpu and memory (a work's GPUs are
//! not asked for: the server sends no start for a job that books GPUs, since it records no
//! device indices), or a whole host for [`Work::whole_host`], and has a wall limit of the
//! work's give-up time in whole seconds (at least one). The front reads the job at every
//! poll until it is terminal, then reads its result once. An item not terminal by its
//! give-up time is given up: the client reports [`HowEnded::GaveUp`] and cancels the job.
//!
//! A work that asks for a retry policy ([`Work::retry`]) submits it as `spec.retry`
//! (`maxAttempts` and, when given, `initialBackoffSeconds` and `maxBackoffSeconds`), and
//! one that asks for a callback ([`Work::callback`]) as `spec.callback`: the URL
//! `CALLBACK_URL_PREFIX` and the job's id, the fixed signing key `CALLBACK_KEY` (the
//! gateway's base64 of 32 bytes) and, when given, `deadlineSeconds`. A job that retries
//! reads as queued between its attempts, so the item keeps polling and ends only
//! at the job's final state.
//!
//! # The mapping
//!
//! Every item is looked at in every poll, in item order, every [`POLL_EVERY`] while any
//! item is not done, and at once after a submit or a cancel. Within one poll an item goes
//! as far as its answers let it: an accepted job is read, and a terminal job's result, in
//! the same poll.
//!
//! | call | answer | event, and what follows |
//! |---|---|---|
//! | `POST /v1/jobs` (SubmitJob) | 201 | none; the job is read (GetJob) in the same poll |
//! | | 422 (`no-capable-host`: no host has said hello yet), or 5xx | none; submitted again at the next poll |
//! | | anything else (400, 409 `job-id-conflict`, ...) | `Terminal(Failed)` |
//! | `GET /v1/jobs/{id}` (GetJob) | 200 with a `hostId` | `Placed { host }`, the first time only |
//! | | 200, `JOB_STATE_STARTING` or `JOB_STATE_RUNNING`, or a `times.startedAtMs` | `Started`, the first time only |
//! | | 200, `JOB_STATE_SUCCEEDED` | `Terminal(Succeeded)` |
//! | | 200, `JOB_STATE_FAILED` | `Terminal(Failed)` |
//! | | 200, `JOB_STATE_CANCELLED` | `Terminal(Cancelled)` |
//! | | 200, `JOB_STATE_LOST` | `Terminal(Lost)` |
//! | | 200, `JOB_STATE_FAILED_TO_START` | `Terminal(Cancelled)` when the client asked to cancel, else `Terminal(Failed)` |
//! | | 200, any other state | none; read again at the next poll |
//! | | 404 (`unknown-job`) | `Terminal(Lost)` |
//! | | anything else | none; read again at the next poll |
//! | `POST /v1/jobs/{id}:cancel` (CancelJob, sent once) | anything | none; the job is read as above |
//! | `GET /v1/jobs/{id}/result` (GetResult) | 200, 404 or 410 | `Released`: the client is done with the job |
//! | | anything else | none; read again at the next poll |
//!
//! Each event of a GetJob is heard in the order of the table, so `Placed` and `Started`
//! come before a terminal answer heard in the same read. A cancel of an item not yet
//! submitted (no 201 yet) ends it at once, `Terminal(Cancelled)`, with nothing to release.
//! A give-up of a submitted item sends the job's cancel at each poll until it is answered
//! 200 or 404, and then reports `Released`.
//!
//! # Running a lost job again
//!
//! A front made with [`JobFront::rerunning_lost`] runs an item again when its job reads
//! `JOB_STATE_LOST` (or is unknown, 404), as the build service does: it hears no end for the
//! item, and submits the same work under a new job id, `sim-job-<n>-run-<k>` for the `k`th run
//! again ([`RERUN_INFIX`]), at its next poll, and hears the new placement. The item's
//! give-up time stands, and an item the client asked to cancel ends cancelled at that poll, as
//! one not yet submitted does. [`item_of_job`] reads the item of any of its job ids.
//!
//! # A lost answer
//!
//! A front made with a [`LostAnswer`] switch ([`JobFront::losing_answers`]) loses the
//! answer to its next SubmitJob once an action throws the switch: whatever the service
//! answered, the item reads it as no answer at all, as a client does whose connection
//! dropped after the request reached the server, and submits again at the next poll under
//! the same job id. The switch then falls back; the answer is still kept ([`Answer`]), so
//! a scenario can name what the service said to the submit whose answer was lost.
//!
//! # Answers
//!
//! Every answer is kept as it came ([`Answer`]), its [`CallKind`] read as the job's call:
//! [`CallKind::Queue`] for SubmitJob, [`CallKind::Read`] for GetJob and GetResult, and
//! [`CallKind::Cancel`] for CancelJob.

use std::cell::Cell as Flag;
use std::collections::BTreeMap;
use std::rc::Rc;

use axum::body::Body;
use axum::http::Request;
use axum::http::header::{AUTHORIZATION, CONTENT_TYPE};
use js_types::HostId;
use js_types::sched::FarmTime;
use serde_json::{Value, json};

use crate::SIM_RUN_IMAGE;
use crate::front::{Answer, CallKind, ClientPort, Front, FrontFactory, POLL_EVERY};
use crate::observe::{ClientEvent, HowEnded, ItemId};
use crate::server::CLIENT_TOKEN;
use crate::work::Work;

/// What the id of an item's job starts with; the item's number follows.
pub const JOB_PREFIX: &str = "sim-job-";

/// What sits between an item's number and the number of its run in the id of a job the
/// client runs again: the `k`th run again of item `n` is `sim-job-<n>-run-<k>`.
pub const RERUN_INFIX: &str = "-run-";

/// The item a job id belongs to: `sim-job-<n>` is item `n`'s job, and so is
/// `sim-job-<n>-run-<k>`, a run again of it ([`JobFront::rerunning_lost`]); `None` for any
/// other id.
#[must_use]
pub fn item_of_job(job: &str) -> Option<ItemId> {
    let rest = job.strip_prefix(JOB_PREFIX)?;
    let number = rest
        .split_once(RERUN_INFIX)
        .map_or(rest, |(number, _)| number);
    number.parse().ok().map(ItemId)
}

/// What the URL of a job's completion callback starts with; the job's id follows. The
/// receiver is the cell's own, so nothing is ever sent to it.
pub(crate) const CALLBACK_URL_PREFIX: &str = "https://receiver.example/sim/";

/// The key every callback of a job is signed with, as the gateway's JSON writes bytes
/// (base64): 32 bytes of 7. It is a fixed test value, not a secret: the receiver is the
/// cell's own and checks no signature.
pub(crate) const CALLBACK_KEY: &str = "BwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwc=";

/// Where an item is.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Stage {
    /// Not yet accepted: submit it.
    Submitting,
    /// Accepted: read it until it is terminal.
    Reading,
    /// Terminal: read its result.
    Result,
    /// Given up: cancel it until the cancel is answered.
    Abandoning,
    /// Done with.
    Done,
}

/// One item the front holds.
struct Item {
    /// The id of the item's first job.
    first: String,
    /// The id of the item's job now: the first, or the last run again.
    id: String,
    /// How many times the item was run again.
    reruns: u32,
    /// The SubmitJob body.
    body: Value,
    gives_up_at: FarmTime,
    stage: Stage,
    /// The client asked to cancel the item.
    cancel: bool,
    /// The job's cancel was sent.
    cancel_sent: bool,
    /// `Placed` was reported.
    placed: bool,
    /// `Started` was reported.
    started: bool,
}

/// What one poll shares across items: the time, the server, the item being polled, the
/// events heard and the answers given, and the front's lost-answer switch.
struct Poll<'a> {
    now: FarmTime,
    server: &'a mut dyn ClientPort,
    item: ItemId,
    heard: Vec<ClientEvent>,
    answers: Vec<Answer>,
    lost: LostAnswer,
    /// Whether a job read lost is run again under a new id.
    rerun: bool,
}

impl Poll<'_> {
    /// One call for the item being polled, its answer kept: the status, and the body as
    /// JSON (`Null` when it is not JSON).
    fn call(
        &mut self,
        kind: CallKind,
        method: &str,
        path: &str,
        body: Option<&Value>,
    ) -> (u16, Value) {
        let body = body.map_or_else(Body::empty, |body| Body::from(body.to_string()));
        let request = Request::builder()
            .method(method)
            .uri(path)
            .header(AUTHORIZATION, format!("Bearer {CLIENT_TOKEN}"))
            .header(CONTENT_TYPE, "application/json")
            .body(body)
            // A method and a path built from the item's own id always make a request;
            // were they not to, the empty request is refused and read as such.
            .unwrap_or_default();
        let answer = self.server.call(request);
        let status = answer.status().as_u16();
        let raw = answer.into_body();
        let json = serde_json::from_str(&raw).unwrap_or(Value::Null);
        self.answers.push(Answer {
            item: self.item,
            kind,
            at: self.now,
            status,
            body: raw,
        });
        (status, json)
    }
}

/// How a job in the terminal `state` ended, as the client hears it; `None` for a state
/// that is not terminal. `cancelled` is whether the client asked to cancel it.
fn ended(state: &str, cancelled: bool) -> Option<HowEnded> {
    match state {
        "JOB_STATE_SUCCEEDED" => Some(HowEnded::Succeeded),
        "JOB_STATE_FAILED" => Some(HowEnded::Failed),
        "JOB_STATE_CANCELLED" => Some(HowEnded::Cancelled),
        "JOB_STATE_LOST" => Some(HowEnded::Lost),
        "JOB_STATE_FAILED_TO_START" if cancelled => Some(HowEnded::Cancelled),
        "JOB_STATE_FAILED_TO_START" => Some(HowEnded::Failed),
        _ => None,
    }
}

impl Item {
    /// One poll of the item: its end when it is due, then each stage it reaches.
    fn poll(&mut self, poll: &mut Poll<'_>) {
        self.close(poll);
        if self.stage == Stage::Submitting {
            self.submit(poll);
        }
        if self.stage == Stage::Reading {
            self.read(poll);
        }
        if self.stage == Stage::Result {
            self.result(poll);
        }
        if self.stage == Stage::Abandoning {
            self.abandon(poll);
        }
    }

    /// Ends an item that is not terminal when the client cancelled it before its job was
    /// accepted, or when its give-up time has come.
    fn close(&mut self, poll: &mut Poll<'_>) {
        let open = matches!(self.stage, Stage::Submitting | Stage::Reading);
        if !open {
            return;
        }
        let submitted = self.stage == Stage::Reading;
        if self.cancel && !submitted {
            self.end(HowEnded::Cancelled, Stage::Done, poll);
        } else if poll.now >= self.gives_up_at {
            let next = if submitted {
                Stage::Abandoning
            } else {
                Stage::Done
            };
            self.end(HowEnded::GaveUp, next, poll);
        }
    }

    /// Reports the terminal `how`, and moves on to `next`.
    fn end(&mut self, how: HowEnded, next: Stage, poll: &mut Poll<'_>) {
        poll.heard.push(ClientEvent::Terminal { how });
        self.stage = next;
    }

    /// Submits the job; an answer the [`LostAnswer`] switch takes is read as none.
    fn submit(&mut self, poll: &mut Poll<'_>) {
        let body = self.body.clone();
        let (status, _) = poll.call(CallKind::Queue, "POST", "/v1/jobs", Some(&body));
        if poll.lost.take() {
            return;
        }
        match status {
            201 => self.stage = Stage::Reading,
            422 | 500..=599 => {}
            _ => self.end(HowEnded::Failed, Stage::Done, poll),
        }
    }

    /// Sends the job's cancel once, when asked for, and reads the job.
    fn read(&mut self, poll: &mut Poll<'_>) {
        if self.cancel && !self.cancel_sent {
            self.cancel_sent = true;
            let path = format!("/v1/jobs/{}:cancel", self.id);
            poll.call(CallKind::Cancel, "POST", &path, Some(&json!({})));
        }
        let path = format!("/v1/jobs/{}", self.id);
        let (status, answer) = poll.call(CallKind::Read, "GET", &path, None);
        let how = match status {
            200 => self.heard_job(&answer["job"], poll),
            404 => Some(HowEnded::Lost),
            _ => None,
        };
        match how {
            Some(HowEnded::Lost) if poll.rerun => self.run_again(),
            Some(how) => self.end(how, Stage::Result, poll),
            None => {}
        }
    }

    /// Ends the job that was lost without a word to the client, and submits the work again
    /// under a new id at the next poll.
    fn run_again(&mut self) {
        self.reruns += 1;
        self.id = format!("{}{RERUN_INFIX}{}", self.first, self.reruns);
        self.body["spec"]["jobId"] = json!(self.id);
        self.placed = false;
        self.stage = Stage::Submitting;
    }

    /// What the job says: `Placed` the first time it names a host, `Started` the first time
    /// it shows the job started, and the terminal, when it is one.
    fn heard_job(&mut self, job: &Value, poll: &mut Poll<'_>) -> Option<HowEnded> {
        let host = job["hostId"]
            .as_str()
            .and_then(|host| HostId::new(host).ok());
        if let Some(host) = host.filter(|_| !self.placed) {
            self.placed = true;
            poll.heard.push(ClientEvent::Placed { host });
        }
        let state = job["state"].as_str().unwrap_or_default();
        let live = matches!(state, "JOB_STATE_STARTING" | "JOB_STATE_RUNNING");
        let ran = job["times"]["startedAtMs"].is_string();
        if (live || ran) && !self.started {
            self.started = true;
            poll.heard.push(ClientEvent::Started);
        }
        ended(state, self.cancel)
    }

    /// Reads the terminal job's result.
    fn result(&mut self, poll: &mut Poll<'_>) {
        let path = format!("/v1/jobs/{}/result", self.id);
        let (status, _) = poll.call(CallKind::Read, "GET", &path, None);
        if matches!(status, 200 | 404 | 410) {
            self.release(poll);
        }
    }

    /// Cancels a job the client gave up on.
    fn abandon(&mut self, poll: &mut Poll<'_>) {
        let path = format!("/v1/jobs/{}:cancel", self.id);
        let (status, _) = poll.call(CallKind::Cancel, "POST", &path, Some(&json!({})));
        if matches!(status, 200 | 404) {
            self.release(poll);
        }
    }

    /// The client is done with the job.
    fn release(&mut self, poll: &mut Poll<'_>) {
        poll.heard.push(ClientEvent::Released);
        self.stage = Stage::Done;
    }
}

/// The SubmitJob body of item `id` for `work`.
fn submit_body(id: &str, work: &Work) -> Value {
    let resources = work.resources();
    let needs = if work.wants_whole_host() {
        json!({ "wholeHost": true })
    } else {
        json!({
            "cpuMillis": resources.cpu_millis().to_string(),
            "memoryBytes": resources.memory_bytes().to_string(),
        })
    };
    let wall = work.gives_up_after().as_secs().max(1);
    let mut spec = json!({
        "jobId": id,
        "image": SIM_RUN_IMAGE,
        "args": [work.runs_for().as_millis().to_string()],
        "needs": needs,
        "wallLimitSeconds": wall.to_string(),
    });
    if let Some(retry) = work.retry_policy() {
        spec["retry"] = json!({ "maxAttempts": retry.max_attempts });
        for (key, wait) in [
            ("initialBackoffSeconds", retry.initial_backoff),
            ("maxBackoffSeconds", retry.max_backoff),
        ] {
            if let Some(wait) = wait {
                spec["retry"][key] = json!(wait.as_secs());
            }
        }
    }
    if let Some(callback) = work.callback_spec() {
        spec["callback"] = json!({
            "url": format!("{CALLBACK_URL_PREFIX}{id}"),
            "signingKey": CALLBACK_KEY,
        });
        if let Some(deadline) = callback.deadline {
            spec["callback"]["deadlineSeconds"] = json!(deadline.as_secs());
        }
    }
    json!({ "spec": spec })
}

/// A switch an action throws so that a [`JobFront`] loses the answer to its next
/// SubmitJob (see the module doc). The front and the action share it: the scenario makes
/// one, gives the front its factory ([`JobFront::losing_answers`]) and the action a clone.
/// A cell runs on one thread, and each seed's front puts the switch back down when it is
/// made, so a throw never reaches the seed after its own.
#[derive(Clone, Debug, Default)]
pub struct LostAnswer(Rc<Flag<bool>>);

impl LostAnswer {
    /// A switch, down.
    #[must_use]
    pub fn new() -> Self {
        Self::default()
    }

    /// Throws the switch: the next SubmitJob answer of the front that shares it is lost.
    pub fn throw(&self) {
        self.0.set(true);
    }

    /// Whether the switch is thrown and no answer has been lost to it since.
    #[must_use]
    pub fn is_thrown(&self) -> bool {
        self.0.get()
    }

    /// Takes the throw: whether it was thrown, putting it back down.
    fn take(&self) -> bool {
        self.0.replace(false)
    }
}

/// The front of the job service: one job per unit of work.
#[derive(Default)]
pub struct JobFront {
    items: BTreeMap<ItemId, Item>,
    due: Option<FarmTime>,
    answers: Vec<Answer>,
    lost: LostAnswer,
    /// Whether a job read lost is run again under a new id (see the module).
    rerun: bool,
}

impl JobFront {
    /// A front with no item.
    #[must_use]
    pub fn new() -> Self {
        Self::default()
    }

    /// The factory of job fronts: the front a scenario's cell gets.
    #[must_use]
    pub fn factory() -> FrontFactory {
        FrontFactory::new(|_| Box::new(JobFront::new()))
    }

    /// The factory of job fronts that lose the answer to their next SubmitJob each time
    /// `switch` is thrown, for [`crate::Scenario::front`] after
    /// the cell's default front. Each front it makes puts the switch down first, so a
    /// seed starts with it down whatever the seed before did.
    #[must_use]
    pub fn losing_answers(switch: &LostAnswer) -> FrontFactory {
        let switch = switch.clone();
        FrontFactory::new(move |_| {
            switch.take();
            Box::new(JobFront {
                lost: switch.clone(),
                ..JobFront::new()
            })
        })
    }

    /// The factory of job fronts that run an item again, under a new job id, when its job
    /// reads lost (see the module): a client that does what the build service does.
    #[must_use]
    pub fn rerunning_lost() -> FrontFactory {
        FrontFactory::new(|_| {
            Box::new(JobFront {
                rerun: true,
                ..JobFront::new()
            })
        })
    }

    /// Polls at `now`, or earlier if a poll is already due.
    fn due_at(&mut self, now: FarmTime) {
        self.due = Some(self.due.map_or(now, |due| due.min(now)));
    }
}

impl Front for JobFront {
    fn submit(&mut self, item: ItemId, work: &Work, now: FarmTime) {
        let id = format!("{JOB_PREFIX}{}", item.0);
        let held = Item {
            body: submit_body(&id, work),
            first: id.clone(),
            id,
            reruns: 0,
            gives_up_at: work.ask(now).gives_up_at,
            stage: Stage::Submitting,
            cancel: false,
            cancel_sent: false,
            placed: false,
            started: false,
        };
        self.items.insert(item, held);
        self.due_at(now);
    }

    fn cancel(&mut self, item: ItemId, now: FarmTime) {
        if let Some(held) = self.items.get_mut(&item) {
            held.cancel = true;
            self.due_at(now);
        }
    }

    fn next_poll(&self) -> Option<FarmTime> {
        self.due
    }

    fn poll(&mut self, now: FarmTime, server: &mut dyn ClientPort) -> Vec<(ItemId, ClientEvent)> {
        let mut poll = Poll {
            now,
            server,
            item: ItemId(0),
            heard: Vec::new(),
            answers: Vec::new(),
            lost: self.lost.clone(),
            rerun: self.rerun,
        };
        let mut heard = Vec::new();
        let open = self.items.iter_mut();
        for (id, item) in open.filter(|(_, item)| item.stage != Stage::Done) {
            poll.item = *id;
            item.poll(&mut poll);
            heard.extend(poll.heard.drain(..).map(|event| (*id, event)));
        }
        self.answers.append(&mut poll.answers);
        let waiting = self.items.values().any(|item| item.stage != Stage::Done);
        self.due = waiting.then(|| now.saturating_add(POLL_EVERY));
        heard
    }

    fn answers(&self) -> &[Answer] {
        &self.answers
    }
}
