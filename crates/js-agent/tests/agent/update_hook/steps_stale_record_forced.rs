//! `prepare` of the update after a force (`updater.after_force = true`, see `step::supersede`)
//! on a host that holds the record of an update of another target past its stop: a force chose
//! the release that runs, so the record is set aside as overtaken when the release link is on
//! the previous release the order names and no in-place request is left, whatever the unit and
//! the lease server say (the agent the force started may not be live). Without the key the same
//! record is kept, as before; with it, a record the host has not left is kept too.

use std::fs;

use js_agent::update_hook::{Clock, Outcome, Params, Reason, Record, StateView};

use super::step_rig::{Rig, Spy, UNIT};
use super::steps_stale_record::{
    HANDOVER_NOTE, LEFT, NEXT, from_third_release, kept, left_by_a_refused_rollback, next_order,
    next_spy, not_complete, prepare, refused_as_is, state_files,
};

/// The agent the force started does not run: it exits at start, so its unit restarts again and
/// again, and the lease server shows the host lost.
fn not_live(rig: &Rig) {
    rig.world.seed_unit(UNIT, "activating", "auto-restart");
    rig.world.alter_host(|host| host.state = "lost".to_owned());
}

/// `params` as hostkeeper writes them for a step of the next update after a force.
fn after_force(params: Params) -> Params {
    Params {
        after_force: true,
        ..params
    }
}

/// What `prepare` says of the record of [`LEFT`] it set aside as `aside` after a force, under
/// `params`.
fn forced(rig: &Rig, params: &Params, aside: &str) -> String {
    format!(
        "set aside the record of {LEFT}, which a force has left: the release link is on the previous release {} ({}) this order names: moved to {}",
        params.previous_release.as_ref().unwrap().display(),
        params.previous_version.as_deref().unwrap(),
        rig.state_dir().join(aside).display()
    )
}

/// The record of an update to 1.4.0 whose rollback was refused, on a host that a force took to
/// the release the next order starts from (the release link is on it) and whose agent does not
/// run. With `updater.after_force = true`, `prepare` of the next order moves the record aside as
/// overtaken with its bytes, writes the next target's record and goes on, with no act on the
/// unit.
///
/// Catches the `state_invalid` ("its rollback is not complete") that halted every update after
/// such a force, since the hello of the previous agent the record's rollback waits for never
/// comes.
#[test]
fn prepare_with_after_force_true_and_no_live_lease_session_sets_the_record_of_another_target_aside_and_succeeds()
 {
    let rig = left_by_a_refused_rollback("hook-forced-aside");
    not_live(&rig);
    let params = after_force(next_order(&rig));
    let before = rig.record_bytes().unwrap();
    let spy = next_spy(&rig);
    let aside = format!("record.overtaken-{LEFT}-{}.json", spy.now_ms());
    let done = prepare(&spy, &rig, &params);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(done.report.reason, None);
    assert_eq!(
        done.report.detail,
        Some(format!(
            "{}; {HANDOVER_NOTE}",
            forced(&rig, &params, &aside)
        ))
    );
    assert_eq!(fs::read(rig.state_dir().join(&aside)).unwrap(), before);
    assert_eq!(state_files(&rig), ["record.json".to_owned(), aside]);
    let record = rig.record().unwrap();
    assert_eq!(record.update.target, NEXT);
    assert_eq!(record.update.previous, params.previous_version);
    assert_eq!(spy.act_names(), Vec::<String>::new());
}

/// The same host and order without the key (`updater.after_force` absent or false): the record
/// is kept, `state_invalid`, with no act and no file moved, and the detail names the unit that
/// runs no agent.
///
/// Catches a `prepare` that sets a record aside on a host no force was said to have switched.
#[test]
fn prepare_with_after_force_false_and_no_live_lease_session_still_fails_state_invalid() {
    let rig = left_by_a_refused_rollback("hook-forced-unsaid");
    not_live(&rig);
    let params = next_order(&rig);
    assert!(!params.after_force);
    let before = rig.record_bytes().unwrap();
    let spy = next_spy(&rig);
    let done = prepare(&spy, &rig, &params);
    assert_eq!(done.report.reason, Some(Reason::StateInvalid), "{done:?}");
    refused_as_is(
        &rig,
        &spy,
        &done,
        &before,
        &not_complete(&format!(
            "{UNIT} is activating (auto-restart): no agent runs"
        )),
    );
}

