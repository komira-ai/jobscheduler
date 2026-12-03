//! The egress class `target` from inside a network namespace the agent wires: a run of the
//! class reaches `--egress-target-allow` endpoints and not `--egress-allow` ones, and a run of
//! no class the reverse.

use js_agent::egress::{Config, Egress, Flags};
use js_agent_wire::EgressClass;
use js_types::JobNetwork;

use crate::sys::{Far, Holder, Reach, Server, far, members, packets, serial, tcp};

/// The allow-list configuration of a test whose host list is `192.0.2.10:9300` and whose target
/// list is `target`, with the default pool and programs.
fn targeted(target: &[&str]) -> Config {
    let allow = vec!["192.0.2.10:9300".to_owned()];
    let target: Vec<String> = target.iter().map(|text| (*text).to_owned()).collect();
    Config::from_flags(&Flags {
        mode: Some("allow-list"),
        allow: &allow,
        target_allow: &target,
        ..Flags::default()
    })
    .expect("a sound configuration")
}

/// Asserts that the two lists are separate end to end. The host list is `192.0.2.10:9300` and
/// the target list `192.0.2.40:9300`, both on the far host. A holder wired as a run of the class
/// `target` connects to the target endpoint (the listener counted it, the rule `target-allow-0`
/// moved) and is refused by `default-reject` at the host list's endpoint; a holder wired as a
/// run of no class connects to the host list's endpoint (`allow-0`) and is refused at the target
/// one. Each interface is a member of its own set only, and a release takes it out of it.
/// Catches a class that makes no difference, a target run that gets the host's list, and a
/// default run that gets the target list.
#[test]
#[ignore = "needs root, ip, nft, unshare: see the module docs"]
fn a_target_run_reaches_the_target_endpoints_and_a_default_run_the_others() {
    let _serial = serial();
    let far_host = Far::new();
    let host_list = Server::tcp(&far_host.ns, far::ALLOWED);
    let target_list = Server::tcp(&far_host.ns, far::OTHER_HOST);
    let egress = Egress::start(targeted(&["192.0.2.40:9300"]), None).expect("start");
    let (target, plain) = (Holder::new(), Holder::new());
    let target_wired = egress
        .attach_classed(
            "target",
            target.pid(),
            (JobNetwork::AllowList, Some(EgressClass::Target)),
            &[],
        )
        .expect("attach");
    let plain_wired = egress
        .attach_classed("plain", plain.pid(), (JobNetwork::AllowList, None), &[])
        .expect("attach");
    assert_eq!(target_wired.interface(), Some("jsv0"));
    assert_eq!(plain_wired.interface(), Some("jsv1"));
    assert_eq!(members("targetifs"), ["jsv0"]);
    assert_eq!(members("jobifs"), ["jsv1"]);

    let to_target = tcp(&target.ns, far::OTHER_HOST);
    assert!(to_target.connected(), "{to_target:?}");
    assert_eq!(target_list.accepted(), 1);
    let to_host_list = tcp(&target.ns, far::ALLOWED);
    assert!(matches!(to_host_list, Reach::Failed(_)), "{to_host_list:?}");
    assert_eq!(
        host_list.accepted(),
        0,
        "the target run reached the host list"
    );
    assert!(packets("target-allow-0") >= 1);
    assert!(packets("default-reject") >= 1);

    let to_host_list = tcp(&plain.ns, far::ALLOWED);
    assert!(to_host_list.connected(), "{to_host_list:?}");
    assert_eq!(host_list.accepted(), 1);
    let to_target = tcp(&plain.ns, far::OTHER_HOST);
    assert!(matches!(to_target, Reach::Failed(_)), "{to_target:?}");
    assert_eq!(
        target_list.accepted(),
        1,
        "the default run reached the target list"
    );
    assert!(packets("allow-0") >= 1);

    target_wired.release().expect("release");
    assert_eq!(members("targetifs"), Vec::<String>::new());
    assert_eq!(members("jobifs"), ["jsv1"]);
    plain_wired.release().expect("release");
    assert_eq!(members("jobifs"), Vec::<String>::new());
}

/// Asserts that an agent with no `--egress-target-allow` endpoint leaves a run of the class
/// `target` wired and reaching nothing: it is in no set, it connects to neither the host list's
/// endpoint nor any other, and the listener counted nothing. Catches a target run that falls
/// back to the host's list.
#[test]
#[ignore = "needs root, ip, nft, unshare: see the module docs"]
fn a_target_run_of_an_agent_with_no_target_endpoint_reaches_nothing() {
    let _serial = serial();
    let far_host = Far::new();
    let host_list = Server::tcp(&far_host.ns, far::ALLOWED);
    let egress = Egress::start(targeted(&[]), None).expect("start");
    let holder = Holder::new();
    let wired = egress
        .attach_classed(
            "target",
            holder.pid(),
            (JobNetwork::AllowList, Some(EgressClass::Target)),
            &[],
        )
        .expect("attach");
    assert_eq!(wired.interface(), Some("jsv0"));
    assert_eq!(members("targetifs"), Vec::<String>::new());
    assert_eq!(members("jobifs"), Vec::<String>::new());
    let reached = tcp(&holder.ns, far::ALLOWED);
    assert!(matches!(reached, Reach::Failed(_)), "{reached:?}");
    assert_eq!(
        host_list.accepted(),
        0,
        "the target run reached the host list"
    );
    wired.release().expect("release");
}
