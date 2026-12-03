//! The class `target` against the scripted machine: the set a run's interface goes in (the
//! target set, or none when there is no target endpoint), what a release takes out, the class
//! in the run's record, and the set a restarted agent puts it back in.

use super::records::{recorded, scratch, started_with, store_in};
use super::*;

/// A configuration whose host list is `192.0.2.10:9300` and whose target list is `target`
/// (none for no target endpoint), with the stand-in programs.
pub(in crate::egress::host) fn targeted(mode: &str, target: &[&str]) -> Config {
    let (ip, nft, nsenter) = (program("ip"), program("nft"), program("nsenter"));
    let allow = vec!["192.0.2.10:9300".to_owned()];
    let target: Vec<String> = target.iter().map(|text| (*text).to_owned()).collect();
    Config::from_flags(&Flags {
        mode: Some(mode),
        allow: &allow,
        target_allow: &target,
        ip: Some(&ip),
        nft: Some(&nft),
        nsenter: Some(&nsenter),
        ..Flags::default()
    })
    .expect("a sound configuration")
}

/// The record of the run of the class `target` that holds block `index` at `allow-list`.
fn target_record(index: u32) -> Record {
    Record {
        index,
        level: JobNetwork::AllowList,
        class: Some(EgressClass::Target),
        ports: Vec::new(),
    }
}

/// The calls of the first attach (block 0) with its set named `set`.
fn calls_in(set: &str) -> Vec<String> {
    let in_jobifs = " jobifs ";
    let named = format!(" {set} ");
    let calls = attach_calls();
    calls
        .into_iter()
        .map(|call| call.replace(in_jobifs, &named))
        .collect()
}

/// Asserts which set a wired run's interface goes in, and that its release takes it out of that
/// set: a run of the class `target` under a configuration with target endpoints goes in
/// `targetifs` (the calls are the wiring's, with that set), one of no class in `jobifs` as it
/// always did (and the unclassed `attach` is the same call), an `open` run in `openifs` whatever
/// its class, and a `none` run in none, with no call at all. Catches a target run wired into the
/// host's list (it would reach what only the other class may), and a class that changes where
/// an `open` run goes.
#[test]
fn a_target_run_goes_in_the_target_set_and_is_taken_out_of_it_on_release() {
    let fake = Fake::new();
    let egress = started(&fake, targeted("allow-list", &["192.0.2.20:443"]));
    let class = Some(EgressClass::Target);
    let before = fake.log().len();
    let target = egress
        .attach_classed("t", PID, (JobNetwork::AllowList, class), &[])
        .expect("attach");
    assert_eq!(target.interface(), Some("jsv0"));
    assert_eq!(fake.log()[before..], calls_in("targetifs")[..]);
    let wired = fake.log().len();
    target.release().expect("release");
    assert_eq!(
        fake.log()[wired..],
        [
            "nft delete element inet js_crun_egress targetifs { \"jsv0\" }",
            "ip link del jsv0",
        ]
    );

    let before = fake.log().len();
    let plain = egress
        .attach_classed("p", PID, (JobNetwork::AllowList, None), &[])
        .expect("attach");
    assert_eq!(fake.log()[before..], attach_calls()[..]);
    drop(plain);
    let before = fake.log().len();
    let unclassed = egress
        .attach("u", PID, JobNetwork::AllowList, &[])
        .expect("attach");
    assert_eq!(fake.log()[before..], attach_calls()[..]);
    drop(unclassed);

    let fake = Fake::new();
    let egress = started(&fake, targeted("open", &["192.0.2.20:443"]));
    let before = fake.log().len();
    let wide = egress
        .attach_classed("w", PID, (JobNetwork::Open, class), &[])
        .expect("attach");
    assert_eq!(fake.log()[before..], calls_in("openifs")[..]);
    drop(wide);
    let before = fake.calls();
    let quiet = egress
        .attach_classed("q", PID, (JobNetwork::None, class), &[])
        .expect("nothing to wire");
    assert_eq!(quiet.interface(), None);
    drop(quiet);
    assert_eq!(fake.calls(), before, "a none run is wired with nothing");
}

/// Asserts that a run of the class `target` under a configuration with no target endpoint is
/// wired (the veth, the address, the route) and is put in no set: its calls are the wiring's
/// without the one that adds the set member, and its release is the deletion of the veth alone.
/// Catches a target run that gets the host's list when the agent has no list of the class, and
/// a release that tries to remove a member that was never added.
#[test]
fn a_target_run_with_no_target_endpoint_is_wired_into_no_set() {
    let fake = Fake::new();
    let egress = started(&fake, allow_list());
    let before = fake.log().len();
    let target = egress
        .attach_classed(
            "t",
            PID,
            (JobNetwork::AllowList, Some(EgressClass::Target)),
            &[],
        )
        .expect("attach");
    assert_eq!(target.interface(), Some("jsv0"));
    let wanted: Vec<String> = attach_calls()
        .into_iter()
        .filter(|call| !call.contains("add element"))
        .collect();
    assert_eq!(fake.log()[before..], wanted[..]);
    assert_eq!(wanted.len(), attach_calls().len() - 1);
    let wired = fake.log().len();
    target.release().expect("release");
    assert_eq!(fake.log()[wired..], ["ip link del jsv0"]);
}

