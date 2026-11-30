//! What the last heartbeat of an agent run on a thread got back, so a test that finds the
//! agent waiting a backoff says why: the transport's error, or the server's status and body.
//! The test of the note is here too: a heartbeat to an address nothing listens on is refused,
//! and the check of a beat names the refusal.

use std::net::TcpListener;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::Path;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use js_agent::{Answer, Connector, HEARTBEAT_PATH, Login, Transport};
use js_client::ClientError;
use serde_json::Value;

use crate::server::{Agent, Redirect, Server};
use crate::support::{code, mac_host};

/// What the last heartbeat got back, shared between the agent's transports and the test.
#[derive(Clone, Default)]
pub struct BeatNote(Arc<Mutex<Option<String>>>);

impl BeatNote {
    /// The words for the last heartbeat: `the heartbeat failed: <why>` when it got no answer,
    /// `the heartbeat was answered <status>: <body>` when it did.
    pub fn last(&self) -> String {
        let held = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        held.clone()
            .unwrap_or_else(|| "no heartbeat was sent".to_owned())
    }

    fn keep(&self, answer: &Result<Answer, String>) {
        let words = match answer {
            Ok(answer) => format!(
                "the heartbeat was answered {}: {}",
                answer.status, answer.body
            ),
            Err(why) => format!("the heartbeat failed: {why}"),
        };
        *self.0.lock().unwrap_or_else(PoisonError::into_inner) = Some(words);
    }
}

/// [`Redirect`], keeping what each heartbeat got back in a [`BeatNote`].
pub struct Noted {
    /// The connector the posts go through.
    pub to: Redirect,
    /// Where the outcome of each heartbeat is kept.
    pub note: BeatNote,
}

struct NotedTransport {
    inner: Box<dyn Transport>,
    note: BeatNote,
}

impl Connector for Noted {
    fn connect(
        &self,
        server: &str,
        login: &Login,
        ca_cert: Option<&Path>,
    ) -> Result<Box<dyn Transport>, ClientError> {
        let inner = self.to.connect(server, login, ca_cert)?;
        Ok(Box::new(NotedTransport {
            inner,
            note: self.note.clone(),
        }))
    }
}

impl Transport for NotedTransport {
    fn post(&mut self, path: &str, body: &Value) -> Result<Answer, String> {
        let answer = self.inner.post(path, body);
        if path == HEARTBEAT_PATH {
            self.note.keep(&answer);
        }
        answer
    }

    fn adopt_credential(&mut self, secret: &str) -> Result<(), String> {
        self.inner.adopt_credential(secret)
    }
}

/// Lets the agent's wait pass and checks the next one: `interval`, or nothing after a reply
/// that says `beat_now`, never the backoff of a heartbeat that failed or was refused. When it
/// is a backoff, the panic says what the last heartbeat got back, from `note`.
#[track_caller]
pub fn beat_through(agent: &Agent, note: &BeatNote, interval: Duration) {
    agent.elapse();
    let wait = agent.next_wait();
    assert!(
        wait == interval || wait.is_zero(),
        "the agent waits {wait:?} after a heartbeat, a backoff: {}",
        note.last()
    );
}

/// An address on the loopback that nothing listens on: a port the system gave a listener
/// that is closed again, as `https://` (a host certificate is presented over TLS alone).
fn closed_address() -> String {
    let listener = TcpListener::bind("127.0.0.1:0").expect("a loopback listener");
    let address = listener.local_addr().expect("its address");
    drop(listener);
    format!("https://{address}")
}

/// Asserts that a heartbeat that is refused shows its reason: after the hello, the agent's
/// next heartbeat goes to a loopback address nothing listens on, the agent waits the backoff
/// of a failure, and the check of the beat panics saying the agent waits it and why the
/// heartbeat failed, the server it could not talk to included. Before the refusal, the note
/// says no heartbeat was sent, and a beat the server answers passes the check and is noted
/// with its status. It catches a check of a beat that says only the wait, which leaves the
/// cause of a failed heartbeat unknown.
#[test]
fn a_refused_heartbeat_is_named_by_the_check_of_the_beat() {
    let server = Server::start("beat_note", &[]);
    let address = Arc::new(Mutex::new(server.url()));
    let note = BeatNote::default();
    let to = Noted {
        to: Redirect(address.clone()),
        note: note.clone(),
    };
    let agent = Agent::spawn(
        server.url(),
        server.identities(),
        &["--host-id", "mac-1"],
        mac_host,
        to,
    );
    let interval = agent.next_wait();
    assert_eq!(
        note.last(),
        "no heartbeat was sent",
        "the hello is not noted"
    );
    beat_through(&agent, &note, interval);
    assert!(
        note.last().starts_with("the heartbeat was answered 200: {"),
        "{}",
        note.last()
    );

    let closed = closed_address();
    *address.lock().unwrap() = closed.clone();
    let checked = catch_unwind(AssertUnwindSafe(|| {
        beat_through(&agent, &note, interval);
    }));
    let said = checked.expect_err("a refused beat fails the check");
    let said = said.downcast_ref::<String>().expect("the check's words");
    let prefix = format!(
        "the agent waits 500ms after a heartbeat, a backoff: the heartbeat failed: cannot talk \
         to {closed}: "
    );
    assert!(said.starts_with(&prefix), "{said}");
    *address.lock().unwrap() = server.url();
    let ran = agent.stop();
    assert_eq!(ran.status(), code(0), "{}", ran.err);
}
