//! The capability key of a VM job's mounts, `vm-mounts`: named, detected so an operator cannot
//! claim it, kept from a node's report, and matched exactly by a request.

use js_caps::{
    DETECTED_KEYS, FLAG_SET, LAYERED_ROOTFS, NodeCaps, ReportError, Request, RequestError, Unmet,
    VM_MOUNTS,
};

fn req(props: &[(&str, &str)]) -> Result<Request, RequestError> {
    Request::parse(props.iter().copied())
}

/// A node reporting `entries` beside an arch.
fn node(entries: &[(&str, &str)]) -> Result<NodeCaps, ReportError> {
    let arch = [("arch", "x86_64")];
    NodeCaps::from_report(arch.iter().chain(entries).copied())
}

/// Asserts that the key carries the name the agent writes and is in `DETECTED_KEYS`, the
/// list the agent refuses an operator's `--capability` against. Catches the key left out of
/// the list: a flag could then claim VM mounts on a host whose agent cannot make them, and a
/// VM job with mounts placed there would be refused at its start.
#[test]
fn a_flag_cannot_claim_vm_mounts() {
    assert_eq!(VM_MOUNTS, "vm-mounts");
    assert_eq!(FLAG_SET, "true");
    assert!(DETECTED_KEYS.contains(&VM_MOUNTS));
}

/// Asserts that a request naming the key parses and reads back as the same pair, and that a
/// request naming it twice is refused naming it. Catches the key missing from the exact keys,
/// where a request naming it is refused as an unknown key and no VM job with mounts can be
/// placed at all.
#[test]
fn a_request_for_vm_mounts_parses() {
    let request = req(&[(VM_MOUNTS, FLAG_SET)]).unwrap();
    assert_eq!(request.exact(VM_MOUNTS), Some("true"));
    assert_eq!(request.properties(), [("vm-mounts", "true".to_owned())]);
    let twice = req(&[(VM_MOUNTS, "true"), (VM_MOUNTS, "true")]);
    assert_eq!(twice, Err(RequestError::Repeated("vm-mounts".into())));
}

/// Asserts that a node's `vm-mounts=true` survives `from_report` and satisfies the request,
/// while a node that reports no such key, another value, or only `layered-rootfs`, does not,
/// and the miss is named. Catches a report reader that drops the key, which would leave every
/// VM job with mounts unplaceable, and a match that takes `layered-rootfs` for it, which
/// would send such a job to an agent whose guest cannot make the mounts.
#[test]
fn a_reported_vm_mounts_is_matched_exactly() {
    let mounted = req(&[(VM_MOUNTS, FLAG_SET)]).unwrap();
    let reporting = node(&[(VM_MOUNTS, FLAG_SET)]).unwrap();
    assert!(mounted.matches(&reporting));
    let unmet = [Unmet::Exact {
        key: "vm-mounts",
        want: "true",
    }];
    let silent = node(&[]).unwrap();
    assert_eq!(mounted.unmet(&silent), unmet);
    assert_eq!(mounted.unmet(&silent)[0].to_string(), "vm-mounts=true");
    let other = node(&[(VM_MOUNTS, "false")]).unwrap();
    assert_eq!(mounted.unmet(&other), unmet);
    let layered = node(&[(LAYERED_ROOTFS, FLAG_SET)]).unwrap();
    assert_eq!(mounted.unmet(&layered), unmet);
    assert!(Request::default().matches(&silent));
}

/// Asserts that a report naming the key twice is refused naming it, as every single-valued
/// entry is. Catches a report whose second entry silently replaces the first.
#[test]
fn a_report_with_vm_mounts_twice_is_refused() {
    let twice = node(&[(VM_MOUNTS, "true"), (VM_MOUNTS, "true")]);
    assert_eq!(twice, Err(ReportError::Repeated("vm-mounts".into())));
}
