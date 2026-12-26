//! Which unit changes hand the runs over and which drain: a staged unit that differs from the
//! installed one only in keys the new agent takes up at its start (`MemoryMin=`, `MemoryLow=`,
//! `MemoryHigh=`, `MemoryMax=`, `LimitNOFILE=`, and an `ExecStart=` that differs only in
//! `--supervisor-memory-min` and its value) hands over by stop and start on a systemd older than
//! 258, never in place; any other key, any other `ExecStart` difference, and a command line this
//! hook cannot split into its words drain
//! (`each_unit_change_hands_over_only_when_every_key_is_one_a_start_takes_up`). On systemd 258 or
//! newer such a change drains and says why
//! (`a_safe_unit_change_drains_on_systemd_258_and_says_why`).

use js_agent::update_hook::Outcome;

use super::step_rig::{Rig, SYSTEMD_258, UNIT};
use super::steps_unit::{EXEC_START, HANDS_OVER, crun_unit, handing_spy, units};

/// The `ExecStart` of the installed unit with `flags` after it.
fn with(flags: &str) -> String {
    format!("{EXEC_START} {flags}")
}

/// One case: the installed unit, the staged unit, whether the update hands over, and the keys the
/// record names.
struct Case {
    name: &'static str,
    old: String,
    new: String,
    hands_over: bool,
    changed: &'static [&'static str],
}

fn case(
    name: &'static str,
    old: String,
    new: String,
    hands_over: bool,
    changed: &'static [&'static str],
) -> Case {
    Case {
        name,
        old,
        new,
        hands_over,
        changed,
    }
}

/// Every boundary of the rule: each memory key, the open-file limit (and the process limit, which
/// is not on the list), the flag in either spelling, its value changed,
/// added and taken away, and each way an `ExecStart` or another key can differ beyond it.
fn cases() -> Vec<Case> {
    let base = || crun_unit(EXEC_START, "");
    let flag = "--supervisor-memory-min 536870912";
    vec![
        case(
            "memory-keys",
            base(),
            crun_unit(
                EXEC_START,
                "MemoryMin=512M\nMemoryLow=1G\nMemoryHigh=90%\nMemoryMax=93%\n",
            ),
            true,
            &[
                "Service.MemoryHigh",
                "Service.MemoryLow",
                "Service.MemoryMax",
                "Service.MemoryMin",
            ],
        ),
        case(
            "memory-value",
            crun_unit(EXEC_START, "MemoryMin=256M\n"),
            crun_unit(EXEC_START, "MemoryMin=512M\n"),
            true,
            &["Service.MemoryMin"],
        ),
        case(
            "open-file-limit",
            base(),
            crun_unit(EXEC_START, "LimitNOFILE=1048576\n"),
            true,
            &["Service.LimitNOFILE"],
        ),
        case(
            "open-file-limit-value",
            crun_unit(EXEC_START, "LimitNOFILE=65536\n"),
            crun_unit(EXEC_START, "LimitNOFILE=1048576\n"),
            true,
            &["Service.LimitNOFILE"],
        ),
        case(
            "open-file-limit-and-memory",
            base(),
            crun_unit(EXEC_START, "LimitNOFILE=1048576\nMemoryMin=512M\n"),
            true,
            &["Service.LimitNOFILE", "Service.MemoryMin"],
        ),
        case(
            "process-limit",
            base(),
            crun_unit(EXEC_START, "LimitNPROC=1048576\n"),
            false,
            &["Service.LimitNPROC"],
        ),
        case(
            "flag-equals",
            base(),
            crun_unit(&with("--supervisor-memory-min=536870912"), ""),
            true,
            &["Service.ExecStart"],
        ),
        case(
            "flag-value",
            crun_unit(&with("--supervisor-memory-min 268435456"), ""),
            crun_unit(&with(flag), ""),
            true,
            &["Service.ExecStart"],
        ),
        case(
            "flag-removed",
            crun_unit(&with(flag), "MemoryMin=512M\n"),
            base(),
            true,
            &["Service.ExecStart", "Service.MemoryMin"],
        ),
        case(
            "flag-moved",
            crun_unit(
                &EXEC_START.replacen("/usr/bin/js-agent", &format!("/usr/bin/js-agent {flag}"), 1),
                "",
            ),
            crun_unit(&with("--supervisor-memory-min=268435456"), ""),
            true,
            &["Service.ExecStart"],
        ),
        case(
            "flag-and-another-flag",
            base(),
            crun_unit(&with(&format!("{flag} --health-listen 127.0.0.1:7311")), ""),
            false,
            &["Service.ExecStart"],
        ),
        case(
            "another-flag-value",
            base(),
            crun_unit(
                &EXEC_START.replace("--drain-wait 3600", "--drain-wait 1800"),
                "",
            ),
            false,
            &["Service.ExecStart"],
        ),
        case(
            "program",
            base(),
            crun_unit(
                &EXEC_START.replace("/usr/bin/js-agent", "/opt/js-agent"),
                "",
            ),
            false,
            &["Service.ExecStart"],
        ),
        case(
            "quoted",
            base(),
            crun_unit(&with("--supervisor-memory-min \"536870912\""), ""),
            false,
            &["Service.ExecStart"],
        ),
        case(
            "flag-without-value",
            base(),
            crun_unit(&with("--supervisor-memory-min"), ""),
            false,
            &["Service.ExecStart"],
        ),
        case(
            "flag-followed-by-a-flag",
            base(),
            crun_unit(
                &EXEC_START.replace(" --drain-wait", " --supervisor-memory-min --drain-wait"),
                "",
            ),
            false,
            &["Service.ExecStart"],
        ),
        case(
            "second-exec-start",
            base(),
            crun_unit(&with(flag), &format!("ExecStart={}\n", with(flag))),
            false,
            &["Service.ExecStart"],
        ),
        case(
            "exec-start-removed",
            base(),
            base().replace(&format!("ExecStart={EXEC_START}\n"), ""),
            false,
            &["Service.ExecStart"],
        ),
        case(
            "memory-and-slice",
            base(),
            crun_unit(EXEC_START, "MemoryMin=512M\n")
                .replace("Slice=jobscheduler.slice", "Slice=other.slice"),
            false,
            &["Service.MemoryMin", "Service.Slice"],
        ),
        case(
            "kill-mode",
            base(),
            base().replace("KillMode=process", "KillMode=mixed"),
            false,
            &["Service.KillMode"],
        ),
        case(
            "unit-section",
            base(),
            crun_unit(&with(flag), "").replace(
                "After=network-online.target",
                "After=network-online.target js-agent-crun-gpu.service",
            ),
            false,
            &["Service.ExecStart", "Unit.After"],
        ),
        case(
            "install-section",
            base(),
            base().replace("WantedBy=multi-user.target", "WantedBy=default.target"),
            false,
            &["Install.WantedBy"],
        ),
    ]
}

