//! The network a run is asked for: the labels that record it in a sidecar, and what a run's
//! network takes over from an earlier process of the agent.

use std::collections::BTreeMap;

use js_agent_wire::{EgressClass, NetworkCeiling};
use js_types::{JobNetwork, PortMap};

use super::net::{EgressPort, Net, Wired, attach, class_of, network_labels, recorded_network};
use crate::egress::EgressError;
use crate::lifecycle::egress_label;

/// Asserts the labels a start writes for a network are read back as the same level and
/// ports (the level's name alone when no port is declared, `host:container` pairs joined by
/// commas otherwise), a sidecar with no network label records no network, and a level that
/// is not one, or a ports list that is empty, has an entry with no colon, a zero or too large
/// port, or a trailing comma, is refused naming the label. Catches a restart that reads a
/// label differently from how it was written, and a damaged label read as no network.
#[test]
fn the_network_labels_are_read_back_as_they_were_written() {
    let ports = vec![
        PortMap {
            host: 8080,
            container: 80,
        },
        PortMap {
            host: 9090,
            container: 90,
        },
    ];
    for (level, ports) in [
        (JobNetwork::AllowList, ports.clone()),
        (JobNetwork::Open, Vec::new()),
        (JobNetwork::None, ports),
    ] {
        let labels: BTreeMap<String, String> = network_labels(level, &ports).into_iter().collect();
        assert_eq!(
            labels.len(),
            1 + usize::from(!ports.is_empty()),
            "{labels:?}"
        );
        assert_eq!(recorded_network(&labels), Ok(Some((level, ports))));
    }
    let written: BTreeMap<String, String> = network_labels(
        JobNetwork::Open,
        &[PortMap {
            host: 8080,
            container: 80,
        }],
    )
    .into_iter()
    .collect();
    assert_eq!(written["jobscheduler.dev/network"], "open");
    assert_eq!(written["jobscheduler.dev/network-ports"], "8080:80");

    assert_eq!(recorded_network(&BTreeMap::new()), Ok(None));
    let level = "jobscheduler.dev/network";
    let ports = "jobscheduler.dev/network-ports";
    let unread = |key: &str| Err(format!("the label {key} is not what the agent writes"));
    let labels = BTreeMap::from([(level.to_owned(), "bogus".to_owned())]);
    assert_eq!(recorded_network(&labels), unread(level));
    for bad in ["", "80", "x:80", "0:80", "80:0", "70000:80", "80:80,"] {
        let labels = BTreeMap::from([
            (level.to_owned(), "open".to_owned()),
            (ports.to_owned(), bad.to_owned()),
        ]);
        assert_eq!(recorded_network(&labels), unread(ports), "{bad:?}");
    }
}

/// An egress that records what it is asked to adopt and answers as told.
#[derive(Debug, Default)]
struct Adopting {
    calls: std::sync::Arc<std::sync::Mutex<Vec<String>>>,
    refuses: bool,
}

impl EgressPort for Adopting {
    fn ceiling(&self) -> NetworkCeiling {
        NetworkCeiling::default()
    }

    fn check(&self) -> Result<(), EgressError> {
        Ok(())
    }

    fn attach(
        &self,
        _run: &str,
        _pid: u32,
        _level: JobNetwork,
        _ports: &[PortMap],
    ) -> Result<Box<dyn Wired>, EgressError> {
        Err(EgressError::Exhausted)
    }

    fn adopt(
        &self,
        run: &str,
        level: JobNetwork,
        ports: &[PortMap],
    ) -> Result<Box<dyn Wired>, EgressError> {
        let call = format!("adopt {run} {} {}", level.name(), ports.len());
        self.calls.lock().expect("calls").push(call);
        match self.refuses {
            true => Err(EgressError::Exhausted),
            false => Ok(Box::new(Left(std::sync::Arc::clone(&self.calls)))),
        }
    }

    fn settle(&self) -> Result<(), EgressError> {
        Ok(())
    }
}

impl Adopting {
    fn taken(&self) -> Vec<String> {
        std::mem::take(&mut *self.calls.lock().expect("calls"))
    }
}

/// A wiring that notes in a shared list that it was left.
struct Left(std::sync::Arc<std::sync::Mutex<Vec<String>>>);

impl Wired for Left {
    fn release(self: Box<Self>) -> Result<(), EgressError> {
        Ok(())
    }

    fn leave(self: Box<Self>) {
        self.0.lock().expect("calls").push("leave".to_owned());
    }
}

/// Asserts what a run's network takes over: the run's name, level and ports are handed to
/// the egress, whatever `crun state` said of the container; a refusal is the egress's own
/// text and wires nothing. A wiring that was taken over is left once. Catches a take-over that
/// asks for a pid, and a refusal that is swallowed or reworded.
#[test]
fn a_runs_network_takes_over_what_its_record_names_and_leaves_it_once() {
    let port = PortMap {
        host: 8080,
        container: 80,
    };
    let egress = Adopting::default();
    let mut open = Net::asked((JobNetwork::Open, None), vec![port], Vec::new());
    assert_eq!(open.adopt(&egress, "js-x-r2"), Ok(()));
    assert_eq!(egress.taken(), ["adopt js-x-r2 open 1"]);
    open.leave();
    open.leave();
    assert_eq!(egress.taken(), ["leave"], "left once");

    let refusing = Adopting {
        refuses: true,
        ..Adopting::default()
    };
    let mut allow = Net::asked((JobNetwork::AllowList, None), Vec::new(), Vec::new());
    assert_eq!(
        allow.adopt(&refusing, "js-x-r3"),
        Err(EgressError::Exhausted.to_string())
    );
    allow.leave();
    assert_eq!(refusing.taken(), ["adopt js-x-r3 allow-list 0"]);
}