/// Asserts that a record carries the class of its run and that a restarted agent puts the
/// interface back in the set of that class: the attach of a target run records
/// `"class":"target"` (a run of no class records none); a start that finds the record loads
/// the member into `targetifs` in its one transaction, the run adopts its wiring, and the
/// release takes it out of `targetifs`, removes the record and the veth; under a configuration
/// with no target endpoint the same record puts the interface back in no set, and an adopted
/// run's release deletes the veth alone. Catches a hand-over that gives a target run the host's
/// list (the interface in `jobifs`), and one that adds a member to a set the ruleset lacks.
#[test]
fn a_restart_puts_a_target_run_back_in_the_target_set() {
    let dir = scratch("target-record");
    let store = store_in(&dir);
    let fake = Fake::new();
    let config = targeted("allow-list", &["192.0.2.20:443"]);
    let egress = started_with(&fake, config.clone(), &store);
    let class = Some(EgressClass::Target);
    let wired = egress
        .attach_classed("t", PID, (JobNetwork::AllowList, class), &[])
        .expect("attach");
    let text = |run: &str| std::fs::read_to_string(store.dir().join(format!("{run}.json")));
    assert_eq!(
        text("t").expect("a record"),
        r#"{"version":1,"index":0,"level":"allow-list","class":"target","ports":[]}"#
    );
    wired.leave();
    drop(egress);

    let fake = Fake::new();
    fake.answer("link show", Ok(links(&["jsv0"])));
    let egress = started_with(&fake, config.clone(), &store);
    let expected = format!(
        "{}add element inet js_crun_egress targetifs {{ \"jsv0\" }}\n{}",
        ruleset::render(&config),
        forward::transaction(&[])
    );
    assert_eq!(loaded(&fake), expected);
    let adopted = egress
        .adopt("t", JobNetwork::AllowList, &[])
        .expect("adopted");
    assert_eq!(adopted.interface(), Some("jsv0"));
    let before = fake.log().len();
    adopted.release().expect("release");
    assert_eq!(
        fake.log()[before..],
        [
            "nft delete element inet js_crun_egress targetifs { \"jsv0\" }",
            "ip link del jsv0",
        ]
    );
    assert_eq!(recorded(&store), Vec::<String>::new());
    drop(egress);

    store.write("t", &target_record(0)).expect("a record");
    let fake = Fake::new();
    fake.answer("link show", Ok(links(&["jsv0"])));
    let egress = started_with(&fake, allow_list(), &store);
    assert_eq!(loaded(&fake), ruleset::render(&allow_list()));
    let adopted = egress
        .adopt("t", JobNetwork::AllowList, &[])
        .expect("adopted");
    let before = fake.log().len();
    adopted.release().expect("release");
    assert_eq!(fake.log()[before..], ["ip link del jsv0"]);
}

/// Asserts that the settle takes a kept target run out of the set its record names: no run
/// claimed `t`, so the settle deletes the member from `targetifs`, then the veth, then removes
/// the record; and with no target endpoint it deletes the veth alone. Catches a settle that
/// leaves a member in `targetifs` for the next run that takes the name to inherit.
#[test]
fn the_settle_takes_a_kept_target_run_out_of_the_target_set() {
    let dir = scratch("target-settle");
    let store = store_in(&dir);
    store.write("t", &target_record(0)).expect("a record");
    let fake = Fake::new();
    fake.answer("link show", Ok(links(&["jsv0"])));
    let egress = started_with(&fake, targeted("allow-list", &["192.0.2.20:443"]), &store);
    let before = fake.log().len();
    egress.settle().expect("settled");
    assert_eq!(
        fake.log()[before..],
        [
            "nft delete element inet js_crun_egress targetifs { \"jsv0\" }",
            "ip link del jsv0",
        ]
    );
    assert_eq!(recorded(&store), Vec::<String>::new());
    drop(egress);

    store.write("t", &target_record(0)).expect("a record");
    let fake = Fake::new();
    fake.answer("link show", Ok(links(&["jsv0"])));
    let egress = started_with(&fake, allow_list(), &store);
    let before = fake.log().len();
    egress.settle().expect("settled");
    assert_eq!(fake.log()[before..], ["ip link del jsv0"]);
    assert_eq!(recorded(&store), Vec::<String>::new());
}

/// Asserts that the crun runtime's port hands the class to the host side: through
/// `EgressPort::attach_classed` a run of the class `target` is wired into `targetifs` (the
/// calls of the wiring with that set, and a release takes it out of it), and a run of no class
/// through the same method is wired into `jobifs` as `attach` does. Catches a port that drops
/// the class on the way (the target run would get the host's list).
#[test]
fn the_crun_runtimes_port_carries_the_class_to_the_host_side() {
    use crate::crun::EgressPort;
    let fake = Fake::new();
    let egress = started(&fake, targeted("allow-list", &["192.0.2.20:443"]));
    let port: Arc<dyn EgressPort> = crate::crun::port_of(&egress);
    let class = Some(EgressClass::Target);
    let before = fake.log().len();
    let target = port
        .attach_classed("t", PID, (JobNetwork::AllowList, class), &[])
        .expect("attach");
    assert_eq!(fake.log()[before..], calls_in("targetifs")[..]);
    let wired = fake.log().len();
    crate::crun::Wired::release(target).expect("release");
    assert_eq!(
        fake.log()[wired..],
        [
            "nft delete element inet js_crun_egress targetifs { \"jsv0\" }",
            "ip link del jsv0",
        ]
    );
    let before = fake.log().len();
    let plain = port
        .attach_classed("p", PID, (JobNetwork::AllowList, None), &[])
        .expect("attach");
    assert_eq!(fake.log()[before..], attach_calls()[..]);
    drop(plain);
}