/// Each case above, on systemd 255 with crun and two agents that hand over in place: the update
/// hands over (by stop and start, not in place, with no cordon) exactly when every changed key is
/// one a start takes up with the runs left where they are, and otherwise drains under a cordon;
/// either way the record names every key that differs.
///
/// Catches a key or a flag the rule does not name let through as a hand-over (a new layout or
/// root would lose the runs), a change of the flag alone that still drains, a command line split
/// wrongly because it quotes, and a hand-over in place, which keeps the old command line.
#[test]
fn each_unit_change_hands_over_only_when_every_key_is_one_a_start_takes_up() {
    for Case {
        name,
        old,
        new,
        hands_over,
        changed,
    } in cases()
    {
        let rig = Rig::new(&format!("hook-unit-keys-{name}"));
        units(&rig, &old, &new);
        rig.world.seed_unit(UNIT, "active", "running");
        let done = handing_spy(&rig).prepare(&rig);
        assert_eq!(done.outcome, Outcome::Success, "{name}: {done:?}");
        let record = rig.record().unwrap();
        assert_eq!(record.handover, hands_over, "{name}: {done:?}");
        assert!(!record.in_place, "{name}");
        assert_eq!(record.cordon.placed, !hands_over, "{name}");
        assert_eq!(
            record.unit_restart.map(|restart| restart.changed),
            Some(changed.iter().map(|key| (*key).to_owned()).collect()),
            "{name}"
        );
        let detail = done.report.detail.unwrap();
        let keys = changed.join(", ");
        let expected = match hands_over {
            true => format!(
                "the cutover hands the running jobs over to the new agent: no cordon and no \
                 drain; the unit changes only in keys the new agent takes up at its start with \
                 the jobs left running ({keys}): the cutover stops the unit and starts it on the \
                 new one (not in place) and does not wait for its cgroup to empty"
            ),
            false => {
                format!("the unit changes ({keys}): cutover starts the agent on the new unit")
            }
        };
        assert_eq!(detail, expected, "{name}");
    }
}

/// A unit that changes only in safe keys, on systemd 258 or newer, where a stop and start with
/// runs left is refused: with agents that hand over in place the update drains and names both the
/// unit change (which keeps it from the in-place way) and the systemd; with agents that do not,
/// the systemd cause is the one named, as for an unchanged unit.
///
/// Catches a hand-over by stop and start on a systemd that refuses the start, and a drain whose
/// detail blames the agents for not listing `in-place` when they both do.
#[test]
fn a_safe_unit_change_drains_on_systemd_258_and_says_why() {
    let unit = "the unit changes (Service.MemoryMin): cutover starts the agent on the new unit; \
         the cutover drains the host first: ";
    let own_cgroup = "the host's systemd starts a service's first process in the unit's own \
         cgroup (258 or newer, or its version cannot be read), which the jobs a stop leaves keep \
         from taking one";
    for (name, agents, why) in [
        (
            "in-place",
            HANDS_OVER,
            format!(
                "the unit changes only in keys the new agent takes up at its start, which a \
                 hand-over in place does not make (the agent runs its own command line again), \
                 and {own_cgroup}"
            ),
        ),
        (
            "stop-only",
            "js-agent 1.4.0\nruntimes: docker crun\nstops: drain handover\n",
            format!(
                "{own_cgroup}, and the previous and staged agents do not both hand over in place \
                 (no `in-place` on their `stops:` line)"
            ),
        ),
    ] {
        let rig = Rig::new(&format!("hook-unit-keys-258-{name}"));
        units(
            &rig,
            &crun_unit(EXEC_START, ""),
            &crun_unit(EXEC_START, "MemoryMin=512M\n"),
        );
        rig.world.seed_unit(UNIT, "active", "running");
        let spy = handing_spy(&rig);
        *spy.version.borrow_mut() = Ok(agents.to_owned());
        *spy.systemd.borrow_mut() = Ok(SYSTEMD_258.to_owned());
        let done = spy.prepare(&rig);
        assert_eq!(done.outcome, Outcome::Success, "{name}: {done:?}");
        assert_eq!(
            done.report.detail.as_deref(),
            Some(format!("{unit}{why}").as_str()),
            "{name}"
        );
        let record = rig.record().unwrap();
        assert!(!record.handover, "{name}");
        assert!(record.cordon.placed, "{name}");
    }
}