/// After a force the record is set aside whatever the unit and the lease server say, neither of
/// which is read for it: the unit failed or cannot be read, the lease server cannot be read, the
/// record returns the host to another release than the order's previous one (a third release
/// the force brought), and a host whose previous agent runs and is live again (which without the
/// key is finished as rolled back).
///
/// Catches an after-force check that still waits on the unit or the lease server, or that sets
/// aside only a record that returns the host to the order's previous release.
#[test]
fn prepare_after_a_force_sets_the_record_aside_whatever_the_unit_and_the_lease_server_say() {
    type Make = fn(&Rig, &Spy<'_>) -> Params;
    let cases: [(&str, Make); 5] = [
        ("unit-failed", |rig, _| {
            rig.world.alter_host(|host| host.state = "lost".to_owned());
            rig.world.seed_unit(UNIT, "failed", "failed");
            next_order(rig)
        }),
        ("unit-unread", |rig, spy| {
            not_live(rig);
            spy.fail("show");
            next_order(rig)
        }),
        ("lease-unread", |rig, spy| {
            not_live(rig);
            spy.fail("host");
            next_order(rig)
        }),
        ("returns-elsewhere", |rig, _| {
            let params = from_third_release(rig);
            not_live(rig);
            params
        }),
        ("previous-agent-live", |rig, _| next_order(rig)),
    ];
    for (name, make) in cases {
        let rig = left_by_a_refused_rollback(&format!("hook-forced-{name}"));
        let spy = next_spy(&rig);
        let params = after_force(make(&rig, &spy));
        let before = rig.record_bytes().unwrap();
        let aside = format!("record.overtaken-{LEFT}-{}.json", spy.now_ms());
        let done = prepare(&spy, &rig, &params);
        assert_eq!(done.outcome, Outcome::Success, "{name}: {done:?}");
        assert!(
            done.report
                .detail
                .as_deref()
                .is_some_and(|d| d.starts_with(&forced(&rig, &params, &aside))),
            "{name}: {done:?}"
        );
        assert_eq!(
            fs::read(rig.state_dir().join(&aside)).unwrap(),
            before,
            "{name}"
        );
        assert_eq!(rig.record().unwrap().update.target, NEXT, "{name}");
        assert_eq!(spy.act_names(), Vec::<String>::new(), "{name}");
    }
}

/// After a force, a record is still kept when the host is not on the release the order starts
/// from, with the detail it has without the key: the order names no previous version and
/// release, the release link is elsewhere, or the record handed the runs over in place and its
/// request is still there or cannot be looked at. No act, no file moved.
///
/// Catches an after-force check that sets the record aside on the key alone.
#[test]
fn prepare_after_a_force_keeps_a_record_when_the_host_is_not_on_the_orders_previous_release() {
    type Make = fn(&Rig, &Spy<'_>, &mut Record, &mut Params);
    type What = fn(&Rig) -> String;
    let unit_down: What = |_| {
        not_complete(&format!(
            "{UNIT} is activating (auto-restart): no agent runs"
        ))
    };
    let cases: [(&str, Make, What); 4] = [
        (
            "first-install-order",
            |_, _, _, params| {
                params.previous_version = None;
                params.previous_release = None;
            },
            |rig| {
                kept(&format!(
                    "the update to {LEFT} returns the host to 1.3.0 at {}, not to the previous release the params table names: run its rollback with the params it was written under",
                    rig.params.previous_release.as_ref().unwrap().display()
                ))
            },
        ),
        (
            "link-staged",
            |rig, _, _, _| rig.updater_links_staged(),
            |rig| {
                not_complete(&format!(
                    "the release link {} is not on the previous release {}",
                    rig.link.display(),
                    rig.params.previous_release.as_ref().unwrap().display()
                ))
            },
        ),
        (
            "in-place-pending",
            |_, spy, record, _| {
                record.in_place = true;
                StateView::request_handover(spy).unwrap();
            },
            unit_down,
        ),
        (
            "in-place-unread",
            |_, spy, record, _| {
                record.in_place = true;
                spy.fail("pending");
            },
            unit_down,
        ),
    ];
    for (name, make, what) in cases {
        let rig = left_by_a_refused_rollback(&format!("hook-forced-kept-{name}"));
        not_live(&rig);
        let mut params = after_force(next_order(&rig));
        let spy = next_spy(&rig);
        let mut record = rig.record().unwrap();
        make(&rig, &spy, &mut record, &mut params);
        rig.put_record(&record);
        spy.acts.borrow_mut().clear();
        let before = rig.record_bytes().unwrap();
        let done = prepare(&spy, &rig, &params);
        refused_as_is(&rig, &spy, &done, &before, &what(&rig));
    }
}
