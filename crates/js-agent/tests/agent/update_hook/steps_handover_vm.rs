//! An update on a crun host whose flags turn the VM backend on: the agent never adopts a VM
//! run, so `prepare` drains the host instead of handing its runs over, as it does on a Mac.

use js_agent::update_hook::Outcome;

use super::step_rig::{Rig, Spy};

/// What an agent that takes the handover prints to `--version`.
const TAKES: &str = "js-agent 1.4.0\nruntimes: docker crun\nstops: drain handover\n";

const HANDOVER: &str =
    "the cutover hands the running jobs over to the new agent: no cordon and no drain";

const VM_BACKEND: &str = "the cutover drains the host first: the host's flags turn the VM \
     backend on (`--vm-driver`), or its flags file cannot be read, and an agent never adopts a \
     VM run";

/// Asserts that on a crun host on systemd, whose previous and staged agents take the handover,
/// `prepare` hands over when the flags do not turn the VM backend on, and drains (the record
/// says no handover, the cordon is placed, and the detail names the VM backend in full) when
/// they do. Catches an update that hands a running VM to an agent that would destroy it.
#[test]
fn a_crun_host_with_the_vm_backend_on_drains_where_it_would_hand_over() {
    for (name, vms, detail) in [("off", false, HANDOVER), ("on", true, VM_BACKEND)] {
        let rig = Rig::new(&format!("hook-handover-vm-{name}"));
        rig.world.seed_unit(&rig.unit, "active", "running");
        let spy = Spy::new(&rig);
        *spy.version.borrow_mut() = Ok(TAKES.to_owned());
        spy.vms.set(vms);
        let done = spy.prepare(&rig);
        assert_eq!(done.outcome, Outcome::Success, "{name}: {done:?}");
        assert_eq!(done.report.detail.as_deref(), Some(detail), "{name}");
        let record = rig.record().unwrap();
        assert_eq!(record.handover, !vms, "{name}");
        assert_eq!(record.cordon.placed, vms, "{name}");
    }
}
