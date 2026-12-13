//! Whether the host has zswap on, and its swap size, as the shape the server builds from a hello:
//! the hello's optional `zswap` and `swap_bytes` become the capabilities `swap-bytes` and `zswap`,
//! and an agent cannot claim either through its `capabilities` map.

mod common;

use common::{hello, map};
use js_agent_wire::Hello;
use js_types::{SWAP_BYTES_KEY, ZSWAP_KEY};
use serde_json::json;

/// The hello of the release before the field, as that release's agents send it.
const PREVIOUS_HELLO: &str = include_str!("fixtures/v0.1.208/hello_per_job.json");

fn with(swap: Option<u64>, zswap: Option<bool>) -> Hello {
    Hello {
        swap_bytes: swap,
        zswap,
        ..hello()
    }
}

/// The value of capability `key` in the shape of `said`.
fn capability(said: &Hello, key: &str) -> Option<String> {
    said.to_shape().unwrap().capabilities().get(key).cloned()
}

/// Asserts the key names the placer reads, and that a hello of the release before (neither
/// field) parses with both absent and gives a shape with neither capability. It catches a
/// required field, which would refuse every deployed agent, a renamed key, and a default that
/// reads an absent figure as zero swap or zswap off.
#[test]
fn a_hello_without_the_swap_facts_has_a_shape_without_them() {
    assert_eq!((SWAP_BYTES_KEY, ZSWAP_KEY), ("swap-bytes", "zswap"));
    let previous: Hello = serde_json::from_str(PREVIOUS_HELLO).unwrap();
    assert_eq!((previous.swap_bytes, previous.zswap), (None, None));
    assert_eq!(previous.validate(), Ok(()));
    assert_eq!(capability(&previous, SWAP_BYTES_KEY), None);
    assert_eq!(capability(&previous, ZSWAP_KEY), None);
}

/// Asserts a hello with 64 GiB of swap and zswap on gives a shape with `swap-bytes` in whole
/// bytes and `zswap` as `true`; zswap off gives no `zswap` key; no swap gives `swap-bytes` of 0;
/// and the shape keeps the capabilities the agent sent. It catches a size sent as GiB, zswap off
/// listed as a capability, and the agent's other capabilities lost.
#[test]
fn the_shape_lists_the_swap_size_and_zswap_the_hello_reported() {
    let on = with(Some(64 << 30), Some(true));
    assert_eq!(
        capability(&on, SWAP_BYTES_KEY).as_deref(),
        Some("68719476736")
    );
    assert_eq!(capability(&on, ZSWAP_KEY).as_deref(), Some("true"));
    assert_eq!(capability(&on, "os").as_deref(), Some("macos"));

    let off = with(Some(64 << 30), Some(false));
    assert_eq!(
        capability(&off, SWAP_BYTES_KEY).as_deref(),
        Some("68719476736")
    );
    assert_eq!(capability(&off, ZSWAP_KEY), None);

    let none = with(Some(0), None);
    assert_eq!(capability(&none, SWAP_BYTES_KEY).as_deref(), Some("0"));
    assert_eq!(capability(&none, ZSWAP_KEY), None);
}

/// Asserts a hello whose `capabilities` map claims `swap-bytes` and `zswap` while its fields are
/// absent gives a shape with neither, and that claims in the map are replaced by the fields when
/// both are present. It catches an agent (or an operator's flag) claiming swap facts its hello's
/// fields do not state.
#[test]
fn an_agent_cannot_claim_the_swap_facts_through_its_capabilities() {
    let claims = map(&[("os", "linux"), (SWAP_BYTES_KEY, "1"), (ZSWAP_KEY, "true")]);
    let claiming = Hello {
        capabilities: claims.clone(),
        ..with(None, None)
    };
    assert_eq!(capability(&claiming, SWAP_BYTES_KEY), None);
    assert_eq!(capability(&claiming, ZSWAP_KEY), None);
    assert_eq!(capability(&claiming, "os").as_deref(), Some("linux"));

    let stated = Hello {
        capabilities: claims,
        ..with(Some(2), Some(false))
    };
    assert_eq!(capability(&stated, SWAP_BYTES_KEY).as_deref(), Some("2"));
    assert_eq!(capability(&stated, ZSWAP_KEY), None);
}

/// Asserts a hello without zswap writes no key and reads back with none, and one with it (false
/// included) writes the key `zswap` and reads back the same hello. It catches a `null` written for
/// an absent figure, which a deployed server would misread, and a renamed key.
#[test]
fn zswap_is_optional_on_the_hello() {
    let absent = serde_json::to_value(with(None, None)).unwrap();
    assert!(absent.get("zswap").is_none(), "{absent}");
    assert_eq!(
        serde_json::from_value::<Hello>(absent).unwrap(),
        with(None, None)
    );

    for on in [false, true] {
        let said = with(None, Some(on));
        let text = serde_json::to_value(&said).unwrap();
        assert_eq!(text["zswap"], json!(on));
        assert_eq!(serde_json::from_value::<Hello>(text).unwrap(), said);
    }
}
