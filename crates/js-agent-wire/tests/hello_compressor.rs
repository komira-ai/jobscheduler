//! Whether a Mac's compressor and swap are active, as the shape the server builds from a hello:
//! the hello's optional `compressor` becomes the capability `compressor` (`true` or `false`), and
//! an agent cannot claim it through its `capabilities` map.

mod common;

use common::{hello, map};
use js_agent_wire::Hello;
use js_types::COMPRESSOR_KEY;
use serde_json::json;

/// The hello of the release before the field, as that release's agents send it.
const PREVIOUS_HELLO: &str = include_str!("fixtures/v0.1.208/hello_per_job.json");

fn with(compressor: Option<bool>) -> Hello {
    Hello {
        compressor,
        ..hello()
    }
}

/// The value of capability `key` in the shape of `said`.
fn capability(said: &Hello, key: &str) -> Option<String> {
    said.to_shape().unwrap().capabilities().get(key).cloned()
}

/// Asserts the key name the placer reads, and that a hello of the release before (no field)
/// parses with none and gives a shape without the capability. It catches a required field, which
/// would refuse every deployed agent, a renamed key, and a default that reads an absent figure as
/// the compressor off.
#[test]
fn a_hello_without_the_compressor_has_a_shape_without_it() {
    assert_eq!(COMPRESSOR_KEY, "compressor");
    let previous: Hello = serde_json::from_str(PREVIOUS_HELLO).unwrap();
    assert_eq!(previous.compressor, None);
    assert_eq!(previous.validate(), Ok(()));
    assert_eq!(capability(&previous, COMPRESSOR_KEY), None);
    assert_eq!(capability(&with(None), COMPRESSOR_KEY), None);
}

/// Asserts a hello with the compressor active gives a shape with `compressor` as `true`, one with
/// it inactive gives `false`, and the shape keeps the capabilities the agent sent. It catches an
/// inactive compressor dropped like an absent one, which would hide a Mac that reported it off,
/// and the agent's other capabilities lost.
#[test]
fn the_shape_lists_the_compressor_the_hello_reported_true_or_false() {
    let on = with(Some(true));
    assert_eq!(capability(&on, COMPRESSOR_KEY).as_deref(), Some("true"));
    assert_eq!(capability(&on, "os").as_deref(), Some("macos"));
    let off = with(Some(false));
    assert_eq!(capability(&off, COMPRESSOR_KEY).as_deref(), Some("false"));
    assert_eq!(capability(&off, "os").as_deref(), Some("macos"));
}

/// Asserts a hello whose `capabilities` map claims `compressor` while its field is absent gives a
/// shape without it, and that the claim is replaced by the field's value when the field is sent.
/// It catches an agent (or an operator's flag) claiming a compressor its hello's field does not
/// state.
#[test]
fn an_agent_cannot_claim_the_compressor_through_its_capabilities() {
    let claims = map(&[("os", "macos"), (COMPRESSOR_KEY, "true")]);
    let claiming = Hello {
        capabilities: claims.clone(),
        ..with(None)
    };
    assert_eq!(capability(&claiming, COMPRESSOR_KEY), None);
    assert_eq!(capability(&claiming, "os").as_deref(), Some("macos"));

    let stated = Hello {
        capabilities: claims,
        ..with(Some(false))
    };
    assert_eq!(
        capability(&stated, COMPRESSOR_KEY).as_deref(),
        Some("false")
    );
}

/// Asserts a hello without the compressor writes no key and reads back with none, and one with it
/// (false included) writes the key `compressor` and reads back the same hello. It catches a
/// `null` written for an absent figure, which a deployed server would misread, and a renamed key.
#[test]
fn the_compressor_is_optional_on_the_hello() {
    let absent = serde_json::to_value(with(None)).unwrap();
    assert!(absent.get("compressor").is_none(), "{absent}");
    assert_eq!(serde_json::from_value::<Hello>(absent).unwrap(), with(None));

    for on in [false, true] {
        let said = with(Some(on));
        let text = serde_json::to_value(&said).unwrap();
        assert_eq!(text["compressor"], json!(on));
        assert_eq!(serde_json::from_value::<Hello>(text).unwrap(), said);
    }
}