/// An egress port that keeps a list for a class: it records what `attach_classed` is asked.
#[derive(Debug, Default)]
struct Classed {
    calls: std::sync::Arc<std::sync::Mutex<Vec<String>>>,
}

impl EgressPort for Classed {
    fn ceiling(&self) -> NetworkCeiling {
        NetworkCeiling::default()
    }

    fn check(&self) -> Result<(), EgressError> {
        Ok(())
    }

    fn attach(
        &self,
        _run: &str,
        _pid: u32,
        _level: JobNetwork,
        _ports: &[PortMap],
    ) -> Result<Box<dyn Wired>, EgressError> {
        Err(EgressError::Exhausted)
    }

    fn attach_classed(
        &self,
        run: &str,
        pid: u32,
        (level, class): (JobNetwork, Option<EgressClass>),
        ports: &[PortMap],
    ) -> Result<Box<dyn Wired>, EgressError> {
        let call = format!(
            "attach {run} {pid} {} {class:?} {}",
            level.name(),
            ports.len()
        );
        self.calls.lock().expect("calls").push(call);
        Ok(Box::new(Left(std::sync::Arc::clone(&self.calls))))
    }

    fn adopt(
        &self,
        _run: &str,
        _level: JobNetwork,
        _ports: &[PortMap],
    ) -> Result<Box<dyn Wired>, EgressError> {
        Err(EgressError::Exhausted)
    }

    fn settle(&self) -> Result<(), EgressError> {
        Ok(())
    }
}

/// The labels of a run with the egress class label `value`.
fn labelled(value: &str) -> BTreeMap<String, String> {
    BTreeMap::from([(egress_label::EGRESS_CLASS.to_owned(), value.to_owned())])
}

/// Asserts that a run's egress class is read from the label the lifecycle writes and from
/// nothing else: the label with the value `target` is the class `target`, another value and
/// no label are no class. Catches a class read from any label value (a run given the class's
/// list by a stray label), and a class lost between the lifecycle and the runtime.
#[test]
fn a_runs_egress_class_is_the_label_the_lifecycle_writes() {
    assert_eq!(
        class_of(&labelled(egress_label::EGRESS_TARGET)),
        Some(EgressClass::Target)
    );
    assert_eq!(class_of(&labelled("open")), None);
    assert_eq!(class_of(&labelled("")), None);
    assert_eq!(class_of(&BTreeMap::new()), None);
    assert_eq!(egress_label::EGRESS_CLASS, "jobscheduler.dev/egress-class");
    assert_eq!(egress_label::EGRESS_TARGET, "target");
}

/// Asserts that the wiring step hands the egress the run's level, class and ports: a port
/// that keeps a list for a class is asked with the class `target`, and with none for a run of
/// no class; a port that does not (it keeps the default `attach_classed`) wires a run of no
/// class through `attach` and refuses a run of a class with a text that names the run and the
/// class, wiring nothing; and with no egress a run is wired by nothing. Catches a class
/// dropped on the way to the port, and a port without a list of the class that gives such a
/// run the host's list.
#[test]
fn the_wiring_step_hands_the_egress_the_level_the_class_and_the_ports() {
    let port = PortMap {
        host: 8080,
        container: 80,
    };
    let classed = Classed::default();
    let target = Some(EgressClass::Target);
    let wired = attach(
        Some(&classed),
        ("js-x-r4", 9),
        (JobNetwork::AllowList, target, &[port]),
    );
    assert!(matches!(wired, Ok(Some(_))));
    let wired = attach(
        Some(&classed),
        ("js-x-r5", 10),
        (JobNetwork::Open, None, &[]),
    );
    assert!(matches!(wired, Ok(Some(_))));
    let calls = std::mem::take(&mut *classed.calls.lock().expect("calls"));
    assert_eq!(
        calls,
        [
            "attach js-x-r4 9 allow-list Some(Target) 1",
            "attach js-x-r5 10 open None 0"
        ]
    );

    let plain = Adopting::default();
    let refused = attach(
        Some(&plain),
        ("js-x-r6", 11),
        (JobNetwork::AllowList, target, &[]),
    );
    let said = refused.err().expect("a refusal").to_string();
    assert!(said.contains("wiring run js-x-r6"), "{said}");
    assert!(said.contains("no allow-list of the class"), "{said}");
    let unclassed = attach(
        Some(&plain),
        ("js-x-r7", 12),
        (JobNetwork::AllowList, None, &[]),
    );
    let said = unclassed.err().expect("exhausted").to_string();
    assert!(said.contains("every address block of the pool"), "{said}");
    let none = attach(None, ("js-x-r8", 13), (JobNetwork::None, None, &[]));
    assert!(matches!(none, Ok(None)));
}
