//! The two classes of the starts the poll hands out: the principal class read from the clients
//! the configuration marks trusted, and the egress class `target`, which only a host whose hello
//! reports `egress-target` is sent.

use js_agent_wire::{EgressClass, PrincipalClass};
use js_jobs::{ClientName, JobClass, NewJob};

use super::*;
use crate::config::{Clients, LiveClients, parse_token};

/// The client `trunk` and no other is marked trusted.
fn trusting_trunk() -> LiveClients {
    let token = parse_token(&[b'c'; 40]).unwrap();
    let mut clients = Clients::only(&token, "--token-file");
    clients.trust(ClientName::parse("trunk").unwrap(), true);
    LiveClients::new(clients)
}

/// A server whose clients are [`trusting_trunk`], with `host-a` registered as an agent that
/// polls, gives the network level `allow-list` and, when `egress_target`, reports the egress
/// class `target`.
fn classed_server(name: &str, egress_target: bool) -> Rig {
    let mut capabilities = polling();
    capabilities["egress"] = json!("allow-list");
    if egress_target {
        capabilities["egress-target"] = json!("yes");
    }
    let mut rig = clocked_rig(name, true, JobLimits::default());
    rig.register_with("host-a", capabilities);
    rig.agents.dispatching.set_claimer("server-a".to_owned());
    let mut agents = Arc::try_unwrap(rig.agents).ok().unwrap();
    agents.clients = trusting_trunk();
    rig.agents = Arc::new(agents);
    timed(rig, Duration::ZERO, NEVER)
}

/// The job `id` of `class` at the network level `allow-list`, submitted by `client`, recorded
/// and placed on `host-a`.
fn place_as(rig: &Rig, id: &str, class: JobClass, client: Option<&str>) {
    let mut job_spec = spec();
    job_spec.network = js_jobs::NetworkPolicy::AllowList;
    let id = JobId::parse(id).unwrap();
    let new = NewJob {
        id: Some(id.clone()),
        spec: job_spec,
        priority: 0,
        client: client.map(|name| ClientName::parse(name).unwrap()),
    };
    rig.jobs.insert_queued_classed(new, class, None).unwrap();
    rig.jobs.place(&id, host(), BOOKED).unwrap();
}

/// The job, egress class and principal class of each start of `reply`, in job order.
fn classes_of(reply: &DispatchReply) -> Vec<(String, Option<EgressClass>, Option<PrincipalClass>)> {
    let mut seen: Vec<_> = reply
        .messages
        .iter()
        .map(|message| {
            let start = message.start.as_ref().unwrap();
            (message.job_id.clone(), start.egress_class, start.principal)
        })
        .collect();
    seen.sort_by(|a, b| a.0.cmp(&b.0));
    seen
}

/// Asserts, through the poll, that the start of a job of a client the configuration marks
/// trusted carries the principal class `trusted`, one of another client or of no client
/// `untrusted`, and that a job of the class `target` at `allow-list` carries the egress class
/// `target` on a host that reports it and a job of the default class none. Catches trust read
/// from nothing (every start untrusted or every start trusted), the host's report and the
/// clients not reaching the start the poll builds, and the egress class sent for a job that is
/// not of the class `target`.
#[tokio::test]
async fn a_polled_start_carries_the_clients_trust_and_the_target_egress_class() {
    let rig = classed_server("dispatch_classes", true);
    place_as(&rig, "job-a-trusted", JobClass::Target, Some("trunk"));
    place_as(&rig, "job-b-plain", JobClass::Default, Some("pr"));
    place_as(&rig, "job-c-nobody", JobClass::Target, None);
    let reply = polled(&rig, Vec::new()).await.unwrap();
    let target = Some(EgressClass::Target);
    assert_eq!(
        classes_of(&reply),
        [
            (
                "job-a-trusted".to_owned(),
                target,
                Some(PrincipalClass::Trusted)
            ),
            (
                "job-b-plain".to_owned(),
                None,
                Some(PrincipalClass::Untrusted)
            ),
            (
                "job-c-nobody".to_owned(),
                target,
                Some(PrincipalClass::Untrusted)
            ),
        ]
    );
}

/// Asserts, through the poll, that the start of a job of the class `target` at `allow-list` is
/// not handed to a host that does not report `egress-target`, and stays claimed, while the
/// start of a job of the default class is. Catches a target job sent to an agent that would
/// give it the host's own allow-list.
#[tokio::test]
async fn a_target_job_is_not_handed_to_a_host_that_does_not_report_the_class() {
    let rig = classed_server("dispatch_classes_unreported", false);
    place_as(&rig, "job-t", JobClass::Target, Some("trunk"));
    place_as(&rig, "job-p", JobClass::Default, Some("trunk"));
    let reply = polled(&rig, Vec::new()).await.unwrap();
    assert_eq!(names(&reply), [start("job-p")]);
    assert!(
        queued(&rig)
            .iter()
            .any(|message| message.job.to_string() == "job-t" && message.claimed_by.is_some()),
        "the target job's start stays claimed"
    );
}
