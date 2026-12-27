//! The anchor text of fixture policies, against golden files. The Mojo package
//! `src/js_mac_provision` reads the same files, so the Rust renderer and the Mojo one are held to
//! one text.

use js_mac_provision::{AnchorName, Endpoint, UidRange, render};

const TWO_ENDPOINTS: &str = include_str!("golden/anchor-two-endpoints.pf");
const NO_ENDPOINT: &str = include_str!("golden/anchor-no-endpoint.pf");
const ONE_UID: &str = include_str!("golden/anchor-one-uid.pf");

fn endpoints(list: &[&str]) -> Vec<Endpoint> {
    list.iter().map(|t| t.parse().unwrap()).collect()
}

#[test]
fn the_anchor_of_two_endpoints_is_the_golden_file() {
    let anchor: AnchorName = "com.apple/com.komira.js.pool".parse().unwrap();
    let text = render(
        UidRange::new(600, 3).unwrap(),
        &endpoints(&["198.51.100.7:8443", "192.0.2.10:443"]),
        &anchor,
    );
    assert_eq!(text, TWO_ENDPOINTS);
}

#[test]
fn the_anchor_of_no_endpoint_is_the_golden_file() {
    let anchor: AnchorName = "com.apple/com.komira.js.pool".parse().unwrap();
    let text = render(UidRange::new(600, 3).unwrap(), &[], &anchor);
    assert_eq!(text, NO_ENDPOINT);
}

#[test]
fn the_anchor_of_one_uid_is_the_golden_file() {
    let anchor: AnchorName = "a".parse().unwrap();
    let text = render(
        UidRange::new(701, 1).unwrap(),
        &endpoints(&["192.0.2.10:443"]),
        &anchor,
    );
    assert_eq!(text, ONE_UID);
}
